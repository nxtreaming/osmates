// AX and CoreGraphics, loaded with dlopen in the session helper only.

use std::ffi::{CStr, c_void};
use std::sync::OnceLock;

use crate::cf::Raw;
use crate::library::Library;
use crate::protocol::RpcError;

const APPLICATION_SERVICES: &CStr =
    c"/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices";
const CORE_GRAPHICS: &CStr = c"/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics";

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct Point {
    pub x: f64,
    pub y: f64,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct Size {
    pub width: f64,
    pub height: f64,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct CgRect {
    pub origin: Point,
    pub size: Size,
}

pub struct Frameworks {
    pub is_trusted: unsafe extern "C" fn() -> u8,
    pub is_trusted_with_options: unsafe extern "C" fn(Raw) -> u8,
    // kAXTrustedCheckOptionPrompt.
    pub prompt: Raw,
    pub create_system_wide: unsafe extern "C" fn() -> Raw,
    pub create_application: unsafe extern "C" fn(i32) -> Raw,
    pub element_type: unsafe extern "C" fn() -> usize,
    pub copy_attribute_values: unsafe extern "C" fn(Raw, Raw, isize, isize, *mut Raw) -> i32,
    pub copy_multiple: unsafe extern "C" fn(Raw, Raw, u32, *mut Raw) -> i32,
    pub copy_action_names: unsafe extern "C" fn(Raw, *mut Raw) -> i32,
    pub is_settable: unsafe extern "C" fn(Raw, Raw, *mut u8) -> i32,
    pub set_attribute: unsafe extern "C" fn(Raw, Raw, Raw) -> i32,
    pub perform_action: unsafe extern "C" fn(Raw, Raw) -> i32,
    pub get_pid: unsafe extern "C" fn(Raw, *mut i32) -> i32,
    pub set_timeout: unsafe extern "C" fn(Raw, f32) -> i32,
    pub value_type: unsafe extern "C" fn() -> usize,
    pub value_get_type: unsafe extern "C" fn(Raw) -> u32,
    pub value_get_value: unsafe extern "C" fn(Raw, u32, *mut c_void) -> u8,
    pub window_list: unsafe extern "C" fn(u32, u32) -> Raw,
    pub main_display: unsafe extern "C" fn() -> u32,
    pub display_bounds: unsafe extern "C" fn(u32) -> CgRect,
    pub copy_display_modes: unsafe extern "C" fn(u32, Raw) -> Raw,
    pub copy_display_mode: unsafe extern "C" fn(u32) -> Raw,
    pub mode_io_flags: unsafe extern "C" fn(Raw) -> u32,
    pub mode_pixel_width: unsafe extern "C" fn(Raw) -> usize,
    pub mode_pixel_height: unsafe extern "C" fn(Raw) -> usize,
    pub rect_from_dictionary: unsafe extern "C" fn(Raw, *mut CgRect) -> u8,
    pub shielding_level: unsafe extern "C" fn() -> i32,
    pub request_screen_capture: unsafe extern "C" fn() -> bool,
    pub owner_pid: Raw,
    pub owner_name: Raw,
    pub layer: Raw,
    pub bounds: Raw,
    pub low_resolution_modes: Raw,
}

// SAFETY: the function pointers and the CFString constants belong to frameworks that stay loaded for the process's
// life, and nothing writes them.
unsafe impl Send for Frameworks {}
// SAFETY: as above.
unsafe impl Sync for Frameworks {}

fn load() -> Result<Frameworks, String> {
    let ax = Library::open(APPLICATION_SERVICES)?;
    let cg = Library::open(CORE_GRAPHICS)?;
    // SAFETY: each type below is the function's declaration in HIServices' and CoreGraphics' headers.
    unsafe {
        Ok(Frameworks {
            is_trusted: ax.function(c"AXIsProcessTrusted")?,
            is_trusted_with_options: ax.function(c"AXIsProcessTrustedWithOptions")?,
            prompt: ax.constant(c"kAXTrustedCheckOptionPrompt")?,
            create_system_wide: ax.function(c"AXUIElementCreateSystemWide")?,
            create_application: ax.function(c"AXUIElementCreateApplication")?,
            element_type: ax.function(c"AXUIElementGetTypeID")?,
            copy_attribute_values: ax.function(c"AXUIElementCopyAttributeValues")?,
            copy_multiple: ax.function(c"AXUIElementCopyMultipleAttributeValues")?,
            copy_action_names: ax.function(c"AXUIElementCopyActionNames")?,
            is_settable: ax.function(c"AXUIElementIsAttributeSettable")?,
            set_attribute: ax.function(c"AXUIElementSetAttributeValue")?,
            perform_action: ax.function(c"AXUIElementPerformAction")?,
            get_pid: ax.function(c"AXUIElementGetPid")?,
            set_timeout: ax.function(c"AXUIElementSetMessagingTimeout")?,
            value_type: ax.function(c"AXValueGetTypeID")?,
            value_get_type: ax.function(c"AXValueGetType")?,
            value_get_value: ax.function(c"AXValueGetValue")?,
            window_list: cg.function(c"CGWindowListCopyWindowInfo")?,
            main_display: cg.function(c"CGMainDisplayID")?,
            display_bounds: cg.function(c"CGDisplayBounds")?,
            copy_display_modes: cg.function(c"CGDisplayCopyAllDisplayModes")?,
            copy_display_mode: cg.function(c"CGDisplayCopyDisplayMode")?,
            mode_io_flags: cg.function(c"CGDisplayModeGetIOFlags")?,
            mode_pixel_width: cg.function(c"CGDisplayModeGetPixelWidth")?,
            mode_pixel_height: cg.function(c"CGDisplayModeGetPixelHeight")?,
            rect_from_dictionary: cg.function(c"CGRectMakeWithDictionaryRepresentation")?,
            shielding_level: cg.function(c"CGShieldingWindowLevel")?,
            request_screen_capture: cg.function(c"CGRequestScreenCaptureAccess")?,
            owner_pid: cg.constant(c"kCGWindowOwnerPID")?,
            owner_name: cg.constant(c"kCGWindowOwnerName")?,
            layer: cg.constant(c"kCGWindowLayer")?,
            bounds: cg.constant(c"kCGWindowBounds")?,
            low_resolution_modes: cg.constant(c"kCGDisplayShowDuplicateLowResolutionModes")?,
        })
    }
}

// Loaded once; a missing symbol answers -32000 naming it.
pub fn frameworks() -> Result<&'static Frameworks, RpcError> {
    static FRAMEWORKS: OnceLock<Result<Frameworks, String>> = OnceLock::new();
    FRAMEWORKS
        .get_or_init(load)
        .as_ref()
        .map_err(|error| RpcError::new(RpcError::SYSTEM_ERROR, error.clone()))
}

#[cfg(test)]
mod tests {
    use super::*;

    // Loads every symbol on this Mac and calls none of AX's.
    #[test]
    fn every_symbol_loads() {
        let frameworks = frameworks().unwrap();
        // SAFETY: takes nothing and only reads.
        assert_ne!(unsafe { (frameworks.main_display)() }, 0);
        // SAFETY: as above.
        assert!(unsafe { (frameworks.shielding_level)() } > 1000);
        let missing = Library::open(CORE_GRAPHICS)
            .unwrap()
            .symbol(c"CGNoSuchFunction")
            .unwrap_err();
        assert_eq!(missing, "CoreGraphics has no CGNoSuchFunction");
    }
}
