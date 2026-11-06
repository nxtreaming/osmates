use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

// The layout typed keys go through now, with each main-block key's virtual key and what it types alone, with Shift,
// with AltGr and with both, which the host maps text to (ADR-0115).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Layout {
    // The HKL as 8 hex digits.
    pub layout: String,
    // foreground, default (a locked session's) or system (nobody signed in).
    pub source: String,
    pub keys: Vec<Key>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Key {
    pub scan: u16,
    pub vk: u8,
    pub shift: bool,
    pub altgr: bool,
    // One UTF-16 unit; a dead key's spacing form.
    pub text: String,
    pub dead: bool,
}

// What the session helper's "keyboard" takes: nothing.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
#[cfg_attr(not(windows), expect(dead_code))]
pub struct NoParams {}

// Set 1 scan codes of the digit row, the three letter rows, Space and the ISO, ろ and ¥ keys.
#[cfg_attr(not(any(windows, test)), expect(dead_code))]
pub const SCAN_CODES: [u16; 51] = [
    0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C, 0x0D, 0x10, 0x11, 0x12, 0x13,
    0x14, 0x15, 0x16, 0x17, 0x18, 0x19, 0x1A, 0x1B, 0x1E, 0x1F, 0x20, 0x21, 0x22, 0x23, 0x24, 0x25,
    0x26, 0x27, 0x28, 0x29, 0x2B, 0x2C, 0x2D, 0x2E, 0x2F, 0x30, 0x31, 0x32, 0x33, 0x34, 0x35, 0x39,
    0x56, 0x73, 0x7D,
];

// What ToUnicodeEx wrote: a character, or a dead key's spacing form; nothing for a control character or more than one
// unit.
#[cfg_attr(not(any(windows, test)), expect(dead_code))]
pub fn text(written: i32, buffer: &[u16]) -> Option<(String, bool)> {
    let dead = written < 0;
    if !dead && written != 1 {
        return None;
    }
    let unit = *buffer.first()?;
    let character = char::from_u32(u32::from(unit))?;
    if character.is_control() {
        return None;
    }
    Some((character.to_string(), dead))
}

// A map whose plain Space types no space is not one to type with: a dead key the person left pending is the likely
// cause.
#[cfg_attr(not(any(windows, test)), expect(dead_code))]
pub fn has_plain_space(keys: &[Key]) -> bool {
    keys.iter()
        .any(|key| key.scan == 0x39 && !key.shift && !key.altgr && !key.dead && key.text == " ")
}

#[cfg(not(windows))]
pub fn layout() -> Result<Layout, RpcError> {
    Err(RpcError::unavailable(
        "the agent reads the keyboard layout in Windows guests only",
    ))
}

// The signed-in user's, through their session helper; the login screen's, through its helper on Winlogon.
#[cfg(windows)]
pub fn layout() -> Result<Layout, RpcError> {
    match crate::helper::Resident::current() {
        Ok(resident) => {
            let (answer, _) = resident.call(
                "keyboard",
                serde_json::json!({}),
                &[],
                std::time::Duration::ZERO,
            )?;
            serde_json::from_value(answer).map_err(|error| {
                RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    format!("the session helper's layout: {error}"),
                )
            })
        }
        Err(error) if error.code == RpcError::NOT_SIGNED_IN => crate::logon::keyboard(),
        Err(error) => Err(error),
    }
}

#[cfg(windows)]
pub mod windows {
    use std::collections::HashMap;
    use std::ffi::c_void;
    use std::ptr;
    use std::sync::Mutex;

    use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
        GetKeyboardLayout, GetKeyboardLayoutList, HKL, MAPVK_VSC_TO_VK_EX, MapVirtualKeyExW,
        ToUnicodeEx, VK_CONTROL, VK_LCONTROL, VK_LSHIFT, VK_MENU, VK_RMENU, VK_SHIFT,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        GetForegroundWindow, GetWindowThreadProcessId, SPI_GETDEFAULTINPUTLANG,
        SystemParametersInfoW,
    };

    use super::{Key, Layout, SCAN_CODES, has_plain_space, text};
    use crate::protocol::RpcError;

    // A layout's keys do not change, so each is read once per process.
    static MAPS: Mutex<Option<HashMap<usize, Vec<Key>>>> = Mutex::new(None);

    // The foreground window's layout, or the user's default while nothing has the foreground.
    pub fn current() -> Result<Layout, RpcError> {
        foreground("foreground").unwrap_or_else(|| default_layout("default"))
    }

    // LogonUI's layout, or LocalSystem's default while nothing has the foreground.
    pub fn login_screen() -> Result<Layout, RpcError> {
        foreground("system").unwrap_or_else(|| default_layout("system"))
    }

    fn foreground(source: &str) -> Option<Result<Layout, RpcError>> {
        // SAFETY: no memory requirements.
        let window = unsafe { GetForegroundWindow() };
        if window.is_null() {
            return None;
        }
        // SAFETY: a null process pointer is allowed.
        let thread = unsafe { GetWindowThreadProcessId(window, ptr::null_mut()) };
        if thread == 0 {
            return None;
        }
        // SAFETY: no memory requirements.
        let layout = unsafe { GetKeyboardLayout(thread) };
        (!layout.is_null()).then(|| map(layout, source))
    }

    fn default_layout(source: &str) -> Result<Layout, RpcError> {
        let mut layout: HKL = ptr::null_mut();
        // SAFETY: SPI_GETDEFAULTINPUTLANG writes one HKL.
        let read = unsafe {
            SystemParametersInfoW(
                SPI_GETDEFAULTINPUTLANG,
                0,
                (&raw mut layout).cast::<c_void>(),
                0,
            )
        };
        if read == 0 || layout.is_null() {
            return Err(RpcError::system(
                "cannot read the default input language",
                &std::io::Error::last_os_error(),
            ));
        }
        map(layout, source)
    }

    // Read with ToUnicodeEx's flag 4, which leaves the keyboard's state, and a dead key pending in it, alone. Nothing
    // is loaded or activated: the layout must be one this process has.
    fn map(layout: HKL, source: &str) -> Result<Layout, RpcError> {
        // SAFETY: a zero count asks for the number.
        let count = unsafe { GetKeyboardLayoutList(0, ptr::null_mut()) };
        let mut loaded: Vec<HKL> = vec![ptr::null_mut(); usize::try_from(count).unwrap_or(0)];
        // SAFETY: the buffer holds `count` HKLs.
        let filled = unsafe { GetKeyboardLayoutList(count, loaded.as_mut_ptr()) };
        loaded.truncate(usize::try_from(filled).unwrap_or(0));
        let identifier = format!("{:08X}", layout as usize as u32);
        if !loaded.contains(&layout) {
            return Err(RpcError::unavailable(format!(
                "the layout {identifier} is not loaded in the answering process"
            )));
        }
        let key = layout as usize;
        let mut maps = MAPS.lock().expect("the layouts' lock is never poisoned");
        if let Some(keys) = maps.as_ref().and_then(|maps| maps.get(&key)) {
            return Ok(Layout {
                layout: identifier,
                source: source.to_string(),
                keys: keys.clone(),
            });
        }
        let keys = read(layout);
        if !has_plain_space(&keys) {
            return Err(RpcError::unavailable(format!(
                "the layout {identifier}'s Space types no space; a dead key may be pending"
            )));
        }
        maps.get_or_insert_with(HashMap::new)
            .insert(key, keys.clone());
        Ok(Layout {
            layout: identifier,
            source: source.to_string(),
            keys,
        })
    }

    fn read(layout: HKL) -> Vec<Key> {
        let mut keys = Vec::new();
        for scan in SCAN_CODES {
            // SAFETY: no memory requirements.
            let vk = unsafe { MapVirtualKeyExW(u32::from(scan), MAPVK_VSC_TO_VK_EX, layout) };
            let Ok(vk) = u8::try_from(vk) else { continue };
            if vk == 0 || vk == 0xFF {
                continue;
            }
            for (shift, altgr) in [(false, false), (true, false), (false, true), (true, true)] {
                let mut state = [0u8; 256];
                if shift {
                    for down in [VK_SHIFT, VK_LSHIFT] {
                        state[usize::from(down)] = 0x80;
                    }
                }
                if altgr {
                    for down in [VK_CONTROL, VK_LCONTROL, VK_MENU, VK_RMENU] {
                        state[usize::from(down)] = 0x80;
                    }
                }
                let mut buffer = [0u16; 8];
                // SAFETY: the state is 256 bytes and the buffer 8 units.
                let written = unsafe {
                    ToUnicodeEx(
                        u32::from(vk),
                        u32::from(scan),
                        state.as_ptr(),
                        buffer.as_mut_ptr(),
                        buffer.len() as i32,
                        4,
                        layout,
                    )
                };
                if let Some((text, dead)) = text(written, &buffer) {
                    keys.push(Key {
                        scan,
                        vk,
                        shift,
                        altgr,
                        text,
                        dead,
                    });
                }
            }
        }
        keys
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn key(scan: u16, text: &str) -> Key {
        Key {
            scan,
            vk: 0x20,
            shift: false,
            altgr: false,
            text: text.to_string(),
            dead: false,
        }
    }

    #[test]
    fn keeps_one_unit_and_marks_a_dead_key() {
        assert_eq!(text(1, &[u16::from(b'a')]), Some(("a".to_string(), false)));
        assert_eq!(text(-1, &[0x5E]), Some(("^".to_string(), true)));
        assert_eq!(text(2, &[0x61, 0x62]), None);
        assert_eq!(text(0, &[0]), None);
        assert_eq!(text(1, &[0x1B]), None);
        assert_eq!(text(1, &[0xD800]), None);
    }

    #[test]
    fn a_map_without_a_plain_space_is_none() {
        assert!(has_plain_space(&[key(0x39, " ")]));
        assert!(!has_plain_space(&[key(0x39, "^")]));
        assert!(!has_plain_space(&[key(0x1E, " ")]));
    }

    #[test]
    fn the_scan_codes_are_the_main_block() {
        assert!(
            SCAN_CODES.contains(&0x56) && SCAN_CODES.contains(&0x73) && SCAN_CODES.contains(&0x39)
        );
        assert!(
            !SCAN_CODES.contains(&0x01)
                && !SCAN_CODES.contains(&0x1C)
                && !SCAN_CODES.contains(&0x3B)
        );
    }

    #[cfg(not(windows))]
    #[test]
    fn other_systems_answer_unavailable() {
        assert_eq!(layout().unwrap_err().code, RpcError::UNAVAILABLE);
    }
}
