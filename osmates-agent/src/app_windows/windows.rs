// On the resident helper's main thread: its loop delivers the hooks, its apartment serves window property stores.

use std::collections::HashMap;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use windows::Win32::Foundation::HWND;
use windows::Win32::System::Com::StructuredStorage::PropVariantToStringAlloc;
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook, UnhookWinEvent};
use windows::Win32::UI::Shell::PropertiesSystem::{IPropertyStore, SHGetPropertyStoreForWindow};
use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, POINT, RECT};
use windows_sys::Win32::Graphics::Dwm::{
    DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS, DWMWA_WINDOW_CORNER_PREFERENCE,
    DwmGetWindowAttribute,
};
use windows_sys::Win32::Graphics::Gdi::{
    GetMonitorInfoW, HMONITOR, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint,
    MonitorFromWindow,
};
use windows_sys::Win32::Storage::Packaging::Appx::GetApplicationUserModelId;
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
    QueryFullProcessImageNameW,
};
use windows_sys::Win32::UI::HiDpi::{GetDpiForMonitor, GetDpiForWindow, MDT_EFFECTIVE_DPI};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_MOUSE, IsWindowEnabled, MOUSEEVENTF_MOVE, MOUSEINPUT, SendInput,
};
use windows_sys::Win32::UI::Shell::{
    FOLDERID_LocalAppData, FOLDERID_ProgramData, FOLDERID_ProgramFiles,
    FOLDERID_ProgramFilesCommon, FOLDERID_ProgramFilesX64, FOLDERID_ProgramFilesX86,
    FOLDERID_RoamingAppData, FOLDERID_System, FOLDERID_SystemX86, FOLDERID_UserProgramFiles,
    FOLDERID_Windows,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GA_ROOT, GW_HWNDNEXT, GW_OWNER, GWL_EXSTYLE, GWL_STYLE, GetAncestor, GetClassNameW,
    GetDesktopWindow, GetForegroundWindow, GetTopWindow, GetWindow, GetWindowLongPtrW,
    GetWindowRect, GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId, HWND_TOP,
    HWND_TOPMOST, IsIconic, IsWindow, IsWindowVisible, IsZoomed, PostMessageW, SC_CLOSE,
    SW_MAXIMIZE, SW_MINIMIZE, SW_RESTORE, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOOWNERZORDER,
    SWP_NOSIZE, SWP_NOZORDER, SetForegroundWindow, SetWindowPos, ShowWindowAsync,
    WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS, WM_SYSCOMMAND,
};

use super::{
    ActParams, Action, After, Answer, Chained, Display, Frame, HOOKS, Program, ROUNDED_BUILD,
    Shortcuts, ThreadAnswers, Window, Woke, guid_text, known_folder_form, moves, placements,
    position_flags, select, with_foreground, work_area,
};
use crate::accessibility::windows::answers;
use crate::apps::windows::{Apartment, known_folder_path, taken};
use crate::protocol::RpcError;

// Bumped by the hooks' callback, which takes no context, and by an arrangement.
static GENERATION: AtomicU64 = AtomicU64::new(0);
const MAX_CHAIN: usize = 4096;
// A window whose thread does not take the activation by then is a refused focus.
const FOCUS_WAIT: Duration = Duration::from_millis(250);
// PKEY_AppUserModel_ID.
const APP_USER_MODEL_ID: windows::Win32::Foundation::PROPERTYKEY =
    windows::Win32::Foundation::PROPERTYKEY {
        fmtid: windows::core::GUID::from_u128(0x9f4c2855_9f79_4b39_a8d0_e1d42de1d5f3),
        pid: 5,
    };
// In the order that breaks a tie at one path: ProgramFilesX64 before ProgramFiles, as the apps folder names them.
const KNOWN_FOLDERS: [windows_sys::core::GUID; 11] = [
    FOLDERID_System,
    FOLDERID_SystemX86,
    FOLDERID_Windows,
    FOLDERID_ProgramFilesX64,
    FOLDERID_ProgramFilesX86,
    FOLDERID_ProgramFiles,
    FOLDERID_ProgramFilesCommon,
    FOLDERID_LocalAppData,
    FOLDERID_RoamingAppData,
    FOLDERID_ProgramData,
    FOLDERID_UserProgramFiles,
];

pub struct Watcher {
    hooks: Vec<HWINEVENTHOOK>,
    // By process id, kept while the process has that image name.
    programs: HashMap<u32, Program>,
    folders: Vec<(String, String)>,
    shortcuts: Shortcuts,
    build: u32,
    own_integrity: u32,
    _apartment: Option<Apartment>,
}

impl Watcher {
    // On the thread whose message loop the hooks call back on.
    pub fn start() -> Watcher {
        let apartment = Apartment::single();
        let hooks = HOOKS
            .iter()
            .filter_map(|(first, last)| {
                // SAFETY: the callback is a plain function that only reads the window it is given.
                let hook = unsafe {
                    SetWinEventHook(
                        *first,
                        *last,
                        None,
                        Some(moved),
                        0,
                        0,
                        WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS,
                    )
                };
                (!hook.is_invalid()).then_some(hook)
            })
            .collect();
        Watcher {
            hooks,
            programs: HashMap::new(),
            folders: known_folders(),
            shortcuts: Shortcuts::new([]),
            build: crate::info::windows_build().unwrap_or(0),
            // SAFETY: the pseudo handle needs no closing.
            own_integrity: crate::accessibility::windows::integrity_of(unsafe {
                GetCurrentProcess()
            })
            .unwrap_or(0x2000),
            _apartment: apartment,
        }
    }

    // The Start menu's shortcuts that carry their own id, from the latest `apps/list` read: each target's path and id.
    pub fn follow_shortcuts(&mut self, targets: &[(String, String)]) {
        self.shortcuts = Shortcuts::new(
            targets
                .iter()
                .map(|(target, id)| (known_folder_form(target, &self.folders), id.clone())),
        );
    }

    pub fn generation(&self) -> u64 {
        GENERATION.load(Ordering::Relaxed)
    }

    // The generation is read before the walk, so a change during it moves the next one.
    pub fn read(&mut self, woke: Woke) -> Result<Answer, RpcError> {
        let generation = self.generation();
        let gpu = crate::display::gpu_bounds()
            .map_err(|error| RpcError::system("cannot read the display", &error))?;
        let display = match gpu {
            Some((x, y, width, height)) => {
                let dpi = monitor_dpi(x, y)
                    .ok_or_else(|| RpcError::failed("cannot read the display's DPI"))?;
                Display::checked(x, y, width, height, dpi)
            }
            None => None,
        };
        let work = display.map_or(Frame::default(), |display| {
            monitor_work(display.x, display.y)
        });
        let windows = self.windows(display.map(|display| display.frame()), true)?;
        Ok(Answer {
            generation,
            woke,
            display,
            work_area: work_area(display.as_ref(), work),
            // SAFETY: no memory requirements.
            foreground: unsafe { GetForegroundWindow() } as u64,
            windows,
        })
    }

    // Windows `read` would list; their own AppUserModelIDs only when `apps` asks for them.
    fn windows(&mut self, gpu: Option<Frame>, apps: bool) -> Result<Vec<Window>, RpcError> {
        let names = crate::session::process_names()
            .map_err(|error| RpcError::system("cannot list the processes", &error))?;
        self.programs
            .retain(|process, program| names.get(process) == Some(&program.image));
        let chain = chain(self.build >= ROUNDED_BUILD);
        for window in &chain {
            if let (Some(image), false) = (
                names.get(&window.process),
                self.programs.contains_key(&window.process),
            ) {
                let program = self.program(window.process, image);
                self.programs.insert(window.process, program);
            }
        }
        Ok(select(
            &chain,
            &self.programs,
            &self.shortcuts,
            gpu,
            self.build,
            |handle| apps.then(|| window_app(handle)).flatten(),
        ))
    }

    fn listed(&mut self) -> Result<Vec<Window>, RpcError> {
        let gpu = crate::display::gpu_bounds()
            .map_err(|error| RpcError::system("cannot read the display", &error))?
            .and_then(|(x, y, width, height)| Display::checked(x, y, width, height, 96))
            .map(|display| display.frame());
        self.windows(gpu, false)
    }

    // The generation moves, so any list read after this answer shows the new order.
    pub fn arrange(&mut self, order: &[u64]) -> Result<u64, RpcError> {
        let listed = self.listed()?;
        let placed = placements(order, &listed);
        let mut threads = ThreadAnswers::new(|window| answers(window as *mut c_void));
        for (handle, after) in &placed {
            let after = match after {
                After::Top => HWND_TOP,
                After::Topmost => HWND_TOPMOST,
                After::Window(previous) => *previous as *mut c_void,
            };
            let window = *handle as *mut c_void;
            let flags = threads.flags(
                *handle,
                thread_of(window),
                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER,
            );
            // SAFETY: the handles were windows just now; a gone one fails the call.
            unsafe { SetWindowPos(window, after, 0, 0, 0, 0, flags) };
        }
        if !placed.is_empty() {
            GENERATION.fetch_add(1, Ordering::Relaxed);
        }
        Ok(self.generation())
    }

    // Done when Windows took the action: for focus, when the window is then the foreground.
    pub fn act(&mut self, params: &ActParams) -> Result<serde_json::Value, RpcError> {
        let listed = self.listed()?;
        let window = params.handle as *mut c_void;
        let done = listed.iter().any(|listed| listed.handle == params.handle)
            // SAFETY: the window was listed just now; a gone one fails each call.
            && unsafe {
                match (params.action, params.outer) {
                    (Action::Focus, _) => focus(window),
                    (Action::Place, Some(outer)) => {
                        let flags = position_flags(SWP_NOZORDER | SWP_NOACTIVATE, answers(window));
                        SetWindowPos(
                            window,
                            ptr::null_mut(),
                            outer.left,
                            outer.top,
                            outer.right - outer.left,
                            outer.bottom - outer.top,
                            flags,
                        ) != 0
                    }
                    (Action::Place, None) => false,
                    (Action::Minimize, _) => ShowWindowAsync(window, SW_MINIMIZE) != 0,
                    (Action::Restore, _) => ShowWindowAsync(window, SW_RESTORE) != 0,
                    (Action::Maximize, _) => ShowWindowAsync(window, SW_MAXIMIZE) != 0,
                    (Action::Close, _) => {
                        PostMessageW(window, WM_SYSCOMMAND, SC_CLOSE as usize, 0) != 0
                    }
                }
            };
        Ok(serde_json::json!({
            "done": done,
            // SAFETY: no memory requirements.
            "foreground": unsafe { GetForegroundWindow() } as u64,
        }))
    }

    fn program(&self, process: u32, image: &str) -> Program {
        let mut program = Program {
            image: image.to_string(),
            ..Program::default()
        };
        // SAFETY: the handle is closed below.
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, process) };
        if handle.is_null() {
            return program;
        }
        program.app = packaged_app(handle)
            .or_else(|| image_path(handle).map(|path| known_folder_form(&path, &self.folders)))
            .unwrap_or_default();
        program.elevated = crate::accessibility::windows::integrity_of(handle)
            .is_some_and(|level| level > self.own_integrity);
        // SAFETY: the handle is open and owned here.
        unsafe { CloseHandle(handle) };
        program
    }
}

impl Drop for Watcher {
    fn drop(&mut self) {
        for hook in self.hooks.drain(..) {
            // SAFETY: each hook was set by this thread and is unhooked once.
            unsafe {
                let _ = UnhookWinEvent(hook);
            }
        }
    }
}

unsafe extern "system" fn moved(
    _hook: HWINEVENTHOOK,
    event: u32,
    window: HWND,
    object: i32,
    child: i32,
    _thread: u32,
    _time: u32,
) {
    let raw = window.0;
    if raw.is_null() {
        return;
    }
    // SAFETY: both read a window handle, which may be gone; they then answer null.
    let (is_desktop, is_root) =
        unsafe { (raw == GetDesktopWindow(), GetAncestor(raw, GA_ROOT) == raw) };
    if moves(event, object, child, is_root, is_desktop) {
        GENERATION.fetch_add(1, Ordering::Relaxed);
    }
}

// The host asks only for what the person did on the Mac. Windows lets the process that sent the last input set the
// foreground, and names none while the window's thread takes the activation.
fn focus(window: *mut c_void) -> bool {
    // SAFETY: no memory requirements.
    if unsafe { GetForegroundWindow() } == window {
        return true;
    }
    let nothing = INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dwFlags: MOUSEEVENTF_MOVE,
                ..Default::default()
            },
        },
    };
    // SAFETY: the input outlives the call, which is told its size; a gone window fails SetForegroundWindow.
    unsafe {
        SendInput(1, &nothing, size_of::<INPUT>() as i32);
        SetForegroundWindow(window);
    }
    let asked = Instant::now();
    loop {
        // SAFETY: no memory requirements.
        let foreground = unsafe { GetForegroundWindow() };
        if !foreground.is_null() || asked.elapsed() >= FOCUS_WAIT {
            return foreground == window;
        }
        std::thread::sleep(Duration::from_millis(5));
    }
}

fn thread_of(window: *mut c_void) -> u32 {
    // SAFETY: reads a window handle, which may be gone; then it answers 0.
    unsafe { GetWindowThreadProcessId(window, ptr::null_mut()) }
}

// The visible top-level windows, top first, as GetTopWindow's chain gives them, and the foreground when it is in
// another band.
fn chain(corners: bool) -> Vec<Chained> {
    let mut windows = Vec::new();
    // SAFETY: a null window asks for the top of the z-order.
    let mut handle = unsafe { GetTopWindow(ptr::null_mut()) };
    let mut seen = 0;
    // SAFETY: each handle is checked with IsWindow before it is used; a destroyed one ends the chain.
    while !handle.is_null() && seen < MAX_CHAIN && unsafe { IsWindow(handle) } != 0 {
        seen += 1;
        // SAFETY: as above.
        if unsafe { IsWindowVisible(handle) } != 0 {
            windows.push(chained(handle, corners));
        }
        // SAFETY: as above.
        handle = unsafe { GetWindow(handle, GW_HWNDNEXT) };
    }
    // SAFETY: a null or gone foreground fails each check, and the handle is read only after them.
    let foreground = unsafe {
        let foreground = GetForegroundWindow();
        (!foreground.is_null()
            && IsWindowVisible(foreground) != 0
            && GetAncestor(foreground, GA_ROOT) == foreground)
            .then(|| chained(foreground, corners))
    };
    with_foreground(windows, foreground)
}

fn chained(handle: *mut c_void, corners: bool) -> Chained {
    let frame = dwm::<RECT>(handle, DWMWA_EXTENDED_FRAME_BOUNDS).map(frame);
    let mut outer = RECT::default();
    let mut process = 0;
    // SAFETY: the handle was a window just now; a gone one answers zeroes.
    unsafe {
        GetWindowThreadProcessId(handle, &mut process);
        GetWindowRect(handle, &mut outer);
        Chained {
            handle: handle as u64,
            process,
            class: class(handle),
            title: title(handle),
            frame,
            outer: self::frame(outer),
            minimized: IsIconic(handle) != 0,
            maximized: IsZoomed(handle) != 0,
            cloaked: dwm::<u32>(handle, DWMWA_CLOAKED).unwrap_or(0) != 0,
            owned_by: GetWindow(handle, GW_OWNER) as u64,
            style: GetWindowLongPtrW(handle, GWL_STYLE) as u32,
            ex_style: GetWindowLongPtrW(handle, GWL_EXSTYLE) as u32,
            dpi: GetDpiForWindow(handle),
            enabled: IsWindowEnabled(handle) != 0,
            corner_preference: corners
                .then(|| dwm::<u32>(handle, DWMWA_WINDOW_CORNER_PREFERENCE))
                .flatten(),
            monitor: monitor_rect(MonitorFromWindow(handle, MONITOR_DEFAULTTONEAREST)).0,
        }
    }
}

fn frame(rect: RECT) -> Frame {
    Frame {
        left: rect.left,
        top: rect.top,
        right: rect.right,
        bottom: rect.bottom,
    }
}

// From the system's copy of the title, without a message, so a hung window does not block.
fn title(handle: *mut c_void) -> Vec<u16> {
    // SAFETY: the buffer holds the length asked for and its terminator.
    unsafe {
        let length = GetWindowTextLengthW(handle);
        if length <= 0 {
            return Vec::new();
        }
        let mut buffer = vec![0u16; length as usize + 1];
        let copied = GetWindowTextW(handle, buffer.as_mut_ptr(), buffer.len() as i32);
        buffer.truncate(copied.max(0) as usize);
        buffer
    }
}

fn class(handle: *mut c_void) -> String {
    // A class name has at most 256 characters.
    let mut buffer = [0u16; 257];
    // SAFETY: the buffer holds the count given.
    let length = unsafe { GetClassNameW(handle, buffer.as_mut_ptr(), buffer.len() as i32) };
    String::from_utf16_lossy(&buffer[..length.max(0) as usize])
}

fn window_app(handle: u64) -> Option<String> {
    // SAFETY: the thread is in an apartment while the watcher lives; the store is released here.
    unsafe {
        let store: IPropertyStore =
            SHGetPropertyStoreForWindow(HWND(handle as *mut c_void)).ok()?;
        let value = store.GetValue(&APP_USER_MODEL_ID).ok()?;
        let text = PropVariantToStringAlloc(&value).ok()?;
        Some(taken(text.0)).filter(|app| !app.is_empty())
    }
}

fn packaged_app(process: HANDLE) -> Option<String> {
    // An AppUserModelID has at most 130 characters.
    let mut buffer = [0u16; 131];
    let mut length = buffer.len() as u32;
    // SAFETY: the buffer holds `length` characters with the terminator.
    let error = unsafe { GetApplicationUserModelId(process, &mut length, buffer.as_mut_ptr()) };
    (error == 0 && length > 1).then(|| String::from_utf16_lossy(&buffer[..length as usize - 1]))
}

fn image_path(process: HANDLE) -> Option<String> {
    let mut buffer = vec![0u16; 32_768];
    let mut length = buffer.len() as u32;
    // SAFETY: the buffer holds `length` characters.
    let read = unsafe {
        QueryFullProcessImageNameW(
            process,
            PROCESS_NAME_WIN32,
            buffer.as_mut_ptr(),
            &mut length,
        )
    };
    (read != 0).then(|| String::from_utf16_lossy(&buffer[..length as usize]))
}

// A folder the user has not is left out.
fn known_folders() -> Vec<(String, String)> {
    KNOWN_FOLDERS
        .iter()
        .filter_map(|id| {
            let path = known_folder_path(id)?;
            Some((path, guid_text(id.data1, id.data2, id.data3, id.data4)))
        })
        .collect()
}

fn dwm<T>(handle: *mut c_void, attribute: i32) -> Option<T> {
    let mut value = std::mem::MaybeUninit::<T>::zeroed();
    // SAFETY: `value` holds the attribute's size, and the call fills it whole when it succeeds.
    let result = unsafe {
        DwmGetWindowAttribute(
            handle,
            attribute as u32,
            value.as_mut_ptr().cast(),
            size_of::<T>() as u32,
        )
    };
    // SAFETY: as above.
    (result == 0).then(|| unsafe { value.assume_init() })
}

// The monitor's rectangle and its work area, without the taskbar.
fn monitor_rect(monitor: HMONITOR) -> (Frame, Frame) {
    let mut info = MONITORINFO {
        cbSize: size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    // SAFETY: `info` says its size.
    if unsafe { GetMonitorInfoW(monitor, &mut info) } == 0 {
        return (Frame::default(), Frame::default());
    }
    (frame(info.rcMonitor), frame(info.rcWork))
}

fn monitor_work(x: i32, y: i32) -> Frame {
    // SAFETY: no memory requirements.
    monitor_rect(unsafe { MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONEAREST) }).1
}

fn monitor_dpi(x: i32, y: i32) -> Option<u32> {
    let (mut dpi_x, mut dpi_y) = (0, 0);
    // SAFETY: both out values are valid.
    let result = unsafe {
        GetDpiForMonitor(
            MonitorFromPoint(POINT { x, y }, MONITOR_DEFAULTTONEAREST),
            MDT_EFFECTIVE_DPI,
            &mut dpi_x,
            &mut dpi_y,
        )
    };
    (result == 0 && dpi_x > 0).then_some(dpi_x)
}
