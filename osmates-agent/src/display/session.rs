// `session display x11|gnome <wait ms>`, as the user at the screen, whose X server and session bus admit only that user:
// waits up to the wait for a change of the desktop's displays, a RandR notice or mutter's MonitorsChanged, then prints
// what the desktop shows as JSON. `session display gnome-arrange <places>` applies places, and `gnome-set <request>` a
// monitor's mode and scale with the monitors beside it moved, both with mutter's temporary method, which keeps no
// configuration, and print the state after it (ADR-0226).

use std::collections::HashMap;
use std::os::fd::AsRawFd;
use std::time::{Duration, Instant};

use osmates_agent::display_wire::{
    self, GnomeLogical, GnomeMode, GnomeMonitor, GnomeState, Raw, Read, Units,
};
use serde::Deserialize;
use x11rb::connection::Connection;
use x11rb::protocol::Event;
use x11rb::protocol::randr::{ConnectionExt as _, NotifyMask};
use zbus::Connection as Bus;
use zbus::zvariant::OwnedValue;

const MUTTER: &str = "org.gnome.Mutter.DisplayConfig";
const MUTTER_PATH: &str = "/org/gnome/Mutter/DisplayConfig";
const BUS_WAIT: Duration = Duration::from_secs(5);

pub fn serve(arguments: &[&str]) -> u8 {
    let outcome = match arguments {
        ["x11", wait] => milliseconds(wait).and_then(x11).and_then(json),
        ["gnome", wait] => milliseconds(wait).and_then(gnome).and_then(json),
        ["gnome-arrange", places] => serde_json::from_str::<GnomePlaces>(places)
            .map_err(|_| "the places were unreadable".to_string())
            .and_then(gnome_arrange)
            .and_then(json),
        ["gnome-set", request] => serde_json::from_str::<display_wire::GnomeSet>(request)
            .map_err(|_| "the request was unreadable".to_string())
            .and_then(gnome_set)
            .and_then(json),
        _ => Err(
            "usage: osmates-agent session display <x11 | gnome> <wait ms> | gnome-arrange <places> | gnome-set <request>"
                .to_string(),
        ),
    };
    match outcome {
        Ok(text) => {
            println!("{text}");
            0
        }
        Err(error) => {
            eprintln!("{error}");
            1
        }
    }
}

fn milliseconds(text: &str) -> Result<Duration, String> {
    text.parse::<u64>()
        .ok()
        .filter(|wait| *wait <= display_wire::MAX_WAIT_MS)
        .map(Duration::from_millis)
        .ok_or_else(|| "the wait is 0 to 10000 ms".to_string())
}

fn json(value: impl serde::Serialize) -> Result<String, String> {
    serde_json::to_string(&value).map_err(|error| error.to_string())
}

// MARK: - X11

fn x11(wait: Duration) -> Result<Read, String> {
    let failed = |error: &dyn std::fmt::Display| format!("the X server's displays: {error}");
    let (connection, number) = x11rb::connect(None).map_err(|error| failed(&error))?;
    let root = connection
        .setup()
        .roots
        .get(number)
        .ok_or_else(|| failed(&"no screen"))?
        .root;
    connection
        .randr_query_version(1, 3)
        .map_err(|error| failed(&error))?
        .reply()
        .map_err(|error| failed(&error))?;
    if !wait.is_zero() {
        connection
            .randr_select_input(
                root,
                NotifyMask::SCREEN_CHANGE | NotifyMask::CRTC_CHANGE | NotifyMask::OUTPUT_CHANGE,
            )
            .map_err(|error| failed(&error))?;
        connection.flush().map_err(|error| failed(&error))?;
        let deadline = Instant::now() + wait;
        'waiting: loop {
            while let Some(event) = connection
                .poll_for_event()
                .map_err(|error| failed(&error))?
            {
                if matches!(
                    event,
                    Event::RandrScreenChangeNotify(_) | Event::RandrNotify(_)
                ) {
                    break 'waiting;
                }
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            crate::capture::poll(&[connection.stream().as_raw_fd()], Some(left))
                .map_err(|error| failed(&error))?;
        }
    }
    let resources = connection
        .randr_get_screen_resources_current(root)
        .map_err(|error| failed(&error))?
        .reply()
        .map_err(|error| failed(&error))?;
    let primary = connection
        .randr_get_output_primary(root)
        .map_err(|error| failed(&error))?
        .reply()
        .map_err(|error| failed(&error))?
        .output;
    let mut outputs = Vec::new();
    for crtc in resources.crtcs {
        let info = connection
            .randr_get_crtc_info(crtc, resources.config_timestamp)
            .map_err(|error| failed(&error))?
            .reply()
            .map_err(|error| failed(&error))?;
        if info.mode == 0 || info.width == 0 || info.height == 0 {
            continue;
        }
        for output in info.outputs {
            let named = connection
                .randr_get_output_info(output, resources.config_timestamp)
                .map_err(|error| failed(&error))?
                .reply()
                .map_err(|error| failed(&error))?;
            outputs.push(Raw {
                connector: String::from_utf8_lossy(&named.name).into_owned(),
                x: i64::from(info.x),
                y: i64::from(info.y),
                width: u32::from(info.width),
                height: u32::from(info.height),
                scale: 1.0,
                transform: display_wire::randr_transform(u16::from(info.rotation)),
                primary: output == primary,
            });
        }
    }
    Ok(Read {
        units: Units::Pixels,
        outputs,
    })
}

// MARK: - GNOME

type MonitorSpec = (String, String, String, String);
type Mode = (
    String,
    i32,
    i32,
    f64,
    f64,
    Vec<f64>,
    HashMap<String, OwnedValue>,
);
type Monitor = (MonitorSpec, Vec<Mode>, HashMap<String, OwnedValue>);
type Logical = (
    i32,
    i32,
    f64,
    u32,
    bool,
    Vec<MonitorSpec>,
    HashMap<String, OwnedValue>,
);
type CurrentState = (u32, Vec<Monitor>, Vec<Logical>, HashMap<String, OwnedValue>);

// A step of the session bus's, within 5 seconds.
async fn bounded<T>(
    future: impl std::future::Future<Output = Result<T, String>>,
) -> Result<T, String> {
    futures_lite::future::or(future, async {
        async_io::Timer::after(BUS_WAIT).await;
        Err("the session bus or mutter did not answer in 5 seconds".to_string())
    })
    .await
}

async fn bus() -> Result<Bus, String> {
    zbus::connection::Builder::session()
        .map_err(|error| format!("cannot find the session bus: {error}"))?
        .build()
        .await
        .map_err(|error| format!("cannot connect to the session bus: {error}"))
}

pub(crate) async fn current_state(bus: &Bus) -> Result<GnomeState, String> {
    let reply = bus
        .call_method(
            Some(MUTTER),
            MUTTER_PATH,
            Some(MUTTER),
            "GetCurrentState",
            &(),
        )
        .await
        .map_err(|error| format!("mutter's GetCurrentState failed: {error}"))?;
    let (serial, monitors, logical, properties): CurrentState = reply
        .body()
        .deserialize()
        .map_err(|error| format!("mutter's display state was unreadable: {error}"))?;
    let flag = |properties: &HashMap<String, OwnedValue>, name: &str| {
        properties
            .get(name)
            .and_then(|value| bool::try_from(value).ok())
            .unwrap_or(false)
    };
    let monitors = monitors
        .into_iter()
        .map(|(spec, modes, _)| GnomeMonitor {
            connector: spec.0,
            mode: modes
                .into_iter()
                .find(|mode| flag(&mode.6, "is-current"))
                .map(|mode| GnomeMode {
                    id: mode.0,
                    width: mode.1,
                    height: mode.2,
                }),
        })
        .collect();
    let logical = logical
        .into_iter()
        .map(|(x, y, scale, transform, primary, specs, _)| GnomeLogical {
            x,
            y,
            scale,
            transform,
            primary,
            connectors: specs.into_iter().map(|spec| spec.0).collect(),
        })
        .collect();
    let layout_mode = properties
        .get("layout-mode")
        .and_then(|value| u32::try_from(value).ok())
        .unwrap_or(1);
    Ok(GnomeState {
        serial,
        monitors,
        logical,
        layout_mode,
    })
}

fn gnome(wait: Duration) -> Result<GnomeState, String> {
    async_io::block_on(async {
        let bus = bounded(bus()).await?;
        if !wait.is_zero() {
            use futures_lite::StreamExt;
            let rule = zbus::MatchRule::builder()
                .msg_type(zbus::message::Type::Signal)
                .interface(MUTTER)
                .and_then(|rule| rule.member("MonitorsChanged"))
                .map_err(|error| error.to_string())?
                .build();
            let mut changes = bounded(async {
                zbus::MessageStream::for_match_rule(rule, &bus, None)
                    .await
                    .map_err(|error| format!("cannot follow mutter's monitors: {error}"))
            })
            .await?;
            futures_lite::future::or(
                async {
                    changes.next().await;
                },
                async {
                    async_io::Timer::after(wait).await;
                },
            )
            .await;
        }
        bounded(current_state(&bus)).await
    })
}

// Each logical monitor at the place its first connector is given, or where it is.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct GnomePlaces {
    places: Vec<(String, i64, i64)>,
    primary: Option<String>,
}

type MonitorConfig = (
    String,
    String,
    HashMap<String, zbus::zvariant::Value<'static>>,
);
type LogicalConfig = (i32, i32, f64, u32, bool, Vec<MonitorConfig>);

fn gnome_arrange(places: GnomePlaces) -> Result<GnomeState, String> {
    async_io::block_on(bounded(async {
        let bus = bus().await?;
        let state = current_state(&bus).await?;
        let configs: Vec<LogicalConfig> = state
            .logical
            .iter()
            .map(|logical| {
                let place = logical
                    .connectors
                    .iter()
                    .find_map(|connector| places.places.iter().find(|place| &place.0 == connector));
                let (x, y) = place.map_or((logical.x, logical.y), |place| {
                    (
                        i32::try_from(place.1).unwrap_or(logical.x),
                        i32::try_from(place.2).unwrap_or(logical.y),
                    )
                });
                let primary = match &places.primary {
                    Some(primary) => logical.connectors.contains(primary),
                    None => logical.primary,
                };
                let monitors = logical
                    .connectors
                    .iter()
                    .filter_map(|connector| {
                        let mode = state
                            .monitors
                            .iter()
                            .find(|monitor| &monitor.connector == connector)?
                            .mode
                            .as_ref()?;
                        Some((connector.clone(), mode.id.clone(), HashMap::new()))
                    })
                    .collect();
                (x, y, logical.scale, logical.transform, primary, monitors)
            })
            .collect();
        let properties: HashMap<String, zbus::zvariant::Value<'static>> = HashMap::new();
        bus.call_method(
            Some(MUTTER),
            MUTTER_PATH,
            Some(MUTTER),
            "ApplyMonitorsConfig",
            &(state.serial, 1u32, configs, properties),
        )
        .await
        .map_err(|error| format!("mutter refused the layout: {error}"))?;
        current_state(&bus).await
    }))
}

// The monitor's mode of the size, the preferred one first, once mutter lists it, which it does a moment after the
// device's change; the scale where that mode supports it, else 1; and the logical monitors beside it moved with its
// new size at that scale, since mutter refuses monitors that overlap. Without such a mode within 4 seconds mutter
// keeps what it shows.
fn gnome_set(request: display_wire::GnomeSet) -> Result<GnomeState, String> {
    const MODE_WAIT: Duration = Duration::from_secs(4);
    const POLL: Duration = Duration::from_millis(200);
    async_io::block_on(async {
        let bus = bounded(bus()).await?;
        let listed_by = Instant::now() + MODE_WAIT;
        let (serial, monitors, logical) = loop {
            let (serial, monitors, logical, _) = bounded(raw_state(&bus)).await?;
            let listed = monitors.iter().any(|(spec, modes, _)| {
                spec.0 == request.connector && modes.iter().any(|mode| sized(mode, &request))
            });
            if listed || Instant::now() + POLL > listed_by {
                break (serial, monitors, logical);
            }
            async_io::Timer::after(POLL).await;
        };
        let modes = monitors
            .iter()
            .find(|(spec, _, _)| spec.0 == request.connector)
            .map(|(_, modes, _)| modes.as_slice())
            .unwrap_or_default();
        let flag = |mode: &Mode, name: &str| {
            mode.6
                .get(name)
                .and_then(|value| bool::try_from(value).ok())
                .unwrap_or(false)
        };
        let chosen = modes
            .iter()
            .filter(|mode| sized(mode, &request))
            .max_by_key(|mode| flag(mode, "is-preferred"));
        let Some(chosen) = chosen else {
            return bounded(current_state(&bus)).await;
        };
        let wanted = f64::from(request.scale);
        let scale = if chosen
            .5
            .iter()
            .any(|supported| (supported - wanted).abs() < 0.001)
        {
            wanted
        } else {
            1.0
        };
        let before = bounded(current_state(&bus)).await?;
        let read = display_wire::gnome_read(&before);
        let transform = read
            .outputs
            .iter()
            .find(|raw| raw.connector == request.connector)
            .map_or(0, |raw| raw.transform);
        let layout_scale = if before.layout_mode == 2 { 1.0 } else { scale };
        let (width, height) =
            display_wire::sides(request.width, request.height, layout_scale, transform);
        let beside = display_wire::resized(&read, &request.connector, width, height);
        let configs: Vec<LogicalConfig> = logical
            .iter()
            .map(|(x, y, current, transform, primary, specs, _)| {
                let is_target = specs.iter().any(|spec| spec.0 == request.connector);
                let place = specs
                    .iter()
                    .find_map(|spec| beside.iter().find(|place| place.0 == spec.0));
                let (x, y) = place.map_or((*x, *y), |place| {
                    (
                        i32::try_from(place.1).unwrap_or(*x),
                        i32::try_from(place.2).unwrap_or(*y),
                    )
                });
                let monitors = specs
                    .iter()
                    .filter_map(|spec| {
                        let mode = if spec.0 == request.connector {
                            chosen.0.clone()
                        } else {
                            let (_, modes, _) =
                                monitors.iter().find(|(other, _, _)| other.0 == spec.0)?;
                            modes
                                .iter()
                                .find(|mode| flag(mode, "is-current"))?
                                .0
                                .clone()
                        };
                        Some((spec.0.clone(), mode, HashMap::new()))
                    })
                    .collect();
                (
                    x,
                    y,
                    if is_target { scale } else { *current },
                    *transform,
                    *primary,
                    monitors,
                )
            })
            .collect();
        let properties: HashMap<String, zbus::zvariant::Value<'static>> = HashMap::new();
        bounded(async {
            bus.call_method(
                Some(MUTTER),
                MUTTER_PATH,
                Some(MUTTER),
                "ApplyMonitorsConfig",
                &(serial, 1u32, configs, properties),
            )
            .await
            .map_err(|error| format!("mutter refused the mode: {error}"))
        })
        .await?;
        bounded(current_state(&bus)).await
    })
}

fn sized(mode: &Mode, request: &display_wire::GnomeSet) -> bool {
    (i64::from(mode.1), i64::from(mode.2)) == (i64::from(request.width), i64::from(request.height))
}

async fn raw_state(bus: &Bus) -> Result<CurrentState, String> {
    let reply = bus
        .call_method(
            Some(MUTTER),
            MUTTER_PATH,
            Some(MUTTER),
            "GetCurrentState",
            &(),
        )
        .await
        .map_err(|error| format!("mutter's GetCurrentState failed: {error}"))?;
    reply
        .body()
        .deserialize()
        .map_err(|error| format!("mutter's display state was unreadable: {error}"))
}
