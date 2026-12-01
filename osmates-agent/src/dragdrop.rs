// Drag and drop between the Mac and the guest's window (ADR-0043), through the session helper. `drop/files`: files the
// person dropped on the machine's window, dropped again in the guest at the same point of the display, so that whatever
// window is there takes them as it would from Explorer or Finder. `drag/files`: the files of a drag the person carried
// off the window, which a window of the helper's own under the pointer reads and ends there, taking nothing.
//
// In Windows, OLE brings a drag to another process's window only while a button is down, so the helper presses the
// left button on a window of its own there, and its drop source lets the button go and drops once the window under it
// takes the files. In macOS a drag begins only at a press, which the host sends: `drag/ready` answers once the helper's
// window waits for it (helper/macos/drags.rs).

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::clipboard::System;
use crate::protocol::RpcError;

pub const MAX_PATHS: usize = 1000;
// What Windows takes as a path, in UTF-16 units, and macOS in bytes.
const MAX_PATH_UNITS: usize = 32767;
const MAX_POSIX_PATH: usize = 1024;
const MAX_COORDINATE: u32 = 16384;

#[cfg(windows)]
const SYSTEM: System = System::Windows;
#[cfg(target_os = "macos")]
const SYSTEM: System = System::MacOS;
#[cfg(target_os = "linux")]
const SYSTEM: System = System::Linux;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Params {
    pub paths: Vec<String>,
    // Pixels of the display, as the host's screenshots have them.
    pub x: u32,
    pub y: u32,
}

impl Params {
    pub fn checked(self) -> Result<Self, RpcError> {
        self.checked_on(SYSTEM)
    }

    pub fn checked_on(self, system: System) -> Result<Self, RpcError> {
        if self.paths.is_empty() || self.paths.len() > MAX_PATHS {
            return Err(RpcError::invalid_params(format!(
                "a drop has 1 to {MAX_PATHS} paths, not {}",
                self.paths.len()
            )));
        }
        let (absolute, form): (fn(&str) -> bool, &str) = match system {
            System::Windows => (is_absolute, "Windows"),
            System::MacOS | System::Linux => (is_absolute_posix, "POSIX"),
        };
        if let Some(path) = self.paths.iter().find(|path| !absolute(path)) {
            return Err(RpcError::invalid_params(format!(
                "{path:?} is not an absolute {form} path"
            )));
        }
        on_display(self.x, self.y)?;
        Ok(self)
    }
}

fn on_display(x: u32, y: u32) -> Result<(), RpcError> {
    if x > MAX_COORDINATE || y > MAX_COORDINATE {
        return Err(RpcError::invalid_params(format!(
            "{x} x {y} is off any display"
        )));
    }
    Ok(())
}

// C:\ and the like, or \\server\share, with no NUL and no longer than Windows takes.
pub(crate) fn is_absolute(path: &str) -> bool {
    let bytes = path.as_bytes();
    let drive =
        bytes.len() >= 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && bytes[2] == b'\\';
    (drive || path.starts_with(r"\\"))
        && !path.contains('\0')
        && path.encode_utf16().count() <= MAX_PATH_UNITS
}

fn is_absolute_posix(path: &str) -> bool {
    path.starts_with('/') && !path.contains('\0') && path.len() <= MAX_POSIX_PATH
}

// What the window at the point did with the files.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Effect {
    None,
    Copy,
    Move,
    Link,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Dropped {
    pub effect: Effect,
}

// Where the guest's pointer is, at the display's edge the person's pointer left it by.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct TakeParams {
    pub x: u32,
    pub y: u32,
}

impl TakeParams {
    pub fn checked(self) -> Result<Self, RpcError> {
        on_display(self.x, self.y)?;
        Ok(self)
    }
}

// None when nothing dragged files there.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Taken {
    pub files: Vec<Dragged>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Dragged {
    pub path: String,
    pub folder: bool,
    // It and what a folder holds, and the bytes of its files, measured as the clipboard's are, so a walk stops past
    // the clipboard's limits.
    pub count: u64,
    pub bytes: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReadyParams {}

#[cfg(target_os = "linux")]
pub fn files(params: Params) -> Result<Dropped, RpcError> {
    params.checked()?;
    Err(RpcError::unavailable(
        "the agent drops files in Windows and macOS guests only",
    ))
}

// Nobody signed in at the screen is -32008, and so is a locked screen, which takes no drop.
#[cfg(windows)]
pub fn files(params: Params) -> Result<Dropped, RpcError> {
    let params = params.checked()?;
    crate::session::require_unlocked()?;
    let (token, _screen) = crate::session::screen(None)?;
    crate::helper::Helper::start(&token)?.drop(params)
}

#[cfg(target_os = "macos")]
pub fn files(params: Params) -> Result<Dropped, RpcError> {
    let params = params.checked()?;
    macos::call("drop", serde_json::to_value(&params)?)
}

#[cfg(target_os = "linux")]
pub fn take(params: TakeParams) -> Result<Taken, RpcError> {
    params.checked()?;
    Err(RpcError::unavailable(
        "the agent takes drags in Windows and macOS guests only",
    ))
}

#[cfg(windows)]
pub fn take(params: TakeParams) -> Result<Taken, RpcError> {
    let params = params.checked()?;
    crate::session::require_unlocked()?;
    let (token, _screen) = crate::session::screen(None)?;
    crate::helper::Helper::start(&token)?.drag(params)
}

#[cfg(target_os = "macos")]
pub fn take(params: TakeParams) -> Result<Taken, RpcError> {
    let params = params.checked()?;
    macos::call("drag", serde_json::to_value(params)?)
}

// Windows' helper makes its own input, so only macOS waits for the host's.
#[cfg(not(target_os = "macos"))]
pub fn ready(_params: ReadyParams) -> Result<Value, RpcError> {
    Err(RpcError::unavailable(
        "the session helper waits for the host's pointer in macOS guests only",
    ))
}

#[cfg(target_os = "macos")]
pub fn ready(params: ReadyParams) -> Result<Value, RpcError> {
    macos::call("ready", serde_json::to_value(params)?)
}

// The session helper of the user at the screen, whose windows on AppKit's main thread take the host's input.
#[cfg(target_os = "macos")]
mod macos {
    use std::time::Duration;

    use serde::de::DeserializeOwned;
    use serde_json::Value;

    use crate::protocol::RpcError;

    // Past the helper's own patience for a drop: the window's showing, the host's press and the drag's end.
    const EXCHANGE: Duration = Duration::from_secs(16);

    pub fn call<T: DeserializeOwned>(method: &str, params: Value) -> Result<T, RpcError> {
        let helper = crate::helper::Resident::current(EXCHANGE)?;
        let (answer, _) = helper.call(method, params, &[], EXCHANGE)?;
        serde_json::from_value(answer).map_err(|error| {
            RpcError::new(
                RpcError::INTERNAL_ERROR,
                format!("the session helper answered {method} with {error}"),
            )
        })
    }
}

#[cfg(windows)]
pub use windows::{apply, take_here};

#[cfg(windows)]
mod windows {
    use std::cell::Cell;
    use std::ffi::{OsStr, OsString, c_void};
    use std::io;
    use std::os::windows::ffi::OsStrExt;
    use std::path::Path;
    use std::ptr;
    use std::time::{Duration, Instant};

    use osmates_agent::clipboard_formats::dropfiles;
    use windows_sys::Win32::Foundation::{
        DRAGDROP_S_CANCEL, DRAGDROP_S_DROP, DRAGDROP_S_USEDEFAULTCURSORS, E_NOINTERFACE,
        ERROR_CLASS_ALREADY_EXISTS, GlobalFree, HWND, POINTL, S_OK,
    };
    use windows_sys::Win32::System::Com::{
        CoDisconnectObject, DVASPECT_CONTENT, FORMATETC, STGMEDIUM, STGMEDIUM_0, TYMED_HGLOBAL,
    };
    use windows_sys::Win32::System::DataExchange::RegisterClipboardFormatW;
    use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows_sys::Win32::System::Memory::{
        GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock,
    };
    use windows_sys::Win32::System::Ole::{
        CF_HDROP, DROPEFFECT, DROPEFFECT_COPY, DROPEFFECT_LINK, DROPEFFECT_MOVE, DROPEFFECT_NONE,
        DoDragDrop, OleInitialize, OleUninitialize, RegisterDragDrop, ReleaseStgMedium,
        RevokeDragDrop,
    };
    use windows_sys::Win32::UI::HiDpi::{
        DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext,
    };
    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        INPUT, INPUT_0, INPUT_KEYBOARD, INPUT_MOUSE, KEYBD_EVENT_FLAGS, KEYBDINPUT,
        KEYEVENTF_KEYUP, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEINPUT, SendInput,
        VIRTUAL_KEY, VK_ESCAPE,
    };
    use windows_sys::Win32::UI::Shell::{HDROP, SHCreateDataObject};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, GetSystemMetrics,
        LWA_ALPHA, MSG, MWMO_INPUTAVAILABLE, MsgWaitForMultipleObjectsEx, PM_NOREMOVE, PM_REMOVE,
        PeekMessageW, QS_ALLINPUT, QS_MOUSEBUTTON, RegisterClassW, SM_CXVIRTUALSCREEN,
        SM_CYVIRTUALSCREEN, SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN, SW_SHOWNOACTIVATE, SetCursorPos,
        SetLayeredWindowAttributes, ShowWindow, TranslateMessage, WM_LBUTTONDOWN, WNDCLASSW,
        WS_EX_LAYERED, WS_EX_NOACTIVATE, WS_EX_TOOLWINDOW, WS_EX_TOPMOST, WS_POPUP,
    };
    use windows_sys::core::{BOOL, GUID, HRESULT};

    use super::{Dragged, Dropped, Effect, Params, TakeParams, Taken};
    use crate::clipboard::windows::{hdrop_paths, measure};
    use crate::protocol::RpcError;
    use crate::service::wide;

    const IID_IUNKNOWN: GUID = GUID::from_u128(0x00000000_0000_0000_c000_000000000046);
    const IID_IDROPSOURCE: GUID = GUID::from_u128(0x00000121_0000_0000_c000_000000000046);
    const IID_IDATAOBJECT: GUID = GUID::from_u128(0x0000010e_0000_0000_c000_000000000046);
    const IID_IDROPTARGET: GUID = GUID::from_u128(0x00000122_0000_0000_c000_000000000046);
    // A window that has not taken the drag by then refuses it. OLE asks the source about every 65 ms while the
    // button is down, and not while the window there answers, so a slow answer still counts.
    const PATIENCE: Duration = Duration::from_secs(2);
    // How long the press may take to reach the helper's window.
    const PRESS_PATIENCE: Duration = Duration::from_secs(1);

    // In the session helper, on the user's desktop. Explorer copies files from another volume by default; the
    // source allows copy and link only, so a share's file is never moved off the Mac. Explorer copies the files
    // before the drop ends.
    pub fn apply(params: Params) -> Result<Dropped, RpcError> {
        if let Some(path) = params.paths.iter().find(|path| !Path::new(path).exists()) {
            return Err(RpcError::invalid_params(format!(
                "{path:?} does not exist in the guest"
            )));
        }
        let failed =
            |context: &'static str| move |error: io::Error| RpcError::system(context, &error);
        // Physical pixels, as the display's.
        // SAFETY: no memory requirements.
        unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        let _ole = Ole::initialize().map_err(failed("cannot start OLE"))?;
        let data = DataObject::new().map_err(failed("cannot make a data object"))?;
        let paths: Vec<Vec<u16>> = params
            .paths
            .iter()
            .map(|path| OsStr::new(path).encode_wide().collect())
            .collect();
        data.set(CF_HDROP, &dropfiles(&paths))
            .map_err(failed("cannot give the data object its files"))?;
        let name = wide("Preferred DropEffect");
        // SAFETY: `name` is NUL-terminated.
        let preferred = unsafe { RegisterClipboardFormatW(name.as_ptr()) };
        data.set(preferred as u16, &DROPEFFECT_COPY.to_le_bytes())
            .map_err(failed("cannot give the data object its effect"))?;
        let button = Button::press(params.x as i32, params.y as i32)
            .map_err(failed("cannot press the button at the point"))?;
        let source = DropSource {
            vtable: &DROP_SOURCE,
            started: Instant::now(),
            taken: Cell::new(false),
            button,
        };
        let mut effect: DROPEFFECT = 0;
        // SAFETY: both objects outlive the call, which is synchronous.
        let result = unsafe {
            DoDragDrop(
                data.as_ptr(),
                (&source as *const DropSource).cast_mut().cast(),
                DROPEFFECT_COPY | DROPEFFECT_LINK,
                &mut effect,
            )
        };
        match result {
            DRAGDROP_S_DROP => Ok(Dropped {
                effect: effect_of(effect),
            }),
            DRAGDROP_S_CANCEL => Ok(Dropped {
                effect: Effect::None,
            }),
            error => Err(failed("cannot drop the files")(
                io::Error::from_raw_os_error(error),
            )),
        }
    }

    fn effect_of(effect: DROPEFFECT) -> Effect {
        if effect & DROPEFFECT_MOVE != 0 {
            Effect::Move
        } else if effect & DROPEFFECT_COPY != 0 {
            Effect::Copy
        } else if effect & DROPEFFECT_LINK != 0 {
            Effect::Link
        } else {
            Effect::None
        }
    }

    struct Ole;

    impl Ole {
        fn initialize() -> io::Result<Ole> {
            // SAFETY: no memory requirements.
            let result = unsafe { OleInitialize(ptr::null()) };
            if result < 0 {
                return Err(io::Error::from_raw_os_error(result));
            }
            Ok(Ole)
        }
    }

    impl Drop for Ole {
        fn drop(&mut self) {
            // SAFETY: paired with the OleInitialize that made `self`.
            unsafe { OleUninitialize() };
        }
    }

    fn same(first: &GUID, second: &GUID) -> bool {
        first.data1 == second.data1
            && first.data2 == second.data2
            && first.data3 == second.data3
            && first.data4 == second.data4
    }

    // IDropSource (oleidl.h): the drag continues until the window at the point takes the files, then lets the
    // button go and drops.
    #[repr(C)]
    struct DropSource {
        vtable: *const DropSourceVtable,
        started: Instant,
        taken: Cell<bool>,
        button: Button,
    }

    #[repr(C)]
    struct DropSourceVtable {
        query_interface:
            unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> HRESULT,
        add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
        release: unsafe extern "system" fn(*mut c_void) -> u32,
        query_continue_drag: unsafe extern "system" fn(*mut c_void, BOOL, u32) -> HRESULT,
        give_feedback: unsafe extern "system" fn(*mut c_void, DROPEFFECT) -> HRESULT,
    }

    static DROP_SOURCE: DropSourceVtable = DropSourceVtable {
        query_interface,
        add_ref,
        release,
        query_continue_drag,
        give_feedback,
    };

    // SAFETY: OLE calls with a valid interface ID and out pointer.
    unsafe extern "system" fn query_interface(
        this: *mut c_void,
        iid: *const GUID,
        object: *mut *mut c_void,
    ) -> HRESULT {
        // SAFETY: as above.
        let iid = unsafe { &*iid };
        let known = same(iid, &IID_IUNKNOWN) || same(iid, &IID_IDROPSOURCE);
        // SAFETY: as above.
        unsafe { *object = if known { this } else { ptr::null_mut() } };
        if known { S_OK } else { E_NOINTERFACE }
    }

    // The source lives on the stack of `apply`, which outlasts every use DoDragDrop makes of it.
    unsafe extern "system" fn add_ref(_: *mut c_void) -> u32 {
        1
    }

    unsafe extern "system" fn release(_: *mut c_void) -> u32 {
        1
    }

    // SAFETY: `this` is the DropSource that `apply` passed.
    unsafe extern "system" fn query_continue_drag(
        this: *mut c_void,
        escape: BOOL,
        _: u32,
    ) -> HRESULT {
        // SAFETY: as above.
        let source = unsafe { &*this.cast::<DropSource>() };
        source.button.uncover();
        let result = if escape != 0 {
            DRAGDROP_S_CANCEL
        } else if source.taken.get() {
            DRAGDROP_S_DROP
        } else if source.started.elapsed() > PATIENCE {
            DRAGDROP_S_CANCEL
        } else {
            return S_OK;
        };
        // Up before the window there copies, which may take a while.
        source.button.release();
        result
    }

    // OLE gives feedback once the window under the pointer has said what it would do.
    // SAFETY: `this` is the DropSource that `apply` passed.
    unsafe extern "system" fn give_feedback(this: *mut c_void, effect: DROPEFFECT) -> HRESULT {
        // SAFETY: as above.
        let source = unsafe { &*this.cast::<DropSource>() };
        if effect & (DROPEFFECT_COPY | DROPEFFECT_MOVE | DROPEFFECT_LINK) != 0 {
            source.taken.set(true);
        }
        DRAGDROP_S_USEDEFAULTCURSORS
    }

    // The left button, pressed on a window of the helper's own at a point. DoDragDrop waits for a mouse message of
    // its thread before it begins, so the press stays queued for it; the window closes once the drag has begun, and
    // the window below gets the drag. The button goes up once.
    struct Button {
        window: Cell<Option<Window>>,
        released: Cell<bool>,
    }

    impl Button {
        fn press(x: i32, y: i32) -> io::Result<Button> {
            let window = Window::open(x - 8, y - 8, 16, 16)?;
            // SAFETY: no memory requirements.
            if unsafe { SetCursorPos(x, y) } == 0 {
                return Err(io::Error::last_os_error());
            }
            send(&[mouse(MOUSEEVENTF_LEFTDOWN)])?;
            let button = Button {
                window: Cell::new(Some(window)),
                released: Cell::new(false),
            };
            if !wait_for_press(PRESS_PATIENCE) {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    "another window took the press",
                ));
            }
            Ok(button)
        }

        fn uncover(&self) {
            drop(self.window.take());
        }

        fn release(&self) {
            self.uncover();
            if !self.released.replace(true) {
                // A button left down would drag whatever the person points at next.
                let _ = send(&[mouse(MOUSEEVENTF_LEFTUP)]);
            }
        }
    }

    // Until the press is this thread's, without taking it.
    fn wait_for_press(patience: Duration) -> bool {
        let deadline = Instant::now() + patience;
        loop {
            // SAFETY: the message is this thread's, and stays queued.
            let queued = unsafe {
                let mut message: MSG = std::mem::zeroed();
                PeekMessageW(
                    &mut message,
                    ptr::null_mut(),
                    WM_LBUTTONDOWN,
                    WM_LBUTTONDOWN,
                    PM_NOREMOVE,
                ) != 0
            };
            let left = deadline.saturating_duration_since(Instant::now());
            if queued || left.is_zero() {
                return queued;
            }
            // SAFETY: no handles are waited on.
            unsafe {
                MsgWaitForMultipleObjectsEx(
                    0,
                    ptr::null(),
                    left.as_millis().min(10) as u32,
                    QS_MOUSEBUTTON,
                    0,
                )
            };
        }
    }

    impl Drop for Button {
        fn drop(&mut self) {
            self.release();
        }
    }

    // The shell's own IDataObject, empty, which takes any format: the one Explorer drags.
    pub(super) struct DataObject(*mut c_void);

    // IDataObject's methods up to SetData (objidl.h).
    #[repr(C)]
    struct DataObjectVtable {
        query_interface: usize,
        add_ref: usize,
        release: unsafe extern "system" fn(*mut c_void) -> u32,
        get_data:
            unsafe extern "system" fn(*mut c_void, *const FORMATETC, *mut STGMEDIUM) -> HRESULT,
        get_data_here: usize,
        query_get_data: usize,
        get_canonical_format_etc: usize,
        set_data: unsafe extern "system" fn(
            *mut c_void,
            *const FORMATETC,
            *const STGMEDIUM,
            BOOL,
        ) -> HRESULT,
    }

    impl DataObject {
        pub(super) fn new() -> io::Result<DataObject> {
            let mut object = ptr::null_mut();
            // SAFETY: an empty object is asked for, and `object` receives it.
            let result = unsafe {
                SHCreateDataObject(
                    ptr::null(),
                    0,
                    ptr::null(),
                    ptr::null_mut(),
                    &IID_IDATAOBJECT,
                    &mut object,
                )
            };
            if result < 0 || object.is_null() {
                return Err(io::Error::from_raw_os_error(result));
            }
            Ok(DataObject(object))
        }

        pub(super) fn as_ptr(&self) -> *mut c_void {
            self.0
        }

        fn vtable(&self) -> &DataObjectVtable {
            // SAFETY: a COM object starts with its vtable, which lives as long as the object.
            unsafe { &**self.0.cast::<*const DataObjectVtable>() }
        }

        // The object takes the memory when it succeeds.
        pub(super) fn set(&self, format: u16, bytes: &[u8]) -> io::Result<()> {
            // SAFETY: a fresh allocation of `bytes.len()` bytes, which `bytes` fills.
            let memory = unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes.len().max(1)) };
            if memory.is_null() {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: `memory` is a movable allocation of at least `bytes.len()` bytes.
            unsafe {
                let target = GlobalLock(memory);
                if target.is_null() {
                    let error = io::Error::last_os_error();
                    GlobalFree(memory);
                    return Err(error);
                }
                ptr::copy_nonoverlapping(bytes.as_ptr(), target.cast(), bytes.len());
                GlobalUnlock(memory);
            }
            let format = FORMATETC {
                cfFormat: format,
                ptd: ptr::null_mut(),
                dwAspect: DVASPECT_CONTENT,
                lindex: -1,
                tymed: TYMED_HGLOBAL as u32,
            };
            let medium = STGMEDIUM {
                tymed: TYMED_HGLOBAL as u32,
                u: STGMEDIUM_0 { hGlobal: memory },
                pUnkForRelease: ptr::null_mut(),
            };
            // SAFETY: the format and the medium are valid for the call, and fRelease hands the memory over.
            let result = unsafe { (self.vtable().set_data)(self.0, &format, &medium, 1) };
            if result < 0 {
                // SAFETY: the object did not take the memory.
                unsafe { GlobalFree(memory) };
                return Err(io::Error::from_raw_os_error(result));
            }
            Ok(())
        }
    }

    impl Drop for DataObject {
        fn drop(&mut self) {
            // SAFETY: the reference SHCreateDataObject gave.
            unsafe { (self.vtable().release)(self.0) };
        }
    }

    // How long the proxy waits for OLE to bring it the drag, and for the drag to end once the button is up.
    const ENTER_PATIENCE: Duration = Duration::from_secs(1);
    const END_PATIENCE: Duration = Duration::from_secs(2);

    // In the session helper, on the user's desktop. OLE brings a drag to the window under the pointer when the pointer
    // moves: the helper's proxy reads the drag's files there and lets the button go, and the drag ends with nothing
    // dropped, since the proxy takes nothing. A drag without files goes on.
    pub fn take_here(params: TakeParams) -> Result<Taken, RpcError> {
        let failed =
            |context: &'static str| move |error: io::Error| RpcError::system(context, &error);
        // Physical pixels, as the display's.
        // SAFETY: no memory requirements.
        unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        let _ole = Ole::initialize().map_err(failed("cannot start OLE"))?;
        let proxy = Proxy::open().map_err(failed("cannot open the drag's window"))?;
        nudge(params.x as i32, params.y as i32).map_err(failed("cannot move the pointer"))?;
        if !pump(|| proxy.target.entered.get(), ENTER_PATIENCE) {
            return Ok(Taken { files: Vec::new() });
        }
        let Some(paths) = proxy.target.files.take() else {
            return Ok(Taken { files: Vec::new() });
        };
        send(&[mouse(MOUSEEVENTF_LEFTUP)]).map_err(failed("cannot let the drag go"))?;
        if !pump(|| proxy.target.ended.get(), END_PATIENCE) {
            // A drag source that goes on once the button is up still takes Escape as a cancel.
            send(&[key(VK_ESCAPE, 0), key(VK_ESCAPE, KEYEVENTF_KEYUP)])
                .map_err(failed("cannot cancel the drag"))?;
            if !pump(|| proxy.target.ended.get(), END_PATIENCE) {
                return Err(RpcError::new(
                    RpcError::INTERNAL_ERROR,
                    "the drag in the guest did not end",
                ));
            }
        }
        drop(proxy);
        let files = paths
            .iter()
            .map(|path| {
                let (folder, count, bytes) = measure(path);
                Dragged {
                    path: path.to_string_lossy().into_owned(),
                    folder,
                    count,
                    bytes,
                }
            })
            .collect();
        Ok(Taken { files })
    }

    // OLE looks for the window under the pointer again when the pointer moves.
    fn nudge(x: i32, y: i32) -> io::Result<()> {
        let aside = if x > 0 { x - 1 } else { x + 1 };
        for x in [aside, x] {
            // SAFETY: no memory requirements.
            if unsafe { SetCursorPos(x, y) } == 0 {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(())
    }

    fn mouse(flags: u32) -> INPUT {
        INPUT {
            r#type: INPUT_MOUSE,
            Anonymous: INPUT_0 {
                mi: MOUSEINPUT {
                    dwFlags: flags,
                    ..Default::default()
                },
            },
        }
    }

    fn key(key: VIRTUAL_KEY, flags: KEYBD_EVENT_FLAGS) -> INPUT {
        INPUT {
            r#type: INPUT_KEYBOARD,
            Anonymous: INPUT_0 {
                ki: KEYBDINPUT {
                    wVk: key,
                    dwFlags: flags,
                    ..Default::default()
                },
            },
        }
    }

    fn send(inputs: &[INPUT]) -> io::Result<()> {
        // SAFETY: the inputs outlive the call, which is told their size.
        let sent = unsafe {
            SendInput(
                inputs.len() as u32,
                inputs.as_ptr(),
                size_of::<INPUT>() as i32,
            )
        };
        if sent as usize != inputs.len() {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    // A window of the helper's own, at the top, that never takes the focus. It is nearly transparent: a window of
    // alpha 0 lets the pointer through to the one below.
    struct Window(HWND);

    impl Window {
        fn open(x: i32, y: i32, width: i32, height: i32) -> io::Result<Window> {
            let class = wide("OSMates Drag");
            // SAFETY: a null name is this executable.
            let instance = unsafe { GetModuleHandleW(ptr::null()) };
            let registration = WNDCLASSW {
                lpfnWndProc: Some(DefWindowProcW),
                hInstance: instance,
                lpszClassName: class.as_ptr(),
                ..Default::default()
            };
            // SAFETY: the class and its name outlive the call.
            if unsafe { RegisterClassW(&registration) } == 0 {
                let error = io::Error::last_os_error();
                if error.raw_os_error() != Some(ERROR_CLASS_ALREADY_EXISTS as i32) {
                    return Err(error);
                }
            }
            // SAFETY: the class is registered, and its name outlives the call.
            let window = unsafe {
                CreateWindowExW(
                    WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED,
                    class.as_ptr(),
                    ptr::null(),
                    WS_POPUP,
                    x,
                    y,
                    width,
                    height,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    instance,
                    ptr::null(),
                )
            };
            if window.is_null() {
                return Err(io::Error::last_os_error());
            }
            let window = Window(window);
            // SAFETY: the window is this thread's.
            unsafe {
                if SetLayeredWindowAttributes(window.0, 0, 1, LWA_ALPHA) == 0 {
                    return Err(io::Error::last_os_error());
                }
                ShowWindow(window.0, SW_SHOWNOACTIVATE);
            }
            Ok(window)
        }
    }

    impl Drop for Window {
        fn drop(&mut self) {
            // SAFETY: the window is this thread's.
            unsafe { DestroyWindow(self.0) };
        }
    }

    // OLE's calls from other processes, and the input of this thread's windows, come as this thread's messages.
    fn pump(done: impl Fn() -> bool, patience: Duration) -> bool {
        let deadline = Instant::now() + patience;
        while !done() {
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            // SAFETY: no handles are waited on, and the message is this thread's.
            unsafe {
                MsgWaitForMultipleObjectsEx(
                    0,
                    ptr::null(),
                    left.as_millis().min(10) as u32,
                    QS_ALLINPUT,
                    MWMO_INPUTAVAILABLE,
                );
                let mut message: MSG = std::mem::zeroed();
                while PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) != 0 {
                    TranslateMessage(&message);
                    DispatchMessageW(&message);
                }
            }
        }
        true
    }

    // A window over every display that takes OLE's drags.
    struct Proxy {
        window: Window,
        target: Box<ProxyTarget>,
    }

    impl Proxy {
        fn open() -> io::Result<Proxy> {
            // SAFETY: no memory requirements.
            let (x, y, width, height) = unsafe {
                (
                    GetSystemMetrics(SM_XVIRTUALSCREEN),
                    GetSystemMetrics(SM_YVIRTUALSCREEN),
                    GetSystemMetrics(SM_CXVIRTUALSCREEN),
                    GetSystemMetrics(SM_CYVIRTUALSCREEN),
                )
            };
            let proxy = Proxy {
                window: Window::open(x, y, width, height)?,
                target: Box::new(ProxyTarget {
                    vtable: &DROP_TARGET,
                    entered: Cell::new(false),
                    ended: Cell::new(false),
                    files: Cell::new(None),
                }),
            };
            // SAFETY: the window is this thread's, and the target outlives its registration, which `drop` revokes.
            let result = unsafe { RegisterDragDrop(proxy.window.0, proxy.target_pointer()) };
            if result < 0 {
                return Err(io::Error::from_raw_os_error(result));
            }
            Ok(proxy)
        }

        fn target_pointer(&self) -> *mut c_void {
            (&*self.target as *const ProxyTarget).cast_mut().cast()
        }
    }

    impl Drop for Proxy {
        fn drop(&mut self) {
            // SAFETY: the window is this thread's; disconnected, the target takes no more calls from other processes.
            unsafe {
                RevokeDragDrop(self.window.0);
                CoDisconnectObject(self.target_pointer(), 0);
            }
        }
    }

    // IDropTarget (oleidl.h): it takes nothing, and keeps the paths of CF_HDROP of the drag that enters it.
    #[repr(C)]
    struct ProxyTarget {
        vtable: *const DropTargetVtable,
        entered: Cell<bool>,
        ended: Cell<bool>,
        files: Cell<Option<Vec<OsString>>>,
    }

    #[repr(C)]
    struct DropTargetVtable {
        query_interface:
            unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> HRESULT,
        add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
        release: unsafe extern "system" fn(*mut c_void) -> u32,
        drag_enter: unsafe extern "system" fn(
            *mut c_void,
            *mut c_void,
            u32,
            POINTL,
            *mut DROPEFFECT,
        ) -> HRESULT,
        drag_over: unsafe extern "system" fn(*mut c_void, u32, POINTL, *mut DROPEFFECT) -> HRESULT,
        drag_leave: unsafe extern "system" fn(*mut c_void) -> HRESULT,
        drop: unsafe extern "system" fn(
            *mut c_void,
            *mut c_void,
            u32,
            POINTL,
            *mut DROPEFFECT,
        ) -> HRESULT,
    }

    static DROP_TARGET: DropTargetVtable = DropTargetVtable {
        query_interface: target_query_interface,
        add_ref,
        release,
        drag_enter,
        drag_over,
        drag_leave,
        drop: target_drop,
    };

    // SAFETY: OLE calls with a valid interface ID and out pointer.
    unsafe extern "system" fn target_query_interface(
        this: *mut c_void,
        iid: *const GUID,
        object: *mut *mut c_void,
    ) -> HRESULT {
        // SAFETY: as above.
        let iid = unsafe { &*iid };
        let known = same(iid, &IID_IUNKNOWN) || same(iid, &IID_IDROPTARGET);
        // SAFETY: as above.
        unsafe { *object = if known { this } else { ptr::null_mut() } };
        if known { S_OK } else { E_NOINTERFACE }
    }

    // SAFETY: `this` is the proxy's target, `data` the drag's IDataObject and `effect` valid, as OLE calls it.
    unsafe extern "system" fn drag_enter(
        this: *mut c_void,
        data: *mut c_void,
        _: u32,
        _: POINTL,
        effect: *mut DROPEFFECT,
    ) -> HRESULT {
        // SAFETY: as above.
        let target = unsafe { &*this.cast::<ProxyTarget>() };
        // SAFETY: as above.
        target.files.set(unsafe { dragged_files(data) });
        target.entered.set(true);
        // SAFETY: as above.
        unsafe { *effect = DROPEFFECT_NONE };
        S_OK
    }

    // SAFETY: `effect` is valid, as OLE calls it.
    unsafe extern "system" fn drag_over(
        _: *mut c_void,
        _: u32,
        _: POINTL,
        effect: *mut DROPEFFECT,
    ) -> HRESULT {
        // SAFETY: as above.
        unsafe { *effect = DROPEFFECT_NONE };
        S_OK
    }

    // SAFETY: `this` is the proxy's target, as OLE calls it.
    unsafe extern "system" fn drag_leave(this: *mut c_void) -> HRESULT {
        // SAFETY: as above.
        unsafe { &*this.cast::<ProxyTarget>() }.ended.set(true);
        S_OK
    }

    // SAFETY: `this` is the proxy's target and `effect` valid, as OLE calls it.
    unsafe extern "system" fn target_drop(
        this: *mut c_void,
        _: *mut c_void,
        _: u32,
        _: POINTL,
        effect: *mut DROPEFFECT,
    ) -> HRESULT {
        // SAFETY: as above.
        unsafe { &*this.cast::<ProxyTarget>() }.ended.set(true);
        // SAFETY: as above.
        unsafe { *effect = DROPEFFECT_NONE };
        S_OK
    }

    // The paths of CF_HDROP in a data object that has it.
    // SAFETY: `data` is an IDataObject.
    unsafe fn dragged_files(data: *mut c_void) -> Option<Vec<OsString>> {
        let format = FORMATETC {
            cfFormat: CF_HDROP,
            ptd: ptr::null_mut(),
            dwAspect: DVASPECT_CONTENT,
            lindex: -1,
            tymed: TYMED_HGLOBAL as u32,
        };
        // SAFETY: as above; a COM object starts with its vtable, and the medium is released once read.
        unsafe {
            let vtable = &**data.cast::<*const DataObjectVtable>();
            let mut medium: STGMEDIUM = std::mem::zeroed();
            if (vtable.get_data)(data, &format, &mut medium) < 0 {
                return None;
            }
            let paths = hdrop_paths(medium.u.hGlobal as HDROP);
            ReleaseStgMedium(&mut medium);
            (!paths.is_empty()).then_some(paths)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn params(value: serde_json::Value) -> Result<Params, RpcError> {
        params_on(System::Windows, value)
    }

    fn params_on(system: System, value: serde_json::Value) -> Result<Params, RpcError> {
        serde_json::from_value::<Params>(value)
            .map_err(RpcError::from)
            .and_then(|params| params.checked_on(system))
    }

    #[test]
    fn takes_absolute_windows_paths_on_the_display() {
        let checked = params(json!({
            "paths": [r"Z:\work\a.txt", r"C:\Users\dat\AppData\Local\Temp\OSMates Clipboard\x\b.png", r"\\host\s\c"],
            "x": 640,
            "y": 400,
        }))
        .unwrap();
        assert_eq!(checked.paths.len(), 3);
    }

    #[test]
    fn refuses_what_is_not_a_drop() {
        for value in [
            json!({ "paths": [], "x": 1, "y": 1 }),
            json!({ "paths": ["relative\\a"], "x": 1, "y": 1 }),
            json!({ "paths": ["/Users/dat/a"], "x": 1, "y": 1 }),
            json!({ "paths": ["C:\\a\u{0}b"], "x": 1, "y": 1 }),
            json!({ "paths": ["C:\\a"], "x": 20000, "y": 1 }),
            json!({ "paths": ["C:\\a"], "x": 1, "y": 1, "effect": "move" }),
            json!({ "paths": "C:\\a", "x": 1, "y": 1 }),
        ] {
            let error = params(value.clone()).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{value}");
        }
        let many = vec!["C:\\a"; MAX_PATHS + 1];
        assert!(params(json!({ "paths": many, "x": 1, "y": 1 })).is_err());
        let long = format!("C:\\{}", "a".repeat(MAX_PATH_UNITS));
        assert!(params(json!({ "paths": [long], "x": 1, "y": 1 })).is_err());
    }

    #[test]
    fn takes_a_point_on_the_display() {
        let take = |value| {
            serde_json::from_value::<TakeParams>(value)
                .map_err(RpcError::from)
                .and_then(TakeParams::checked)
        };
        assert_eq!(
            take(json!({ "x": 1599, "y": 0 })).unwrap(),
            TakeParams { x: 1599, y: 0 }
        );
        for value in [
            json!({ "x": 20000, "y": 1 }),
            json!({ "x": -1, "y": 1 }),
            json!({ "x": 1 }),
            json!({ "x": 1, "y": 1, "button": "left" }),
        ] {
            assert_eq!(
                take(value.clone()).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{value}"
            );
        }
    }

    #[test]
    fn names_the_effect_as_the_host_reads_it() {
        assert_eq!(
            serde_json::to_value(Dropped {
                effect: Effect::Copy
            })
            .unwrap(),
            json!({ "effect": "copy" })
        );
        assert!(serde_json::from_value::<Dropped>(json!({ "effect": "delete" })).is_err());
    }

    // A window of the test's own takes the drop as Explorer would. Windows sends a drop only to the desktop the person
    // sees, so the test runs as the user there (CONTRIBUTING).
    #[cfg(windows)]
    #[test]
    #[ignore = "needs the user's desktop: run it as the user with --ignored"]
    fn drops_files_on_the_window_at_the_point() {
        let file = std::env::temp_dir().join("osmates-drop-test.txt");
        std::fs::write(&file, b"dropped").unwrap();
        let path = file.to_string_lossy().into_owned();
        let target = target::Window::open(200, 200, 400, 300);
        let dropped = windows::apply(Params {
            paths: vec![path.clone()],
            x: 400,
            y: 350,
        })
        .unwrap();
        assert_eq!(dropped.effect, Effect::Copy);
        assert_eq!(target.dropped(), vec![path]);
        drop(target);
        std::fs::remove_file(file).unwrap();
    }

    // Explorer, a program of its own, takes the drop on its folder's view as from a person's drag, and has copied the
    // file once the drop ends. Windows sends a drop only to the desktop the person sees, so the test runs as the user
    // there (CONTRIBUTING).
    #[cfg(windows)]
    #[test]
    #[ignore = "needs the user's desktop: run it as the user with --ignored"]
    fn drops_files_in_an_explorer_window() {
        let folder = std::env::temp_dir().join(format!("osmates-drop-{}", std::process::id()));
        std::fs::create_dir(&folder).unwrap();
        let file = std::env::temp_dir().join("osmates-drop-explorer.txt");
        std::fs::write(&file, b"dropped").unwrap();
        let explorer = explorer::Window::open(&folder);
        let (x, y) = explorer.view_center();
        let dropped = windows::apply(Params {
            paths: vec![file.to_string_lossy().into_owned()],
            x,
            y,
        })
        .unwrap();
        assert_eq!(dropped.effect, Effect::Copy);
        assert_eq!(
            std::fs::read(folder.join("osmates-drop-explorer.txt")).unwrap(),
            b"dropped"
        );
        assert!(button_goes_up(), "the button is up again");
        drop(explorer);
        std::fs::remove_dir_all(folder).unwrap();
        std::fs::remove_file(file).unwrap();
    }

    // Another program's window that takes no files refuses the drag, which ends with nothing dropped.
    #[cfg(windows)]
    #[test]
    #[ignore = "needs the user's desktop: run it as the user with --ignored"]
    fn drops_nothing_on_a_window_that_takes_no_files() {
        let file = std::env::temp_dir().join("osmates-refused-test.txt");
        std::fs::write(&file, b"refused").unwrap();
        let window = plain::Window::open(200, 200, 400, 300);
        let started = std::time::Instant::now();
        let dropped = windows::apply(Params {
            paths: vec![file.to_string_lossy().into_owned()],
            x: 400,
            y: 350,
        })
        .unwrap();
        assert_eq!(dropped.effect, Effect::None);
        assert!(started.elapsed() < std::time::Duration::from_secs(5));
        assert!(button_goes_up(), "the button is up again");
        drop(window);
        std::fs::remove_file(file).unwrap();
    }

    // The system sees the helper's release a moment after it is sent.
    #[cfg(windows)]
    fn button_goes_up() -> bool {
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{GetAsyncKeyState, VK_LBUTTON};
        let started = std::time::Instant::now();
        // SAFETY: no memory requirements.
        while unsafe { GetAsyncKeyState(i32::from(VK_LBUTTON)) } < 0 {
            if started.elapsed() > std::time::Duration::from_secs(1) {
                return false;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        true
    }

    // A drag of the test's own, begun with the button down on a window of its own as the person's would be: the proxy
    // takes its files at the pointer and ends it there, with nothing dropped. Windows takes a drag only on the desktop
    // the person sees, so the test runs as the user there (CONTRIBUTING).
    #[cfg(windows)]
    #[test]
    #[ignore = "needs the user's desktop: run it as the user with --ignored"]
    fn takes_the_files_of_a_drag_at_the_pointer() {
        let file = std::env::temp_dir().join("osmates-drag-test.txt");
        std::fs::write(&file, b"dragged").unwrap();
        let path = file.to_string_lossy().into_owned();
        let dragging = source::drag(path.clone(), 300, 300);
        let taken = windows::take_here(TakeParams { x: 300, y: 300 }).unwrap();
        assert_eq!(
            taken.files,
            vec![Dragged {
                path,
                folder: false,
                count: 1,
                bytes: 7
            }]
        );
        assert_eq!(dragging.join().unwrap(), 0, "the drag's effect");
        std::fs::remove_file(file).unwrap();
    }

    // On a thread of its own: a window under the point, the left button pressed on it, then OLE's drag of a file,
    // which drops when the button goes up and gives up after 10 seconds. Returns the drag's effect.
    #[cfg(windows)]
    mod source {
        use std::ffi::{OsStr, c_void};
        use std::os::windows::ffi::OsStrExt;
        use std::ptr;
        use std::sync::mpsc;
        use std::thread::{self, JoinHandle};
        use std::time::{Duration, Instant};

        use osmates_agent::clipboard_formats::dropfiles;
        use windows_sys::Win32::Foundation::{
            DRAGDROP_S_CANCEL, DRAGDROP_S_DROP, DRAGDROP_S_USEDEFAULTCURSORS, S_OK,
        };
        use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
        use windows_sys::Win32::System::Ole::{
            CF_HDROP, DROPEFFECT, DROPEFFECT_COPY, DoDragDrop, OleInitialize,
        };
        use windows_sys::Win32::System::SystemServices::MK_LBUTTON;
        use windows_sys::Win32::UI::HiDpi::{
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext,
        };
        use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
            GetKeyState, INPUT, INPUT_0, INPUT_MOUSE, MOUSEEVENTF_LEFTDOWN, MOUSEINPUT, SendInput,
            VK_LBUTTON,
        };
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, MSG, PM_REMOVE,
            PeekMessageW, RegisterClassW, SetCursorPos, WNDCLASSW, WS_EX_TOPMOST, WS_POPUP,
            WS_VISIBLE,
        };
        use windows_sys::core::{BOOL, GUID, HRESULT};

        use super::super::windows::DataObject;
        use crate::service::wide;

        #[repr(C)]
        struct Source {
            vtable: *const SourceVtable,
            started: Instant,
        }

        #[repr(C)]
        struct SourceVtable {
            query_interface:
                unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> HRESULT,
            add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
            release: unsafe extern "system" fn(*mut c_void) -> u32,
            query_continue_drag: unsafe extern "system" fn(*mut c_void, BOOL, u32) -> HRESULT,
            give_feedback: unsafe extern "system" fn(*mut c_void, DROPEFFECT) -> HRESULT,
        }

        static VTABLE: SourceVtable = SourceVtable {
            query_interface,
            add_ref,
            release,
            query_continue_drag,
            give_feedback,
        };

        unsafe extern "system" fn query_interface(
            this: *mut c_void,
            _: *const GUID,
            object: *mut *mut c_void,
        ) -> HRESULT {
            // SAFETY: OLE passes a valid out pointer, and asks only for IUnknown and IDropSource.
            unsafe { *object = this };
            S_OK
        }

        unsafe extern "system" fn add_ref(_: *mut c_void) -> u32 {
            1
        }

        unsafe extern "system" fn release(_: *mut c_void) -> u32 {
            1
        }

        unsafe extern "system" fn query_continue_drag(
            this: *mut c_void,
            escape: BOOL,
            keys: u32,
        ) -> HRESULT {
            // SAFETY: `this` is the Source that `drag` passed.
            let source = unsafe { &*this.cast::<Source>() };
            if escape != 0 || source.started.elapsed() > Duration::from_secs(10) {
                DRAGDROP_S_CANCEL
            } else if keys & MK_LBUTTON == 0 {
                DRAGDROP_S_DROP
            } else {
                S_OK
            }
        }

        unsafe extern "system" fn give_feedback(_: *mut c_void, _: DROPEFFECT) -> HRESULT {
            DRAGDROP_S_USEDEFAULTCURSORS
        }

        pub fn drag(path: String, x: i32, y: i32) -> JoinHandle<DROPEFFECT> {
            let (started, dragging) = mpsc::channel();
            let thread = thread::spawn(move || {
                let class = wide("OSMatesDragTest");
                // SAFETY: the class, the window and the drag are this thread's, and outlive their uses.
                unsafe {
                    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
                    OleInitialize(ptr::null());
                    let instance = GetModuleHandleW(ptr::null());
                    RegisterClassW(&WNDCLASSW {
                        lpfnWndProc: Some(DefWindowProcW),
                        hInstance: instance,
                        lpszClassName: class.as_ptr(),
                        ..std::mem::zeroed()
                    });
                    let window = CreateWindowExW(
                        WS_EX_TOPMOST,
                        class.as_ptr(),
                        class.as_ptr(),
                        WS_POPUP | WS_VISIBLE,
                        x - 50,
                        y - 50,
                        100,
                        100,
                        ptr::null_mut(),
                        ptr::null_mut(),
                        instance,
                        ptr::null(),
                    );
                    assert!(!window.is_null());
                    let data = DataObject::new().unwrap();
                    let wide: Vec<u16> = OsStr::new(&path).encode_wide().collect();
                    data.set(CF_HDROP, &dropfiles(&[wide])).unwrap();
                    SetCursorPos(x, y);
                    let press = INPUT {
                        r#type: INPUT_MOUSE,
                        Anonymous: INPUT_0 {
                            mi: MOUSEINPUT {
                                dwFlags: MOUSEEVENTF_LEFTDOWN,
                                ..Default::default()
                            },
                        },
                    };
                    assert_eq!(SendInput(1, &press, size_of::<INPUT>() as i32), 1);
                    // OLE reads the button from this thread's input state, as a drag that a press began has it.
                    let pressed = Instant::now();
                    while GetKeyState(i32::from(VK_LBUTTON)) >= 0 {
                        assert!(
                            pressed.elapsed() < Duration::from_secs(2),
                            "the press never came"
                        );
                        let mut message: MSG = std::mem::zeroed();
                        while PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) != 0 {
                            DispatchMessageW(&message);
                        }
                        thread::sleep(Duration::from_millis(5));
                    }
                    let source = Source {
                        vtable: &VTABLE,
                        started: Instant::now(),
                    };
                    started.send(()).unwrap();
                    let mut effect: DROPEFFECT = 0;
                    DoDragDrop(
                        data.as_ptr(),
                        (&source as *const Source).cast_mut().cast(),
                        DROPEFFECT_COPY,
                        &mut effect,
                    );
                    DestroyWindow(window);
                    effect
                }
            });
            dragging.recv().unwrap();
            thread::sleep(Duration::from_millis(300));
            thread
        }
    }

    // An OLE drop target on a topmost window, which takes copies and keeps the paths of CF_HDROP.
    #[cfg(windows)]
    mod target {
        use std::cell::RefCell;
        use std::ffi::c_void;
        use std::ptr;

        use windows_sys::Win32::Foundation::{E_NOINTERFACE, HWND, POINTL, S_OK};
        use windows_sys::Win32::System::Com::{
            DVASPECT_CONTENT, FORMATETC, STGMEDIUM, TYMED_HGLOBAL,
        };
        use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
        use windows_sys::Win32::System::Ole::{
            CF_HDROP, DROPEFFECT, DROPEFFECT_COPY, OleInitialize, RegisterDragDrop,
            ReleaseStgMedium, RevokeDragDrop,
        };
        use windows_sys::Win32::UI::HiDpi::{
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext,
        };
        use windows_sys::Win32::UI::Shell::{DragQueryFileW, HDROP};
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            CreateWindowExW, DefWindowProcW, DestroyWindow, RegisterClassW, WNDCLASSW,
            WS_EX_TOPMOST, WS_POPUP, WS_VISIBLE,
        };
        use windows_sys::core::{GUID, HRESULT};

        use crate::service::wide;

        #[repr(C)]
        struct Target {
            vtable: *const TargetVtable,
            dropped: RefCell<Vec<String>>,
        }

        #[repr(C)]
        struct TargetVtable {
            query_interface:
                unsafe extern "system" fn(*mut c_void, *const GUID, *mut *mut c_void) -> HRESULT,
            add_ref: unsafe extern "system" fn(*mut c_void) -> u32,
            release: unsafe extern "system" fn(*mut c_void) -> u32,
            drag_enter: unsafe extern "system" fn(
                *mut c_void,
                *mut c_void,
                u32,
                POINTL,
                *mut DROPEFFECT,
            ) -> HRESULT,
            drag_over:
                unsafe extern "system" fn(*mut c_void, u32, POINTL, *mut DROPEFFECT) -> HRESULT,
            drag_leave: unsafe extern "system" fn(*mut c_void) -> HRESULT,
            drop: unsafe extern "system" fn(
                *mut c_void,
                *mut c_void,
                u32,
                POINTL,
                *mut DROPEFFECT,
            ) -> HRESULT,
        }

        static VTABLE: TargetVtable = TargetVtable {
            query_interface,
            add_ref,
            release,
            drag_enter,
            drag_over,
            drag_leave,
            drop,
        };

        unsafe extern "system" fn query_interface(
            this: *mut c_void,
            iid: *const GUID,
            object: *mut *mut c_void,
        ) -> HRESULT {
            // SAFETY: OLE passes a valid IID and out pointer; IUnknown and IDropTarget end in ...C000-000000000046.
            let iid = unsafe { &*iid };
            let known = (iid.data1 == 0 || iid.data1 == 0x122)
                && iid.data4 == [0xc0, 0, 0, 0, 0, 0, 0, 0x46];
            // SAFETY: as above.
            unsafe { *object = if known { this } else { ptr::null_mut() } };
            if known { S_OK } else { E_NOINTERFACE }
        }

        unsafe extern "system" fn add_ref(_: *mut c_void) -> u32 {
            1
        }

        unsafe extern "system" fn release(_: *mut c_void) -> u32 {
            1
        }

        unsafe extern "system" fn drag_enter(
            _: *mut c_void,
            _: *mut c_void,
            _: u32,
            _: POINTL,
            effect: *mut DROPEFFECT,
        ) -> HRESULT {
            // SAFETY: OLE passes a valid effect.
            unsafe { *effect &= DROPEFFECT_COPY };
            S_OK
        }

        unsafe extern "system" fn drag_over(
            _: *mut c_void,
            _: u32,
            _: POINTL,
            effect: *mut DROPEFFECT,
        ) -> HRESULT {
            // SAFETY: as above.
            unsafe { *effect &= DROPEFFECT_COPY };
            S_OK
        }

        unsafe extern "system" fn drag_leave(_: *mut c_void) -> HRESULT {
            S_OK
        }

        unsafe extern "system" fn drop(
            this: *mut c_void,
            data: *mut c_void,
            _: u32,
            _: POINTL,
            effect: *mut DROPEFFECT,
        ) -> HRESULT {
            type GetData =
                unsafe extern "system" fn(*mut c_void, *const FORMATETC, *mut STGMEDIUM) -> HRESULT;
            let format = FORMATETC {
                cfFormat: CF_HDROP,
                ptd: ptr::null_mut(),
                dwAspect: DVASPECT_CONTENT,
                lindex: -1,
                tymed: TYMED_HGLOBAL as u32,
            };
            // SAFETY: `data` is the IDataObject OLE drops, whose fourth method is GetData; `this` is a Target.
            unsafe {
                let vtable = *data.cast::<*const usize>();
                let get_data: GetData = std::mem::transmute(*vtable.add(3));
                let mut medium: STGMEDIUM = std::mem::zeroed();
                if get_data(data, &format, &mut medium) < 0 {
                    return S_OK;
                }
                let files = medium.u.hGlobal as HDROP;
                let count = DragQueryFileW(files, u32::MAX, ptr::null_mut(), 0);
                let target = &*this.cast::<Target>();
                for index in 0..count {
                    let mut name =
                        vec![0u16; DragQueryFileW(files, index, ptr::null_mut(), 0) as usize + 1];
                    let length = DragQueryFileW(files, index, name.as_mut_ptr(), name.len() as u32);
                    target
                        .dropped
                        .borrow_mut()
                        .push(String::from_utf16_lossy(&name[..length as usize]));
                }
                ReleaseStgMedium(&mut medium);
                *effect = DROPEFFECT_COPY;
            }
            S_OK
        }

        pub struct Window {
            window: HWND,
            target: Box<Target>,
        }

        impl Window {
            pub fn open(x: i32, y: i32, width: i32, height: i32) -> Window {
                let class = wide("OSMatesDropTest");
                // SAFETY: the class and the window are this thread's, and the target outlives its registration.
                unsafe {
                    SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
                    OleInitialize(ptr::null());
                    let instance = GetModuleHandleW(ptr::null());
                    RegisterClassW(&WNDCLASSW {
                        lpfnWndProc: Some(DefWindowProcW),
                        hInstance: instance,
                        lpszClassName: class.as_ptr(),
                        ..std::mem::zeroed()
                    });
                    let window = CreateWindowExW(
                        WS_EX_TOPMOST,
                        class.as_ptr(),
                        class.as_ptr(),
                        WS_POPUP | WS_VISIBLE,
                        x,
                        y,
                        width,
                        height,
                        ptr::null_mut(),
                        ptr::null_mut(),
                        instance,
                        ptr::null(),
                    );
                    assert!(!window.is_null());
                    let target = Box::new(Target {
                        vtable: &VTABLE,
                        dropped: RefCell::new(Vec::new()),
                    });
                    assert_eq!(
                        RegisterDragDrop(window, (&*target as *const Target).cast_mut().cast()),
                        S_OK
                    );
                    Window { window, target }
                }
            }

            pub fn dropped(&self) -> Vec<String> {
                self.target.dropped.borrow().clone()
            }
        }

        impl Drop for Window {
            fn drop(&mut self) {
                // SAFETY: the window is this thread's.
                unsafe {
                    RevokeDragDrop(self.window);
                    DestroyWindow(self.window);
                }
            }
        }
    }

    // A topmost window that takes no drop, on a thread of its own as another program's would be.
    #[cfg(windows)]
    mod plain {
        use std::ptr;
        use std::sync::Arc;
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::mpsc;
        use std::thread::{self, JoinHandle};
        use std::time::Duration;

        use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
        use windows_sys::Win32::UI::HiDpi::{
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext,
        };
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            CreateWindowExW, DefWindowProcW, DestroyWindow, DispatchMessageW, MSG, PM_REMOVE,
            PeekMessageW, RegisterClassW, WNDCLASSW, WS_EX_TOPMOST, WS_POPUP, WS_VISIBLE,
        };

        use crate::service::wide;

        pub struct Window {
            stop: Arc<AtomicBool>,
            thread: Option<JoinHandle<()>>,
        }

        impl Window {
            pub fn open(x: i32, y: i32, width: i32, height: i32) -> Window {
                let stop = Arc::new(AtomicBool::new(false));
                let (opened, wait) = mpsc::channel();
                let stopped = stop.clone();
                let thread = thread::spawn(move || {
                    let class = wide("OSMatesPlainTest");
                    // SAFETY: the class and the window are this thread's, and outlive their uses.
                    unsafe {
                        SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
                        let instance = GetModuleHandleW(ptr::null());
                        RegisterClassW(&WNDCLASSW {
                            lpfnWndProc: Some(DefWindowProcW),
                            hInstance: instance,
                            lpszClassName: class.as_ptr(),
                            ..std::mem::zeroed()
                        });
                        let window = CreateWindowExW(
                            WS_EX_TOPMOST,
                            class.as_ptr(),
                            class.as_ptr(),
                            WS_POPUP | WS_VISIBLE,
                            x,
                            y,
                            width,
                            height,
                            ptr::null_mut(),
                            ptr::null_mut(),
                            instance,
                            ptr::null(),
                        );
                        assert!(!window.is_null());
                        opened.send(()).unwrap();
                        while !stopped.load(Ordering::Relaxed) {
                            let mut message: MSG = std::mem::zeroed();
                            while PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) != 0
                            {
                                DispatchMessageW(&message);
                            }
                            thread::sleep(Duration::from_millis(5));
                        }
                        DestroyWindow(window);
                    }
                });
                wait.recv().unwrap();
                Window {
                    stop,
                    thread: Some(thread),
                }
            }
        }

        impl Drop for Window {
            fn drop(&mut self) {
                self.stop.store(true, Ordering::Relaxed);
                if let Some(thread) = self.thread.take() {
                    thread.join().unwrap();
                }
            }
        }
    }

    // Explorer's window of a folder, which the shell's process opens, in front.
    #[cfg(windows)]
    mod explorer {
        use std::ffi::OsString;
        use std::os::windows::ffi::OsStringExt;
        use std::path::Path;
        use std::process::Command;
        use std::ptr;
        use std::thread;
        use std::time::{Duration, Instant};

        use windows_sys::Win32::Foundation::{HWND, LPARAM, POINT, RECT};
        use windows_sys::Win32::UI::HiDpi::{
            DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext,
        };
        use windows_sys::Win32::UI::WindowsAndMessaging::{
            EnumChildWindows, EnumWindows, GA_ROOT, GetAncestor, GetClassNameW, GetWindowRect,
            GetWindowTextW, HWND_TOPMOST, IsWindow, IsWindowVisible, PostMessageW, SWP_NOACTIVATE,
            SWP_NOMOVE, SWP_NOSIZE, SetWindowPos, WM_CLOSE, WindowFromPoint,
        };
        use windows_sys::core::BOOL;

        pub struct Window {
            window: HWND,
            view: HWND,
        }

        struct Search {
            class: &'static str,
            title: String,
            found: HWND,
        }

        fn text(window: HWND, class: bool) -> String {
            let mut buffer = [0u16; 256];
            // SAFETY: the buffer outlives the call, which is told its length.
            let length = unsafe {
                if class {
                    GetClassNameW(window, buffer.as_mut_ptr(), 256)
                } else {
                    GetWindowTextW(window, buffer.as_mut_ptr(), 256)
                }
            };
            OsString::from_wide(&buffer[..length.max(0) as usize])
                .to_string_lossy()
                .into_owned()
        }

        // SAFETY: `search` is the Search that `find` passed.
        unsafe extern "system" fn visit(window: HWND, search: LPARAM) -> BOOL {
            // SAFETY: as above.
            let search = unsafe { &mut *(search as *mut Search) };
            // SAFETY: no memory requirements.
            let visible = unsafe { IsWindowVisible(window) } != 0;
            if visible
                && text(window, true) == search.class
                && text(window, false).starts_with(&search.title)
            {
                search.found = window;
                return 0;
            }
            1
        }

        // A visible window of the class whose title begins with `title`, among the top ones or the children of
        // `parent`.
        fn find(parent: Option<HWND>, class: &'static str, title: &str) -> Option<HWND> {
            let mut search = Search {
                class,
                title: title.to_owned(),
                found: ptr::null_mut(),
            };
            let search_pointer = &mut search as *mut Search as LPARAM;
            // SAFETY: `search` outlives the enumeration, which calls `visit` with it.
            unsafe {
                match parent {
                    Some(parent) => EnumChildWindows(parent, Some(visit), search_pointer),
                    None => EnumWindows(Some(visit), search_pointer),
                };
            }
            (!search.found.is_null()).then_some(search.found)
        }

        // The middle of a window, in physical pixels.
        fn center(window: HWND) -> (i32, i32) {
            let mut rect = RECT::default();
            // SAFETY: `rect` outlives the call.
            unsafe { GetWindowRect(window, &mut rect) };
            ((rect.left + rect.right) / 2, (rect.top + rect.bottom) / 2)
        }

        impl Window {
            // Once its folder's view shows in front: a window a background process opens may open behind the
            // person's, so it is put at the top.
            pub fn open(folder: &Path) -> Window {
                // SAFETY: no memory requirements.
                unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
                // It hands the folder to the shell's process and ends.
                let _ = Command::new("explorer.exe").arg(folder).status().unwrap();
                let name = folder.file_name().unwrap().to_string_lossy().into_owned();
                let opened = Instant::now();
                loop {
                    if let Some(window) = find(None, "CabinetWClass", &name)
                        && let Some(view) = find(Some(window), "SHELLDLL_DefView", "")
                    {
                        let (x, y) = center(view);
                        // SAFETY: no memory requirements.
                        let front =
                            unsafe { GetAncestor(WindowFromPoint(POINT { x, y }), GA_ROOT) };
                        if front == window {
                            return Window { window, view };
                        }
                        // SAFETY: no memory requirements.
                        unsafe {
                            SetWindowPos(
                                window,
                                HWND_TOPMOST,
                                0,
                                0,
                                0,
                                0,
                                SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE,
                            )
                        };
                    }
                    assert!(
                        opened.elapsed() < Duration::from_secs(20),
                        "Explorer did not show {name} in front"
                    );
                    thread::sleep(Duration::from_millis(100));
                }
            }

            pub fn view_center(&self) -> (u32, u32) {
                let (x, y) = center(self.view);
                (x as u32, y as u32)
            }
        }

        impl Drop for Window {
            fn drop(&mut self) {
                // SAFETY: no memory requirements.
                unsafe { PostMessageW(self.window, WM_CLOSE, 0, 0) };
                let closing = Instant::now();
                // SAFETY: no memory requirements.
                while unsafe { IsWindow(self.window) } != 0
                    && closing.elapsed() < Duration::from_secs(5)
                {
                    thread::sleep(Duration::from_millis(50));
                }
            }
        }
    }

    // macOS takes the user's own paths, as Finder gives them, whatever their names.
    #[test]
    fn takes_absolute_macos_paths_on_the_display() {
        let checked = params_on(
            System::MacOS,
            json!({
                "paths": ["/Users/dat/Desktop/Báo cáo.pdf", "/var/folders/x/T/OSMates Clipboard/1a/C:a", "/Volumes/osmates/work"],
                "x": 2879,
                "y": 0,
            }),
        )
        .unwrap();
        assert_eq!(checked.paths.len(), 3);
        for value in [
            json!({ "paths": [r"C:\a"], "x": 1, "y": 1 }),
            json!({ "paths": ["Desktop/a"], "x": 1, "y": 1 }),
            json!({ "paths": ["/a\u{0}b"], "x": 1, "y": 1 }),
            json!({ "paths": [format!("/{}", "a".repeat(MAX_POSIX_PATH))], "x": 1, "y": 1 }),
        ] {
            let error = params_on(System::MacOS, value.clone()).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{value}");
        }
    }

    #[test]
    fn ready_takes_nothing() {
        assert!(serde_json::from_value::<ReadyParams>(json!({})).is_ok());
        assert!(serde_json::from_value::<ReadyParams>(json!({ "x": 1 })).is_err());
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn takes_drags_only_in_windows_and_macos() {
        let error = take(TakeParams { x: 1, y: 1 }).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn drops_only_in_windows_and_macos() {
        let error = files(Params {
            paths: vec!["/a".into()],
            x: 1,
            y: 1,
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn only_macos_waits_for_the_hosts_pointer() {
        assert_eq!(
            ready(ReadyParams {}).unwrap_err().code,
            RpcError::UNAVAILABLE
        );
    }

    // A path macOS does not take is refused before the session helper is asked.
    #[cfg(target_os = "macos")]
    #[test]
    fn macos_refuses_a_windows_path_before_its_helper() {
        let error = files(Params {
            paths: vec![r"C:\a".into()],
            x: 1,
            y: 1,
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
    }
}
