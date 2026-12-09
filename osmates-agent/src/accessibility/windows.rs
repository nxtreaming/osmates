// UI Automation through the `windows` crate, on a thread of its own in the COM multithreaded apartment that owns no
// window, as Microsoft asks of a client that may reach its own UI; the windows and processes through windows-sys.

use std::collections::HashMap;
use std::ffi::c_void;
use std::marker::PhantomData;
use std::ptr;
use std::time::{Duration, Instant};

use osmates_agent::tree::walk::{
    Bounds, Check, Fault, Pattern, Props, Rect, Refusal, Root, Source, decode_units,
};
use windows::Win32::Foundation::{E_ACCESSDENIED, ERROR_TIMEOUT, HWND, RECT, S_OK};
use windows::Win32::System::Com::{
    CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx, CoUninitialize,
};
use windows::Win32::System::Variant::{VARIANT, VT_BOOL, VT_BSTR, VT_I4, VT_R8};
use windows::Win32::UI::Accessibility::{
    AutomationElementMode_Full, CUIAutomation8, IUIAutomation2, IUIAutomationCacheRequest,
    IUIAutomationElement, IUIAutomationExpandCollapsePattern, IUIAutomationInvokePattern,
    IUIAutomationRangeValuePattern, IUIAutomationScrollItemPattern,
    IUIAutomationSelectionItemPattern, IUIAutomationTextPattern, IUIAutomationTogglePattern,
    IUIAutomationTreeWalker, IUIAutomationValuePattern, TreeScope_Element,
    UIA_E_ELEMENTNOTAVAILABLE, UIA_E_ELEMENTNOTENABLED, UIA_E_NOTSUPPORTED, UIA_E_TIMEOUT,
    UIA_ExpandCollapseExpandCollapseStatePropertyId, UIA_ExpandCollapsePatternId,
    UIA_InvokePatternId, UIA_IsDialogPropertyId, UIA_IsExpandCollapsePatternAvailablePropertyId,
    UIA_IsInvokePatternAvailablePropertyId, UIA_IsRangeValuePatternAvailablePropertyId,
    UIA_IsScrollItemPatternAvailablePropertyId, UIA_IsSelectionItemPatternAvailablePropertyId,
    UIA_IsTextPatternAvailablePropertyId, UIA_IsTogglePatternAvailablePropertyId,
    UIA_IsValuePatternAvailablePropertyId, UIA_IsWindowPatternAvailablePropertyId, UIA_PROPERTY_ID,
    UIA_RangeValueIsReadOnlyPropertyId, UIA_RangeValueMaximumPropertyId,
    UIA_RangeValueMinimumPropertyId, UIA_RangeValuePatternId, UIA_RangeValueValuePropertyId,
    UIA_ScrollItemPatternId, UIA_SelectionItemIsSelectedPropertyId, UIA_SelectionItemPatternId,
    UIA_TextPatternId, UIA_TogglePatternId, UIA_ToggleToggleStatePropertyId,
    UIA_ValueIsReadOnlyPropertyId, UIA_ValuePatternId, UIA_ValueValuePropertyId,
    UIA_WindowWindowInteractionStatePropertyId,
};
use windows::Win32::UI::Accessibility::{
    UIA_AutomationIdPropertyId, UIA_BoundingRectanglePropertyId, UIA_ControlTypePropertyId,
    UIA_HasKeyboardFocusPropertyId, UIA_IsEnabledPropertyId, UIA_IsKeyboardFocusablePropertyId,
    UIA_IsOffscreenPropertyId, UIA_IsPasswordPropertyId, UIA_LocalizedControlTypePropertyId,
    UIA_NamePropertyId, UIA_NativeWindowHandlePropertyId, UIA_ProcessIdPropertyId,
};
use windows::core::{BSTR, HRESULT, Interface};
use windows_sys::Win32::Foundation::{CloseHandle, HANDLE, LPARAM, POINT};
use windows_sys::Win32::Graphics::Dwm::{
    DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS, DwmGetWindowAttribute,
};
use windows_sys::Win32::Graphics::Gdi::{
    GetMonitorInfoW, MONITOR_DEFAULTTOPRIMARY, MONITORINFO, MonitorFromPoint,
};
use windows_sys::Win32::Security::{
    GetSidSubAuthority, GetSidSubAuthorityCount, GetTokenInformation, TOKEN_MANDATORY_LABEL,
    TOKEN_QUERY, TokenIntegrityLevel,
};
use windows_sys::Win32::System::Threading::{
    GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows_sys::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetThreadDpiAwarenessContext,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    EnumChildWindows, GW_HWNDNEXT, GetForegroundWindow, GetTopWindow, GetWindow,
    GetWindowTextLengthW, GetWindowTextW, GetWindowThreadProcessId, IsIconic, IsWindow,
    IsWindowVisible, SMTO_ABORTIFHUNG, SMTO_BLOCK, SendMessageTimeoutW, WM_NULL,
};

use super::uia::{self, Call, Desktop, Detail, Focus, Patterns, RangeProps, Raw, Window};
use super::{Action, Scope};

const MAX_WINDOWS: usize = 4096;
// A thread that has not read its messages for 5 seconds fails at once with SMTO_ABORTIFHUNG; a busy one, within this.
const PROBE_MS: u32 = 250;
const CONNECTION_MS: u64 = 2000;
const TRANSACTION_MS: u64 = 3000;
// When UI Automation's ConnectionTimeout ends a call on a hung window it answers HRESULT_FROM_WIN32(ERROR_TIMEOUT).
const WIN32_TIMEOUT: u32 = HRESULT::from_win32(ERROR_TIMEOUT.0).0 as u32;
const ACCESS_DENIED: u32 = E_ACCESSDENIED.0 as u32;
const MAX_PARENTS: usize = 64;
// The focused element's lookup and each call for UIA's roots take at most this, as a window that has just stopped
// reading its messages still answers WM_NULL within its 5 seconds' grace.
const FOCUS_MS: u64 = 1000;
const ROOTS_MS: u64 = 1000;

const PROPERTIES: [UIA_PROPERTY_ID; 31] = [
    UIA_ControlTypePropertyId,
    UIA_LocalizedControlTypePropertyId,
    UIA_NamePropertyId,
    UIA_AutomationIdPropertyId,
    UIA_BoundingRectanglePropertyId,
    UIA_IsEnabledPropertyId,
    UIA_IsOffscreenPropertyId,
    UIA_HasKeyboardFocusPropertyId,
    UIA_IsKeyboardFocusablePropertyId,
    UIA_IsPasswordPropertyId,
    UIA_ProcessIdPropertyId,
    UIA_NativeWindowHandlePropertyId,
    UIA_IsDialogPropertyId,
    UIA_WindowWindowInteractionStatePropertyId,
    UIA_IsInvokePatternAvailablePropertyId,
    UIA_IsTogglePatternAvailablePropertyId,
    UIA_IsExpandCollapsePatternAvailablePropertyId,
    UIA_IsSelectionItemPatternAvailablePropertyId,
    UIA_IsValuePatternAvailablePropertyId,
    UIA_IsRangeValuePatternAvailablePropertyId,
    UIA_IsScrollItemPatternAvailablePropertyId,
    UIA_IsTextPatternAvailablePropertyId,
    UIA_IsWindowPatternAvailablePropertyId,
    UIA_ToggleToggleStatePropertyId,
    UIA_ExpandCollapseExpandCollapseStatePropertyId,
    UIA_SelectionItemIsSelectedPropertyId,
    UIA_ValueIsReadOnlyPropertyId,
    UIA_RangeValueValuePropertyId,
    UIA_RangeValueMinimumPropertyId,
    UIA_RangeValueMaximumPropertyId,
    UIA_RangeValueIsReadOnlyPropertyId,
];

fn fault(error: &windows::core::Error) -> Fault {
    match error.code().0 as u32 {
        UIA_E_ELEMENTNOTAVAILABLE => Fault::Gone,
        UIA_E_TIMEOUT | WIN32_TIMEOUT => Fault::TimedOut,
        ACCESS_DENIED => Fault::Denied,
        UIA_E_ELEMENTNOTENABLED => Fault::NotEnabled,
        UIA_E_NOTSUPPORTED => Fault::Unsupported,
        _ => Fault::Other(format!(
            "{} ({:#010x})",
            error.message(),
            error.code().0 as u32
        )),
    }
}

// In windows 0.62.2 a walker's call that finds no element answers an error whose code is S_OK.
fn optional(
    result: windows::core::Result<IUIAutomationElement>,
) -> Result<Option<IUIAutomationElement>, Fault> {
    match result {
        Ok(element) => Ok(Some(element)),
        Err(error) if error.code() == S_OK => Ok(None),
        Err(error) => Err(fault(&error)),
    }
}

fn text(result: windows::core::Result<BSTR>) -> String {
    result.map(|text| text.to_string()).unwrap_or_default()
}

fn flag(result: windows::core::Result<windows::core::BOOL>) -> bool {
    result.is_ok_and(|value| value.as_bool())
}

// SAFETY for the readers below: `vt` says which member of the VARIANT is set.
fn integer(value: &VARIANT) -> Option<i32> {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        (inner.vt == VT_I4).then(|| inner.Anonymous.lVal)
    }
}

fn boolean(value: &VARIANT) -> Option<bool> {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        (inner.vt == VT_BOOL).then(|| inner.Anonymous.boolVal.as_bool())
    }
}

fn real(value: &VARIANT) -> Option<f64> {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        (inner.vt == VT_R8).then(|| inner.Anonymous.dblVal)
    }
}

fn string(value: &VARIANT) -> Option<String> {
    unsafe {
        let inner = &value.Anonymous.Anonymous;
        (inner.vt == VT_BSTR).then(|| inner.Anonymous.bstrVal.to_string())
    }
}

// A property UIA gives only when the element supports it; otherwise ReservedNotSupportedValue, which is no number.
fn supported(element: &IUIAutomationElement, property: UIA_PROPERTY_ID) -> Option<VARIANT> {
    // SAFETY: the element is valid and was cached with the property.
    unsafe { element.GetCachedPropertyValueEx(property, true) }.ok()
}

fn available(element: &IUIAutomationElement, property: UIA_PROPERTY_ID) -> bool {
    // SAFETY: as above.
    unsafe { element.GetCachedPropertyValue(property) }
        .ok()
        .and_then(|value| boolean(&value))
        .unwrap_or(false)
}

fn raw(element: &IUIAutomationElement) -> Raw {
    // SAFETY: every call reads the element's cache, filled by a call with the cache request.
    unsafe {
        let patterns = Patterns {
            invoke: available(element, UIA_IsInvokePatternAvailablePropertyId),
            toggle: available(element, UIA_IsTogglePatternAvailablePropertyId),
            expand_collapse: available(element, UIA_IsExpandCollapsePatternAvailablePropertyId),
            selection_item: available(element, UIA_IsSelectionItemPatternAvailablePropertyId),
            value: available(element, UIA_IsValuePatternAvailablePropertyId),
            range_value: available(element, UIA_IsRangeValuePatternAvailablePropertyId),
            scroll_item: available(element, UIA_IsScrollItemPatternAvailablePropertyId),
            text: available(element, UIA_IsTextPatternAvailablePropertyId),
            window: available(element, UIA_IsWindowPatternAvailablePropertyId),
        };
        // Only for an element with the pattern, whose provider may leave the property to UIA's default.
        let read = |property, wanted: bool| {
            wanted
                .then(|| element.GetCachedPropertyValue(property).ok())
                .flatten()
        };
        let range = patterns.range_value.then(|| RangeProps {
            value: read(UIA_RangeValueValuePropertyId, true)
                .and_then(|value| real(&value))
                .unwrap_or_default(),
            minimum: read(UIA_RangeValueMinimumPropertyId, true)
                .and_then(|value| real(&value))
                .unwrap_or_default(),
            maximum: read(UIA_RangeValueMaximumPropertyId, true)
                .and_then(|value| real(&value))
                .unwrap_or_default(),
            read_only: read(UIA_RangeValueIsReadOnlyPropertyId, true)
                .and_then(|value| boolean(&value))
                .unwrap_or(true),
        });
        let rect = element
            .CachedBoundingRectangle()
            .ok()
            .map(|rect: RECT| Rect {
                left: rect.left,
                top: rect.top,
                right: rect.right,
                bottom: rect.bottom,
            });
        Raw {
            control_type: element.CachedControlType().map(|kind| kind.0).unwrap_or(0),
            localized_type: text(element.CachedLocalizedControlType()),
            name: text(element.CachedName()),
            id: text(element.CachedAutomationId()),
            rect,
            enabled: flag(element.CachedIsEnabled()),
            offscreen: flag(element.CachedIsOffscreen()),
            focusable: flag(element.CachedIsKeyboardFocusable()),
            has_keyboard_focus: flag(element.CachedHasKeyboardFocus()),
            password: flag(element.CachedIsPassword()),
            dialog: supported(element, UIA_IsDialogPropertyId)
                .and_then(|value| boolean(&value))
                .unwrap_or(false),
            process: element
                .CachedProcessId()
                .map_or(0, |process| process as u32),
            handle: element
                .CachedNativeWindowHandle()
                .map_or(0, |handle| handle.0 as usize),
            toggle: read(UIA_ToggleToggleStatePropertyId, patterns.toggle)
                .and_then(|value| integer(&value)),
            expand: read(
                UIA_ExpandCollapseExpandCollapseStatePropertyId,
                patterns.expand_collapse,
            )
            .and_then(|value| integer(&value)),
            selected: read(
                UIA_SelectionItemIsSelectedPropertyId,
                patterns.selection_item,
            )
            .and_then(|value| boolean(&value)),
            value_read_only: read(UIA_ValueIsReadOnlyPropertyId, patterns.value)
                .and_then(|value| boolean(&value)),
            range,
            interaction: read(UIA_WindowWindowInteractionStatePropertyId, patterns.window)
                .and_then(|value| integer(&value)),
            patterns,
        }
    }
}

// The thread's place in the MTA, which it leaves when this drops.
struct Apartment(PhantomData<*const ()>);

impl Apartment {
    fn enter() -> windows::core::Result<Apartment> {
        // SAFETY: no memory requirements; Drop pairs it with CoUninitialize on this thread.
        unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) }.ok()?;
        Ok(Apartment(PhantomData))
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        // SAFETY: enter() joined the MTA on this thread, which the type cannot leave.
        unsafe { CoUninitialize() };
    }
}

pub struct Uia {
    automation: IUIAutomation2,
    walker: IUIAutomationTreeWalker,
    cache: IUIAutomationCacheRequest,
    deadline: Instant,
    timeouts: Option<(u32, u32)>,
    focused: Option<IUIAutomationElement>,
    own_integrity: u32,
    // One snapshot per request names every process, also those that cannot be opened, as dwm.exe.
    apps: Option<HashMap<u32, String>>,
    // Last, so the COM objects above are released before the thread leaves the MTA.
    _apartment: Apartment,
}

impl Uia {
    // On the UIA thread: the thread is per-monitor aware v2, as the process is, and joins the MTA.
    pub fn new() -> windows::core::Result<Uia> {
        // SAFETY: no memory requirements.
        unsafe { SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        let apartment = Apartment::enter()?;
        // SAFETY: the pseudo handle needs no closing.
        let own_integrity = integrity_of(unsafe { GetCurrentProcess() }).unwrap_or(0x2000);
        // SAFETY: the thread is in the MTA until `apartment` drops, after these objects.
        unsafe {
            let automation: IUIAutomation2 =
                CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER)?;
            let cache = automation.CreateCacheRequest()?;
            for property in PROPERTIES {
                cache.AddProperty(property)?;
            }
            cache.SetTreeScope(TreeScope_Element)?;
            cache.SetAutomationElementMode(AutomationElementMode_Full)?;
            let walker = automation.ControlViewWalker()?;
            Ok(Uia {
                automation,
                walker,
                cache,
                deadline: Instant::now(),
                timeouts: None,
                focused: None,
                own_integrity,
                apps: None,
                _apartment: apartment,
            })
        }
    }

    // UI Automation waits for a provider no longer than the time left, rounded up, so a call whose timeout the
    // deadline cut ends at or after it.
    fn arm(&mut self) -> Result<(), Fault> {
        self.arm_within(TRANSACTION_MS)
    }

    fn arm_within(&mut self, most: u64) -> Result<(), Fault> {
        let left = self.deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(Fault::TimedOut);
        }
        let left = (left.as_micros().div_ceil(1000) as u64).min(most);
        let timeouts = (
            left.clamp(1, CONNECTION_MS) as u32,
            left.clamp(1, TRANSACTION_MS) as u32,
        );
        if self.timeouts != Some(timeouts) {
            // SAFETY: the client is valid; both are plain setters.
            unsafe {
                self.automation
                    .SetConnectionTimeout(timeouts.0)
                    .map_err(|error| fault(&error))?;
                self.automation
                    .SetTransactionTimeout(timeouts.1)
                    .map_err(|error| fault(&error))?;
            }
            self.timeouts = Some(timeouts);
        }
        Ok(())
    }

    fn cached(&mut self, element: IUIAutomationElement) -> (IUIAutomationElement, Props<Detail>) {
        let props = uia::props(&raw(&element));
        (element, props)
    }

    // The focused element's cached properties alone, for the login screen's helper (ADR-0145).
    pub(crate) fn focused(&mut self) -> Result<Option<Props<Detail>>, Fault> {
        self.set_deadline(Instant::now() + Duration::from_millis(FOCUS_MS));
        self.arm_within(FOCUS_MS)?;
        // SAFETY: the client and the cache request are valid.
        let focused =
            optional(unsafe { self.automation.GetFocusedElementBuildCache(&self.cache) })?;
        Ok(focused.map(|element| self.cached(element).1))
    }

    fn top_level(
        &mut self,
        focused: &IUIAutomationElement,
    ) -> Result<Option<IUIAutomationElement>, Fault> {
        self.arm()?;
        // SAFETY: the client and the element are valid.
        let root = unsafe { self.automation.GetRootElement() }.map_err(|error| fault(&error))?;
        let mut element = focused.clone();
        for _ in 0..MAX_PARENTS {
            self.arm()?;
            // SAFETY: as above.
            let parent = optional(unsafe {
                self.walker
                    .GetParentElementBuildCache(&element, &self.cache)
            })?;
            let Some(parent) = parent else {
                return Ok(None);
            };
            // SAFETY: as above.
            if unsafe { self.automation.CompareElements(&parent, &root) }
                .is_ok_and(|same| same.as_bool())
            {
                return Ok(Some(element));
            }
            element = parent;
        }
        Ok(None)
    }

    fn pattern<T: Interface>(
        &mut self,
        element: &IUIAutomationElement,
        id: windows::Win32::UI::Accessibility::UIA_PATTERN_ID,
    ) -> Result<T, Fault> {
        self.arm()?;
        // SAFETY: the element is valid.
        unsafe { element.GetCurrentPatternAs::<T>(id) }.map_err(|error| {
            // A provider without the pattern answers S_OK and no pattern, which windows 0.62.2 makes an error.
            if error.code() == S_OK {
                Fault::Unsupported
            } else {
                fault(&error)
            }
        })
    }
}

fn window_text(handle: usize) -> String {
    let window = handle as *mut c_void;
    // SAFETY: a window of another process answers from the system's copy of its title, without a message, so a hung
    // window does not block the call.
    unsafe {
        let length = GetWindowTextLengthW(window);
        if length <= 0 {
            return String::new();
        }
        let mut buffer = vec![0u16; length as usize + 1];
        let copied = GetWindowTextW(window, buffer.as_mut_ptr(), buffer.len() as i32);
        String::from_utf16_lossy(&buffer[..copied.max(0) as usize])
    }
}

fn dwm<T: Default>(handle: usize, attribute: i32) -> Option<T> {
    let mut value = T::default();
    // SAFETY: `value` holds the attribute's size.
    let result = unsafe {
        DwmGetWindowAttribute(
            handle as *mut c_void,
            attribute as u32,
            (&raw mut value).cast(),
            size_of::<T>() as u32,
        )
    };
    (result == 0).then_some(value)
}

pub(crate) fn integrity_of(process: HANDLE) -> Option<u32> {
    let mut token: HANDLE = ptr::null_mut();
    // SAFETY: the process handle is open; the token is closed below.
    if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
        return None;
    }
    // Of u64, so the TOKEN_MANDATORY_LABEL in it is aligned.
    let mut buffer = [0u64; 16];
    let mut size = 0;
    // SAFETY: the buffer holds `buffer.len()` bytes.
    let read = unsafe {
        GetTokenInformation(
            token,
            TokenIntegrityLevel,
            buffer.as_mut_ptr().cast(),
            size_of_val(&buffer) as u32,
            &mut size,
        )
    } != 0;
    let level = read.then(|| {
        // SAFETY: the buffer holds a TOKEN_MANDATORY_LABEL whose SID points into it.
        unsafe {
            let label = &*buffer.as_ptr().cast::<TOKEN_MANDATORY_LABEL>();
            let count = *GetSidSubAuthorityCount(label.Label.Sid);
            *GetSidSubAuthority(label.Label.Sid, u32::from(count.saturating_sub(1)))
        }
    });
    // SAFETY: the token is open and owned here.
    unsafe { CloseHandle(token) };
    level
}

unsafe extern "system" fn collect_process(
    window: *mut c_void,
    list: LPARAM,
) -> windows_sys::core::BOOL {
    let mut process = 0;
    // SAFETY: `list` is the vector enumerate_hosted passed, alive during EnumChildWindows.
    unsafe {
        GetWindowThreadProcessId(window, &mut process);
        let list = &mut *(list as *mut Vec<u32>);
        if process != 0 && !list.contains(&process) {
            list.push(process);
        }
    }
    1
}

impl Desktop for Uia {
    type Element = IUIAutomationElement;

    // GetWindow's chain lists the same windows as EnumWindows, without a callback.
    fn windows(&mut self) -> Vec<Window> {
        let mut windows = Vec::new();
        // SAFETY: a null window asks for the top of the z-order.
        let mut handle = unsafe { GetTopWindow(ptr::null_mut()) };
        let mut seen = 0;
        // SAFETY: each handle is checked with IsWindow before it is used; a destroyed one ends the chain.
        while !handle.is_null() && seen < MAX_WINDOWS && unsafe { IsWindow(handle) } != 0 {
            seen += 1;
            let raw = handle as usize;
            // SAFETY: as above.
            let visible = unsafe { IsWindowVisible(handle) } != 0;
            if visible {
                let cloaked = dwm::<u32>(raw, DWMWA_CLOAKED).unwrap_or(0) != 0;
                let frame = dwm::<RECT>(raw, DWMWA_EXTENDED_FRAME_BOUNDS).unwrap_or_default();
                let mut process = 0;
                // SAFETY: as above.
                unsafe { GetWindowThreadProcessId(handle, &mut process) };
                windows.push(Window {
                    handle: raw,
                    process,
                    title: if cloaked {
                        String::new()
                    } else {
                        window_text(raw)
                    },
                    frame: Rect {
                        left: frame.left,
                        top: frame.top,
                        right: frame.right,
                        bottom: frame.bottom,
                    },
                    visible,
                    // SAFETY: as above.
                    minimized: unsafe { IsIconic(handle) } != 0,
                    cloaked,
                });
            }
            // SAFETY: as above.
            handle = unsafe { GetWindow(handle, GW_HWNDNEXT) };
        }
        windows
    }

    // Each call waits at most a second, and the roots found before one that does not answer are kept.
    fn uia_roots(&mut self) -> Result<Vec<(IUIAutomationElement, Props<Detail>)>, Fault> {
        self.arm_within(ROOTS_MS)?;
        // SAFETY: the client and the cache request are valid.
        let root = unsafe { self.automation.GetRootElementBuildCache(&self.cache) }
            .map_err(|error| fault(&error))?;
        let mut roots = Vec::new();
        self.arm_within(ROOTS_MS)?;
        // SAFETY: as above.
        let mut next = optional(unsafe {
            self.walker
                .GetFirstChildElementBuildCache(&root, &self.cache)
        })?;
        while let Some(element) = next {
            if roots.len() >= MAX_WINDOWS || self.arm_within(ROOTS_MS).is_err() {
                break;
            }
            // SAFETY: as above.
            next = optional(unsafe {
                self.walker
                    .GetNextSiblingElementBuildCache(&element, &self.cache)
            })
            .unwrap_or(None);
            roots.push(self.cached(element));
        }
        Ok(roots)
    }

    fn foreground(&mut self) -> usize {
        // SAFETY: no memory requirements.
        unsafe { GetForegroundWindow() as usize }
    }

    // UIA's focused element, not GetForegroundWindow, which is SearchHost's window while Start or Search shows. UIA asks
    // the foreground window's provider, so a foreground window that does not answer is taken as the focused one.
    fn focus(&mut self) -> Result<Option<Focus<IUIAutomationElement>>, Fault> {
        // SAFETY: no memory requirements.
        let foreground = unsafe { GetForegroundWindow() } as usize;
        if foreground != 0 && !self.responds(foreground) {
            return Ok(Some(Focus {
                handle: foreground,
                top: None,
            }));
        }
        self.arm_within(FOCUS_MS)?;
        // SAFETY: the client and the cache request are valid.
        let focused = match unsafe { self.automation.GetFocusedElementBuildCache(&self.cache) } {
            Ok(focused) => focused,
            Err(error) if fault(&error) == Fault::TimedOut => {
                return Ok(Some(Focus {
                    handle: foreground,
                    top: None,
                }));
            }
            Err(error) => return Err(fault(&error)),
        };
        self.focused = Some(focused.clone());
        let Some(top) = self.top_level(&focused)? else {
            return Ok(None);
        };
        let (node, props) = self.cached(top);
        Ok(Some(Focus {
            handle: props.handle,
            top: Some((node, props)),
        }))
    }

    fn hosted(&mut self, handle: usize) -> Vec<u32> {
        let mut processes: Vec<u32> = Vec::new();
        if handle == 0 {
            return processes;
        }
        // SAFETY: the callback writes only to `processes`, which outlives the call.
        unsafe {
            EnumChildWindows(
                handle as *mut c_void,
                Some(collect_process),
                (&raw mut processes) as LPARAM,
            );
        }
        processes
    }

    fn own_integrity(&mut self) -> u32 {
        self.own_integrity
    }

    fn integrity(&mut self, process: u32) -> Option<u32> {
        // SAFETY: the handle is closed below.
        let handle = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, process) };
        if handle.is_null() {
            return None;
        }
        let level = integrity_of(handle);
        // SAFETY: the handle is open and owned here.
        unsafe { CloseHandle(handle) };
        level
    }

    // WM_NULL tells a hung window from a busy one; it does not tell UIPI, which lets it through.
    fn responds(&mut self, handle: usize) -> bool {
        if handle == 0 {
            return true;
        }
        let mut result = 0;
        // SAFETY: WM_NULL carries nothing; the call returns within PROBE_MS.
        unsafe {
            SendMessageTimeoutW(
                handle as *mut c_void,
                WM_NULL,
                0,
                0,
                SMTO_ABORTIFHUNG | SMTO_BLOCK,
                PROBE_MS,
                &mut result,
            ) != 0
        }
    }

    fn same(&mut self, one: &IUIAutomationElement, other: &IUIAutomationElement) -> bool {
        if self.arm().is_err() {
            return false;
        }
        // SAFETY: both elements are valid.
        unsafe { self.automation.CompareElements(one, other) }.is_ok_and(|same| same.as_bool())
    }
}

impl Source for Uia {
    type Node = IUIAutomationElement;
    type Detail = Detail;
    type Call = Call;

    fn now(&mut self) -> Instant {
        Instant::now()
    }

    fn set_deadline(&mut self, deadline: Instant) {
        self.deadline = deadline;
        self.focused = None;
        self.apps = None;
    }

    fn display(&mut self) -> Result<Option<Bounds>, Fault> {
        if let Some((x, y, width, height)) =
            crate::display::gpu_bounds().map_err(|error| Fault::Other(error.to_string()))?
        {
            return Ok(Some(Bounds {
                x,
                y,
                width,
                height,
            }));
        }
        // Only the firmware's framebuffer shows, before display/set or the first logon's `display`.
        let mut info = MONITORINFO {
            cbSize: size_of::<MONITORINFO>() as u32,
            ..Default::default()
        };
        // SAFETY: `info` says its size.
        let found = unsafe {
            GetMonitorInfoW(
                MonitorFromPoint(POINT { x: 0, y: 0 }, MONITOR_DEFAULTTOPRIMARY),
                &mut info,
            )
        } != 0;
        if !found {
            return Err(Fault::Other("Windows names no monitor".into()));
        }
        let monitor = info.rcMonitor;
        Ok(Some(Bounds {
            x: monitor.left,
            y: monitor.top,
            width: (monitor.right - monitor.left).max(0) as u32,
            height: (monitor.bottom - monitor.top).max(0) as u32,
        }))
    }

    fn roots(
        &mut self,
        scope: Scope,
        display: Option<&Bounds>,
        _offscreen: bool,
    ) -> Result<(Vec<Root<IUIAutomationElement, Detail>>, Scope), Fault> {
        let display = display.ok_or_else(|| Fault::Other("Windows names no monitor".into()))?;
        Ok(uia::roots(self, scope, display))
    }

    fn read_focus(&mut self) {
        let _ = self.focus();
    }

    fn check(&mut self, root: &Root<IUIAutomationElement, Detail>) -> Check {
        uia::check(self, root.process, root.handle)
    }

    fn open(
        &mut self,
        root: &Root<IUIAutomationElement, Detail>,
    ) -> Result<(IUIAutomationElement, Props<Detail>), Fault> {
        self.arm()?;
        // SAFETY: the client and the cache request are valid; a destroyed window is UIA's error.
        let element = unsafe {
            self.automation
                .ElementFromHandleBuildCache(HWND(root.handle as *mut c_void), &self.cache)
        }
        .map_err(|error| fault(&error))?;
        Ok(self.cached(element))
    }

    fn app(&mut self, process: u32) -> Option<String> {
        self.apps
            .get_or_insert_with(|| crate::session::process_names().unwrap_or_default())
            .get(&process)
            .cloned()
    }

    fn first_child(
        &mut self,
        node: &IUIAutomationElement,
    ) -> Result<Option<(IUIAutomationElement, Props<Detail>)>, Fault> {
        self.arm()?;
        // SAFETY: as above.
        let child = optional(unsafe {
            self.walker
                .GetFirstChildElementBuildCache(node, &self.cache)
        })?;
        Ok(child.map(|child| self.cached(child)))
    }

    fn next_sibling(
        &mut self,
        node: &IUIAutomationElement,
    ) -> Result<Option<(IUIAutomationElement, Props<Detail>)>, Fault> {
        self.arm()?;
        // SAFETY: as above.
        let sibling = optional(unsafe {
            self.walker
                .GetNextSiblingElementBuildCache(node, &self.cache)
        })?;
        Ok(sibling.map(|sibling| self.cached(sibling)))
    }

    fn is_focused(&mut self, node: &IUIAutomationElement) -> bool {
        let Some(focused) = self.focused.clone() else {
            return false;
        };
        self.same(node, &focused)
    }

    fn has_focus(&mut self, node: &IUIAutomationElement) -> Result<bool, Fault> {
        self.arm()?;
        // SAFETY: as above.
        let focused =
            unsafe { self.automation.GetFocusedElement() }.map_err(|error| fault(&error))?;
        self.arm()?;
        // SAFETY: as above.
        unsafe { self.automation.CompareElements(node, &focused) }
            .map(|same| same.as_bool())
            .map_err(|error| fault(&error))
    }

    // GetText counts UTF-16 units, of which `chars` characters take at most twice as many.
    fn text(&mut self, node: &IUIAutomationElement, chars: usize) -> Result<String, Fault> {
        let pattern: IUIAutomationTextPattern = self.pattern(node, UIA_TextPatternId)?;
        self.arm()?;
        // SAFETY: the pattern is valid.
        let range = unsafe { pattern.DocumentRange() }.map_err(|error| fault(&error))?;
        self.arm()?;
        let units = 2 * chars;
        // SAFETY: the range is valid.
        unsafe { range.GetText(units as i32) }
            .map(|text| decode_units(&text, units))
            .map_err(|error| fault(&error))
    }

    fn value(&mut self, node: &IUIAutomationElement) -> Result<String, Fault> {
        self.arm()?;
        // SAFETY: the element is valid.
        let value = unsafe { node.GetCurrentPropertyValue(UIA_ValueValuePropertyId) }
            .map_err(|error| fault(&error))?;
        Ok(string(&value).unwrap_or_default())
    }

    fn refresh(
        &mut self,
        node: &IUIAutomationElement,
    ) -> Result<(IUIAutomationElement, Props<Detail>), Fault> {
        self.arm()?;
        // SAFETY: the element and the cache request are valid.
        let element =
            unsafe { node.BuildUpdatedCache(&self.cache) }.map_err(|error| fault(&error))?;
        Ok(self.cached(element))
    }

    fn choose(
        &mut self,
        _node: &IUIAutomationElement,
        props: &Props<Detail>,
        action: Action,
        value: Option<&str>,
    ) -> Result<(Call, Pattern), Refusal> {
        uia::choose(action, props, value)
    }

    // Invoke and SetValue focus the element first unless AutoSetFocus is off, which a menu or a popup needs.
    fn perform(
        &mut self,
        node: &IUIAutomationElement,
        call: &Call,
        focus_first: bool,
    ) -> Result<(), Fault> {
        if !focus_first {
            // SAFETY: a plain setter of the client.
            unsafe { self.automation.SetAutoSetFocus(false) }.map_err(|error| fault(&error))?;
        }
        let done = self.call(node, call);
        if !focus_first {
            // SAFETY: as above.
            let _ = unsafe { self.automation.SetAutoSetFocus(true) };
        }
        done
    }
}

impl Uia {
    fn call(&mut self, node: &IUIAutomationElement, call: &Call) -> Result<(), Fault> {
        let done = match call {
            Call::Invoke => {
                let pattern: IUIAutomationInvokePattern =
                    self.pattern(node, UIA_InvokePatternId)?;
                self.arm()?;
                // SAFETY: the pattern is valid.
                unsafe { pattern.Invoke() }
            }
            Call::Toggle => {
                let pattern: IUIAutomationTogglePattern =
                    self.pattern(node, UIA_TogglePatternId)?;
                self.arm()?;
                // SAFETY: as above.
                unsafe { pattern.Toggle() }
            }
            Call::Select => {
                let pattern: IUIAutomationSelectionItemPattern =
                    self.pattern(node, UIA_SelectionItemPatternId)?;
                self.arm()?;
                // SAFETY: as above.
                unsafe { pattern.Select() }
            }
            Call::Expand | Call::Collapse => {
                let pattern: IUIAutomationExpandCollapsePattern =
                    self.pattern(node, UIA_ExpandCollapsePatternId)?;
                self.arm()?;
                // SAFETY: as above.
                unsafe {
                    if *call == Call::Expand {
                        pattern.Expand()
                    } else {
                        pattern.Collapse()
                    }
                }
            }
            Call::SetValue(value) => {
                let pattern: IUIAutomationValuePattern = self.pattern(node, UIA_ValuePatternId)?;
                self.arm()?;
                // SAFETY: as above.
                unsafe { pattern.SetValue(&BSTR::from(value.as_str())) }
            }
            Call::SetRange(value) => {
                let pattern: IUIAutomationRangeValuePattern =
                    self.pattern(node, UIA_RangeValuePatternId)?;
                self.arm()?;
                // SAFETY: as above.
                unsafe { pattern.SetValue(*value) }
            }
            Call::Focus => {
                self.arm()?;
                // SAFETY: the element is valid.
                unsafe { node.SetFocus() }
            }
            Call::ScrollIntoView => {
                let pattern: IUIAutomationScrollItemPattern =
                    self.pattern(node, UIA_ScrollItemPatternId)?;
                self.arm()?;
                // SAFETY: as above.
                unsafe { pattern.ScrollIntoView() }
            }
        };
        done.map_err(|error| fault(&error))
    }
}

#[cfg(test)]
mod tests;
