// Where a Wayland desktop shows each window (ADR-0146). On Wayland a toolkit gives an element's position only from its
// toplevel's corner, so its box is that position from where the compositor shows the window: Hyprland's IPC, a KWin
// script, or OSMates' GNOME Shell extension. A window is matched by its process, its title and its size among every
// window the desktop has, shown or not, and no match, two, or one the desktop does not show is no box. What the desktop
// says comes from the session's programs, so the parsers here take nothing on trust.

use std::collections::BTreeMap;

use serde::Deserialize;

use super::replies::{NAME_CHARS, cut};
use crate::display_wire::{self, Raw, Read, Units};
use crate::tree::walk::{Bounds, Rect};

// More windows than a desktop shows; the rest are left out.
pub const MOST_WINDOWS: usize = 512;
// mutter's physical layout mode measures a window in the display's pixels, up to three to each of the toolkit's.
const LARGEST_FACTOR: u32 = 3;
const LARGEST_SCALE: f64 = 8.0;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Area {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl Area {
    // Finite, within the layout's coordinates, and not empty.
    pub fn of([x, y, width, height]: [f64; 4]) -> Option<Area> {
        let range =
            *display_wire::COORDINATES.start() as f64..=*display_wire::COORDINATES.end() as f64;
        let inside = |value: f64| value.is_finite() && range.contains(&value);
        (inside(x)
            && inside(y)
            && inside(x + width)
            && inside(y + height)
            && width >= 1.0
            && height >= 1.0)
            .then_some(Area {
                x,
                y,
                width,
                height,
            })
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Placed {
    pub pid: u32,
    pub title: String,
    // On the current workspace and activity, not minimized and not behind a group's tab. A toolkit lists the others as
    // shown too.
    pub shown: bool,
    // Where its toolkit's window starts, in the desktop's units: its client area, or its own decorations' area for a
    // window that draws them, without the invisible margins around them.
    pub frame: Area,
    // The whole surface, margins included, where the desktop gives it: GTK 3's positions start there.
    pub surface: Option<Area>,
}

impl Placed {
    pub fn new(pid: u32, title: &str, frame: Area, surface: Option<Area>, shown: bool) -> Placed {
        Placed {
            pid,
            title: plain(title),
            shown,
            frame,
            surface,
        }
    }
}

// A title as AT-SPI's name of it is compared: cut where names are, its runs of white space one space, as KWin keeps it.
pub fn plain(title: &str) -> String {
    cut(title, NAME_CHARS)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

#[derive(Debug, Clone, PartialEq)]
pub struct Places {
    // Display 0 in its own pixels, which are the screenshot's; none where the desktop names no such output.
    pub display: Option<Bounds>,
    // Pixels: the desktop's units are the display's pixels, as mutter's in its physical layout mode. Logical: the
    // display's scale turns them into its pixels.
    pub units: Units,
    // Display 0's corner in the desktop's units.
    pub origin: (f64, f64),
    pub scale: f64,
    pub windows: Vec<Placed>,
}

// How a window's positions become the display's pixels.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Offset {
    // The window's corner on the display.
    corner: (f64, f64),
    // Where the window itself starts in its toolkit's positions.
    start: (i32, i32),
    // The display's pixels to one of the toolkit's.
    factor: f64,
}

impl Offset {
    pub fn apply(&self, rect: Rect) -> Option<Rect> {
        let x = |at: i32| self.corner.0 + f64::from(at.saturating_sub(self.start.0)) * self.factor;
        let y = |at: i32| self.corner.1 + f64::from(at.saturating_sub(self.start.1)) * self.factor;
        let whole = |value: f64| {
            (value.is_finite() && value >= f64::from(i32::MIN) && value <= f64::from(i32::MAX))
                .then_some(value as i32)
        };
        Some(Rect {
            left: whole(x(rect.left).floor())?,
            top: whole(y(rect.top).floor())?,
            right: whole(x(rect.right).ceil())?,
            bottom: whole(y(rect.bottom).ceil())?,
        })
    }
}

impl Places {
    // A Wayland desktop's windows on display 0: the output its port's EDID names, else the desktop's only output. With
    // several outputs and none of them a port, no display is known and nothing has a box.
    pub fn on(read: &Read, ports: &BTreeMap<String, u32>, windows: Vec<Placed>) -> Places {
        let layout = display_wire::layout("", read, ports, 0);
        let shown = layout
            .displays
            .iter()
            .find(|output| output.display == 0)
            .map(|output| {
                (
                    output.x,
                    output.y,
                    output.width,
                    output.height,
                    output.scale,
                )
            })
            .or_else(|| match read.outputs.as_slice() {
                [only] if layout.displays.is_empty() && usable(only) => {
                    Some((only.x, only.y, only.width, only.height, only.scale))
                }
                _ => None,
            });
        let Some((x, y, width, height, scale)) = shown else {
            return Places {
                display: None,
                units: read.units,
                origin: (0.0, 0.0),
                scale: 1.0,
                windows,
            };
        };
        let pixels = |side: u32| match read.units {
            Units::Pixels => side,
            Units::Logical => (f64::from(side) * scale)
                .round()
                .clamp(1.0, f64::from(u32::MAX)) as u32,
        };
        Places {
            display: Some(Bounds {
                x: 0,
                y: 0,
                width: pixels(width),
                height: pixels(height),
            }),
            units: read.units,
            origin: (x as f64, y as f64),
            scale,
            windows,
        }
    }

    // The window of `pid` titled `title` whose size is `own`'s, the toolkit's window in its own positions, if it is the
    // only such window and shown; `surface` for a toolkit whose positions start at the window's whole surface. On a
    // logical desktop the sizes are equal, on one in pixels a whole number of times the toolkit's, as the scale makes
    // them; within a pixel either way.
    pub fn offset(&self, pid: u32, title: &str, own: Rect, surface: bool) -> Option<Offset> {
        let width = f64::from(own.right) - f64::from(own.left);
        let height = f64::from(own.bottom) - f64::from(own.top);
        if width < 1.0 || height < 1.0 {
            return None;
        }
        let title = plain(title);
        let mut found = None;
        for window in self
            .windows
            .iter()
            .filter(|window| window.pid == pid && window.title == title)
        {
            let area = if surface {
                window.surface.unwrap_or(window.frame)
            } else {
                window.frame
            };
            let Some(factor) = self.factor(area, width, height) else {
                continue;
            };
            if found.is_some() {
                return None;
            }
            found = Some((window.shown, area, factor));
        }
        let (shown, area, factor) = found?;
        if !shown {
            return None;
        }
        let per_unit = match self.units {
            Units::Pixels => 1.0,
            Units::Logical => self.scale,
        };
        Some(Offset {
            corner: (
                (area.x - self.origin.0) * per_unit,
                (area.y - self.origin.1) * per_unit,
            ),
            start: (own.left, own.top),
            factor: factor * per_unit,
        })
    }

    fn factor(&self, area: Area, width: f64, height: f64) -> Option<f64> {
        let fits = |factor: f64| {
            (area.width - width * factor).abs() <= 1.0
                && (area.height - height * factor).abs() <= 1.0
        };
        match self.units {
            Units::Logical => fits(1.0).then_some(1.0),
            Units::Pixels => (1..=LARGEST_FACTOR)
                .map(f64::from)
                .find(|&factor| fits(factor)),
        }
    }
}

fn usable(raw: &Raw) -> bool {
    raw.width > 0
        && raw.height > 0
        && raw.scale.is_finite()
        && raw.scale > 0.0
        && raw.scale <= LARGEST_SCALE
        && display_wire::COORDINATES.contains(&raw.x)
        && display_wire::COORDINATES.contains(&raw.y)
}

fn pid(value: i64) -> Option<u32> {
    u32::try_from(value).ok().filter(|pid| *pid > 0)
}

#[derive(Deserialize, Default)]
struct HyprlandWorkspace {
    #[serde(default)]
    id: i64,
}

#[derive(Deserialize)]
struct HyprlandClient {
    #[serde(default)]
    mapped: bool,
    #[serde(default)]
    hidden: bool,
    at: [f64; 2],
    size: [f64; 2],
    #[serde(default)]
    workspace: HyprlandWorkspace,
    #[serde(default)]
    monitor: i64,
    #[serde(default)]
    pid: i64,
    #[serde(default)]
    title: String,
}

#[derive(Deserialize)]
struct HyprlandMonitor {
    id: i64,
    #[serde(default, rename = "activeWorkspace")]
    active: HyprlandWorkspace,
    #[serde(default, rename = "specialWorkspace")]
    special: HyprlandWorkspace,
}

// `j/clients` and `j/monitors` from Hyprland's socket: each window at its place in the layout's logical pixels, shown
// when mapped, not hidden in a group and on its monitor's active or open special workspace. Hyprland keeps a window's
// place without the shadow GTK draws around it, so a GTK 3 window with one matches nothing.
pub fn hyprland(clients: &str, monitors: &str) -> Result<Vec<Placed>, String> {
    let clients: Vec<HyprlandClient> = serde_json::from_str(clients)
        .map_err(|_| "Hyprland's windows were unreadable".to_string())?;
    let monitors: Vec<HyprlandMonitor> = serde_json::from_str(monitors)
        .map_err(|_| "Hyprland's monitors were unreadable".to_string())?;
    Ok(clients
        .into_iter()
        .filter_map(|client| {
            let shown = client.mapped
                && !client.hidden
                && monitors.iter().any(|monitor| {
                    monitor.id == client.monitor
                        && (client.workspace.id == monitor.active.id
                            || (monitor.special.id != 0
                                && client.workspace.id == monitor.special.id))
                });
            let frame = Area::of([client.at[0], client.at[1], client.size[0], client.size[1]])?;
            Some(Placed::new(
                pid(client.pid)?,
                &client.title,
                frame,
                None,
                shown,
            ))
        })
        .take(MOST_WINDOWS)
        .collect())
}

// A window as OSMates' KWin script and GNOME Shell extension report it.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Reported {
    pid: i64,
    title: String,
    frame: [f64; 4],
    #[serde(default)]
    surface: Option<[f64; 4]>,
    shown: bool,
}

fn placed(reported: Vec<Reported>) -> Vec<Placed> {
    reported
        .into_iter()
        .filter_map(|window| {
            let frame = Area::of(window.frame)?;
            let surface = window.surface.and_then(Area::of);
            Some(Placed::new(
                pid(window.pid)?,
                &window.title,
                frame,
                surface,
                window.shown,
            ))
        })
        .take(MOST_WINDOWS)
        .collect()
}

// The GNOME Shell extension's `Windows`: mutter's client rectangle of each window, its buffer rectangle, and whether
// it shows on the active workspace.
pub fn gnome(text: &str) -> Result<Vec<Placed>, String> {
    let windows: Vec<Reported> = serde_json::from_str(text)
        .map_err(|_| "the GNOME Shell extension's windows were unreadable".to_string())?;
    Ok(placed(windows))
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct KWinOutput {
    name: String,
    frame: [f64; 4],
    scale: f64,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct KWinReport {
    windows: Vec<Reported>,
    outputs: Vec<KWinOutput>,
}

// The KWin script's report: each window's client and buffer geometry and whether it shows on the current virtual
// desktop and activity, and each output's connector, logical geometry and scale.
pub fn kwin(text: &str) -> Result<(Vec<Placed>, Read), String> {
    let report: KWinReport =
        serde_json::from_str(text).map_err(|_| "KWin's windows were unreadable".to_string())?;
    let outputs = report
        .outputs
        .into_iter()
        .filter_map(|output| {
            let area = Area::of(output.frame)?;
            Some(Raw {
                connector: output.name,
                x: area.x.round() as i64,
                y: area.y.round() as i64,
                width: area.width.round() as u32,
                height: area.height.round() as u32,
                scale: output.scale,
                transform: 0,
                primary: false,
            })
        })
        .collect();
    Ok((
        placed(report.windows),
        Read {
            units: Units::Logical,
            outputs,
        },
    ))
}

#[cfg(test)]
mod tests;
