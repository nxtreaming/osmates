// display/layout, display/watch and display/arrange in Linux (ADR-0226): the desktop of the user at the screen says
// where its outputs are, each matched to a port of the machine by the EDID the kernel lists in /sys/class/drm. X.Org
// and GNOME are read in `session display` as the user, through RandR and mutter's DisplayConfig, which wait for their
// own change notices; Plasma through kscreen-doctor, read again each second while a watch waits; Hyprland through
// hyprctl, whose event socket wakes a watch, also read again each second for moves. A greeter or a desktop still
// starting is -32008, as display/set has it; another desktop is -32007.

use std::collections::BTreeMap;
#[cfg(target_os = "linux")]
use std::io::Read as _;
use std::sync::Mutex;
#[cfg(target_os = "linux")]
use std::time::{Duration, Instant};

use osmates_agent::display_wire::{self, Layout};
#[cfg(target_os = "linux")]
use osmates_agent::display_wire::{ArrangeParams, Read, WatchParams};

use crate::desktop::{Screen, SessionType};
use crate::protocol::RpcError;
#[cfg(target_os = "linux")]
use crate::users::Account;

pub const READS: &str = "the agent reads display layouts on X11, GNOME, Plasma and Hyprland";
const STARTING: &str = "the desktop is still starting";
#[cfg(target_os = "linux")]
const STEP: Duration = Duration::from_secs(6);
#[cfg(target_os = "linux")]
const POLL: Duration = Duration::from_secs(1);
#[cfg(target_os = "linux")]
const SETTLE: Duration = Duration::from_secs(2);

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Desktop {
    X11,
    Gnome,
    Plasma,
    Hyprland,
}

impl Desktop {
    // Right after a sign-in the compositor's socket is not in the session yet: still starting, not another desktop.
    fn of_session(
        screen: &Screen,
        environment: &BTreeMap<String, String>,
    ) -> Result<Desktop, RpcError> {
        if screen.session_type == SessionType::Wayland
            && crate::desktop::require_wayland(environment).is_err()
        {
            return Err(RpcError::new(RpcError::NOT_SIGNED_IN, STARTING));
        }
        Desktop::of(screen, environment)
    }

    pub fn name(self) -> &'static str {
        match self {
            Desktop::X11 => "x11",
            Desktop::Gnome => "gnome",
            Desktop::Plasma => "plasma",
            Desktop::Hyprland => "hyprland",
        }
    }

    // An X11 session is read through its X server whatever its desktop; on Wayland, the compositor's own tools.
    pub fn of(
        screen: &Screen,
        environment: &BTreeMap<String, String>,
    ) -> Result<Desktop, RpcError> {
        if screen.session_type == SessionType::X11 {
            return Ok(Desktop::X11);
        }
        if environment
            .get("HYPRLAND_INSTANCE_SIGNATURE")
            .is_some_and(|value| !value.is_empty())
        {
            return Ok(Desktop::Hyprland);
        }
        let current = environment
            .get("XDG_CURRENT_DESKTOP")
            .map(|value| value.to_ascii_uppercase())
            .unwrap_or_default();
        let names: Vec<&str> = current.split(':').collect();
        if names.contains(&"GNOME") {
            Ok(Desktop::Gnome)
        } else if names.contains(&"KDE") {
            Ok(Desktop::Plasma)
        } else {
            Err(RpcError::unavailable(READS))
        }
    }
}

// Each change a run of the agent sees takes the next generation; the first read is generation 1.
struct Generations {
    generation: u64,
    last: Option<Layout>,
}

static GENERATIONS: Mutex<Generations> = Mutex::new(Generations {
    generation: 0,
    last: None,
});

#[cfg(target_os = "linux")]
// One change of the desktop's displays at a time: each reads the layout it changes, and a change made over another
// one's makes xrandr fail, as when every display window asks for its size at once.
static CHANGES: Mutex<()> = Mutex::new(());

fn noted(mut layout: Layout) -> Layout {
    let mut generations = GENERATIONS
        .lock()
        .expect("the generations' lock is never poisoned");
    layout.generation = 0;
    if generations.last.as_ref() != Some(&layout) {
        generations.generation += 1;
        generations.last = Some(layout.clone());
    }
    layout.generation = generations.generation;
    layout
}

#[cfg(target_os = "linux")]
// The connector of each port with OSMates' EDID, which the kernel lists under /sys/class/drm for every account.
pub fn ports() -> BTreeMap<String, u32> {
    let mut ports = BTreeMap::new();
    let Ok(entries) = std::fs::read_dir("/sys/class/drm") else {
        return ports;
    };
    for entry in entries.flatten() {
        let name = entry.file_name().to_string_lossy().into_owned();
        let Some(connector) = display_wire::sysfs_connector(&name) else {
            continue;
        };
        let mut edid = Vec::new();
        let read = std::fs::File::open(entry.path().join("edid"))
            .and_then(|file| file.take(32 * 1024).read_to_end(&mut edid));
        if read.is_ok()
            && let Some(port) = display_wire::edid_port(&edid)
        {
            ports.insert(connector.to_string(), port);
        }
    }
    ports
}

#[cfg(target_os = "linux")]
struct Context {
    desktop: Desktop,
    screen: Screen,
    account: Account,
    environment: BTreeMap<String, String>,
}

#[cfg(target_os = "linux")]
fn context(deadline: Instant) -> Result<Context, RpcError> {
    let screen = super::desktop_screen(
        crate::desktop::screen(deadline)?,
        crate::desktop::display_manager_enabled(deadline),
    )?;
    let (account, environment) = crate::desktop::session(&screen, &BTreeMap::new(), deadline)?;
    let desktop = Desktop::of_session(&screen, &environment)?;
    Ok(Context {
        desktop,
        screen,
        account,
        environment,
    })
}

#[cfg(target_os = "linux")]
impl Context {
    fn run(&self, argv: &[&str], deadline: Instant) -> Result<String, RpcError> {
        crate::desktop::run_as(&self.account, &self.environment, argv, deadline)
    }

    fn session(&self, arguments: &[&str], deadline: Instant) -> Result<String, RpcError> {
        let program = std::env::current_exe()
            .map_err(|error| RpcError::system("cannot find the agent's executable", &error))?;
        let program = program.to_string_lossy();
        let mut argv = vec![program.as_ref(), "session", "display"];
        argv.extend_from_slice(arguments);
        self.run(&argv, deadline)
    }

    // What the desktop shows once a change came or `wait` passed; at once without a wait.
    fn read(&self, wait: Duration) -> Result<Read, RpcError> {
        let deadline = Instant::now() + wait + STEP;
        let milliseconds = wait.as_millis().to_string();
        let text = match self.desktop {
            Desktop::X11 => self.session(&["x11", &milliseconds], deadline)?,
            Desktop::Gnome => self.session(&["gnome", &milliseconds], deadline)?,
            Desktop::Plasma => {
                std::thread::sleep(wait.min(POLL));
                self.run(&["kscreen-doctor", "-j"], deadline)?
            }
            Desktop::Hyprland => {
                self.wait_for_hyprland(wait.min(POLL));
                self.run(&["hyprctl", "-j", "monitors"], deadline)?
            }
        };
        let read = match self.desktop {
            Desktop::X11 => display_wire::x11(&text),
            Desktop::Gnome => display_wire::gnome(&text),
            Desktop::Plasma => display_wire::plasma(&text),
            Desktop::Hyprland => display_wire::hyprland(&text),
        };
        read.map_err(RpcError::failed)
    }

    // Hyprland's event socket names a monitor added or removed at once; a move only shows in the next read.
    fn wait_for_hyprland(&self, wait: Duration) {
        if wait.is_zero() {
            return;
        }
        let path = match (
            self.environment.get("XDG_RUNTIME_DIR"),
            self.environment.get("HYPRLAND_INSTANCE_SIGNATURE"),
        ) {
            (Some(runtime), Some(instance)) => format!("{runtime}/hypr/{instance}/.socket2.sock"),
            _ => return std::thread::sleep(wait),
        };
        let deadline = Instant::now() + wait;
        let Ok(mut socket) = std::os::unix::net::UnixStream::connect(&path) else {
            return std::thread::sleep(wait);
        };
        let mut buffer = [0u8; 4096];
        let mut line = Vec::new();
        loop {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() || socket.set_read_timeout(Some(left)).is_err() {
                return;
            }
            match socket.read(&mut buffer) {
                Ok(0) | Err(_) => return,
                Ok(read) => {
                    line.extend_from_slice(&buffer[..read]);
                    if line.split(|&byte| byte == b'\n').any(|event| {
                        event.starts_with(b"monitoradded") || event.starts_with(b"monitorremoved")
                    }) {
                        return;
                    }
                    if let Some(end) = line.iter().rposition(|&byte| byte == b'\n') {
                        line.drain(..=end);
                    }
                }
            }
        }
    }

    fn layout(&self, read: &Read) -> Layout {
        noted(display_wire::layout(self.desktop.name(), read, &ports(), 0))
    }
}

#[cfg(target_os = "linux")]
pub fn layout() -> Result<Layout, RpcError> {
    let context = context(Instant::now() + STEP)?;
    Ok(context.layout(&context.read(Duration::ZERO)?))
}

#[cfg(target_os = "linux")]
// The layout once its generation is other than `after`, or at the wait's end.
pub fn watch(params: WatchParams) -> Result<Layout, RpcError> {
    let params = params.checked().map_err(RpcError::invalid_params)?;
    let deadline = Instant::now() + Duration::from_millis(params.wait_ms);
    let context = context(Instant::now() + STEP)?;
    let mut layout = context.layout(&context.read(Duration::ZERO)?);
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if Some(layout.generation) != params.after || left.is_zero() {
            return Ok(layout);
        }
        layout = context.layout(&context.read(left)?);
    }
}

#[cfg(target_os = "linux")]
// Each display named at its place, the others where they are, and the primary; the answer is what the desktop applied
// once it settled, within 2 seconds.
pub fn arrange(params: ArrangeParams) -> Result<Layout, RpcError> {
    let params = params.checked().map_err(RpcError::invalid_params)?;
    let _change = CHANGES
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let context = context(Instant::now() + STEP)?;
    let current = context.layout(&context.read(Duration::ZERO)?);
    if params.units != current.units {
        return Err(RpcError::invalid_params(format!(
            "the desktop lays its displays out in {:?}, not {:?}",
            current.units, params.units
        )));
    }
    let places = display_wire::arranged(&current, &params);
    let primary = params.primary.and_then(|display| {
        current
            .displays
            .iter()
            .find(|output| output.display == display)
            .map(|output| output.connector.clone())
    });
    let deadline = Instant::now() + STEP;
    match context.desktop {
        Desktop::X11 => {
            let arguments = display_wire::xrandr_arguments(&places, primary.as_deref());
            let mut argv = vec!["xrandr"];
            argv.extend(arguments.iter().map(String::as_str));
            context.run(&argv, deadline)?;
        }
        Desktop::Gnome => {
            let places = serde_json::json!({ "places": places, "primary": primary }).to_string();
            context.session(&["gnome-arrange", &places], deadline)?;
        }
        Desktop::Plasma => {
            let arguments = display_wire::kscreen_arguments(&places, primary.as_deref());
            let mut argv = vec!["kscreen-doctor"];
            argv.extend(arguments.iter().map(String::as_str));
            context.run(&argv, deadline)?;
        }
        Desktop::Hyprland => hyprland_arrange(&context, &places, deadline)?,
    }
    let settled = Instant::now() + SETTLE;
    loop {
        let layout = context.layout(&context.read(Duration::ZERO)?);
        let placed = places.iter().all(|(connector, x, y)| {
            layout
                .displays
                .iter()
                .any(|output| &output.connector == connector && (output.x, output.y) == (*x, *y))
        });
        if placed || Instant::now() + super::POLL >= settled {
            return Ok(layout);
        }
        std::thread::sleep(super::POLL);
    }
}

#[cfg(target_os = "linux")]
// display/set: the output of the display the host names takes the mode, and its scale where the desktop scales each
// output, and the outputs beside it move with its new size. Display 0 of a GPU without ports is the desktop's primary
// output, or its first.
pub fn set(params: super::Params, deadline: Instant) -> Result<super::Shown, RpcError> {
    let _change = CHANGES
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    let context = context(deadline).map_err(|error| {
        if error.code == RpcError::UNAVAILABLE && error.message == READS {
            RpcError::unavailable(super::SETS)
        } else {
            error
        }
    })?;
    let read = context.read(Duration::ZERO)?;
    let ported = ports()
        .into_iter()
        .find(|(_, port)| *port == params.display)
        .map(|(connector, _)| connector)
        .filter(|connector| read.outputs.iter().any(|raw| &raw.connector == connector));
    if ported.is_none() && params.display != 0 {
        return Err(RpcError::failed(format!(
            "no output of the desktop shows display {}",
            params.display
        )));
    }
    if context.desktop == Desktop::X11 {
        let beside = ported.as_deref().map_or(Vec::new(), |connector| {
            display_wire::resized(&read, connector, params.width, params.height)
        });
        let mut xrandr = super::SessionXrandr {
            account: &context.account,
            environment: &context.environment,
        };
        return super::apply_mode(&mut xrandr, params, ported.as_deref(), &beside, deadline);
    }
    let raw = match &ported {
        Some(connector) => read.outputs.iter().find(|raw| &raw.connector == connector),
        None if context.desktop == Desktop::Hyprland => None,
        None => read
            .outputs
            .iter()
            .find(|raw| raw.primary)
            .or(read.outputs.first()),
    };
    let (width, height) = display_wire::sides(
        params.width,
        params.height,
        f64::from(params.scale),
        raw.map_or(0, |raw| raw.transform),
    );
    let beside = raw.map_or(Vec::new(), |raw| {
        display_wire::resized(&read, &raw.connector, width, height)
    });
    match context.desktop {
        Desktop::Hyprland => {
            let shown = super::hyprland::set_on(
                &context.screen,
                &context.account,
                &context.environment,
                params,
                raw.map(|raw| raw.connector.as_str()),
                raw.map(|raw| (raw.x, raw.y)),
                deadline,
            )?;
            let places = raw.map_or(Vec::new(), |raw| {
                display_wire::pinned(&read, &raw.connector, &beside)
            });
            hyprland_arrange(&context, &places, deadline)?;
            Ok(shown)
        }
        Desktop::Gnome => {
            let raw = raw.ok_or_else(|| RpcError::failed("mutter shows no monitor"))?;
            let request = display_wire::GnomeSet {
                connector: raw.connector.clone(),
                width: params.width,
                height: params.height,
                scale: params.scale,
            };
            let text =
                context.session(&["gnome-set", &serde_json::to_string(&request)?], deadline)?;
            let state: display_wire::GnomeState = serde_json::from_str(&text)
                .map_err(|_| RpcError::failed("mutter's display state was unreadable"))?;
            let shown = state
                .monitors
                .iter()
                .find(|monitor| monitor.connector == raw.connector)
                .and_then(|monitor| monitor.mode.as_ref())
                .zip(
                    state
                        .logical
                        .iter()
                        .find(|logical| logical.connectors.contains(&raw.connector)),
                )
                .and_then(|(mode, logical)| {
                    Some((
                        u32::try_from(mode.width).ok()?,
                        u32::try_from(mode.height).ok()?,
                        logical.scale,
                    ))
                });
            whole(shown, "mutter")
        }
        Desktop::Plasma => {
            let raw = raw.ok_or_else(|| RpcError::failed("kscreen-doctor shows no output"))?;
            plasma_set(&context, &raw.connector, params, &beside, deadline)
        }
        Desktop::X11 => unreachable!("X11 returned above"),
    }
}

#[cfg(target_os = "linux")]
// Once the output lists a mode of the size, which it does a moment after the device's change, it takes that mode and
// the scale; the answer is what it shows once it has held the size for a moment, or when the deadline is near. Plasma
// may then apply what it keeps for the connector's new EDID over it, so the change is made once more when Plasma
// shows something else a second after it, or after it had shown it.
fn plasma_set(
    context: &Context,
    connector: &str,
    params: super::Params,
    beside: &[(String, i64, i64)],
    deadline: Instant,
) -> Result<super::Shown, RpcError> {
    let read = || context.run(&["kscreen-doctor", "-j"], deadline);
    let preferred_by = (Instant::now() + super::PREFERRED_WAIT).min(deadline);
    let mode = loop {
        let mode = display_wire::plasma_mode(&read()?, connector, params.width, params.height)
            .map_err(RpcError::failed)?;
        if mode.is_some() || Instant::now() + super::POLL > preferred_by {
            break mode;
        }
        std::thread::sleep(super::POLL);
    };
    let shown = || -> Result<Option<(u32, u32, f64)>, RpcError> {
        display_wire::plasma_shown(&read()?, connector).map_err(RpcError::failed)
    };
    let Some(mode) = mode else {
        return whole(shown()?, "kscreen-doctor");
    };
    let arguments = display_wire::kscreen_set_arguments(connector, &mode, params.scale, beside);
    let mut argv = vec!["kscreen-doctor"];
    argv.extend(arguments.iter().map(String::as_str));
    const SETTLE: Duration = Duration::from_millis(600);
    const AGAIN_AFTER: Duration = Duration::from_secs(1);
    context.run(&argv, deadline)?;
    let mut applied_at = Instant::now();
    let mut applied_again = false;
    let mut shown_since: Option<Instant> = None;
    loop {
        let current = shown()?;
        let now = Instant::now();
        let done = current.is_some_and(|(width, height, scale)| {
            (width, height) == (params.width, params.height)
                && (scale - f64::from(params.scale)).abs() < 0.001
        });
        if done {
            let since = *shown_since.get_or_insert(now);
            if now.duration_since(since) >= SETTLE {
                return whole(current, "kscreen-doctor");
            }
        } else if !applied_again
            && (shown_since.is_some() || now.duration_since(applied_at) >= AGAIN_AFTER)
        {
            context.run(&argv, deadline)?;
            applied_at = Instant::now();
            applied_again = true;
            shown_since = None;
        } else {
            shown_since = None;
        }
        if Instant::now() + super::POLL >= deadline {
            return whole(current, "kscreen-doctor");
        }
        std::thread::sleep(super::POLL);
    }
}

#[cfg(target_os = "linux")]
// A mode the desktop shows at a whole scale, which the host takes.
fn whole(shown: Option<(u32, u32, f64)>, tool: &str) -> Result<super::Shown, RpcError> {
    let (width, height, scale) =
        shown.ok_or_else(|| RpcError::failed(format!("{tool} shows no mode for the display")))?;
    let scale = super::LINUX_SCALES
        .clone()
        .find(|whole| (scale - f64::from(*whole)).abs() < 0.001)
        .filter(|_| super::LINUX_SIDES.contains(&width) && super::LINUX_SIDES.contains(&height))
        .ok_or_else(|| {
            RpcError::failed(format!(
                "{tool} did not report a supported mode at scale 1 or 2"
            ))
        })?;
    Ok(super::Shown {
        width,
        height,
        dpi: 96 * scale,
        scale,
    })
}

#[cfg(target_os = "linux")]
#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
struct HyprlandMode {
    name: String,
    width: u32,
    height: u32,
    refresh_rate: f64,
    scale: f64,
}

#[cfg(target_os = "linux")]
// Each monitor at its mode and scale, at its new place, through the same rule display/set uses.
fn hyprland_arrange(
    context: &Context,
    places: &[(String, i64, i64)],
    deadline: Instant,
) -> Result<(), RpcError> {
    let monitors: Vec<HyprlandMode> =
        serde_json::from_str(&context.run(&["hyprctl", "-j", "monitors"], deadline)?)
            .map_err(|_| RpcError::failed("hyprctl returned invalid monitors"))?;
    for (connector, x, y) in places {
        let Some(monitor) = monitors.iter().find(|monitor| &monitor.name == connector) else {
            continue;
        };
        if monitor.name.chars().any(|c| c == ',' || c.is_control())
            || !monitor.refresh_rate.is_finite()
            || !monitor.scale.is_finite()
        {
            return Err(RpcError::failed("hyprctl returned an invalid monitor"));
        }
        // JSON string quoting is also valid Lua here because control characters were rejected above.
        let output = serde_json::to_string(&monitor.name)?;
        let rule = format!(
            "hl.monitor({{output={output},mode=\"{}x{}@{}\",position=\"{x}x{y}\",scale={}}})",
            monitor.width, monitor.height, monitor.refresh_rate, monitor.scale
        );
        let answer = context.run(&["hyprctl", "eval", &rule], deadline)?;
        if answer.trim() != "ok" {
            return Err(RpcError::failed("hyprctl refused the monitor's place"));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn screen(session_type: SessionType) -> Screen {
        Screen {
            user: "me".into(),
            session_type,
            display: None,
            session: "2".into(),
            locked: false,
        }
    }

    fn environment(pairs: &[(&str, &str)]) -> BTreeMap<String, String> {
        pairs
            .iter()
            .map(|(name, value)| (name.to_string(), value.to_string()))
            .collect()
    }

    #[test]
    fn each_desktop_is_read_with_its_own_tools() {
        let wayland = screen(SessionType::Wayland);
        let of = |pairs: &[(&str, &str)]| Desktop::of(&wayland, &environment(pairs));
        assert_eq!(
            Desktop::of(&screen(SessionType::X11), &environment(&[])).unwrap(),
            Desktop::X11
        );
        assert_eq!(
            of(&[("HYPRLAND_INSTANCE_SIGNATURE", "abc")]).unwrap(),
            Desktop::Hyprland
        );
        assert_eq!(
            of(&[("XDG_CURRENT_DESKTOP", "GNOME")]).unwrap(),
            Desktop::Gnome
        );
        assert_eq!(
            of(&[("XDG_CURRENT_DESKTOP", "ubuntu:GNOME")]).unwrap(),
            Desktop::Gnome
        );
        assert_eq!(
            of(&[("XDG_CURRENT_DESKTOP", "KDE")]).unwrap(),
            Desktop::Plasma
        );
        let other = of(&[("XDG_CURRENT_DESKTOP", "sway")]).unwrap_err();
        assert_eq!(
            (other.code, other.message.as_str()),
            (RpcError::UNAVAILABLE, READS)
        );
        assert!(of(&[]).is_err());
        let names = [
            Desktop::X11,
            Desktop::Gnome,
            Desktop::Plasma,
            Desktop::Hyprland,
        ]
        .map(Desktop::name);
        assert_eq!(
            names,
            ["x11", "gnome", "plasma", "hyprland"],
            "the layout's desktop"
        );
    }

    #[test]
    fn a_wayland_session_without_its_socket_is_still_starting() {
        let wayland = screen(SessionType::Wayland);
        let gnome = [
            ("XDG_CURRENT_DESKTOP", "ubuntu:GNOME"),
            ("XDG_RUNTIME_DIR", "/run/user/501"),
        ];
        let starting = Desktop::of_session(&wayland, &environment(&gnome)).unwrap_err();
        assert_eq!(
            (starting.code, starting.message.as_str()),
            (RpcError::NOT_SIGNED_IN, STARTING)
        );
        assert_eq!(starting.data, None, "nobody else is at the screen");
        let started = [gnome.as_slice(), &[("WAYLAND_DISPLAY", "wayland-0")]].concat();
        assert_eq!(
            Desktop::of_session(&wayland, &environment(&started)).unwrap(),
            Desktop::Gnome
        );
        let other = [
            ("XDG_CURRENT_DESKTOP", "sway"),
            ("XDG_RUNTIME_DIR", "/run/user/501"),
            ("WAYLAND_DISPLAY", "wayland-1"),
        ];
        assert_eq!(
            Desktop::of_session(&wayland, &environment(&other))
                .unwrap_err()
                .code,
            RpcError::UNAVAILABLE
        );
        assert_eq!(
            Desktop::of_session(&screen(SessionType::X11), &environment(&[])).unwrap(),
            Desktop::X11
        );
    }

    #[test]
    fn a_change_takes_the_next_generation() {
        let layout = |x| Layout {
            generation: 0,
            desktop: "x11".into(),
            units: display_wire::Units::Pixels,
            displays: vec![display_wire::Output {
                display: 0,
                connector: "Virtual-1".into(),
                x,
                y: 0,
                width: 1280,
                height: 800,
                scale: 1.0,
                transform: 0,
                primary: true,
            }],
            others: Vec::new(),
        };
        let first = noted(layout(0)).generation;
        assert_eq!(
            noted(layout(0)).generation,
            first,
            "the same layout keeps it"
        );
        assert_eq!(noted(layout(5)).generation, first + 1);
    }
}
