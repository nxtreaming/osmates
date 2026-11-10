// AX through the frameworks, in the session helper (ADR-0081): the System the AX source walks over, and whether macOS
// trusts OSMates Agent for accessibility.

pub mod ffi;

use std::collections::HashMap;
use std::ffi::c_void;
use std::time::Instant;

use super::ax::source::{AxSource, System};
use super::ax::{CgWindow, Frame, Mode, Screen, Setting, Value};
use super::walk::Accessibility;
use crate::cf::{self, Cf, Raw};
use crate::protocol::RpcError;
use ffi::Frameworks;

// IOGraphicsTypes.h.
const NATIVE_MODE: u32 = 0x0200_0000;
const ON_SCREEN_ONLY: u32 = 1;
const EXCLUDE_DESKTOP_ELEMENTS: u32 = 1 << 4;
// AXValueType.
const POINT: u32 = 1;
const SIZE: u32 = 2;
const ERROR: u32 = 5;

#[derive(Clone, PartialEq)]
pub struct Element(Cf);

pub struct Native {
    frameworks: &'static Frameworks,
    system_wide: Element,
    timeout: Option<f32>,
    names: HashMap<&'static str, Cf>,
}

impl Native {
    pub fn new() -> Result<Native, RpcError> {
        let frameworks = ffi::frameworks()?;
        // SAFETY: the element is new and owned here.
        let system_wide =
            unsafe { Cf::owned((frameworks.create_system_wide)()) }.ok_or_else(|| {
                RpcError::new(RpcError::SYSTEM_ERROR, "AX gave no system-wide element")
            })?;
        Ok(Native {
            frameworks,
            system_wide: Element(system_wide),
            timeout: None,
            names: HashMap::new(),
        })
    }

    fn name(&mut self, name: &'static str) -> Raw {
        self.names
            .entry(name)
            .or_insert_with(|| cf::string(name))
            .raw()
    }

    fn element_type(&self) -> usize {
        // SAFETY: takes nothing.
        unsafe { (self.frameworks.element_type)() }
    }

    fn convert(&self, value: Cf) -> Value<Element> {
        let frameworks = self.frameworks;
        let kind = value.type_id();
        if kind == self.element_type() {
            return Value::Element(Element(value));
        }
        // SAFETY: takes nothing.
        if kind == unsafe { (frameworks.value_type)() } {
            // SAFETY: an AXValue, read into the type its own type names.
            return unsafe {
                match (frameworks.value_get_type)(value.raw()) {
                    POINT => {
                        let mut point = ffi::Point::default();
                        (frameworks.value_get_value)(value.raw(), POINT, (&raw mut point).cast());
                        Value::Point(point.x, point.y)
                    }
                    SIZE => {
                        let mut size = ffi::Size::default();
                        (frameworks.value_get_value)(value.raw(), SIZE, (&raw mut size).cast());
                        Value::Size(size.width, size.height)
                    }
                    ERROR => {
                        let mut code = 0i32;
                        (frameworks.value_get_value)(value.raw(), ERROR, (&raw mut code).cast());
                        Value::Missing(code)
                    }
                    _ => Value::Other,
                }
            };
        }
        if let Some(text) = value.text() {
            return Value::Text(text);
        }
        if let Some(flag) = value.flag() {
            return Value::Flag(flag);
        }
        if let Some(number) = value.number() {
            return Value::Number(number);
        }
        if let Some(items) = value.items() {
            let element = self.element_type();
            return Value::Elements(
                items
                    .into_iter()
                    .filter(|item| item.type_id() == element)
                    .map(Element)
                    .collect(),
            );
        }
        if let Some(path) = value.path() {
            return Value::Url(path);
        }
        Value::Other
    }

    fn elements(&self, array: Option<Cf>) -> Vec<Element> {
        let element = self.element_type();
        array
            .and_then(|array| array.items())
            .unwrap_or_default()
            .into_iter()
            .filter(|item| item.type_id() == element)
            .map(Element)
            .collect()
    }
}

fn checked(code: i32) -> Result<(), i32> {
    if code == 0 { Ok(()) } else { Err(code) }
}

impl System for Native {
    type Element = Element;

    fn now(&mut self) -> Instant {
        Instant::now()
    }

    // The process's timeout, set on the system-wide element only: no element keeps one of its own.
    fn set_timeout(&mut self, seconds: f32) {
        if self.timeout != Some(seconds) {
            // SAFETY: the system-wide element is valid.
            unsafe { (self.frameworks.set_timeout)(self.system_wide.0.raw(), seconds) };
            self.timeout = Some(seconds);
        }
    }

    fn system_wide(&mut self) -> Element {
        self.system_wide.clone()
    }

    fn application(&mut self, pid: i32) -> Element {
        // SAFETY: the element is new and owned here; AX makes one for any pid.
        Element(
            unsafe { Cf::owned((self.frameworks.create_application)(pid)) }
                .expect("AX makes an application element"),
        )
    }

    fn read(
        &mut self,
        element: &Element,
        attributes: &[&'static str],
    ) -> Result<Vec<Value<Element>>, i32> {
        let names: Vec<Raw> = attributes.iter().map(|name| self.name(name)).collect();
        let names = cf::array(&names);
        let mut values: Raw = std::ptr::null();
        // SAFETY: the element and the array are valid; the values come back owned.
        checked(unsafe {
            (self.frameworks.copy_multiple)(element.0.raw(), names.raw(), 0, &mut values)
        })?;
        // SAFETY: as above.
        let values = unsafe { Cf::owned(values) }
            .and_then(|values| values.items())
            .unwrap_or_default();
        let mut read: Vec<Value<Element>> = values
            .into_iter()
            .map(|value| self.convert(value))
            .collect();
        read.resize_with(attributes.len(), || {
            Value::Missing(super::ax::error::NO_VALUE)
        });
        Ok(read)
    }

    fn actions(&mut self, element: &Element) -> Result<Vec<String>, i32> {
        let mut names: Raw = std::ptr::null();
        // SAFETY: the element is valid; the names come back owned.
        checked(unsafe { (self.frameworks.copy_action_names)(element.0.raw(), &mut names) })?;
        // SAFETY: as above.
        Ok(unsafe { Cf::owned(names) }
            .and_then(|names| names.items())
            .unwrap_or_default()
            .iter()
            .filter_map(Cf::text)
            .collect())
    }

    fn settable(&mut self, element: &Element, attribute: &'static str) -> Result<bool, i32> {
        let name = self.name(attribute);
        let mut settable = 0u8;
        // SAFETY: the element and the name are valid.
        checked(unsafe { (self.frameworks.is_settable)(element.0.raw(), name, &mut settable) })?;
        Ok(settable != 0)
    }

    fn children(
        &mut self,
        element: &Element,
        attribute: &'static str,
        start: usize,
        most: usize,
    ) -> Result<Vec<Element>, i32> {
        let name = self.name(attribute);
        let mut values: Raw = std::ptr::null();
        // SAFETY: the element and the name are valid; the values come back owned.
        checked(unsafe {
            (self.frameworks.copy_attribute_values)(
                element.0.raw(),
                name,
                start as isize,
                most as isize,
                &mut values,
            )
        })?;
        // SAFETY: as above.
        Ok(self.elements(unsafe { Cf::owned(values) }))
    }

    fn perform(&mut self, element: &Element, action: &'static str) -> Result<(), i32> {
        let name = self.name(action);
        // SAFETY: the element and the name are valid.
        checked(unsafe { (self.frameworks.perform_action)(element.0.raw(), name) })
    }

    fn set(
        &mut self,
        element: &Element,
        attribute: &'static str,
        value: Setting<Element>,
    ) -> Result<(), i32> {
        let name = self.name(attribute);
        let owned = match value {
            Setting::Flag(flag) => {
                // SAFETY: the element and the name are valid; the boolean is a constant.
                return checked(unsafe {
                    (self.frameworks.set_attribute)(element.0.raw(), name, cf::boolean(flag))
                });
            }
            Setting::Text(text) => cf::string(&text),
            Setting::Number(number) => cf::number(number),
            Setting::Elements(elements) => {
                let raws: Vec<Raw> = elements.iter().map(|element| element.0.raw()).collect();
                cf::array(&raws)
            }
        };
        // SAFETY: the element, the name and the value are valid.
        checked(unsafe { (self.frameworks.set_attribute)(element.0.raw(), name, owned.raw()) })
    }

    fn pid(&mut self, element: &Element) -> Option<i32> {
        let mut pid = 0;
        // SAFETY: the element is valid; this reads no other process.
        let code = unsafe { (self.frameworks.get_pid)(element.0.raw(), &mut pid) };
        (code == 0).then_some(pid)
    }

    fn same(&mut self, one: &Element, other: &Element) -> bool {
        one == other
    }

    fn windows(&mut self) -> Vec<CgWindow> {
        let frameworks = self.frameworks;
        // SAFETY: a new array, owned here; its names need Screen Recording, which nothing here reads.
        let list = unsafe {
            Cf::owned((frameworks.window_list)(
                ON_SCREEN_ONLY | EXCLUDE_DESKTOP_ELEMENTS,
                0,
            ))
        };
        list.and_then(|list| list.items())
            .unwrap_or_default()
            .into_iter()
            .filter_map(|window| {
                let mut rect = ffi::CgRect::default();
                let bounds = window.get(frameworks.bounds)?;
                // SAFETY: a bounds dictionary of the window list.
                if unsafe { (frameworks.rect_from_dictionary)(bounds.raw(), &mut rect) } == 0 {
                    return None;
                }
                Some(CgWindow {
                    pid: window.get(frameworks.owner_pid)?.integer()?,
                    layer: window.get(frameworks.layer)?.integer()?,
                    frame: Frame {
                        x: rect.origin.x,
                        y: rect.origin.y,
                        width: rect.size.width,
                        height: rect.size.height,
                    },
                    owner: window
                        .get(frameworks.owner_name)
                        .and_then(|name| name.text())
                        .unwrap_or_default(),
                })
            })
            .collect()
    }

    fn screen(&mut self) -> Option<Screen> {
        let frameworks = self.frameworks;
        // SAFETY: takes nothing.
        let display = unsafe { (frameworks.main_display)() };
        // SAFETY: a display id.
        let bounds = unsafe { (frameworks.display_bounds)(display) };
        let options = cf::dictionary(&[(frameworks.low_resolution_modes, cf::boolean(true))]);
        let size = |mode: &Cf| {
            // SAFETY: a display mode.
            unsafe {
                (
                    (frameworks.mode_pixel_width)(mode.raw()) as u32,
                    (frameworks.mode_pixel_height)(mode.raw()) as u32,
                )
            }
        };
        // SAFETY: a display id and an options dictionary; the modes come back owned.
        let modes = unsafe { Cf::owned((frameworks.copy_display_modes)(display, options.raw())) }
            .and_then(|modes| modes.items())
            .unwrap_or_default()
            .iter()
            .map(|mode| {
                let (width, height) = size(mode);
                Mode {
                    width,
                    height,
                    // SAFETY: a display mode.
                    native: unsafe { (frameworks.mode_io_flags)(mode.raw()) } & NATIVE_MODE != 0,
                }
            })
            .collect();
        // SAFETY: a display id; the mode comes back owned.
        let current = unsafe { Cf::owned((frameworks.copy_display_mode)(display)) }?;
        Some(Screen {
            points: (bounds.size.width, bounds.size.height),
            modes,
            current: size(&current),
        })
    }

    fn shielding_level(&mut self) -> i32 {
        // SAFETY: takes nothing.
        unsafe { (self.frameworks.shielding_level)() }
    }

    fn user_of(&mut self, pid: i32) -> Option<u32> {
        // SAFETY: zeroed is a valid proc_bsdinfo.
        let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
        let size = size_of::<libc::proc_bsdinfo>() as i32;
        // SAFETY: `info` holds `size` bytes.
        let read = unsafe {
            libc::proc_pidinfo(
                pid,
                libc::PROC_PIDTBSDINFO,
                0,
                (&raw mut info).cast::<c_void>(),
                size,
            )
        };
        (read == size).then_some(info.pbi_uid)
    }

    fn path_of(&mut self, pid: i32) -> Option<String> {
        let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: the buffer holds its length.
        let length =
            unsafe { libc::proc_pidpath(pid, buffer.as_mut_ptr().cast(), buffer.len() as u32) };
        (length > 0).then(|| String::from_utf8_lossy(&buffer[..length as usize]).into_owned())
    }
}

// Whether the lock screen covers the display, by the rule the AX source applies (ADR-0081 point 8).
pub fn locked() -> Result<bool, RpcError> {
    let mut native = Native::new()?;
    let windows = native.windows();
    let Some(screen) = native.screen() else {
        return Ok(false);
    };
    let shielding = native.shielding_level();
    Ok(super::ax::locked(&windows, screen.points, shielding))
}

// The main display, as the tree places its elements on it; None when CoreGraphics gives none.
pub fn screen() -> Result<Option<Screen>, RpcError> {
    Ok(Native::new()?.screen())
}

// Whether macOS trusts this process for accessibility, read without asking.
pub fn trusted() -> Result<bool, RpcError> {
    let frameworks = ffi::frameworks()?;
    // SAFETY: takes nothing.
    Ok(unsafe { (frameworks.is_trusted)() } != 0)
}

// macOS's own request to the person, which shows asynchronously.
pub fn ask() -> Result<(), RpcError> {
    let frameworks = ffi::frameworks()?;
    let options = cf::dictionary(&[(frameworks.prompt, cf::boolean(true))]);
    // SAFETY: a dictionary of the documented option.
    unsafe { (frameworks.is_trusted_with_options)(options.raw()) };
    Ok(())
}

// The helper's AX thread: the walk over the frameworks, with refs of a random seed.
pub fn accessibility(
    uid: u32,
    user: String,
    seed: u64,
) -> Result<Accessibility<AxSource<Native>>, RpcError> {
    Ok(Accessibility::new(
        AxSource::new(Native::new()?, uid, user),
        seed,
    ))
}
