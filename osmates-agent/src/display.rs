// The display of the machine's virtio GPU (ADR-0030, ADR-0044): `display/set` has Windows show the GPU's monitor
// alone at the size the host gave the device, and has the user's session take the machine's scale at its next sign-in,
// through the Connecting and Configuring Displays API and the DPI settings Microsoft documents. The first logon's
// `display` command does the same with the monitor's preferred mode. The machine also has the framebuffer its firmware
// drew on, which Windows' basic display driver keeps as a monitor of its own. The API takes a change only from a
// program on the input desktop, not from a service, so the session helper makes it, or the Winlogon helper where that
// desktop has the input (ADR-0190).
//
// In Linux the kernel gives the connector the new size as its preferred mode, which a desktop does not take by itself:
// `display/set` applies it to the output of the display it names, matched by its port's EDID, and answers with the mode
// the desktop shows, within 6 seconds. X11 desktops take the mode through xrandr and keep their one scale; GNOME,
// Plasma and Hyprland take the mode and the display's scale. The outputs beside it move with its new size, so that a
// row or a column of displays keeps touching. It opens no DRM device, whose first opener would become its master while
// the display server has none (ADR-0136, ADR-0157, ADR-0226).

use std::ops::RangeInclusive;
#[cfg(any(target_os = "linux", all(test, unix)))]
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

#[cfg(any(not(target_os = "linux"), test))]
pub use osmates_agent::logon_wire::{HEIGHTS, WIDTHS};
#[cfg(any(not(target_os = "linux"), test))]
pub const SCALES: RangeInclusive<u32> = 1..=2;
#[cfg(any(target_os = "linux", all(test, unix)))]
pub const LINUX_SIDES: RangeInclusive<u32> = 320..=8192;
#[cfg(any(target_os = "linux", all(test, unix)))]
pub const LINUX_SCALES: RangeInclusive<u32> = 1..=2;

// `display` counts from 0, as the host's ports do; Windows and macOS have display 0 alone.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Params {
    pub width: u32,
    pub height: u32,
    pub scale: u32,
    #[serde(default, skip_serializing_if = "is_first")]
    pub display: u32,
}

fn is_first(display: &u32) -> bool {
    *display == 0
}

impl Params {
    #[cfg(any(not(target_os = "linux"), test))]
    pub fn checked(self) -> Result<Self, RpcError> {
        if self.display != 0 {
            return Err(RpcError::invalid_params(format!(
                "the guest draws one display, display 0, not display {}",
                self.display
            )));
        }
        if WIDTHS.contains(&self.width)
            && HEIGHTS.contains(&self.height)
            && SCALES.contains(&self.scale)
        {
            return Ok(self);
        }
        Err(RpcError::invalid_params(format!(
            "a display is {} to {} pixels wide and {} to {} high, at scale 1 or 2, not {} x {} at {}",
            WIDTHS.start(),
            WIDTHS.end(),
            HEIGHTS.start(),
            HEIGHTS.end(),
            self.width,
            self.height,
            self.scale
        )))
    }
}

// The mode Windows shows, the system DPI of the user's session, and the scale the user's settings ask for.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Shown {
    pub width: u32,
    pub height: u32,
    pub dpi: u32,
    pub scale: u32,
}

#[cfg(any(windows, test))]
impl Shown {
    pub fn answers(&self, params: &Params) -> bool {
        (self.width, self.height, self.scale) == (params.width, params.height, params.scale)
            && osmates_agent::logon_wire::DPIS.contains(&self.dpi)
    }
}

// LogPixels for a scale, as Microsoft's "DPI-related APIs and registry settings" has it: 96 is 100%, 192 is 200%.
#[cfg(any(windows, test))]
pub fn log_pixels(scale: u32) -> u32 {
    96 * scale
}

// What display/set changes: nothing that is already so.
#[cfg(any(windows, test))]
#[derive(Debug, PartialEq)]
pub struct Plan {
    pub sets_mode: bool,
    pub writes_scale: bool,
}

// `gpu_alone` is the size of the GPU's source mode while its path is the only active one; `scaling` the user's
// Win8DpiScaling and LogPixels.
#[cfg(any(windows, test))]
pub fn plan(
    gpu_alone: Option<(u32, u32)>,
    scaling: (Option<u32>, Option<u32>),
    wanted: &Params,
) -> Plan {
    Plan {
        sets_mode: gpu_alone != Some((wanted.width, wanted.height)),
        writes_scale: scaling != (Some(1), Some(log_pixels(wanted.scale))),
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
impl Params {
    pub fn checked_for_linux(self) -> Result<Self, RpcError> {
        if self.display >= osmates_agent::display_wire::PORTS {
            return Err(RpcError::invalid_params(format!(
                "the machine's displays are 0 to {}, not {}",
                osmates_agent::display_wire::PORTS - 1,
                self.display
            )));
        }
        if !LINUX_SCALES.contains(&self.scale) {
            return Err(RpcError::invalid_params("Linux draws at scale 1 or 2"));
        }
        if LINUX_SIDES.contains(&self.width) && LINUX_SIDES.contains(&self.height) {
            return Ok(self);
        }
        Err(RpcError::invalid_params(format!(
            "a Linux display is {} to {} pixels each way, not {} x {}",
            LINUX_SIDES.start(),
            LINUX_SIDES.end(),
            self.width,
            self.height
        )))
    }
}

#[cfg(target_os = "macos")]
pub fn set(params: Params) -> Result<Shown, RpcError> {
    params.checked()?;
    Err(RpcError::unavailable(
        "the agent sets the display in Windows and Linux guests only",
    ))
}

// One deadline from the request bounds every step, inside the host's 10 seconds; the kernel lists the new preferred
// mode by about 2 seconds after the device's change.
#[cfg(any(target_os = "linux", all(test, unix)))]
const LINUX_DEADLINE: Duration = Duration::from_secs(6);
#[cfg(any(target_os = "linux", all(test, unix)))]
const PREFERRED_WAIT: Duration = Duration::from_secs(4);
#[cfg(any(target_os = "linux", all(test, unix)))]
const POLL: Duration = Duration::from_millis(200);

#[cfg(target_os = "linux")]
const SETS: &str = "the agent sets display modes on X11, GNOME, Plasma and Hyprland";
#[cfg(any(target_os = "linux", all(test, unix)))]
const CONSOLE: &str = "a Linux console keeps the mode it chose at its start";

// A greeter or a desktop still starting asks the host to wait for sign-in.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn desktop_screen(
    at_screen: crate::desktop::AtScreen,
    display_manager: bool,
) -> Result<crate::desktop::Screen, RpcError> {
    use crate::desktop::AtScreen;
    match at_screen {
        AtScreen::User(screen) => Ok(screen),
        AtScreen::Greeter => Err(crate::desktop::login_screen()),
        AtScreen::Nobody if display_manager => Err(RpcError::not_signed_in(None)),
        AtScreen::Nobody => Err(RpcError::unavailable(CONSOLE)),
    }
}

#[cfg(target_os = "linux")]
mod hyprland;

// The desktop's layout (ADR-0226).
#[cfg(any(target_os = "linux", all(test, unix)))]
mod layout;
#[cfg(target_os = "linux")]
pub mod session;
#[cfg(target_os = "linux")]
pub use layout::{arrange, layout, ports, watch};

#[cfg(not(target_os = "linux"))]
pub fn layout() -> Result<osmates_agent::display_wire::Layout, RpcError> {
    Err(RpcError::unavailable(LAYOUTS))
}

#[cfg(not(target_os = "linux"))]
pub fn watch(
    params: osmates_agent::display_wire::WatchParams,
) -> Result<osmates_agent::display_wire::Layout, RpcError> {
    params.checked().map_err(RpcError::invalid_params)?;
    Err(RpcError::unavailable(LAYOUTS))
}

#[cfg(not(target_os = "linux"))]
pub fn arrange(
    params: osmates_agent::display_wire::ArrangeParams,
) -> Result<osmates_agent::display_wire::Layout, RpcError> {
    params.checked().map_err(RpcError::invalid_params)?;
    Err(RpcError::unavailable(LAYOUTS))
}

#[cfg(not(target_os = "linux"))]
const LAYOUTS: &str = "the agent reads display layouts in Linux guests only";

#[cfg(target_os = "linux")]
pub fn set(params: Params) -> Result<Shown, RpcError> {
    layout::set(params.checked_for_linux()?, Instant::now() + LINUX_DEADLINE)
}

// xrandr in the session, and the clock its waits run on, which tests replace.
#[cfg(any(target_os = "linux", all(test, unix)))]
trait Xrandr {
    fn run(&mut self, arguments: &[&str], deadline: Instant) -> Result<String, RpcError>;
    fn now(&self) -> Instant;
    fn sleep(&mut self, duration: Duration);
}

#[cfg(target_os = "linux")]
struct SessionXrandr<'a> {
    account: &'a crate::users::Account,
    environment: &'a std::collections::BTreeMap<String, String>,
}

#[cfg(target_os = "linux")]
impl Xrandr for SessionXrandr<'_> {
    fn run(&mut self, arguments: &[&str], deadline: Instant) -> Result<String, RpcError> {
        let mut argv = vec!["xrandr"];
        argv.extend_from_slice(arguments);
        crate::desktop::run_as(self.account, self.environment, &argv, deadline)
    }

    fn now(&self) -> Instant {
        Instant::now()
    }

    fn sleep(&mut self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

// Waits for the output of the display, or without one any connected output, to prefer the size, which the query also
// has the X server probe for, applies it with the outputs beside it at their new places in one call, and answers with
// the mode the output shows once it is the size or the deadline is near. Without such an output in time the answer is
// the mode shown, which the host reports as kept.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn apply_mode(
    xrandr: &mut impl Xrandr,
    params: Params,
    target: Option<&str>,
    beside: &[(String, i64, i64)],
    deadline: Instant,
) -> Result<Shown, RpcError> {
    let wanted = (params.width, params.height);
    let named = |output: &XrandrOutput| target.is_none_or(|target| output.name == target);
    let preferred_by = (xrandr.now() + PREFERRED_WAIT).min(deadline);
    let output = loop {
        let outputs = xrandr_outputs(&xrandr.run(&["--query"], deadline)?);
        if let Some(output) = outputs
            .into_iter()
            .find(|output| named(output) && output.connected && output.preferred == Some(wanted))
        {
            break Some(output.name);
        }
        if xrandr.now() + POLL > preferred_by {
            break None;
        }
        xrandr.sleep(POLL);
    };
    let Some(output) = output else {
        let outputs = xrandr_outputs(&xrandr.run(&["--current"], deadline)?);
        let shown = outputs
            .iter()
            .find(|output| named(output) && output.connected && output.current.is_some());
        return shown_mode(shown.and_then(|output| output.current));
    };
    let mut arguments = vec!["--output".to_string(), output.clone(), "--auto".to_string()];
    for (name, x, y) in beside {
        arguments.extend([
            "--output".to_string(),
            name.clone(),
            "--pos".to_string(),
            format!("{x}x{y}"),
        ]);
    }
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    xrandr.run(&arguments, deadline)?;
    loop {
        let outputs = xrandr_outputs(&xrandr.run(&["--current"], deadline)?);
        let mode = outputs
            .iter()
            .find(|shown| shown.name == output)
            .and_then(|shown| shown.current);
        if mode == Some(wanted) || xrandr.now() + POLL >= deadline {
            return shown_mode(mode);
        }
        xrandr.sleep(POLL);
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn shown_mode(mode: Option<(u32, u32)>) -> Result<Shown, RpcError> {
    let (width, height) =
        mode.ok_or_else(|| RpcError::failed("xrandr shows no connected output with a mode"))?;
    Ok(Shown {
        width,
        height,
        dpi: 96,
        scale: 1,
    })
}

// An output of `xrandr --query` or `--current`: its current mode from its line's geometry, which stays when the mode
// has left the list, and the first mode the list marks preferred.
#[cfg(any(target_os = "linux", all(test, unix)))]
#[derive(Debug, PartialEq)]
struct XrandrOutput {
    name: String,
    connected: bool,
    current: Option<(u32, u32)>,
    preferred: Option<(u32, u32)>,
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn xrandr_outputs(text: &str) -> Vec<XrandrOutput> {
    let mut outputs: Vec<XrandrOutput> = Vec::new();
    for line in text.lines() {
        if line.starts_with("Screen ") {
            continue;
        }
        let mut words = line.split_whitespace();
        if !line.starts_with(char::is_whitespace) {
            let Some(name) = words.next() else { continue };
            let rest: Vec<&str> = words.take_while(|word| !word.starts_with('(')).collect();
            outputs.push(XrandrOutput {
                name: name.to_string(),
                connected: rest.first() == Some(&"connected"),
                current: rest.iter().find_map(|word| geometry(word)),
                preferred: None,
            });
            continue;
        }
        let Some(output) = outputs.last_mut() else {
            continue;
        };
        let Some(size) = words.next().and_then(mode_size) else {
            continue;
        };
        let rates: Vec<&str> = words.collect();
        if rates.first().is_some_and(|word| word.starts_with('(')) {
            continue;
        }
        if output.preferred.is_none() && rates.iter().any(|word| word.contains('+')) {
            output.preferred = Some(size);
        }
    }
    outputs
}

// The X screen's size, `current W x H` on the Screen line of `xrandr --current`, which is the screenshot's at scale 1
// (ADR-0146).
#[cfg(any(target_os = "linux", all(test, unix)))]
pub fn xrandr_screen(text: &str) -> Option<(u32, u32)> {
    let line = text.lines().find(|line| line.starts_with("Screen "))?;
    let current = line
        .split(',')
        .find_map(|part| part.trim().strip_prefix("current "))?;
    let (width, height) = current.split_once(" x ")?;
    mode_size(&format!("{}x{}", width.trim(), height.trim()))
}

// `1280x800+0+0`.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn geometry(word: &str) -> Option<(u32, u32)> {
    let (size, _) = word.split_once('+')?;
    mode_size(size)
}

// `1600x900`, or `1920x1080i` for an interlaced mode.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn mode_size(word: &str) -> Option<(u32, u32)> {
    let (width, height) = word.split_once('x')?;
    let height = height.strip_suffix('i').unwrap_or(height);
    let digits = |text: &str| !text.is_empty() && text.bytes().all(|byte| byte.is_ascii_digit());
    if !digits(width) || !digits(height) {
        return None;
    }
    Some((width.parse().ok()?, height.parse().ok()?))
}

#[cfg(any(windows, test))]
pub mod winlogon;

// The user's helper on their desktop, the Winlogon helper where that desktop has the input; nobody at the console,
// or a desktop that refuses both, is -32008 (ADR-0190).
#[cfg(windows)]
pub fn set(params: Params) -> Result<Shown, RpcError> {
    winlogon::set(params.checked()?)
}

#[cfg(windows)]
pub use windows::{apply, gpu_bounds, show_only_gpu};

#[cfg(windows)]
mod windows {
    use std::io;
    use std::ptr;
    use std::thread;
    use std::time::{Duration, Instant};

    use windows_sys::Win32::Devices::Display::{
        DISPLAYCONFIG_ADAPTER_NAME, DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME,
        DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_MODE_INFO_0, DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE,
        DISPLAYCONFIG_PATH_INFO, DISPLAYCONFIG_PIXELFORMAT_32BPP, DISPLAYCONFIG_SOURCE_MODE,
        DisplayConfigGetDeviceInfo, GetDisplayConfigBufferSizes, QDC_ALL_PATHS,
        QDC_ONLY_ACTIVE_PATHS, QUERY_DISPLAY_CONFIG_FLAGS, QueryDisplayConfig, SDC_ALLOW_CHANGES,
        SDC_APPLY, SDC_FORCE_MODE_ENUMERATION, SDC_SAVE_TO_DATABASE,
        SDC_USE_SUPPLIED_DISPLAY_CONFIG, SetDisplayConfig,
    };
    use windows_sys::Win32::Foundation::{
        ERROR_ACCESS_DENIED, ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS, LUID, POINTL,
    };
    use windows_sys::Win32::Graphics::Gdi::{
        DISPLAYCONFIG_PATH_ACTIVE, DISPLAYCONFIG_PATH_MODE_IDX_INVALID,
    };
    use windows_sys::Win32::System::Power::{ES_DISPLAY_REQUIRED, SetThreadExecutionState};
    use windows_sys::Win32::System::Registry::{
        HKEY_CURRENT_USER, REG_DWORD, RRF_RT_REG_DWORD, RegGetValueW, RegSetKeyValueW,
    };
    use windows_sys::Win32::UI::HiDpi::{
        DPI_AWARENESS_CONTEXT_SYSTEM_AWARE, GetDpiForSystem, SetThreadDpiAwarenessContext,
    };

    use super::{Params, Shown, log_pixels, plan};
    use crate::protocol::RpcError;
    use crate::service::wide;

    // The GPU's PCI vendor and device, as Windows writes them in the adapter's device path.
    const ADAPTER: &str = "ven_1af4&dev_1050";
    // The GPU's monitor arrives a moment after its driver is installed.
    const PATIENCE: Duration = Duration::from_secs(60);
    // The driver's mode list takes a new size during the call, which may take a retry.
    const MODE_PATIENCE: Duration = Duration::from_secs(2);
    const DESKTOP_KEY: &str = r"Control Panel\Desktop";
    const FLAGS: u32 = SDC_APPLY
        | SDC_USE_SUPPLIED_DISPLAY_CONFIG
        | SDC_ALLOW_CHANGES
        | SDC_SAVE_TO_DATABASE
        | SDC_FORCE_MODE_ENUMERATION;

    // In the session helper, on the user's desktop.
    pub fn apply(params: Params) -> Result<Shown, RpcError> {
        fn failed(context: &'static str) -> impl Fn(io::Error) -> RpcError {
            move |error| RpcError::system(context, &error)
        }
        // A display that the power plan turned off shows no new mode until it is on again.
        // SAFETY: no memory requirements.
        unsafe { SetThreadExecutionState(ES_DISPLAY_REQUIRED) };
        let scaling = (read_dword("Win8DpiScaling"), read_dword("LogPixels"));
        let current = gpu_alone().map_err(failed("cannot read the displays"))?;
        let plan = plan(current, scaling, &params);
        if plan.sets_mode {
            set_mode(params.width, params.height)?;
        }
        if plan.writes_scale {
            write_scaling(params.scale).map_err(failed("cannot set the scale"))?;
        }
        let (width, height) = gpu_alone()
            .map_err(failed("cannot read the displays"))?
            .ok_or_else(|| RpcError::failed("Windows does not show the GPU's display alone"))?;
        Ok(Shown {
            width,
            height,
            dpi: system_dpi(),
            scale: params.scale,
        })
    }

    // The first logon's `display`: Windows chooses the monitor's preferred mode, which the host gave the device.
    pub fn show_only_gpu(scale: u32) -> io::Result<()> {
        let deadline = Instant::now() + PATIENCE;
        loop {
            if let Some(mut path) = gpu_path()? {
                path.flags = DISPLAYCONFIG_PATH_ACTIVE;
                path.sourceInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                path.targetInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                // SAFETY: one valid path and no modes.
                let result = unsafe { SetDisplayConfig(1, &path, 0, ptr::null(), FLAGS) };
                if result == ERROR_SUCCESS as i32 {
                    return write_scaling(scale);
                }
                if Instant::now() >= deadline {
                    return Err(io::Error::from_raw_os_error(result));
                }
            } else if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    "the virtio GPU has no display yet",
                ));
            }
            thread::sleep(Duration::from_secs(1));
        }
    }

    // The GPU's path alone, with an explicit source mode, until Windows reads that mode back.
    fn set_mode(width: u32, height: u32) -> Result<(), RpcError> {
        let deadline = Instant::now() + MODE_PATIENCE;
        loop {
            let result = try_set_mode(width, height);
            if let Err(error) = &result
                && error.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32)
            {
                return Err(super::winlogon::secure_desktop());
            }
            let shown = gpu_alone().ok().flatten();
            if result.is_ok() && shown == Some((width, height)) {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(match result {
                    Err(error) => RpcError::system("cannot set the display's mode", &error),
                    Ok(()) => RpcError::failed(format!("Windows does not show {width} x {height}")),
                });
            }
            thread::sleep(Duration::from_millis(100));
        }
    }

    pub(super) fn try_set_mode(width: u32, height: u32) -> io::Result<()> {
        let mut path = gpu_path()?.ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotFound, "the virtio GPU has no display")
        })?;
        path.flags = DISPLAYCONFIG_PATH_ACTIVE;
        path.sourceInfo.Anonymous.modeInfoIdx = 0;
        path.targetInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        let mode = DISPLAYCONFIG_MODE_INFO {
            infoType: DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE,
            id: path.sourceInfo.id,
            adapterId: path.sourceInfo.adapterId,
            Anonymous: DISPLAYCONFIG_MODE_INFO_0 {
                sourceMode: DISPLAYCONFIG_SOURCE_MODE {
                    width,
                    height,
                    pixelFormat: DISPLAYCONFIG_PIXELFORMAT_32BPP,
                    position: POINTL { x: 0, y: 0 },
                },
            },
        };
        // SAFETY: one valid path and the source mode it names.
        let result = unsafe { SetDisplayConfig(1, &path, 1, &mode, FLAGS) };
        if result != ERROR_SUCCESS as i32 {
            return Err(io::Error::from_raw_os_error(result));
        }
        Ok(())
    }

    // The size of the GPU's source mode while its path is the only active one.
    pub(super) fn gpu_alone() -> io::Result<Option<(u32, u32)>> {
        let (paths, modes) = query(QDC_ONLY_ACTIVE_PATHS)?;
        let [path] = paths.as_slice() else {
            return Ok(None);
        };
        if !is_gpu(path.sourceInfo.adapterId) {
            return Ok(None);
        }
        // SAFETY: without QDC_VIRTUAL_MODE_AWARE the index is the whole field.
        let index = unsafe { path.sourceInfo.Anonymous.modeInfoIdx } as usize;
        Ok(modes
            .get(index)
            .filter(|mode| mode.infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
            .map(|mode| {
                // SAFETY: a source mode's union holds its source mode.
                let source = unsafe { mode.Anonymous.sourceMode };
                (source.width, source.height)
            }))
    }

    // The position and size of the active GPU path's source mode. To a per-monitor aware thread desktop coordinates are
    // the source's pixels, which are the display's at scale 1 and 2 (ADR-0058).
    pub fn gpu_bounds() -> io::Result<Option<(i32, i32, u32, u32)>> {
        let (paths, modes) = query(QDC_ONLY_ACTIVE_PATHS)?;
        let Some(path) = paths.iter().find(|path| is_gpu(path.sourceInfo.adapterId)) else {
            return Ok(None);
        };
        // SAFETY: without QDC_VIRTUAL_MODE_AWARE the index is the whole field.
        let index = unsafe { path.sourceInfo.Anonymous.modeInfoIdx } as usize;
        Ok(modes
            .get(index)
            .filter(|mode| mode.infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
            .map(|mode| {
                // SAFETY: a source mode's union holds its source mode.
                let source = unsafe { mode.Anonymous.sourceMode };
                (
                    source.position.x,
                    source.position.y,
                    source.width,
                    source.height,
                )
            }))
    }

    // A path from one of the GPU's sources to its connected monitor.
    fn gpu_path() -> io::Result<Option<DISPLAYCONFIG_PATH_INFO>> {
        let (paths, _) = query(QDC_ALL_PATHS)?;
        Ok(paths
            .into_iter()
            .find(|path| path.targetInfo.targetAvailable != 0 && is_gpu(path.targetInfo.adapterId)))
    }

    fn is_gpu(adapter: LUID) -> bool {
        let mut name = DISPLAYCONFIG_ADAPTER_NAME::default();
        name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
        name.header.size = size_of::<DISPLAYCONFIG_ADAPTER_NAME>() as u32;
        name.header.adapterId = adapter;
        // SAFETY: the header says what the packet is and how large.
        if unsafe { DisplayConfigGetDeviceInfo(&mut name.header) } != ERROR_SUCCESS as i32 {
            return false;
        }
        let length = name
            .adapterDevicePath
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(name.adapterDevicePath.len());
        String::from_utf16_lossy(&name.adapterDevicePath[..length])
            .to_lowercase()
            .contains(ADAPTER)
    }

    // The paths the flags ask for, with the modes of those that are active.
    fn query(
        flags: QUERY_DISPLAY_CONFIG_FLAGS,
    ) -> io::Result<(Vec<DISPLAYCONFIG_PATH_INFO>, Vec<DISPLAYCONFIG_MODE_INFO>)> {
        loop {
            let (mut path_count, mut mode_count) = (0, 0);
            // SAFETY: both counts are valid for the call.
            let result =
                unsafe { GetDisplayConfigBufferSizes(flags, &mut path_count, &mut mode_count) };
            if result != ERROR_SUCCESS {
                return Err(io::Error::from_raw_os_error(result as i32));
            }
            let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
            let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
            // SAFETY: the arrays hold the counts passed with them.
            let result = unsafe {
                QueryDisplayConfig(
                    flags,
                    &mut path_count,
                    paths.as_mut_ptr(),
                    &mut mode_count,
                    modes.as_mut_ptr(),
                    ptr::null_mut(),
                )
            };
            match result {
                ERROR_SUCCESS => {
                    paths.truncate(path_count as usize);
                    modes.truncate(mode_count as usize);
                    return Ok((paths, modes));
                }
                // The configuration changed between the two calls.
                ERROR_INSUFFICIENT_BUFFER => continue,
                error => return Err(io::Error::from_raw_os_error(error as i32)),
            }
        }
    }

    // One scale for every display, which the user's session takes when it starts.
    fn write_scaling(scale: u32) -> io::Result<()> {
        if (read_dword("Win8DpiScaling"), read_dword("LogPixels"))
            == (Some(1), Some(log_pixels(scale)))
        {
            return Ok(());
        }
        write_dword("Win8DpiScaling", 1)?;
        write_dword("LogPixels", log_pixels(scale))
    }

    fn read_dword(name: &str) -> Option<u32> {
        let key = wide(DESKTOP_KEY);
        let name = wide(name);
        let mut value = 0u32;
        let mut size = size_of::<u32>() as u32;
        // SAFETY: the strings are NUL-terminated, and `value` holds `size` bytes.
        let result = unsafe {
            RegGetValueW(
                HKEY_CURRENT_USER,
                key.as_ptr(),
                name.as_ptr(),
                RRF_RT_REG_DWORD,
                ptr::null_mut(),
                (&raw mut value).cast(),
                &mut size,
            )
        };
        (result == ERROR_SUCCESS).then_some(value)
    }

    fn write_dword(name: &str, value: u32) -> io::Result<()> {
        let key = wide(DESKTOP_KEY);
        let name = wide(name);
        // SAFETY: the strings are NUL-terminated, and `value` is four bytes.
        let result = unsafe {
            RegSetKeyValueW(
                HKEY_CURRENT_USER,
                key.as_ptr(),
                name.as_ptr(),
                REG_DWORD,
                (&raw const value).cast(),
                size_of::<u32>() as u32,
            )
        };
        if result != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(result as i32));
        }
        Ok(())
    }

    // A thread unaware of DPI reads 96; a system-aware one reads the DPI the session started with.
    pub(super) fn system_dpi() -> u32 {
        // SAFETY: no memory requirements; the thread gets its own awareness back.
        unsafe {
            let previous = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_SYSTEM_AWARE);
            let dpi = GetDpiForSystem();
            if !previous.is_null() {
                SetThreadDpiAwarenessContext(previous);
            }
            dpi
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use windows_sys::Win32::Devices::Display::{
            DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_SOURCE_DEVICE_NAME,
        };
        use windows_sys::Win32::Graphics::Gdi::{DEVMODEW, EnumDisplaySettingsW};

        // The modes the GPU's driver lists for its source.
        fn listed_modes() -> Vec<(u32, u32)> {
            let path = gpu_path().unwrap().expect("the GPU has a monitor");
            let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
            source.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            source.header.size = size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32;
            source.header.adapterId = path.sourceInfo.adapterId;
            source.header.id = path.sourceInfo.id;
            // SAFETY: the header says what the packet is and how large.
            let result = unsafe { DisplayConfigGetDeviceInfo(&mut source.header) };
            assert_eq!(result, ERROR_SUCCESS as i32);
            let mut modes = Vec::new();
            let mut mode = DEVMODEW {
                dmSize: size_of::<DEVMODEW>() as u16,
                ..Default::default()
            };
            // SAFETY: the name is NUL-terminated, and `mode` says its size.
            while unsafe {
                EnumDisplaySettingsW(
                    source.viewGdiDeviceName.as_ptr(),
                    modes.len() as u32,
                    &mut mode,
                )
            } != 0
            {
                modes.push((mode.dmPelsWidth, mode.dmPelsHeight));
            }
            modes
        }

        // On the user's desktop of an OSMates machine, from `vm exec --desktop`: another mode the driver lists, then
        // the one shown before.
        #[test]
        #[ignore = "needs the user's desktop: run it as the user with --ignored"]
        fn set_mode_reads_back_the_source_mode() {
            let shown = gpu_alone()
                .unwrap()
                .expect("an OSMates machine shows the GPU's display alone");
            let other = listed_modes()
                .into_iter()
                .filter(|&mode| mode.0 < shown.0 && mode.1 < shown.1)
                .max()
                .expect("the driver lists a smaller mode");
            let changed = set_mode(other.0, other.1).map(|()| gpu_alone().unwrap());
            let restored = set_mode(shown.0, shown.1).map(|()| gpu_alone().unwrap());
            assert_eq!(changed.map_err(|error| error.message), Ok(Some(other)));
            assert_eq!(restored.map_err(|error| error.message), Ok(Some(shown)));
        }
    }
}

#[cfg(all(test, unix))]
mod linux_tests {
    use super::*;
    use crate::desktop::{AtScreen, Screen, SessionType};

    // Two seconds after the device changes to 1600 x 900, the connector prefers it, but Xfce still shows 1280 x 800.
    // That mode is no longer in the list, so xrandr prints it separately.
    const PREFERS_1600: &str = "\
Screen 0: minimum 320 x 200, current 1280 x 800, maximum 8192 x 8192
Virtual-1 connected 1280x800+0+0 (normal left inverted right x axis y axis) 0mm x 0mm
   1600x900      59.99 +  60.00  
   4096x2160     60.00    59.94  
   1920x1200     59.88    59.95  
   1280x800      59.81    59.91  
   1024x768      60.00  
  1280x800 (0x41) 83.707MHz -HSync +VSync
        h: width  1280 start 1352 end 1480 total 1680 skew    0 clock  49.83KHz
        v: height  800 start  803 end  809 total  831           clock  59.96Hz
Virtual-2 disconnected (normal left inverted right x axis y axis)
";

    const BEFORE: &str = "\
Screen 0: minimum 320 x 200, current 1280 x 800, maximum 8192 x 8192
Virtual-1 connected 1280x800+0+0 (normal left inverted right x axis y axis) 0mm x 0mm
   1280x800      59.96*+  59.81    59.91  
   1600x900      60.00  
";

    const AFTER_AUTO: &str = "\
Screen 0: minimum 320 x 200, current 1600 x 900, maximum 8192 x 8192
Virtual-1 connected 1600x900+0+0 (normal left inverted right x axis y axis) 0mm x 0mm
   1600x900      59.99*+  60.00  
   1280x800      59.81    59.91  
";

    fn screen(session_type: SessionType) -> Screen {
        Screen {
            user: "me".into(),
            session_type,
            display: Some(":0".into()),
            session: "2".into(),
            locked: false,
        }
    }

    type Answer = Box<dyn FnMut(&str, Duration) -> Result<String, RpcError>>;

    // A clock that moves only when the agent sleeps or runs xrandr, and xrandr answering from the time asked.
    struct FakeXrandr {
        start: Instant,
        now: Instant,
        calls: Vec<(String, Duration, Instant)>,
        answer: Answer,
    }

    impl FakeXrandr {
        fn new(answer: impl FnMut(&str, Duration) -> Result<String, RpcError> + 'static) -> Self {
            let start = Instant::now();
            FakeXrandr {
                start,
                now: start,
                calls: Vec::new(),
                answer: Box::new(answer),
            }
        }

        fn deadline(&self) -> Instant {
            self.start + LINUX_DEADLINE
        }

        fn arguments(&self) -> Vec<&str> {
            self.calls.iter().map(|call| call.0.as_str()).collect()
        }
    }

    impl Xrandr for FakeXrandr {
        fn run(&mut self, arguments: &[&str], deadline: Instant) -> Result<String, RpcError> {
            let joined = arguments.join(" ");
            let elapsed = self.now - self.start;
            self.calls.push((joined.clone(), elapsed, deadline));
            self.now += Duration::from_millis(10);
            (self.answer)(&joined, elapsed)
        }

        fn now(&self) -> Instant {
            self.now
        }

        fn sleep(&mut self, duration: Duration) {
            self.now += duration;
        }
    }

    fn wanted() -> Params {
        Params {
            width: 1600,
            height: 900,
            scale: 1,
            display: 0,
        }
    }

    #[test]
    fn linux_takes_320_to_8192_at_scale_1_or_2() {
        for good in [
            (320, 320, 1),
            (1600, 900, 1),
            (8192, 8192, 1),
            (1603, 900, 1),
            (2880, 1800, 2),
        ] {
            let params = Params {
                width: good.0,
                height: good.1,
                scale: good.2,
                display: 0,
            };
            assert_eq!(params.checked_for_linux().unwrap(), params);
        }
        for bad in [
            (319, 900, 1),
            (1600, 8193, 1),
            (1600, 900, 3),
            (1600, 900, 0),
        ] {
            let error = Params {
                width: bad.0,
                height: bad.1,
                scale: bad.2,
                display: 0,
            }
            .checked_for_linux()
            .unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{bad:?}");
        }
        let three = Params {
            scale: 3,
            ..wanted()
        }
        .checked_for_linux()
        .unwrap_err();
        assert_eq!(three.message, "Linux draws at scale 1 or 2");
    }

    #[test]
    fn picks_the_output_that_prefers_the_size() {
        let outputs = xrandr_outputs(PREFERS_1600);
        assert_eq!(
            outputs,
            [
                XrandrOutput {
                    name: "Virtual-1".into(),
                    connected: true,
                    current: Some((1280, 800)),
                    preferred: Some((1600, 900)),
                },
                XrandrOutput {
                    name: "Virtual-2".into(),
                    connected: false,
                    current: None,
                    preferred: None,
                },
            ]
        );
        assert_eq!(xrandr_outputs("").len(), 0);
        let primary = "Virtual-1 connected primary 1920x1080+0+0 (normal) 0mm x 0mm\n   1920x1080i    60.00*+\n";
        assert_eq!(
            xrandr_outputs(primary)[0]
                .current
                .zip(xrandr_outputs(primary)[0].preferred),
            Some(((1920, 1080), (1920, 1080)))
        );
    }

    #[test]
    fn reads_the_current_mode() {
        assert_eq!(xrandr_outputs(BEFORE)[0].current, Some((1280, 800)));
        assert_eq!(xrandr_outputs(BEFORE)[0].preferred, Some((1280, 800)));
        assert_eq!(xrandr_outputs(AFTER_AUTO)[0].current, Some((1600, 900)));
    }

    #[test]
    fn reads_the_x_screens_size() {
        assert_eq!(xrandr_screen(PREFERS_1600), Some((1280, 800)));
        assert_eq!(xrandr_screen(AFTER_AUTO), Some((1600, 900)));
        assert_eq!(xrandr_screen("Virtual-1 connected 1280x800+0+0"), None);
        assert_eq!(
            xrandr_screen("Screen 0: minimum 320 x 200, current 12 x"),
            None
        );
        assert_eq!(xrandr_screen(""), None);
    }

    #[test]
    fn applies_the_preferred_mode_and_answers_with_the_one_shown() {
        let mut applied = false;
        let mut xrandr = FakeXrandr::new(move |arguments, _| {
            Ok(match arguments {
                "--query" => PREFERS_1600.to_string(),
                "--output Virtual-1 --auto" => {
                    applied = true;
                    String::new()
                }
                "--current" if applied => AFTER_AUTO.to_string(),
                _ => PREFERS_1600.to_string(),
            })
        });
        let deadline = xrandr.deadline();
        let shown = apply_mode(&mut xrandr, wanted(), None, &[], deadline).unwrap();
        assert_eq!(
            shown,
            Shown {
                width: 1600,
                height: 900,
                dpi: 96,
                scale: 1
            }
        );
        assert_eq!(
            xrandr.arguments(),
            ["--query", "--output Virtual-1 --auto", "--current"]
        );
    }

    #[test]
    fn applies_the_mode_on_the_displays_output_and_moves_the_ones_beside_it() {
        const TWO: &str = "Screen 0: minimum 320 x 200, current 2560 x 800, maximum 16384 x 16384
Virtual-1 connected primary 1280x800+0+0 (normal) 0mm x 0mm
   1280x800      59.91*+
Virtual-2 connected 1280x800+1280+0 (normal) 0mm x 0mm
   1600x900      59.98 +
   1280x800      59.91*
";
        const AFTER: &str = "Screen 0: minimum 320 x 200, current 2880 x 900, maximum 16384 x 16384
Virtual-1 connected primary 1280x800+0+0 (normal) 0mm x 0mm
   1280x800      59.91*+
Virtual-2 connected 1600x900+1280+0 (normal) 0mm x 0mm
   1600x900      59.98*+
";
        let mut applied = false;
        let mut xrandr = FakeXrandr::new(move |arguments, _| {
            Ok(match arguments {
                "--output Virtual-2 --auto --output Virtual-3 --pos 2880x0" => {
                    applied = true;
                    String::new()
                }
                "--current" if applied => AFTER.to_string(),
                _ => TWO.to_string(),
            })
        });
        let deadline = xrandr.deadline();
        let beside = [("Virtual-3".to_string(), 2880, 0)];
        let shown =
            apply_mode(&mut xrandr, wanted(), Some("Virtual-2"), &beside, deadline).unwrap();
        assert_eq!((shown.width, shown.height), (1600, 900));
        assert_eq!(
            xrandr.arguments(),
            [
                "--query",
                "--output Virtual-2 --auto --output Virtual-3 --pos 2880x0",
                "--current"
            ]
        );

        let mut other = FakeXrandr::new(|_, _| Ok(TWO.to_string()));
        let deadline = other.deadline();
        let kept = apply_mode(&mut other, wanted(), Some("Virtual-1"), &[], deadline).unwrap();
        assert_eq!(
            (kept.width, kept.height),
            (1280, 800),
            "another output's preferred mode is not the display's"
        );
        assert!(!other.arguments().iter().any(|call| call.contains("--auto")));
    }

    #[test]
    fn waits_up_to_4_s_for_the_preferred_mode() {
        let mut xrandr = FakeXrandr::new(|arguments, elapsed| {
            Ok(match arguments {
                "--query" if elapsed >= Duration::from_secs(1) => PREFERS_1600.to_string(),
                "--current" => AFTER_AUTO.to_string(),
                _ => BEFORE.to_string(),
            })
        });
        let deadline = xrandr.deadline();
        assert_eq!(
            apply_mode(&mut xrandr, wanted(), None, &[], deadline)
                .unwrap()
                .width,
            1600
        );
        let queries = xrandr
            .arguments()
            .iter()
            .filter(|call| **call == "--query")
            .count();
        assert!((5..=7).contains(&queries), "{queries} queries");

        let mut never = FakeXrandr::new(|_, _| Ok(BEFORE.to_string()));
        let deadline = never.deadline();
        let kept = apply_mode(&mut never, wanted(), None, &[], deadline).unwrap();
        assert_eq!(
            (kept.width, kept.height),
            (1280, 800),
            "the mode shown, which the host reports as kept"
        );
        let last_query = never
            .calls
            .iter()
            .filter(|call| call.0 == "--query")
            .map(|call| call.1)
            .max()
            .unwrap();
        assert!(last_query <= PREFERRED_WAIT, "{last_query:?}");
        assert_eq!(never.arguments().last(), Some(&"--current"));
        assert!(!never.arguments().iter().any(|call| call.contains("--auto")));
    }

    #[test]
    fn the_deadline_bounds_every_step() {
        let mut xrandr = FakeXrandr::new(|arguments, _| {
            Ok(match arguments {
                "--query" => PREFERS_1600.to_string(),
                _ => BEFORE.to_string(),
            })
        });
        let deadline = xrandr.deadline();
        let kept = apply_mode(&mut xrandr, wanted(), None, &[], deadline).unwrap();
        assert_eq!((kept.width, kept.height), (1280, 800));
        assert!(xrandr.calls.iter().all(|call| call.2 == deadline));
        let last = xrandr.calls.last().unwrap().1;
        assert!(last < LINUX_DEADLINE, "{last:?}");

        let mut failing =
            FakeXrandr::new(|_, _| Err(RpcError::failed("xrandr did not answer in time")));
        let deadline = failing.deadline();
        assert_eq!(
            apply_mode(&mut failing, wanted(), None, &[], deadline)
                .unwrap_err()
                .code,
            RpcError::SYSTEM_ERROR
        );
        assert_eq!(failing.calls.len(), 1);
    }

    #[test]
    fn graphical_sessions_are_selected_and_consoles_are_unavailable() {
        assert!(desktop_screen(AtScreen::User(screen(SessionType::Wayland)), true).is_ok());
        let console = desktop_screen(AtScreen::Nobody, false).unwrap_err();
        assert_eq!(
            (console.code, console.message.as_str()),
            (RpcError::UNAVAILABLE, CONSOLE)
        );
        assert_eq!(
            desktop_screen(AtScreen::User(screen(SessionType::X11)), false).unwrap(),
            screen(SessionType::X11)
        );
    }

    #[test]
    fn a_display_manager_without_a_user_is_32008() {
        let nobody = desktop_screen(AtScreen::Nobody, true).unwrap_err();
        assert_eq!((nobody.code, nobody.data), (RpcError::NOT_SIGNED_IN, None));
        let greeter = desktop_screen(AtScreen::Greeter, true).unwrap_err();
        assert_eq!(greeter, crate::desktop::login_screen());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_set_refuses_unknown_fields() {
        let params = serde_json::json!({ "width": 1600, "height": 1000, "scale": 1, "x": 1 });
        assert!(serde_json::from_value::<Params>(params).is_err());
        let shown = serde_json::json!({ "width": 1, "height": 1, "dpi": 96, "scale": 1, "x": 1 });
        assert!(serde_json::from_value::<Shown>(shown).is_err());
    }

    #[test]
    fn display_set_refuses_sizes_out_of_range() {
        let good = Params {
            width: 2880,
            height: 1800,
            scale: 2,
            display: 0,
        };
        assert_eq!(good.checked().unwrap(), good);
        for bad in [
            (639, 480, 1),
            (640, 479, 1),
            (8193, 480, 1),
            (1600, 1000, 0),
            (1600, 1000, 3),
        ] {
            let params = Params {
                width: bad.0,
                height: bad.1,
                scale: bad.2,
                display: 0,
            };
            assert_eq!(
                params.checked().unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{bad:?}"
            );
        }
    }

    #[test]
    fn log_pixels_for_scale() {
        assert_eq!((log_pixels(1), log_pixels(2)), (96, 192));
    }

    #[test]
    fn plan_changes_nothing_when_mode_and_values_match() {
        let wanted = Params {
            width: 2880,
            height: 1800,
            scale: 2,
            display: 0,
        };
        let nothing = Plan {
            sets_mode: false,
            writes_scale: false,
        };
        assert_eq!(
            plan(Some((2880, 1800)), (Some(1), Some(192)), &wanted),
            nothing
        );
        let both = plan(None, (None, None), &wanted);
        assert!(
            both.sets_mode && both.writes_scale,
            "two monitors, Windows' own scaling"
        );
        let mode = plan(Some((1920, 1200)), (Some(1), Some(192)), &wanted);
        assert!(mode.sets_mode && !mode.writes_scale);
        let scale = plan(Some((2880, 1800)), (Some(1), Some(96)), &wanted);
        assert!(!scale.sets_mode && scale.writes_scale);
    }

    #[test]
    fn a_reply_answers_its_request() {
        let params = Params {
            width: 1600,
            height: 1000,
            scale: 2,
            display: 0,
        };
        let shown = Shown {
            width: 1600,
            height: 1000,
            dpi: 96,
            scale: 2,
        };
        assert!(
            shown.answers(&params),
            "the scale applies at the next sign-in"
        );
        assert!(
            !Shown {
                width: 1024,
                ..shown
            }
            .answers(&params)
        );
        assert!(!Shown { dpi: 20, ..shown }.answers(&params));
    }
}
