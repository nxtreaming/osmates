// What a watch of an app's windows answers, chosen from GetTopWindow's chain, and which WinEvents move it.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use super::WatchParams;

pub const MAX_WINDOWS: usize = 64;
pub const MAX_TITLE_UNITS: usize = 256;

// One SetWinEventHook a range.
pub const HOOKS: [(u32, u32); 6] = [
    (EVENT_SYSTEM_FOREGROUND, EVENT_SYSTEM_FOREGROUND),
    (EVENT_SYSTEM_MOVESIZESTART, EVENT_SYSTEM_MOVESIZEEND),
    (EVENT_SYSTEM_MINIMIZESTART, EVENT_SYSTEM_MINIMIZEEND),
    (EVENT_OBJECT_CREATE, EVENT_OBJECT_REORDER),
    (EVENT_OBJECT_LOCATIONCHANGE, EVENT_OBJECT_NAMECHANGE),
    (EVENT_OBJECT_CLOAKED, EVENT_OBJECT_UNCLOAKED),
];

pub const EVENT_SYSTEM_FOREGROUND: u32 = 0x0003;
pub const EVENT_SYSTEM_MOVESIZESTART: u32 = 0x000A;
pub const EVENT_SYSTEM_MOVESIZEEND: u32 = 0x000B;
pub const EVENT_SYSTEM_MINIMIZESTART: u32 = 0x0016;
pub const EVENT_SYSTEM_MINIMIZEEND: u32 = 0x0017;
pub const EVENT_OBJECT_CREATE: u32 = 0x8000;
pub const EVENT_OBJECT_REORDER: u32 = 0x8004;
pub const EVENT_OBJECT_LOCATIONCHANGE: u32 = 0x800B;
pub const EVENT_OBJECT_NAMECHANGE: u32 = 0x800C;
pub const EVENT_OBJECT_CLOAKED: u32 = 0x8017;
pub const EVENT_OBJECT_UNCLOAKED: u32 = 0x8018;
pub const OBJID_WINDOW: i32 = 0;
pub const CHILDID_SELF: i32 = 0;

const WS_POPUP: u32 = 0x8000_0000;
const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
const WS_EX_TOPMOST: u32 = 0x0000_0008;

impl WatchParams {
    fn wants(&self, process: u32, name: Option<&str>) -> bool {
        match (&self.process, self.pid) {
            (Some(wanted), _) => name.is_some_and(|name| name.eq_ignore_ascii_case(wanted)),
            (None, Some(pid)) => pid == process,
            (None, None) => false,
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct Frame {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl Frame {
    fn is_empty(&self) -> bool {
        self.right <= self.left || self.bottom <= self.top
    }

    fn crosses(&self, other: &Frame) -> bool {
        !self.is_empty()
            && !other.is_empty()
            && self.left < other.right
            && other.left < self.right
            && self.top < other.bottom
            && other.top < self.bottom
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Monitor {
    Gpu,
    Firmware,
    Other,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum State {
    Normal,
    Minimized,
    Maximized,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Kind {
    Main,
    Owned,
    Popup,
    Tool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Woke {
    // At once: the host's generation was not the helper's.
    Now,
    Hook,
    Poll,
    Time,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AppWindow {
    pub handle: u64,
    pub process: u32,
    pub app: String,
    pub title: String,
    pub title_cut: bool,
    pub frame: Frame,
    pub z: u32,
    pub dpi: u32,
    pub monitor: Monitor,
    pub state: State,
    pub cloaked: bool,
    pub owner: u64,
    pub kind: Kind,
    pub topmost: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Cover {
    pub handle: u64,
    pub process: u32,
    pub app: String,
    pub frame: Frame,
    pub z: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Display {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
    pub dpi: u32,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    pub generation: u64,
    pub woke: Woke,
    pub display: Option<Display>,
    pub foreground: u64,
    pub windows: Vec<AppWindow>,
    pub above: Vec<Cover>,
}

impl Answer {
    // What a re-read compares: a change hooks missed.
    pub fn same_windows(&self, other: &Answer) -> bool {
        self.display == other.display
            && self.foreground == other.foreground
            && self.windows == other.windows
            && self.above == other.above
    }
}

// A visible top-level window as GetTopWindow's chain gives it, top first.
#[derive(Debug, Clone, Default)]
pub struct Chained {
    pub handle: u64,
    pub process: u32,
    pub title: Vec<u16>,
    pub frame: Frame,
    pub minimized: bool,
    pub maximized: bool,
    pub cloaked: bool,
    pub owner: u64,
    pub style: u32,
    pub ex_style: u32,
    pub dpi: u32,
    // The rectangle of the monitor MonitorFromWindow names.
    pub monitor: Frame,
}

// A window without a frame or a DPI went as it was read, or cannot show.
pub fn select(
    chain: &[Chained],
    names: &HashMap<u32, String>,
    params: &WatchParams,
    gpu: Option<Frame>,
) -> (Vec<AppWindow>, Vec<Cover>) {
    let mut windows = Vec::new();
    for (z, window) in chain.iter().enumerate() {
        let name = names.get(&window.process).map(String::as_str);
        if windows.len() >= MAX_WINDOWS
            || !params.wants(window.process, name)
            || window.frame.is_empty()
            || window.dpi == 0
        {
            continue;
        }
        let (title, title_cut) = cut_title(&window.title);
        windows.push(AppWindow {
            handle: window.handle,
            process: window.process,
            app: name.unwrap_or_default().to_string(),
            title,
            title_cut,
            frame: window.frame,
            z: z as u32,
            dpi: window.dpi,
            monitor: match gpu {
                Some(gpu) if gpu == window.monitor => Monitor::Gpu,
                Some(_) => Monitor::Other,
                None => Monitor::Firmware,
            },
            state: if window.minimized {
                State::Minimized
            } else if window.maximized {
                State::Maximized
            } else {
                State::Normal
            },
            cloaked: window.cloaked,
            owner: window.owner,
            kind: kind(window),
            topmost: window.ex_style & WS_EX_TOPMOST != 0,
        });
    }
    let shown: Vec<&AppWindow> = windows
        .iter()
        .filter(|window| window.state != State::Minimized && !window.cloaked)
        .collect();
    let mut above = Vec::new();
    for (z, window) in chain.iter().enumerate() {
        if above.len() >= MAX_WINDOWS {
            break;
        }
        let name = names.get(&window.process).map(String::as_str);
        if params.wants(window.process, name) || window.cloaked || window.minimized {
            continue;
        }
        let covers = shown
            .iter()
            .any(|app| (z as u32) < app.z && window.frame.crosses(&app.frame));
        if covers {
            above.push(Cover {
                handle: window.handle,
                process: window.process,
                app: name.unwrap_or_default().to_string(),
                frame: window.frame,
                z: z as u32,
            });
        }
    }
    (windows, above)
}

fn kind(window: &Chained) -> Kind {
    if window.ex_style & WS_EX_TOOLWINDOW != 0 {
        Kind::Tool
    } else if window.style & WS_POPUP != 0 && window.owner != 0 {
        Kind::Popup
    } else if window.owner != 0 {
        Kind::Owned
    } else {
        Kind::Main
    }
}

// At most 256 UTF-16 units, never half a surrogate pair.
fn cut_title(units: &[u16]) -> (String, bool) {
    if units.len() <= MAX_TITLE_UNITS {
        return (String::from_utf16_lossy(units), false);
    }
    let mut end = MAX_TITLE_UNITS;
    if (0xD800..0xDC00).contains(&units[end - 1]) {
        end -= 1;
    }
    (String::from_utf16_lossy(&units[..end]), true)
}

// The caret's, the cursor's and child windows' events do not move the generation.
pub fn moves(event: u32, object: i32, child: i32, is_root: bool, is_desktop: bool) -> bool {
    if !HOOKS
        .iter()
        .any(|(first, last)| (*first..=*last).contains(&event))
    {
        return false;
    }
    if event == EVENT_OBJECT_REORDER && is_desktop {
        return true;
    }
    object == OBJID_WINDOW && child == CHILDID_SELF && is_root && !is_desktop
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::RpcError;

    fn params(process: &str) -> WatchParams {
        WatchParams {
            process: Some(process.into()),
            pid: None,
            after: None,
            wait_ms: 0,
        }
    }

    fn window(handle: u64, process: u32, frame: (i32, i32, i32, i32)) -> Chained {
        Chained {
            handle,
            process,
            title: "Untitled - Notepad".encode_utf16().collect(),
            frame: Frame {
                left: frame.0,
                top: frame.1,
                right: frame.2,
                bottom: frame.3,
            },
            dpi: 192,
            monitor: GPU,
            ..Chained::default()
        }
    }

    const GPU: Frame = Frame {
        left: 0,
        top: 0,
        right: 2880,
        bottom: 1800,
    };

    fn names() -> HashMap<u32, String> {
        HashMap::from([
            (10, "Notepad.exe".to_string()),
            (20, "explorer.exe".to_string()),
            (30, "powershell.exe".to_string()),
        ])
    }

    #[test]
    fn picks_the_app_by_image_name_without_case() {
        let chain = [
            window(1, 10, (100, 100, 900, 700)),
            window(2, 20, (0, 1700, 2880, 1800)),
        ];
        for name in ["Notepad.exe", "notepad.exe", "NOTEPAD.EXE"] {
            let (windows, _) = select(&chain, &names(), &params(name), Some(GPU));
            assert_eq!(
                windows.iter().map(|w| w.handle).collect::<Vec<_>>(),
                [1],
                "{name}"
            );
            assert_eq!(windows[0].app, "Notepad.exe");
        }
        let error = params(r"C:\Windows\notepad.exe").check().unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        let by_pid = WatchParams {
            process: None,
            pid: Some(10),
            after: None,
            wait_ms: 0,
        };
        assert_eq!(select(&chain, &names(), &by_pid, Some(GPU)).0.len(), 1);
    }

    #[test]
    fn z_is_the_index_in_the_whole_chain() {
        let chain = [
            window(1, 20, (0, 1700, 2880, 1800)),
            window(2, 30, (2000, 0, 2400, 300)),
            window(3, 10, (100, 100, 900, 700)),
        ];
        let (windows, _) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(windows[0].z, 2);
        assert_eq!(windows[0].monitor, Monitor::Gpu);
        assert_eq!(windows[0].dpi, 192);
    }

    #[test]
    fn above_lists_only_other_processes_that_cross_a_frame() {
        let mut cloaked = window(5, 30, (150, 150, 400, 400));
        cloaked.cloaked = true;
        let chain = [
            window(1, 30, (50, 50, 300, 300)),
            window(2, 20, (2000, 1000, 2400, 1300)),
            cloaked,
            window(3, 10, (100, 100, 900, 700)),
            window(4, 20, (0, 0, 2880, 1800)),
        ];
        let (windows, above) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(windows.len(), 1);
        assert_eq!(above.iter().map(|c| c.handle).collect::<Vec<_>>(), [1]);
        assert_eq!(above[0].app, "powershell.exe");
        assert_eq!(above[0].z, 0);
    }

    #[test]
    fn a_minimised_window_keeps_its_state_and_is_not_above() {
        let mut minimised = window(1, 10, (-32000, -32000, -31840, -31972));
        minimised.minimized = true;
        let mut maximised = window(2, 10, (0, 0, 2880, 1700));
        maximised.maximized = true;
        let mut other = window(3, 30, (10, 10, 20, 20));
        other.minimized = true;
        let chain = [other, minimised, maximised];
        let (windows, above) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(
            windows.iter().map(|w| w.state).collect::<Vec<_>>(),
            [State::Minimized, State::Maximized]
        );
        assert!(above.is_empty());
    }

    #[test]
    fn a_window_without_a_frame_or_a_dpi_is_left_out() {
        let mut empty = window(1, 10, (100, 100, 100, 700));
        empty.title.clear();
        let mut gone = window(2, 10, (100, 100, 900, 700));
        gone.dpi = 0;
        let chain = [empty, gone, window(3, 10, (100, 100, 900, 700))];
        let (windows, _) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(windows.iter().map(|w| w.handle).collect::<Vec<_>>(), [3]);
    }

    #[test]
    fn kinds_from_owner_and_styles() {
        let main = window(1, 10, (0, 0, 10, 10));
        let mut owned = window(2, 10, (0, 0, 10, 10));
        owned.owner = 1;
        let mut popup = window(3, 10, (0, 0, 10, 10));
        popup.owner = 1;
        popup.style = WS_POPUP;
        let mut tool = window(4, 10, (0, 0, 10, 10));
        tool.ex_style = WS_EX_TOOLWINDOW | WS_EX_TOPMOST;
        let chain = [main, owned, popup, tool];
        let (windows, _) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(
            windows.iter().map(|w| w.kind).collect::<Vec<_>>(),
            [Kind::Main, Kind::Owned, Kind::Popup, Kind::Tool]
        );
        assert_eq!(
            windows.iter().map(|w| w.topmost).collect::<Vec<_>>(),
            [false, false, false, true]
        );
    }

    #[test]
    fn a_monitor_other_than_the_gpus_is_named() {
        let mut elsewhere = window(1, 10, (0, 0, 10, 10));
        elsewhere.monitor = Frame {
            left: 2880,
            top: 0,
            right: 4800,
            bottom: 1200,
        };
        let chain = [elsewhere, window(2, 10, (0, 0, 10, 10))];
        let (windows, _) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(windows[0].monitor, Monitor::Other);
        assert_eq!(windows[1].monitor, Monitor::Gpu);
        let (firmware, _) = select(&chain, &names(), &params("Notepad.exe"), None);
        assert_eq!(firmware[0].monitor, Monitor::Firmware);
    }

    #[test]
    fn limits_are_64_and_titles_are_256_units() {
        let mut long = window(1, 10, (0, 0, 10, 10));
        long.title = "a"
            .repeat(299)
            .encode_utf16()
            .chain([0xD83D, 0xDE00])
            .collect();
        let mut chain = vec![long];
        chain.extend((2..100).map(|handle| window(handle, 10, (0, 0, 10, 10))));
        chain.extend((100..200).map(|handle| window(handle, 30, (0, 0, 10, 10))));
        let (windows, _) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(windows.len(), MAX_WINDOWS);
        assert_eq!(windows[0].title.encode_utf16().count(), MAX_TITLE_UNITS);
        assert!(windows[0].title_cut);
        assert!(!windows[1].title_cut);
        let mut covered = vec![window(1000, 10, (0, 0, 10, 10))];
        covered.splice(
            0..0,
            (100..200).map(|handle| window(handle, 30, (0, 0, 10, 10))),
        );
        let (_, above) = select(&covered, &names(), &params("Notepad.exe"), Some(GPU));
        assert_eq!(above.len(), MAX_WINDOWS);
        let surrogate: Vec<u16> = "a"
            .repeat(255)
            .encode_utf16()
            .chain([0xD83D, 0xDE00])
            .collect();
        let (title, cut) = cut_title(&surrogate);
        assert!(cut);
        assert_eq!(title.encode_utf16().count(), 255);
    }

    #[test]
    fn only_root_window_events_move_the_generation() {
        const OBJID_CARET: i32 = -8;
        const OBJID_CURSOR: i32 = -9;
        assert!(!moves(
            EVENT_OBJECT_LOCATIONCHANGE,
            OBJID_CARET,
            CHILDID_SELF,
            true,
            false
        ));
        assert!(!moves(
            EVENT_OBJECT_LOCATIONCHANGE,
            OBJID_CURSOR,
            CHILDID_SELF,
            false,
            false
        ));
        assert!(!moves(
            EVENT_OBJECT_LOCATIONCHANGE,
            OBJID_WINDOW,
            3,
            true,
            false
        ));
        assert!(!moves(
            EVENT_OBJECT_LOCATIONCHANGE,
            OBJID_WINDOW,
            CHILDID_SELF,
            false,
            false
        ));
        assert!(moves(
            EVENT_OBJECT_LOCATIONCHANGE,
            OBJID_WINDOW,
            CHILDID_SELF,
            true,
            false
        ));
        assert!(moves(
            EVENT_SYSTEM_FOREGROUND,
            OBJID_WINDOW,
            CHILDID_SELF,
            true,
            false
        ));
        assert!(moves(
            EVENT_OBJECT_CLOAKED,
            OBJID_WINDOW,
            CHILDID_SELF,
            true,
            false
        ));
        assert!(moves(
            EVENT_OBJECT_REORDER,
            OBJID_CLIENT_OF_DESKTOP,
            CHILDID_SELF,
            true,
            true
        ));
        assert!(!moves(0x8005, OBJID_WINDOW, CHILDID_SELF, true, false));
    }

    const OBJID_CLIENT_OF_DESKTOP: i32 = -4;

    #[test]
    fn hooks_cover_only_the_events_used() {
        let hooked = |event: u32| {
            HOOKS
                .iter()
                .any(|(first, last)| (*first..=*last).contains(&event))
        };
        for event in [
            0x0003, 0x000A, 0x000B, 0x0016, 0x0017, 0x8000, 0x8001, 0x8002, 0x8003, 0x8004, 0x800B,
            0x800C, 0x8017, 0x8018,
        ] {
            assert!(hooked(event), "{event:#x}");
        }
        for event in (0x8005..=0x800A)
            .chain(0x800D..=0x8016)
            .chain([0x0001, 0x0002])
        {
            assert!(!hooked(event), "{event:#x}");
        }
        assert!(HOOKS.iter().all(|(first, last)| first <= last));
    }

    #[test]
    fn a_reread_compares_what_the_host_shows() {
        let chain = [window(1, 10, (100, 100, 900, 700))];
        let (windows, above) = select(&chain, &names(), &params("Notepad.exe"), Some(GPU));
        let answer = Answer {
            generation: 3,
            woke: Woke::Now,
            display: None,
            foreground: 1,
            windows,
            above,
        };
        let mut later = answer.clone();
        later.generation = 4;
        later.woke = Woke::Hook;
        assert!(answer.same_windows(&later));
        later.windows[0].frame.left += 1;
        assert!(!answer.same_windows(&later));
        let encoded = serde_json::to_value(&answer).unwrap();
        assert_eq!(encoded["woke"], "now");
        let woken = [Woke::Now, Woke::Hook, Woke::Poll, Woke::Time]
            .map(|woke| serde_json::to_value(woke).unwrap());
        assert_eq!(woken, ["now", "hook", "poll", "time"]);
        let display = Display {
            x: -1920,
            y: 0,
            width: 2880,
            height: 1800,
            dpi: 192,
        };
        assert_eq!(
            serde_json::to_value(display).unwrap(),
            serde_json::json!({ "x": -1920, "y": 0, "width": 2880, "height": 1800, "dpi": 192 })
        );
        assert_eq!(encoded["windows"][0]["titleCut"], false);
        assert_eq!(encoded["windows"][0]["state"], "normal");
        assert_eq!(encoded["windows"][0]["frame"]["right"], 900);
    }
}
