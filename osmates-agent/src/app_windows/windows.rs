// Runs on the resident helper's main thread, whose message loop delivers the out-of-context hooks.

use std::collections::HashMap;
use std::ffi::c_void;
use std::ptr;
use std::sync::atomic::{AtomicU64, Ordering};

use windows::Win32::Foundation::HWND;
use windows::Win32::UI::Accessibility::{HWINEVENTHOOK, SetWinEventHook, UnhookWinEvent};
use windows_sys::Win32::Foundation::{POINT, RECT};
use windows_sys::Win32::Graphics::Dwm::{
    DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS, DwmGetWindowAttribute,
};
use windows_sys::Win32::Graphics::Gdi::{
    GetMonitorInfoW, HMONITOR, MONITOR_DEFAULTTONEAREST, MONITORINFO, MonitorFromPoint,
    MonitorFromWindow,
};
use windows_sys::Win32::UI::HiDpi::{GetDpiForMonitor, GetDpiForWindow, MDT_EFFECTIVE_DPI};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GA_ROOT, GW_HWNDNEXT, GW_OWNER, GWL_EXSTYLE, GWL_STYLE, GetAncestor, GetDesktopWindow,
    GetForegroundWindow, GetTopWindow, GetWindow, GetWindowLongPtrW, GetWindowTextLengthW,
    GetWindowTextW, GetWindowThreadProcessId, IsIconic, IsWindow, IsWindowVisible, IsZoomed,
    WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS,
};

use super::{Answer, Chained, Display, Frame, HOOKS, WatchParams, Woke, moves, select};
use crate::protocol::RpcError;

// Bumped by the hooks' callback, which takes no context.
static GENERATION: AtomicU64 = AtomicU64::new(0);
const MAX_CHAIN: usize = 4096;

pub struct Watcher {
    hooks: Vec<HWINEVENTHOOK>,
}

impl Watcher {
    // On the thread whose message loop the hooks call back on.
    pub fn start() -> Watcher {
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
        Watcher { hooks }
    }

    pub fn generation(&self) -> u64 {
        GENERATION.load(Ordering::Relaxed)
    }

    // The generation is read before the walk, so a change during it moves the next one.
    pub fn read(&self, params: &WatchParams, woke: Woke) -> Result<Answer, RpcError> {
        let generation = self.generation();
        let names: HashMap<u32, String> = crate::session::process_names()
            .map_err(|error| RpcError::system("cannot list the processes", &error))?;
        let gpu = crate::display::gpu_bounds()
            .map_err(|error| RpcError::system("cannot read the display", &error))?;
        let chain = chain();
        let gpu_frame = gpu.map(|(x, y, width, height)| Frame {
            left: x,
            top: y,
            right: x.saturating_add(width.min(i32::MAX as u32) as i32),
            bottom: y.saturating_add(height.min(i32::MAX as u32) as i32),
        });
        let (windows, above) = select(&chain, &names, params, gpu_frame);
        let display = match gpu {
            Some((x, y, width, height)) => Some(Display {
                x,
                y,
                width,
                height,
                dpi: monitor_dpi(x, y).ok_or_else(|| {
                    RpcError::new(RpcError::SYSTEM_ERROR, "cannot read the display's DPI")
                })?,
            }),
            None => None,
        };
        Ok(Answer {
            generation,
            woke,
            display,
            // SAFETY: no memory requirements.
            foreground: unsafe { GetForegroundWindow() } as u64,
            windows,
            above,
        })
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

// The visible top-level windows, top first, as GetTopWindow's chain gives them.
fn chain() -> Vec<Chained> {
    let mut windows = Vec::new();
    // SAFETY: a null window asks for the top of the z-order.
    let mut handle = unsafe { GetTopWindow(ptr::null_mut()) };
    let mut seen = 0;
    // SAFETY: each handle is checked with IsWindow before it is used; a destroyed one ends the chain.
    while !handle.is_null() && seen < MAX_CHAIN && unsafe { IsWindow(handle) } != 0 {
        seen += 1;
        // SAFETY: as above.
        if unsafe { IsWindowVisible(handle) } != 0 {
            windows.push(chained(handle));
        }
        // SAFETY: as above.
        handle = unsafe { GetWindow(handle, GW_HWNDNEXT) };
    }
    windows
}

fn chained(handle: *mut c_void) -> Chained {
    let frame = dwm::<RECT>(handle, DWMWA_EXTENDED_FRAME_BOUNDS).unwrap_or(RECT {
        left: 0,
        top: 0,
        right: 0,
        bottom: 0,
    });
    let mut process = 0;
    // SAFETY: the handle was a window just now; a gone one answers zeroes.
    unsafe {
        GetWindowThreadProcessId(handle, &mut process);
        Chained {
            handle: handle as u64,
            process,
            title: title(handle),
            frame: Frame {
                left: frame.left,
                top: frame.top,
                right: frame.right,
                bottom: frame.bottom,
            },
            minimized: IsIconic(handle) != 0,
            maximized: IsZoomed(handle) != 0,
            cloaked: dwm::<u32>(handle, DWMWA_CLOAKED).unwrap_or(0) != 0,
            owner: GetWindow(handle, GW_OWNER) as u64,
            style: GetWindowLongPtrW(handle, GWL_STYLE) as u32,
            ex_style: GetWindowLongPtrW(handle, GWL_EXSTYLE) as u32,
            dpi: GetDpiForWindow(handle),
            monitor: monitor_rect(MonitorFromWindow(handle, MONITOR_DEFAULTTONEAREST)),
        }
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

fn monitor_rect(monitor: HMONITOR) -> Frame {
    let mut info = MONITORINFO {
        cbSize: size_of::<MONITORINFO>() as u32,
        ..Default::default()
    };
    // SAFETY: `info` says its size.
    if unsafe { GetMonitorInfoW(monitor, &mut info) } == 0 {
        return Frame::default();
    }
    Frame {
        left: info.rcMonitor.left,
        top: info.rcMonitor.top,
        right: info.rcMonitor.right,
        bottom: info.rcMonitor.bottom,
    }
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
