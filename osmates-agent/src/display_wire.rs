// The desktop's layout as display/layout, display/watch and display/arrange carry it (ADR-0226): each output of the
// desktop that shows one of the machine's displays, matched to its port by the serial number OSMates writes in the
// port's EDID, at its place in the space the desktop spreads an unmapped absolute pointer over: logical pixels on
// Wayland, root pixels on X11. That space takes in the desktop's other outputs too, such as the firmware's framebuffer
// that Hyprland lists, so their rectangles come along. The parsers here read what each desktop's tool says, which comes
// from the guest's own programs, so they take nothing on trust.

use std::collections::{BTreeMap, BTreeSet};

use serde::{Deserialize, Serialize};

// A machine has 4 ports at most, and a report may place an output this far from the origin.
pub const PORTS: u32 = 4;
pub const COORDINATES: std::ops::RangeInclusive<i64> = -65535..=65535;
pub const MAX_WAIT_MS: u64 = 10_000;
pub const MOST_OTHERS: usize = 8;
const LONGEST_NAME: usize = 64;
const LARGEST_SCALE: f64 = 8.0;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Units {
    Logical,
    Pixels,
}

// One output on one of the machine's displays. `transform` is Wayland's `wl_output` transform, 0 to 7.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Output {
    pub display: u32,
    pub connector: String,
    pub x: i64,
    pub y: i64,
    pub width: u32,
    pub height: u32,
    pub scale: f64,
    pub transform: u32,
    pub primary: bool,
}

// An output of the desktop on none of the ports.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Area {
    pub x: i64,
    pub y: i64,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Layout {
    pub generation: u64,
    pub desktop: String,
    pub units: Units,
    pub displays: Vec<Output>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub others: Vec<Area>,
}

// An enabled output as its desktop's tool reports it, its rectangle in the layout's units.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Raw {
    pub connector: String,
    pub x: i64,
    pub y: i64,
    pub width: u32,
    pub height: u32,
    pub scale: f64,
    pub transform: u32,
    pub primary: bool,
}

// What a desktop's tool reported: its outputs and the units their rectangles are in.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Read {
    pub units: Units,
    pub outputs: Vec<Raw>,
}

// The port an output's EDID names: OSMates' manufacturer and product, and serial `n`, 1 to 4, for port `n - 1`. Any
// other monitor, of this GPU or another, is no port.
pub fn edid_port(edid: &[u8]) -> Option<u32> {
    const HEADER: [u8; 8] = [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00];
    if edid.len() < 128 || edid[..8] != HEADER {
        return None;
    }
    let vendor = u16::from_be_bytes([edid[8], edid[9]]);
    let letters = [(vendor >> 10) & 0x1F, (vendor >> 5) & 0x1F, vendor & 0x1F];
    let manufacturer: String = letters
        .iter()
        .map(|&letter| char::from(b'@' + letter as u8))
        .collect();
    let product = u16::from_le_bytes([edid[10], edid[11]]);
    let serial = u32::from_le_bytes([edid[12], edid[13], edid[14], edid[15]]);
    (manufacturer == "OSM" && product == 0x0001 && (1..=PORTS).contains(&serial))
        .then(|| serial - 1)
}

// `/sys/class/drm` names a connector `card<n>-<connector>`, such as card0-Virtual-1.
pub fn sysfs_connector(entry: &str) -> Option<&str> {
    let rest = entry.strip_prefix("card")?;
    let (card, connector) = rest.split_once('-')?;
    (!card.is_empty() && card.bytes().all(|byte| byte.is_ascii_digit()) && is_name(connector))
        .then_some(connector)
}

fn is_name(name: &str) -> bool {
    (1..=LONGEST_NAME).contains(&name.len())
        && name.bytes().all(|byte| (0x21..=0x7E).contains(&byte))
}

// The outputs on ports, each port once, in port order, and the rectangles of the others, at places a desktop can
// have, all moved so that the top left of them together is the origin. An output past the bounds is left out, and a
// second output on a port counts as another.
pub fn layout(
    desktop: &str,
    read: &Read,
    ports: &BTreeMap<String, u32>,
    generation: u64,
) -> Layout {
    let mut seen = BTreeSet::new();
    let mut displays = Vec::new();
    let mut others = Vec::new();
    let fit = read
        .outputs
        .iter()
        .filter(|raw| is_name(&raw.connector) && raw.width > 0 && raw.height > 0)
        .filter(|raw| raw.scale.is_finite() && raw.scale > 0.0 && raw.scale <= LARGEST_SCALE)
        .filter(|raw| raw.transform <= 7)
        .filter(|raw| {
            COORDINATES.contains(&raw.x)
                && COORDINATES.contains(&raw.y)
                && COORDINATES.contains(&(raw.x + i64::from(raw.width)))
                && COORDINATES.contains(&(raw.y + i64::from(raw.height)))
        });
    for raw in fit {
        match ports.get(&raw.connector) {
            Some(&display) if seen.insert(display) => displays.push(Output {
                display,
                connector: raw.connector.clone(),
                x: raw.x,
                y: raw.y,
                width: raw.width,
                height: raw.height,
                scale: raw.scale,
                transform: raw.transform,
                primary: raw.primary,
            }),
            _ if others.len() < MOST_OTHERS => others.push(Area {
                x: raw.x,
                y: raw.y,
                width: raw.width,
                height: raw.height,
            }),
            _ => {}
        }
    }
    // Moved to the origin, the far side must stay within the bounds too: the others go first, then the whole report.
    if displays.is_empty() || !fits(&displays, &others) {
        others.clear();
    }
    if !fits(&displays, &others) {
        displays.clear();
    }
    let (left, top, _, _) = span(&displays, &others).unwrap_or((0, 0, 0, 0));
    for output in &mut displays {
        output.x -= left;
        output.y -= top;
    }
    for area in &mut others {
        area.x -= left;
        area.y -= top;
    }
    displays.sort_by_key(|output| output.display);
    Layout {
        generation,
        desktop: desktop.to_string(),
        units: read.units,
        displays,
        others,
    }
}

// The left, top, right and bottom of every rectangle together.
fn span(displays: &[Output], others: &[Area]) -> Option<(i64, i64, i64, i64)> {
    displays
        .iter()
        .map(|output| (output.x, output.y, output.width, output.height))
        .chain(
            others
                .iter()
                .map(|area| (area.x, area.y, area.width, area.height)),
        )
        .map(|(x, y, width, height)| (x, y, x + i64::from(width), y + i64::from(height)))
        .reduce(|a, b| (a.0.min(b.0), a.1.min(b.1), a.2.max(b.2), a.3.max(b.3)))
}

fn fits(displays: &[Output], others: &[Area]) -> bool {
    span(displays, others).is_none_or(|(left, top, right, bottom)| {
        right - left <= *COORDINATES.end() && bottom - top <= *COORDINATES.end()
    })
}

// A logical side, the pixels at the scale, as a compositor rounds it.
fn logical(pixels: u32, scale: f64) -> u32 {
    (f64::from(pixels) / scale)
        .round()
        .clamp(1.0, f64::from(u32::MAX)) as u32
}

// The output's logical size, its sides swapped by a quarter turn.
pub fn sides(width: u32, height: u32, scale: f64, transform: u32) -> (u32, u32) {
    let (width, height) = (logical(width, scale), logical(height, scale));
    if transform % 2 == 1 {
        (height, width)
    } else {
        (width, height)
    }
}

#[derive(Deserialize)]
struct HyprlandMonitor {
    name: String,
    width: u32,
    height: u32,
    x: i64,
    y: i64,
    scale: f64,
    #[serde(default)]
    transform: u32,
    #[serde(default)]
    disabled: bool,
}

// `hyprctl -j monitors`: each enabled monitor's mode in pixels, its place in logical pixels, its scale and its
// transform. Hyprland has no primary output.
pub fn hyprland(text: &str) -> Result<Read, String> {
    let monitors: Vec<HyprlandMonitor> =
        serde_json::from_str(text).map_err(|_| "hyprctl returned invalid monitors".to_string())?;
    let outputs = monitors
        .into_iter()
        .filter(|monitor| !monitor.disabled && monitor.scale.is_finite() && monitor.scale > 0.0)
        .map(|monitor| {
            let (width, height) = sides(
                monitor.width,
                monitor.height,
                monitor.scale,
                monitor.transform,
            );
            Raw {
                connector: monitor.name,
                x: monitor.x,
                y: monitor.y,
                width,
                height,
                scale: monitor.scale,
                transform: monitor.transform,
                primary: false,
            }
        })
        .collect();
    Ok(Read {
        units: Units::Logical,
        outputs,
    })
}

#[derive(Deserialize)]
struct PlasmaOutputs {
    outputs: Vec<PlasmaOutput>,
}

#[derive(Deserialize)]
struct PlasmaPoint {
    x: i64,
    y: i64,
}

#[derive(Deserialize)]
struct PlasmaSize {
    width: u32,
    height: u32,
}

#[derive(Deserialize)]
struct PlasmaMode {
    id: String,
    size: PlasmaSize,
    #[serde(default, rename = "refreshRate")]
    refresh_rate: f64,
}

#[derive(Deserialize)]
struct PlasmaOutput {
    name: String,
    #[serde(default)]
    modes: Vec<PlasmaMode>,
    #[serde(default, rename = "preferredModes")]
    preferred_modes: Vec<String>,
    #[serde(default)]
    enabled: bool,
    #[serde(default)]
    connected: bool,
    pos: Option<PlasmaPoint>,
    size: Option<PlasmaSize>,
    #[serde(default = "one")]
    scale: f64,
    #[serde(default = "one_u32")]
    rotation: u32,
    #[serde(default)]
    priority: u32,
}

fn one() -> f64 {
    1.0
}

fn one_u32() -> u32 {
    1
}

// `kscreen-doctor -j`: each enabled, connected output's place in logical pixels, its mode's size in pixels, its scale,
// its rotation as KScreen's flags (1 none, 2 left, 4 inverted, 8 right), and priority 1 for the primary.
pub fn plasma(text: &str) -> Result<Read, String> {
    let read: PlasmaOutputs = serde_json::from_str(text)
        .map_err(|_| "kscreen-doctor returned invalid outputs".to_string())?;
    let outputs = read
        .outputs
        .into_iter()
        .filter(|output| {
            output.enabled && output.connected && output.scale.is_finite() && output.scale > 0.0
        })
        .filter_map(|output| {
            let (pos, size) = (output.pos?, output.size?);
            let transform = match output.rotation {
                2 => 1,
                4 => 2,
                8 => 3,
                _ => 0,
            };
            let (width, height) = sides(size.width, size.height, output.scale, transform);
            Some(Raw {
                connector: output.name,
                x: pos.x,
                y: pos.y,
                width,
                height,
                scale: output.scale,
                transform,
                primary: output.priority == 1,
            })
        })
        .collect();
    Ok(Read {
        units: Units::Logical,
        outputs,
    })
}

// The id of a mode of `connector` of `width` by `height` pixels, which kscreen-doctor sets a mode by: a preferred one,
// else the one nearest 60 Hz; nil while the output lists none of that size.
pub fn plasma_mode(
    text: &str,
    connector: &str,
    width: u32,
    height: u32,
) -> Result<Option<String>, String> {
    let read: PlasmaOutputs = serde_json::from_str(text)
        .map_err(|_| "kscreen-doctor returned invalid outputs".to_string())?;
    let Some(output) = read.outputs.iter().find(|output| output.name == connector) else {
        return Ok(None);
    };
    let sized: Vec<&PlasmaMode> = output
        .modes
        .iter()
        .filter(|mode| (mode.size.width, mode.size.height) == (width, height))
        .filter(|mode| is_name(&mode.id) && mode.refresh_rate.is_finite())
        .collect();
    let preferred = sized
        .iter()
        .find(|mode| output.preferred_modes.contains(&mode.id));
    let nearest = sized.iter().min_by(|a, b| {
        (a.refresh_rate - 60.0)
            .abs()
            .total_cmp(&(b.refresh_rate - 60.0).abs())
    });
    Ok(preferred.or(nearest).map(|mode| mode.id.clone()))
}

// The current mode of `connector` in pixels and its scale, as kscreen-doctor reports them.
pub fn plasma_shown(text: &str, connector: &str) -> Result<Option<(u32, u32, f64)>, String> {
    let read: PlasmaOutputs = serde_json::from_str(text)
        .map_err(|_| "kscreen-doctor returned invalid outputs".to_string())?;
    Ok(read
        .outputs
        .iter()
        .find(|output| output.name == connector && output.enabled)
        .and_then(|output| {
            let size = output.size.as_ref()?;
            Some((size.width, size.height, output.scale))
        }))
}

// One `kscreen-doctor` call: the output's mode and scale, and the places of the outputs that move beside it.
pub fn kscreen_set_arguments(
    connector: &str,
    mode: &str,
    scale: u32,
    beside: &[(String, i64, i64)],
) -> Vec<String> {
    let mut arguments = vec![
        format!("output.{connector}.mode.{mode}"),
        format!("output.{connector}.scale.{scale}"),
    ];
    arguments.extend(
        beside
            .iter()
            .map(|(name, x, y)| format!("output.{name}.position.{x},{y}")),
    );
    arguments
}

// Where the outputs beside `connector` go once its rectangle takes `width` by `height` in the read's units, its top left
// kept, so that a row or a column of displays keeps touching. The outputs right of its left edge in its row are led
// by the nearest, which moves to its new right edge, and every output at or past the leader moves across with it;
// the same down its column. The nearest, not the change of size: KDE Plasma takes a connector's new preferred mode
// by itself, so the read may show the output at its new size beside a gap or over its neighbour. Only the outputs
// that move are listed, in the desktop's own coordinates; none when the output is not in the read.
pub fn resized(read: &Read, connector: &str, width: u32, height: u32) -> Vec<(String, i64, i64)> {
    let Some(target) = read.outputs.iter().find(|raw| raw.connector == connector) else {
        return Vec::new();
    };
    let others: Vec<&Raw> = read
        .outputs
        .iter()
        .filter(|raw| raw.connector != connector && is_name(&raw.connector))
        .collect();
    // In i128: a desktop's coordinates are its own.
    let end = |start: i64, length: u32| i128::from(start) + i128::from(length);
    let overlaps = |start: i64, length: u32, from: i64, to: i128| {
        i128::from(start) < to && end(start, length) > i128::from(from)
    };
    let moved = |start: i64, origin: i64, length: u32, leader: i64| {
        i64::try_from(i128::from(start) + end(origin, length) - i128::from(leader)).ok()
    };
    let row_end = end(target.y, target.height.max(height));
    let column_end = end(target.x, target.width.max(width));
    let leader_x = others
        .iter()
        .filter(|raw| raw.x > target.x && overlaps(raw.y, raw.height, target.y, row_end))
        .map(|raw| raw.x)
        .min();
    let leader_y = others
        .iter()
        .filter(|raw| raw.y > target.y && overlaps(raw.x, raw.width, target.x, column_end))
        .map(|raw| raw.y)
        .min();
    others
        .into_iter()
        .filter_map(|raw| {
            let x = match leader_x.filter(|leader| raw.x >= *leader) {
                Some(leader) => moved(raw.x, target.x, width, leader)?,
                None => raw.x,
            };
            let y = match leader_y.filter(|leader| raw.y >= *leader) {
                Some(leader) => moved(raw.y, target.y, height, leader)?,
                None => raw.y,
            };
            ((x, y) != (raw.x, raw.y) && COORDINATES.contains(&x) && COORDINATES.contains(&y))
                .then(|| (raw.connector.clone(), x, y))
        })
        .collect()
}

// Every other output's place after `connector` takes a new size: where `resized` moves it, else where it is. Hyprland
// places a monitor without a place of its own (`auto`) again at each monitor change, so it gets one.
pub fn pinned(
    read: &Read,
    connector: &str,
    moved: &[(String, i64, i64)],
) -> Vec<(String, i64, i64)> {
    read.outputs
        .iter()
        .filter(|raw| raw.connector != connector && is_name(&raw.connector))
        .map(|raw| {
            moved
                .iter()
                .find(|(name, _, _)| name == &raw.connector)
                .cloned()
                .unwrap_or_else(|| (raw.connector.clone(), raw.x, raw.y))
        })
        .collect()
}

// What `session display gnome-set` takes: the monitor of `connector` at a mode of `width` by `height` and `scale`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GnomeSet {
    pub connector: String,
    pub width: u32,
    pub height: u32,
    pub scale: u32,
}

// RandR's rotation and reflection bits as a Wayland transform: a reflection in X is Wayland's flip, one in Y a flip
// and a half turn.
pub fn randr_transform(rotation: u16) -> u32 {
    let turns = match rotation & 0x0F {
        2 => 1,
        4 => 2,
        8 => 3,
        _ => 0,
    };
    match (rotation & 0x10 != 0, rotation & 0x20 != 0) {
        (false, false) => turns,
        (true, false) => 4 + turns,
        (false, true) => 4 + (turns + 2) % 4,
        (true, true) => (turns + 2) % 4,
    }
}

// The session helper's read of an X server: each CRTC's outputs at its place on the root window, already at the root's
// pixels, which X11 desktops spread the pointer over at one scale.
pub fn x11(text: &str) -> Result<Read, String> {
    let read: Read = serde_json::from_str(text)
        .map_err(|_| "the X server's outputs were unreadable".to_string())?;
    if read.units != Units::Pixels {
        return Err("the X server's outputs were not in pixels".to_string());
    }
    Ok(read)
}

// What the session helper reads of mutter's `GetCurrentState`: each monitor's connector and current mode, each logical
// monitor's place, scale, transform, primary and monitors, and the layout mode, 1 logical and 2 physical.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GnomeState {
    pub serial: u32,
    pub monitors: Vec<GnomeMonitor>,
    pub logical: Vec<GnomeLogical>,
    pub layout_mode: u32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GnomeMonitor {
    pub connector: String,
    // The current mode's id, width and height and refresh rate; none for a monitor that shows nothing.
    pub mode: Option<GnomeMode>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GnomeMode {
    pub id: String,
    pub width: i32,
    pub height: i32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct GnomeLogical {
    pub x: i32,
    pub y: i32,
    pub scale: f64,
    pub transform: u32,
    pub primary: bool,
    pub connectors: Vec<String>,
}

pub fn gnome(text: &str) -> Result<Read, String> {
    let state: GnomeState = serde_json::from_str(text)
        .map_err(|_| "mutter's display state was unreadable".to_string())?;
    Ok(gnome_read(&state))
}

// A logical monitor's rectangle is its monitor's mode at its scale in the logical layout mode, the mode itself in the
// physical one; each of a mirrored group's monitors has the group's rectangle.
pub fn gnome_read(state: &GnomeState) -> Read {
    let physical = state.layout_mode == 2;
    let mut outputs = Vec::new();
    for logical in &state.logical {
        if !logical.scale.is_finite() || logical.scale <= 0.0 || logical.transform > 7 {
            continue;
        }
        for connector in &logical.connectors {
            let Some(mode) = state
                .monitors
                .iter()
                .find(|monitor| &monitor.connector == connector)
                .and_then(|monitor| monitor.mode.as_ref())
            else {
                continue;
            };
            let (Ok(width), Ok(height)) = (u32::try_from(mode.width), u32::try_from(mode.height))
            else {
                continue;
            };
            let scale = if physical { 1.0 } else { logical.scale };
            let (width, height) = sides(width, height, scale, logical.transform);
            outputs.push(Raw {
                connector: connector.clone(),
                x: i64::from(logical.x),
                y: i64::from(logical.y),
                width,
                height,
                scale: logical.scale,
                transform: logical.transform,
                primary: logical.primary,
            });
        }
    }
    Read {
        units: if physical {
            Units::Pixels
        } else {
            Units::Logical
        },
        outputs,
    }
}

// display/watch's parameters: the generation last seen, none for the first watch, and at most 10 seconds' wait.
#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct WatchParams {
    pub after: Option<u64>,
    pub wait_ms: u64,
}

impl WatchParams {
    pub fn checked(self) -> Result<Self, String> {
        if self.wait_ms > MAX_WAIT_MS {
            return Err(format!("a watch waits at most {MAX_WAIT_MS} ms"));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Place {
    pub display: u32,
    pub x: i64,
    pub y: i64,
}

// display/arrange's parameters: where to place displays, in the layout's units, and which is primary; displays not
// named stay where they are.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ArrangeParams {
    pub units: Units,
    pub displays: Vec<Place>,
    #[serde(default)]
    pub primary: Option<u32>,
}

impl ArrangeParams {
    pub fn checked(self) -> Result<Self, String> {
        if self.displays.len() > PORTS as usize {
            return Err(format!("at most {PORTS} displays are placed"));
        }
        let mut seen = BTreeSet::new();
        for place in &self.displays {
            if place.display >= PORTS || !seen.insert(place.display) {
                return Err(format!(
                    "display {} is not a port, or is placed twice",
                    place.display
                ));
            }
            if !COORDINATES.contains(&place.x) || !COORDINATES.contains(&place.y) {
                return Err(format!("display {} is placed past ±65535", place.display));
            }
        }
        if self.primary.is_some_and(|primary| primary >= PORTS) {
            return Err("the primary display is not a port".to_string());
        }
        Ok(self)
    }
}

// Each placed output's new place, the others' where they are, moved so that the layout's top left is the origin,
// which mutter requires and the others take; by connector.
pub fn arranged(current: &Layout, params: &ArrangeParams) -> Vec<(String, i64, i64)> {
    let mut places: Vec<(String, i64, i64)> = current
        .displays
        .iter()
        .map(|output| {
            let place = params
                .displays
                .iter()
                .find(|place| place.display == output.display);
            (
                output.connector.clone(),
                place.map_or(output.x, |place| place.x),
                place.map_or(output.y, |place| place.y),
            )
        })
        .collect();
    let left = places.iter().map(|place| place.1).min().unwrap_or(0);
    let top = places.iter().map(|place| place.2).min().unwrap_or(0);
    for place in &mut places {
        place.1 -= left;
        place.2 -= top;
    }
    places
}

// One `xrandr` call that places each output and names the primary.
pub fn xrandr_arguments(places: &[(String, i64, i64)], primary: Option<&str>) -> Vec<String> {
    let mut arguments = Vec::new();
    for (connector, x, y) in places {
        arguments.extend([
            "--output".to_string(),
            connector.clone(),
            "--pos".to_string(),
            format!("{x}x{y}"),
        ]);
        if primary == Some(connector.as_str()) {
            arguments.push("--primary".to_string());
        }
    }
    arguments
}

// One `kscreen-doctor` call: each output's position, and priority 1 for the primary.
pub fn kscreen_arguments(places: &[(String, i64, i64)], primary: Option<&str>) -> Vec<String> {
    let mut arguments: Vec<String> = places
        .iter()
        .map(|(connector, x, y)| format!("output.{connector}.position.{x},{y}"))
        .collect();
    if let Some(primary) = primary {
        arguments.push(format!("output.{primary}.priority.1"));
    }
    arguments
}

#[cfg(test)]
mod tests;
