// What `windows/watch` lists from GetTopWindow's chain and the foreground, the WinEvents that move its generation, and
// arrangements.

use std::collections::{HashMap, HashSet};
use std::ops::RangeInclusive;

use serde::{Deserialize, Serialize};

use super::{COORDINATES, Frame};

pub const MAX_WINDOWS: usize = 128;
pub const MAX_TITLE_UNITS: usize = 256;
pub const MAX_IMAGE_UNITS: usize = 260;
pub const MAX_APP_UNITS: usize = 512;
pub const MAX_BORDER: i32 = 64;
pub const DPIS: RangeInclusive<u32> = 96..=480;
// Windows 11, whose DWM rounds the corners of top-level windows.
pub const ROUNDED_BUILD: u32 = 22_000;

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

// The shell's desktop and taskbars, which the Mac never shows.
const SHELL_CLASSES: [&str; 4] = [
    "Progman",
    "WorkerW",
    "Shell_TrayWnd",
    "Shell_SecondaryTrayWnd",
];
const MENU_CLASS: &str = "#32768";
const TIP_CLASS: &str = "tooltips_class32";

const WS_POPUP: u32 = 0x8000_0000;
const WS_EX_TOPMOST: u32 = 0x0000_0008;
const WS_EX_TRANSPARENT: u32 = 0x0000_0020;
const WS_EX_TOOLWINDOW: u32 = 0x0000_0080;
const WS_EX_NOACTIVATE: u32 = 0x0800_0000;
pub const DWMWCP_DONOTROUND: u32 = 1;
pub const DWMWCP_ROUNDSMALL: u32 = 3;

impl Frame {
    fn intersection(&self, other: &Frame) -> Option<Frame> {
        let frame = Frame {
            left: self.left.max(other.left),
            top: self.top.max(other.top),
            right: self.right.min(other.right),
            bottom: self.bottom.min(other.bottom),
        };
        (!frame.is_empty()).then_some(frame)
    }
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
    Menu,
    Tip,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Corners {
    Round,
    Small,
    Square,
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
pub struct Window {
    pub handle: u64,
    pub process: u32,
    pub image: String,
    pub app: String,
    pub title: String,
    pub title_cut: bool,
    pub frame: Frame,
    pub outer: Frame,
    pub z: u32,
    pub dpi: u32,
    pub state: State,
    pub owned_by: u64,
    pub kind: Kind,
    pub topmost: bool,
    pub activates: bool,
    pub enabled: bool,
    pub corners: Corners,
    pub elevated: bool,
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

impl Display {
    // None for a source no Windows gives, which the host would refuse.
    pub fn checked(x: i32, y: i32, width: u32, height: u32, dpi: u32) -> Option<Display> {
        let side = 1..=*COORDINATES.end() as u32;
        let ends = [
            i64::from(x),
            i64::from(y),
            i64::from(x) + i64::from(width),
            i64::from(y) + i64::from(height),
        ];
        (side.contains(&width)
            && side.contains(&height)
            && ends.iter().all(|end| {
                (i64::from(*COORDINATES.start())..=i64::from(*COORDINATES.end())).contains(end)
            })
            && dpi > 0)
            .then(|| Display {
                x,
                y,
                width,
                height,
                dpi: dpi.clamp(*DPIS.start(), *DPIS.end()),
            })
    }

    pub fn frame(&self) -> Frame {
        Frame {
            left: self.x,
            top: self.y,
            right: self.x + self.width as i32,
            bottom: self.y + self.height as i32,
        }
    }
}

// Only beside a display, and only one the host takes.
pub fn work_area(display: Option<&Display>, work: Frame) -> Option<Frame> {
    display.and((!work.is_empty() && work.in_range()).then_some(work))
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    pub generation: u64,
    pub woke: Woke,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub display: Option<Display>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub work_area: Option<Frame>,
    pub foreground: u64,
    pub windows: Vec<Window>,
}

impl Answer {
    // What a re-read compares: a change hooks missed.
    pub fn same_windows(&self, other: &Answer) -> bool {
        self.display == other.display
            && self.work_area == other.work_area
            && self.foreground == other.foreground
            && self.windows == other.windows
    }
}

// A visible top-level window as GetTopWindow's chain gives it, top first.
#[derive(Debug, Clone, Default)]
pub struct Chained {
    pub handle: u64,
    pub process: u32,
    pub class: String,
    pub title: Vec<u16>,
    // DWM's extended frame bounds, None when DWM does not frame the window.
    pub frame: Option<Frame>,
    // GetWindowRect, with the invisible resize borders.
    pub outer: Frame,
    pub minimized: bool,
    pub maximized: bool,
    pub cloaked: bool,
    pub owned_by: u64,
    pub style: u32,
    pub ex_style: u32,
    pub dpi: u32,
    pub enabled: bool,
    // DWMWA_WINDOW_CORNER_PREFERENCE, where DWM answers it.
    pub corner_preference: Option<u32>,
    // The rectangle of the monitor MonitorFromWindow names.
    pub monitor: Frame,
}

// The Start menu, Search and the other windows of the shell's own bands are in neither GetTopWindow's chain nor
// EnumWindows. The one that holds the foreground lies above every window of the desktop, so it goes first.
pub fn with_foreground(mut chain: Vec<Chained>, foreground: Option<Chained>) -> Vec<Chained> {
    if let Some(window) = foreground
        && window.handle != 0
        && !chain.iter().any(|chained| chained.handle == window.handle)
    {
        chain.insert(0, window);
    }
    chain
}

#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Program {
    pub image: String,
    // The packaged process's AppUserModelID, else its program's path in the apps folder's form.
    pub app: String,
    pub elevated: bool,
}

// `window_app` is asked only of listed windows; one that went while read, or that the host would refuse, is left out.
pub fn select(
    chain: &[Chained],
    programs: &HashMap<u32, Program>,
    shortcuts: &Shortcuts,
    gpu: Option<Frame>,
    build: u32,
    mut window_app: impl FnMut(u64) -> Option<String>,
) -> Vec<Window> {
    let mut windows = Vec::new();
    let mut seen = HashSet::new();
    for (z, window) in chain.iter().enumerate() {
        if windows.len() >= MAX_WINDOWS {
            break;
        }
        if window.handle == 0
            || !seen.insert(window.handle)
            || window.cloaked
            || window.dpi == 0
            || is_shell(&window.class)
            || (!window.minimized && gpu != Some(window.monitor))
        {
            continue;
        }
        let Some((frame, outer)) = fitted(window.frame, window.outer) else {
            continue;
        };
        let program = programs.get(&window.process);
        let kind = kind(window);
        let state = if window.minimized {
            State::Minimized
        } else if window.maximized {
            State::Maximized
        } else {
            State::Normal
        };
        let app = window_app(window.handle)
            .filter(|app| !app.is_empty())
            .or_else(|| {
                program.map(|program| {
                    shortcuts
                        .app(&program.app)
                        .unwrap_or(&program.app)
                        .to_string()
                })
            })
            .unwrap_or_default();
        let (title, title_cut) = cut_units(&window.title, MAX_TITLE_UNITS);
        windows.push(Window {
            handle: window.handle,
            process: window.process,
            image: cut_text(
                program.map_or("", |program| &program.image),
                MAX_IMAGE_UNITS,
            ),
            app: cut_text(&app, MAX_APP_UNITS),
            title,
            title_cut,
            frame,
            outer,
            z: z as u32,
            dpi: window.dpi.clamp(*DPIS.start(), *DPIS.end()),
            state,
            owned_by: window.owned_by,
            kind,
            topmost: window.ex_style & WS_EX_TOPMOST != 0,
            activates: window.ex_style & WS_EX_NOACTIVATE == 0
                && !matches!(kind, Kind::Menu | Kind::Tip),
            enabled: window.enabled,
            corners: corners(kind, state, window.corner_preference, build),
            elevated: program.is_some_and(|program| program.elevated),
        });
    }
    break_loops(&mut windows);
    windows
}

fn is_shell(class: &str) -> bool {
    SHELL_CLASSES
        .iter()
        .any(|shell| shell.eq_ignore_ascii_case(class))
}

// DWM's frame inside GetWindowRect's, with at most 64 pixels of border a side; DWM's when the two disagree.
fn fitted(frame: Option<Frame>, outer: Frame) -> Option<(Frame, Frame)> {
    if outer.is_empty() || !outer.in_range() {
        return None;
    }
    let frame = match frame {
        Some(frame) => frame.intersection(&outer)?,
        None => outer,
    };
    let outer = Frame {
        left: outer.left.max(frame.left - MAX_BORDER),
        top: outer.top.max(frame.top - MAX_BORDER),
        right: outer.right.min(frame.right + MAX_BORDER),
        bottom: outer.bottom.min(frame.bottom + MAX_BORDER),
    };
    Some((frame, outer))
}

fn kind(window: &Chained) -> Kind {
    let tool = window.ex_style & WS_EX_TOOLWINDOW != 0;
    if window.class == MENU_CLASS {
        Kind::Menu
    } else if window.class.eq_ignore_ascii_case(TIP_CLASS)
        || (tool && window.ex_style & WS_EX_TRANSPARENT != 0)
    {
        Kind::Tip
    } else if tool {
        Kind::Tool
    } else if window.style & WS_POPUP != 0 && window.owned_by != 0 {
        Kind::Popup
    } else if window.owned_by != 0 {
        Kind::Owned
    } else {
        Kind::Main
    }
}

fn corners(kind: Kind, state: State, preference: Option<u32>, build: u32) -> Corners {
    if build < ROUNDED_BUILD || state == State::Maximized || preference == Some(DWMWCP_DONOTROUND) {
        Corners::Square
    } else if matches!(kind, Kind::Menu | Kind::Tip) || preference == Some(DWMWCP_ROUNDSMALL) {
        Corners::Small
    } else {
        Corners::Round
    }
}

// A chain read mid-change can name a window owned by itself through others; the one closing the loop gets none.
fn break_loops(windows: &mut [Window]) {
    let index: HashMap<u64, usize> = windows
        .iter()
        .enumerate()
        .map(|(index, window)| (window.handle, index))
        .collect();
    for start in 0..windows.len() {
        let mut above = windows[start].owned_by;
        for _ in 0..windows.len() {
            if above == 0 {
                break;
            }
            if above == windows[start].handle {
                windows[start].owned_by = 0;
                break;
            }
            above = index
                .get(&above)
                .map_or(0, |&index| windows[index].owned_by);
        }
    }
}

// At most `limit` UTF-16 units, never half a surrogate pair.
fn cut_units(units: &[u16], limit: usize) -> (String, bool) {
    if units.len() <= limit {
        return (String::from_utf16_lossy(units), false);
    }
    let mut end = limit;
    if (0xD800..0xDC00).contains(&units[end - 1]) {
        end -= 1;
    }
    (String::from_utf16_lossy(&units[..end]), true)
}

pub fn cut_text(text: &str, limit: usize) -> String {
    let units: Vec<u16> = text.encode_utf16().collect();
    cut_units(&units, limit).0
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

pub fn guid_text(data1: u32, data2: u16, data3: u16, data4: [u8; 8]) -> String {
    format!(
        "{{{data1:08X}-{data2:04X}-{data3:04X}-{:02X}{:02X}-{:02X}{:02X}{:02X}{:02X}{:02X}{:02X}}}",
        data4[0], data4[1], data4[2], data4[3], data4[4], data4[5], data4[6], data4[7]
    )
}

// The apps folder's name for a program without an AppUserModelID: its longest known folder as `{GUID}`, first on a tie.
pub fn known_folder_form(path: &str, folders: &[(String, String)]) -> String {
    let mut best: Option<(usize, &str, &str)> = None;
    for (folder, guid) in folders {
        let folder = folder.trim_end_matches('\\');
        if folder.is_empty() {
            continue;
        }
        let Some(rest) = strip_folder(path, folder) else {
            continue;
        };
        let length = folder.chars().count();
        if best.is_none_or(|(longest, _, _)| length > longest) {
            best = Some((length, guid, rest));
        }
    }
    match best {
        Some((_, guid, rest)) => format!("{guid}{rest}"),
        None => path.to_string(),
    }
}

// The rest of `path` after `folder`, compared without case, when it goes on inside the folder.
fn strip_folder<'a>(path: &'a str, folder: &str) -> Option<&'a str> {
    let mut rest = path.char_indices();
    for wanted in folder.chars() {
        let (_, found) = rest.next()?;
        if !found.to_lowercase().eq(wanted.to_lowercase()) {
            return None;
        }
    }
    let rest = rest.next().map_or("", |(index, _)| &path[index..]);
    (rest.starts_with('\\') && rest.len() > 1).then_some(rest)
}

// Start menu shortcuts that carry their own AppUserModelID, by their program in the apps folder's form. A process
// that sets its id for itself, as Squirrel's Electron apps do, shows it on none of its windows, which then name the
// program's path and would miss the app's launcher.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct Shortcuts {
    // Each target lowercased, with its shortcut's id.
    targets: Vec<(String, String)>,
}

// File Explorer's windows carry no AppUserModelID of their own, and its apps folder item names a shell location, not
// its program: explorer.exe in the Windows folder takes File Explorer's id, as the taskbar groups its windows, also
// before the agent read the apps folder.
const FILE_EXPLORER: (&str, &str) = (
    r"{F38BF404-1D43-42F2-9305-67DE0B28FC23}\explorer.exe",
    "Microsoft.Windows.Explorer",
);

impl Shortcuts {
    // `targets`: each target's path in the apps folder's form, with its shortcut's id.
    pub fn new(targets: impl IntoIterator<Item = (String, String)>) -> Shortcuts {
        let explorer = (FILE_EXPLORER.0.to_string(), FILE_EXPLORER.1.to_string());
        Shortcuts {
            targets: targets
                .into_iter()
                .chain([explorer])
                .map(|(target, id)| (lowercase(&target), id))
                .collect(),
        }
    }

    // The id of the shortcut whose target is the program; under Squirrel's layout, where a program runs from
    // `<root>\app-<version>\`, the one whose target is the root's program of that name or else the root's
    // `Update.exe`. None when two different ids fit as well.
    pub fn app(&self, program: &str) -> Option<&str> {
        let program = lowercase(program);
        let mut parts = program.rsplitn(3, '\\');
        let (file, version, root) = (parts.next(), parts.next(), parts.next());
        let (stub, updater) = match (file, version, root) {
            (Some(file), Some(version), Some(root))
                if version.starts_with("app-") && !root.is_empty() =>
            {
                (
                    Some(format!("{root}\\{file}")),
                    Some(format!("{root}\\update.exe")),
                )
            }
            _ => (None, None),
        };
        [Some(program), stub, updater]
            .into_iter()
            .flatten()
            .find_map(|wanted| {
                let mut ids = self
                    .targets
                    .iter()
                    .filter(|(target, _)| *target == wanted)
                    .map(|(_, id)| id.as_str());
                let first = ids.next()?;
                Some(ids.all(|id| id == first).then_some(first))
            })
            .flatten()
    }
}

// Without case, a character at a time, as the known folders are matched.
fn lowercase(path: &str) -> String {
    path.chars().flat_map(char::to_lowercase).collect()
}

// SWP_ASYNCWINDOWPOS: SetWindowPos then only posts the change to the window's thread.
pub const ASYNC_WINDOW_POS: u32 = 0x4000;

// SetWindowPos waits for the window's thread; one that did not answer WM_NULL takes the change once it reads its
// messages again, so the helper never waits on a busy app.
pub fn position_flags(flags: u32, answers: bool) -> u32 {
    if answers {
        flags
    } else {
        flags | ASYNC_WINDOW_POS
    }
}

// One WM_NULL a thread, as its windows share its queue.
pub struct ThreadAnswers<F> {
    answers: F,
    threads: HashMap<u32, bool>,
}

impl<F: FnMut(u64) -> bool> ThreadAnswers<F> {
    pub fn new(answers: F) -> ThreadAnswers<F> {
        ThreadAnswers {
            answers,
            threads: HashMap::new(),
        }
    }

    pub fn flags(&mut self, window: u64, thread: u32, flags: u32) -> u32 {
        let answers = match self.threads.get(&thread) {
            Some(answers) => *answers,
            None => {
                let answers = (self.answers)(window);
                self.threads.insert(thread, answers);
                answers
            }
        };
        position_flags(flags, answers)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum After {
    // HWND_TOP: the top of the windows that are not topmost.
    Top,
    // HWND_TOPMOST: the top of the topmost ones.
    Topmost,
    Window(u64),
}

// Each window right after the previous one of its band; unlisted windows, and elevated ones UIPI guards, are skipped.
pub fn placements(order: &[u64], listed: &[Window]) -> Vec<(u64, After)> {
    let mut placed = Vec::new();
    let (mut last_topmost, mut last_normal) = (None, None);
    for handle in order {
        let Some(window) = listed.iter().find(|window| window.handle == *handle) else {
            continue;
        };
        if window.elevated {
            continue;
        }
        let last = if window.topmost {
            &mut last_topmost
        } else {
            &mut last_normal
        };
        let after = match *last {
            Some(previous) => After::Window(previous),
            None if window.topmost => After::Topmost,
            None => After::Top,
        };
        *last = Some(*handle);
        placed.push((*handle, after));
    }
    placed
}

#[cfg(test)]
mod tests {
    use super::*;

    const GPU: Frame = Frame {
        left: 0,
        top: 0,
        right: 2944,
        bottom: 1920,
    };

    fn rect(left: i32, top: i32, right: i32, bottom: i32) -> Frame {
        Frame {
            left,
            top,
            right,
            bottom,
        }
    }

    fn window(handle: u64, process: u32, frame: (i32, i32, i32, i32)) -> Chained {
        let frame = rect(frame.0, frame.1, frame.2, frame.3);
        Chained {
            handle,
            process,
            class: "Notepad".into(),
            title: "Untitled - Notepad".encode_utf16().collect(),
            frame: Some(frame),
            outer: rect(frame.left - 8, frame.top, frame.right + 8, frame.bottom + 8),
            dpi: 192,
            enabled: true,
            monitor: GPU,
            ..Chained::default()
        }
    }

    fn programs() -> HashMap<u32, Program> {
        HashMap::from([
            (
                10,
                Program {
                    image: "Notepad.exe".into(),
                    app: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App".into(),
                    elevated: false,
                },
            ),
            (
                20,
                Program {
                    image: "cmd.exe".into(),
                    app: r"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\cmd.exe".into(),
                    elevated: false,
                },
            ),
            (
                30,
                Program {
                    image: "regedit.exe".into(),
                    app: r"{F38BF404-1D43-42F2-9305-67DE0B28FC23}\regedit.exe".into(),
                    elevated: true,
                },
            ),
        ])
    }

    fn select_all(chain: &[Chained]) -> Vec<Window> {
        select(
            chain,
            &programs(),
            &Shortcuts::default(),
            Some(GPU),
            26100,
            |_| None,
        )
    }

    #[test]
    fn lists_every_app_of_the_desktop_with_its_z_in_the_whole_chain() {
        let mut desktop = window(1, 20, (0, 0, 2944, 1920));
        desktop.class = "Progman".into();
        let mut taskbar = window(2, 20, (0, 1824, 2944, 1920));
        taskbar.class = "shell_traywnd".into();
        let mut cloaked = window(3, 10, (10, 10, 500, 500));
        cloaked.cloaked = true;
        let chain = [
            window(4, 20, (900, 500, 2100, 1300)),
            taskbar,
            cloaked,
            window(5, 10, (100, 80, 1300, 900)),
            desktop,
        ];
        let windows = select_all(&chain);
        assert_eq!(
            windows.iter().map(|w| (w.handle, w.z)).collect::<Vec<_>>(),
            [(4, 0), (5, 3)]
        );
        assert_eq!(windows[0].image, "cmd.exe");
        assert_eq!(windows[1].app, "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App");
        assert_eq!(windows[1].frame, rect(100, 80, 1300, 900));
        assert_eq!(windows[1].outer, rect(92, 80, 1308, 908));
        assert_eq!(windows[1].dpi, 192);
    }

    #[test]
    fn the_foreground_of_another_band_goes_first_and_one_in_the_chain_stays() {
        let chain = vec![
            window(4, 20, (900, 500, 2100, 1300)),
            window(5, 10, (100, 80, 1300, 900)),
        ];
        let mut start = window(9, 40, (640, 204, 2240, 1704));
        start.class = "Windows.UI.Core.CoreWindow".into();
        let listed = select_all(&with_foreground(chain.clone(), Some(start)));
        assert_eq!(
            listed.iter().map(|w| (w.handle, w.z)).collect::<Vec<_>>(),
            [(9, 0), (4, 1), (5, 2)]
        );
        let again = with_foreground(chain.clone(), Some(window(5, 10, (100, 80, 1300, 900))));
        assert_eq!(again.iter().map(|w| w.handle).collect::<Vec<_>>(), [4, 5]);
        assert_eq!(with_foreground(chain.clone(), None).len(), 2);
        assert_eq!(
            with_foreground(chain, Some(window(0, 40, (0, 0, 10, 10)))).len(),
            2
        );
    }

    #[test]
    fn a_window_names_its_own_app_before_its_process() {
        let chain = [window(1, 10, (0, 0, 10, 10)), window(2, 40, (0, 0, 10, 10))];
        let windows = select(
            &chain,
            &programs(),
            &Shortcuts::default(),
            Some(GPU),
            26100,
            |handle| (handle == 1).then(|| "Microsoft.Windows.Explorer".to_string()),
        );
        assert_eq!(windows[0].app, "Microsoft.Windows.Explorer");
        assert_eq!(windows[1].app, "");
        assert_eq!(windows[1].image, "");
        let empty = select(
            &chain[..1],
            &programs(),
            &Shortcuts::default(),
            Some(GPU),
            26100,
            |_| Some(String::new()),
        );
        assert_eq!(empty[0].app, "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App");
    }

    #[test]
    fn only_the_gpus_monitor_and_minimised_windows_are_listed() {
        let mut elsewhere = window(1, 10, (3000, 0, 3500, 500));
        elsewhere.monitor = rect(2944, 0, 4864, 1200);
        let mut minimised = window(2, 10, (-32000, -32000, -31840, -31972));
        minimised.minimized = true;
        minimised.monitor = rect(2944, 0, 4864, 1200);
        let mut maximised = window(3, 10, (0, 0, 2944, 1824));
        maximised.maximized = true;
        let chain = [elsewhere, minimised, maximised];
        let windows = select_all(&chain);
        assert_eq!(
            windows
                .iter()
                .map(|w| (w.handle, w.state))
                .collect::<Vec<_>>(),
            [(2, State::Minimized), (3, State::Maximized)]
        );
        let firmware = select(
            &chain,
            &programs(),
            &Shortcuts::default(),
            None,
            26100,
            |_| None,
        );
        assert_eq!(firmware.iter().map(|w| w.handle).collect::<Vec<_>>(), [2]);
    }

    #[test]
    fn frames_sit_inside_their_outer_rectangle_with_borders_of_64_pixels_at_most() {
        let mut empty = window(1, 10, (100, 100, 100, 700));
        empty.title.clear();
        let mut undrawn = window(2, 10, (0, 0, 0, 0));
        undrawn.frame = None;
        undrawn.outer = rect(50, 60, 450, 360);
        let mut wide = window(3, 10, (500, 500, 600, 600));
        wide.outer = rect(300, 480, 900, 620);
        let mut spilling = window(4, 10, (90, 90, 410, 410));
        spilling.outer = rect(100, 100, 400, 400);
        let mut gone = window(5, 10, (0, 0, 10, 10));
        gone.dpi = 0;
        let mut far = window(6, 10, (0, 0, 10, 10));
        far.outer = rect(-32768, 0, 10, 10);
        let chain = [empty, undrawn, wide, spilling, gone, far];
        let windows = select_all(&chain);
        let frames: Vec<(u64, Frame, Frame)> = windows
            .iter()
            .map(|w| (w.handle, w.frame, w.outer))
            .collect();
        assert_eq!(
            frames,
            [
                (2, rect(50, 60, 450, 360), rect(50, 60, 450, 360)),
                (3, rect(500, 500, 600, 600), rect(436, 480, 664, 620)),
                (4, rect(100, 100, 400, 400), rect(100, 100, 400, 400)),
            ]
        );
    }

    #[test]
    fn kinds_activation_and_topmost_from_classes_and_styles() {
        let main = window(1, 10, (0, 0, 10, 10));
        let mut owned = window(2, 10, (0, 0, 10, 10));
        owned.owned_by = 1;
        let mut popup = window(3, 10, (0, 0, 10, 10));
        popup.owned_by = 1;
        popup.style = WS_POPUP;
        let mut tool = window(4, 10, (0, 0, 10, 10));
        tool.ex_style = WS_EX_TOOLWINDOW | WS_EX_TOPMOST;
        let mut menu = window(5, 10, (0, 0, 10, 10));
        menu.class = "#32768".into();
        menu.ex_style = WS_EX_TOOLWINDOW | WS_EX_TOPMOST;
        let mut tip = window(6, 10, (0, 0, 10, 10));
        tip.class = "tooltips_class32".into();
        let mut clear = window(7, 10, (0, 0, 10, 10));
        clear.ex_style = WS_EX_TOOLWINDOW | WS_EX_TRANSPARENT;
        let mut quiet = window(8, 10, (0, 0, 10, 10));
        quiet.ex_style = WS_EX_NOACTIVATE;
        quiet.enabled = false;
        let windows = select_all(&[main, owned, popup, tool, menu, tip, clear, quiet]);
        assert_eq!(
            windows.iter().map(|w| w.kind).collect::<Vec<_>>(),
            [
                Kind::Main,
                Kind::Owned,
                Kind::Popup,
                Kind::Tool,
                Kind::Menu,
                Kind::Tip,
                Kind::Tip,
                Kind::Main
            ]
        );
        assert_eq!(
            windows.iter().map(|w| w.activates).collect::<Vec<_>>(),
            [true, true, true, true, false, false, false, false]
        );
        assert_eq!(
            windows.iter().map(|w| w.topmost).collect::<Vec<_>>(),
            [false, false, false, true, true, false, false, false]
        );
        assert_eq!(
            windows.iter().map(|w| w.enabled).collect::<Vec<_>>(),
            [true, true, true, true, true, true, true, false]
        );
        assert_eq!(windows[1].owned_by, 1);
    }

    #[test]
    fn corners_follow_the_build_the_state_and_dwms_preference() {
        let main = window(1, 10, (0, 0, 10, 10));
        let mut maximised = window(2, 10, (0, 0, 10, 10));
        maximised.maximized = true;
        let mut square = window(3, 10, (0, 0, 10, 10));
        square.corner_preference = Some(DWMWCP_DONOTROUND);
        let mut small = window(4, 10, (0, 0, 10, 10));
        small.corner_preference = Some(DWMWCP_ROUNDSMALL);
        let mut menu = window(5, 10, (0, 0, 10, 10));
        menu.class = "#32768".into();
        let mut tip = window(6, 10, (0, 0, 10, 10));
        tip.class = "tooltips_class32".into();
        let mut rounded = window(7, 10, (0, 0, 10, 10));
        rounded.corner_preference = Some(2);
        let chain = [main, maximised, square, small, menu, tip, rounded];
        let corners = |build| {
            select(
                &chain,
                &programs(),
                &Shortcuts::default(),
                Some(GPU),
                build,
                |_| None,
            )
            .iter()
            .map(|w| w.corners)
            .collect::<Vec<_>>()
        };
        use Corners::{Round, Small, Square};
        assert_eq!(
            corners(22000),
            [Round, Square, Square, Small, Small, Small, Round]
        );
        assert_eq!(corners(19045), [Square; 7]);
    }

    #[test]
    fn elevated_is_the_processs() {
        let windows = select_all(&[window(1, 30, (0, 0, 10, 10)), window(2, 10, (0, 0, 10, 10))]);
        assert_eq!(
            windows.iter().map(|w| w.elevated).collect::<Vec<_>>(),
            [true, false]
        );
    }

    #[test]
    fn handles_are_listed_once_and_no_window_is_owned_by_itself() {
        let mut first = window(1, 10, (0, 0, 10, 10));
        first.owned_by = 2;
        let mut second = window(2, 10, (0, 0, 10, 10));
        second.owned_by = 3;
        let mut third = window(3, 10, (0, 0, 10, 10));
        third.owned_by = 1;
        let mut itself = window(4, 10, (0, 0, 10, 10));
        itself.owned_by = 4;
        let mut outside = window(5, 10, (0, 0, 10, 10));
        outside.owned_by = 99;
        let again = window(2, 10, (0, 0, 10, 10));
        let none = window(0, 10, (0, 0, 10, 10));
        let windows = select_all(&[first, second, third, itself, outside, again, none]);
        assert_eq!(
            windows
                .iter()
                .map(|w| (w.handle, w.owned_by))
                .collect::<Vec<_>>(),
            [(1, 0), (2, 3), (3, 1), (4, 0), (5, 99)]
        );
    }

    #[test]
    fn limits_are_128_windows_and_256_512_and_260_units() {
        let mut long = window(1, 10, (0, 0, 10, 10));
        long.title = "a"
            .repeat(299)
            .encode_utf16()
            .chain([0xD83D, 0xDE00])
            .collect();
        let mut chain = vec![long];
        chain.extend((2..200).map(|handle| window(handle, 10, (0, 0, 10, 10))));
        let windows = select(
            &chain,
            &programs(),
            &Shortcuts::default(),
            Some(GPU),
            26100,
            |handle| (handle == 1).then(|| "x".repeat(600)),
        );
        assert_eq!(windows.len(), MAX_WINDOWS);
        assert_eq!(windows[0].title.encode_utf16().count(), MAX_TITLE_UNITS);
        assert!(windows[0].title_cut);
        assert!(!windows[1].title_cut);
        assert_eq!(windows[0].app.encode_utf16().count(), MAX_APP_UNITS);
        let surrogate: Vec<u16> = "a"
            .repeat(255)
            .encode_utf16()
            .chain([0xD83D, 0xDE00])
            .collect();
        let (title, cut) = cut_units(&surrogate, MAX_TITLE_UNITS);
        assert!(cut);
        assert_eq!(title.encode_utf16().count(), 255);
        assert_eq!(
            cut_text(&"é".repeat(300), MAX_IMAGE_UNITS).chars().count(),
            260
        );
        assert_eq!(cut_text("cmd.exe", MAX_IMAGE_UNITS), "cmd.exe");
    }

    #[test]
    fn a_display_and_its_work_area_are_only_what_the_host_takes() {
        let display = Display::checked(0, 0, 2944, 1920, 192).unwrap();
        assert_eq!(display.frame(), GPU);
        assert_eq!(Display::checked(0, 0, 2944, 1920, 600).unwrap().dpi, 480);
        assert_eq!(Display::checked(0, 0, 2944, 1920, 72).unwrap().dpi, 96);
        assert!(Display::checked(0, 0, 0, 1920, 192).is_none());
        assert!(Display::checked(30000, 0, 2944, 1920, 192).is_none());
        assert!(Display::checked(0, 0, 2944, 1920, 0).is_none());
        let work = rect(0, 0, 2944, 1824);
        assert_eq!(work_area(Some(&display), work), Some(work));
        assert_eq!(work_area(None, work), None);
        assert_eq!(work_area(Some(&display), rect(0, 1824, 2944, 0)), None);
    }

    #[test]
    fn only_root_window_events_move_the_generation() {
        const OBJID_CARET: i32 = -8;
        const OBJID_CLIENT: i32 = -4;
        let location = EVENT_OBJECT_LOCATIONCHANGE;
        assert!(!moves(location, OBJID_CARET, CHILDID_SELF, true, false));
        assert!(!moves(location, OBJID_WINDOW, 3, true, false));
        assert!(!moves(location, OBJID_WINDOW, CHILDID_SELF, false, false));
        assert!(moves(location, OBJID_WINDOW, CHILDID_SELF, true, false));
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
            OBJID_CLIENT,
            CHILDID_SELF,
            true,
            true
        ));
        assert!(!moves(0x8005, OBJID_WINDOW, CHILDID_SELF, true, false));
    }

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
    fn an_answer_has_the_hosts_shape() {
        let windows = select_all(&[window(12345, 10, (100, 80, 1300, 900))]);
        let answer = Answer {
            generation: 7,
            woke: Woke::Hook,
            display: Display::checked(0, 0, 2944, 1920, 192),
            work_area: Some(rect(0, 0, 2944, 1824)),
            foreground: 12345,
            windows,
        };
        let encoded = serde_json::to_value(&answer).unwrap();
        assert_eq!(
            encoded,
            serde_json::json!({
                "generation": 7, "woke": "hook",
                "display": { "x": 0, "y": 0, "width": 2944, "height": 1920, "dpi": 192 },
                "workArea": { "left": 0, "top": 0, "right": 2944, "bottom": 1824 },
                "foreground": 12345,
                "windows": [{
                    "handle": 12345, "process": 10, "image": "Notepad.exe",
                    "app": "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", "title": "Untitled - Notepad",
                    "titleCut": false,
                    "frame": { "left": 100, "top": 80, "right": 1300, "bottom": 900 },
                    "outer": { "left": 92, "top": 80, "right": 1308, "bottom": 908 },
                    "z": 0, "dpi": 192, "state": "normal", "ownedBy": 0, "kind": "main", "topmost": false,
                    "activates": true, "enabled": true, "corners": "round", "elevated": false
                }]
            })
        );
        let firmware = Answer {
            display: None,
            work_area: None,
            ..answer.clone()
        };
        let encoded = serde_json::to_value(&firmware).unwrap();
        assert!(encoded.get("display").is_none() && encoded.get("workArea").is_none());
        let mut later = answer.clone();
        later.generation = 8;
        later.woke = Woke::Poll;
        assert!(answer.same_windows(&later));
        later.work_area = None;
        assert!(!answer.same_windows(&later));
        let woken = [Woke::Now, Woke::Hook, Woke::Poll, Woke::Time]
            .map(|woke| serde_json::to_value(woke).unwrap());
        assert_eq!(woken, ["now", "hook", "poll", "time"]);
    }

    #[test]
    fn a_program_path_takes_its_longest_known_folder() {
        let folders: Vec<(String, String)> = [
            (r"C:\Windows\system32", "{SYSTEM}"),
            (r"C:\Windows\SysWOW64", "{SYSTEMX86}"),
            (r"C:\Windows", "{WINDOWS}"),
            (r"C:\Program Files", "{X64}"),
            (r"C:\Program Files (x86)", "{X86}"),
            (r"C:\Program Files", "{PROGRAMFILES}"),
            (r"C:\Program Files\Common Files", "{COMMON}"),
            (r"C:\Users\Đạt\AppData\Local\", "{LOCAL}"),
            ("", "{EMPTY}"),
        ]
        .map(|(path, guid)| (path.to_string(), guid.to_string()))
        .into();
        let form = |path| known_folder_form(path, &folders);
        assert_eq!(form(r"C:\WINDOWS\System32\cmd.exe"), r"{SYSTEM}\cmd.exe");
        assert_eq!(form(r"C:\Windows\regedit.exe"), r"{WINDOWS}\regedit.exe");
        assert_eq!(
            form(r"C:\Program Files\Paint\paint.exe"),
            r"{X64}\Paint\paint.exe"
        );
        assert_eq!(
            form(r"C:\Program Files (x86)\App\app.exe"),
            r"{X86}\App\app.exe"
        );
        assert_eq!(
            form(r"C:\Program Files\Common Files\Tool\tool.exe"),
            r"{COMMON}\Tool\tool.exe"
        );
        assert_eq!(
            form(r"C:\Users\đạt\AppData\Local\Programs\app.exe"),
            r"{LOCAL}\Programs\app.exe"
        );
        assert_eq!(form(r"D:\Tools\tool.exe"), r"D:\Tools\tool.exe");
        assert_eq!(form(r"C:\Windowsy\tool.exe"), r"C:\Windowsy\tool.exe");
        assert_eq!(form(r"C:\Windows"), r"C:\Windows");
        assert_eq!(form(r"C:\Windows\"), r"C:\Windows\");
    }

    #[test]
    fn guids_are_written_as_the_apps_folder_writes_them() {
        let system = guid_text(
            0x1ac14e77,
            0x02e7,
            0x4e5d,
            [0xb7, 0x44, 0x2e, 0xb1, 0xae, 0x51, 0x98, 0xb7],
        );
        assert_eq!(system, "{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}");
    }

    #[test]
    fn an_arrangement_chains_each_band_front_to_back() {
        let mut listed = select_all(&[
            window(1, 10, (0, 0, 10, 10)),
            window(2, 10, (0, 0, 10, 10)),
            window(3, 10, (0, 0, 10, 10)),
            window(4, 30, (0, 0, 10, 10)),
            window(5, 10, (0, 0, 10, 10)),
        ]);
        listed[0].topmost = true;
        listed[2].topmost = true;
        assert_eq!(
            placements(&[2, 1, 99, 4, 3, 5], &listed),
            [
                (2, After::Top),
                (1, After::Topmost),
                (3, After::Window(1)),
                (5, After::Window(2)),
            ]
        );
        assert!(placements(&[99], &listed).is_empty());
    }

    const LOCAL: &str = "{F1B32785-6FBA-4FCF-9D55-7B8E7F157091}";

    fn shortcuts(targets: &[(&str, &str)]) -> Shortcuts {
        Shortcuts::new(
            targets
                .iter()
                .map(|(target, id)| (format!("{LOCAL}\\{target}"), (*id).to_string())),
        )
    }

    fn program(path: &str) -> String {
        format!("{LOCAL}\\{path}")
    }

    #[test]
    fn file_explorers_windows_take_its_id_before_any_list() {
        for shortcuts in [
            Shortcuts::new([]),
            shortcuts(&[(r"Programs\Obsidian\Obsidian.exe", "md.obsidian")]),
        ] {
            assert_eq!(
                shortcuts.app(r"{F38BF404-1D43-42F2-9305-67DE0B28FC23}\EXPLORER.EXE"),
                Some("Microsoft.Windows.Explorer")
            );
        }
    }

    #[test]
    fn a_program_takes_the_id_of_the_shortcut_whose_target_it_is() {
        let shortcuts = shortcuts(&[
            (r"Programs\Obsidian\Obsidian.exe", "md.obsidian"),
            (r"slack\slack.exe", "com.squirrel.slack.slack"),
            (r"Discord\Update.exe", "com.squirrel.Discord.Discord"),
        ]);
        assert_eq!(
            shortcuts.app(&program(r"PROGRAMS\obsidian\OBSIDIAN.EXE")),
            Some("md.obsidian")
        );
        assert_eq!(
            shortcuts.app(&program(r"slack\app-4.41.105\slack.exe")),
            Some("com.squirrel.slack.slack")
        );
        assert_eq!(
            shortcuts.app(&program(r"Discord\app-1.0.9175\Discord.exe")),
            Some("com.squirrel.Discord.Discord")
        );
        assert_eq!(
            shortcuts.app(&program(r"Discord\Update.exe")),
            Some("com.squirrel.Discord.Discord")
        );
        for unknown in [
            program(r"Programs\Other\Other.exe"),
            program(r"slack\4.41.105\slack.exe"),
            program(r"slack\app-4.41.105\other\slack.exe"),
            program(r"Discord\Discord.exe"),
            "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App".to_string(),
            String::new(),
        ] {
            assert_eq!(shortcuts.app(&unknown), None, "{unknown}");
        }
        assert_eq!(Shortcuts::default().app(&program(r"slack\slack.exe")), None);
    }

    #[test]
    fn the_closest_target_wins_and_two_ids_for_one_target_give_none() {
        let both = shortcuts(&[
            (r"Teams\Update.exe", "com.squirrel.Teams.Teams"),
            (r"Teams\Teams.exe", "com.squirrel.Teams.Stub"),
            (r"Teams\app-1.0\Teams.exe", "com.squirrel.Teams.Exact"),
        ]);
        assert_eq!(
            both.app(&program(r"Teams\app-1.0\Teams.exe")),
            Some("com.squirrel.Teams.Exact")
        );
        assert_eq!(
            both.app(&program(r"Teams\app-2.0\Teams.exe")),
            Some("com.squirrel.Teams.Stub")
        );
        assert_eq!(
            both.app(&program(r"Teams\app-2.0\Helper.exe")),
            Some("com.squirrel.Teams.Teams")
        );
        let twice = shortcuts(&[
            (r"Tools\Update.exe", "com.squirrel.Tools.One"),
            (r"Tools\Update.exe", "com.squirrel.Tools.Two"),
        ]);
        assert_eq!(twice.app(&program(r"Tools\app-1.0\One.exe")), None);
        let same = shortcuts(&[
            (r"slack\slack.exe", "com.squirrel.slack.slack"),
            (r"SLACK\Slack.exe", "com.squirrel.slack.slack"),
        ]);
        assert_eq!(
            same.app(&program(r"slack\app-4.0\slack.exe")),
            Some("com.squirrel.slack.slack")
        );
    }

    #[test]
    fn a_window_of_a_program_names_its_shortcuts_id_but_not_over_its_own() {
        let mut programs = programs();
        programs.insert(
            50,
            Program {
                image: "slack.exe".into(),
                app: program(r"slack\app-4.41.105\slack.exe"),
                elevated: false,
            },
        );
        let chain = [
            window(1, 50, (0, 0, 10, 10)),
            window(2, 50, (0, 0, 10, 10)),
            window(3, 10, (0, 0, 10, 10)),
            window(4, 20, (0, 0, 10, 10)),
        ];
        let shortcuts = shortcuts(&[(r"slack\slack.exe", "com.squirrel.slack.slack")]);
        let windows = select(&chain, &programs, &shortcuts, Some(GPU), 26100, |handle| {
            (handle == 2).then(|| "Own.Id".to_string())
        });
        assert_eq!(
            windows
                .iter()
                .map(|window| window.app.as_str())
                .collect::<Vec<_>>(),
            [
                "com.squirrel.slack.slack",
                "Own.Id",
                "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App",
                r"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\cmd.exe",
            ]
        );
    }

    #[test]
    fn a_thread_that_does_not_answer_takes_its_windows_changes_later() {
        let mut asked = Vec::new();
        let mut threads = ThreadAnswers::new(|window| {
            asked.push(window);
            window != 2
        });
        let base = 0x0010;
        assert_eq!(threads.flags(1, 100, base), base);
        assert_eq!(threads.flags(2, 200, base), base | ASYNC_WINDOW_POS);
        assert_eq!(threads.flags(3, 100, base), base);
        assert_eq!(threads.flags(4, 200, base), base | ASYNC_WINDOW_POS);
        drop(threads);
        assert_eq!(asked, [1, 2]);
        assert_eq!(position_flags(base, true), base);
        assert_eq!(position_flags(base, false), base | ASYNC_WINDOW_POS);
    }
}
