// `session display x11|gnome <wait ms>`, as the user at the screen, whose X server and session bus admit only that user:
// waits up to the wait for a change of the desktop's displays, a RandR notice or mutter's MonitorsChanged, then prints
// what the desktop shows as JSON. `session display gnome-arrange <places>` applies places with mutter's temporary
// method, which keeps no configuration, and prints the state after it (ADR-0226).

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
        _ => Err(
            "usage: osmates-agent session display <x11 | gnome> <wait ms> | gnome-arrange <places>"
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

async fn current_state(bus: &Bus) -> Result<GnomeState, String> {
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
