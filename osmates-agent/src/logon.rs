// Focus and layout at Windows' login and lock screens, from a LocalSystem helper on Winlogon (ADR-0145, ADR-0115).

#[cfg(any(windows, test))]
use std::sync::atomic::{AtomicBool, Ordering};
#[cfg(windows)]
use std::time::{Duration, Instant};

#[cfg(any(windows, test))]
use osmates_agent::logon_wire::Focus;
use osmates_agent::logon_wire::{Answer, Params};

use crate::protocol::RpcError;

#[cfg(not(windows))]
pub fn focus(params: Params) -> Result<Answer, RpcError> {
    params.check()?;
    Err(RpcError::unavailable(
        "the agent reads the login screen in Windows guests only",
    ))
}

#[cfg(windows)]
pub fn focus(params: Params) -> Result<Answer, RpcError> {
    let params = params.check()?;
    let _reading = Turn::read()?;
    let Some(session) = crate::session::console_session() else {
        return Ok(Answer {
            focus: Focus::Nothing,
        });
    };
    let focus = crate::helper::read_login_focus(session, params)?;
    Ok(Answer { focus })
}

// The login screen's layout, read where LogonUI's layouts are loaded: the service's session 0 has its own (ADR-0115).
#[cfg(windows)]
pub fn keyboard() -> Result<crate::keyboard::Layout, RpcError> {
    let _reading = Turn::read()?;
    let session = crate::session::console_session().ok_or_else(|| RpcError::not_signed_in(None))?;
    crate::helper::read_login_keyboard(session)
}

// Each read and each display change starts a LocalSystem process on the secure desktop, so one of each runs at a
// time; a display change does not hold up a sign-in's reads (ADR-0190).
#[cfg(any(windows, test))]
static READING: AtomicBool = AtomicBool::new(false);
#[cfg(any(windows, test))]
static CHANGING: AtomicBool = AtomicBool::new(false);

#[cfg(any(windows, test))]
pub struct Turn(&'static AtomicBool);

#[cfg(any(windows, test))]
impl Turn {
    fn read() -> Result<Turn, RpcError> {
        Turn::take(&READING, "another read of the login screen is running")
    }

    pub fn change() -> Result<Turn, RpcError> {
        Turn::take(
            &CHANGING,
            "another display change on the Winlogon desktop is running",
        )
    }

    fn take(held: &'static AtomicBool, busy: &str) -> Result<Turn, RpcError> {
        held.compare_exchange(false, true, Ordering::Acquire, Ordering::Relaxed)
            .map(|_| Turn(held))
            .map_err(|_| RpcError::new(RpcError::BUSY, busy))
    }
}

#[cfg(any(windows, test))]
impl Drop for Turn {
    fn drop(&mut self) {
        self.0.store(false, Ordering::Release);
    }
}

#[cfg(any(windows, test))]
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Focused {
    pub password: bool,
    // An edit control whose value is not read-only, as a user name box.
    pub text: bool,
    pub enabled: bool,
    pub offscreen: bool,
    pub pid: u32,
}

// Only LogonUI's element counts, not consent.exe's on the same desktop; names and ids are localized, IsPassword and
// the control type are not.
#[cfg(any(windows, test))]
pub fn classify(input_desktop: Option<&str>, focused: Option<Focused>, logon_ui: &[u32]) -> Focus {
    if !input_desktop.is_some_and(|name| name.eq_ignore_ascii_case("Winlogon")) {
        return Focus::Nothing;
    }
    match focused {
        Some(focused) if logon_ui.contains(&focused.pid) => {
            if !focused.enabled || focused.offscreen {
                Focus::OtherControl
            } else if focused.password {
                Focus::PasswordBox
            } else if focused.text {
                Focus::TextBox
            } else {
                Focus::OtherControl
            }
        }
        _ => Focus::Nothing,
    }
}

#[cfg(windows)]
const EVERY: Duration = Duration::from_millis(100);

// In the login screen's helper, whose request checked the wait.
#[cfg(windows)]
pub fn watch(params: Params) -> Result<Focus, RpcError> {
    use osmates_agent::tree::walk::{Fault, Role};
    let until = Instant::now() + Duration::from_millis(u64::from(params.wait_ms));
    let mut uia = crate::accessibility::windows::Uia::new()
        .map_err(|error| RpcError::failed(format!("cannot start UI Automation: {error}")))?;
    let session = own_session()?;
    let mut logon_ui = logon_ui_in(session)?;
    loop {
        let desktop = input_desktop();
        let focused = match uia.focused() {
            Ok(props) => props.map(|props| Focused {
                password: props.password,
                text: props.role == Role::Textbox && !props.marks.read_only,
                enabled: props.enabled,
                offscreen: props.offscreen,
                pid: props.process,
            }),
            // LogonUI does not answer while it starts.
            Err(Fault::TimedOut | Fault::Gone) => None,
            Err(fault) => {
                return Err(RpcError::failed(format!(
                    "UI Automation cannot read the focused element: {fault:?}"
                )));
            }
        };
        // LogonUI starts again between a sign-out and the next login screen.
        if focused.is_some_and(|focused| !logon_ui.contains(&focused.pid)) {
            logon_ui = logon_ui_in(session)?;
        }
        let focus = classify(desktop.as_deref(), focused, &logon_ui);
        let now = Instant::now();
        // The host decides whether a box other than the password box will do.
        if matches!(focus, Focus::PasswordBox | Focus::TextBox) || now >= until {
            return Ok(focus);
        }
        std::thread::sleep(EVERY.min(until - now));
    }
}

#[cfg(windows)]
fn own_session() -> Result<u32, RpcError> {
    use windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId;
    let mut session = 0;
    // SAFETY: `session` is valid for the call.
    if unsafe { ProcessIdToSessionId(std::process::id(), &mut session) } == 0 {
        return Err(RpcError::system(
            "cannot read the helper's session",
            &std::io::Error::last_os_error(),
        ));
    }
    Ok(session)
}

#[cfg(windows)]
fn logon_ui_in(session: u32) -> Result<Vec<u32>, RpcError> {
    crate::session::pids_of("LogonUI.exe", session)
        .map_err(|error| RpcError::system("cannot list the processes", &error))
}

// None when the input desktop cannot be opened, as while it changes.
#[cfg(windows)]
pub fn input_desktop() -> Option<String> {
    use windows_sys::Win32::System::StationsAndDesktops::{
        CloseDesktop, DESKTOP_READOBJECTS, OpenInputDesktop,
    };
    // SAFETY: no memory requirements; the handle is closed below.
    let desktop = unsafe { OpenInputDesktop(0, 0, DESKTOP_READOBJECTS) };
    if desktop.is_null() {
        return None;
    }
    let name = desktop_name(desktop);
    // SAFETY: the desktop is open and owned here.
    unsafe { CloseDesktop(desktop) };
    name
}

// The desktop the calling thread is on, which the helper's launch named.
#[cfg(windows)]
pub fn own_desktop() -> Option<String> {
    use windows_sys::Win32::System::StationsAndDesktops::GetThreadDesktop;
    use windows_sys::Win32::System::Threading::GetCurrentThreadId;
    // SAFETY: no memory requirements; the handle needs no closing.
    let desktop = unsafe { GetThreadDesktop(GetCurrentThreadId()) };
    if desktop.is_null() {
        return None;
    }
    desktop_name(desktop)
}

#[cfg(windows)]
fn desktop_name(desktop: windows_sys::Win32::System::StationsAndDesktops::HDESK) -> Option<String> {
    use windows_sys::Win32::System::StationsAndDesktops::{GetUserObjectInformationW, UOI_NAME};
    let mut name = [0u16; 64];
    let mut needed = 0;
    // SAFETY: the desktop is open and `name` holds its size in bytes.
    let read = unsafe {
        GetUserObjectInformationW(
            desktop,
            UOI_NAME,
            name.as_mut_ptr().cast(),
            size_of_val(&name) as u32,
            &mut needed,
        )
    } != 0;
    read.then(|| {
        let length = name
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(name.len());
        String::from_utf16_lossy(&name[..length])
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    const LOGON_UI: u32 = 704;

    fn element(password: bool, enabled: bool, offscreen: bool, pid: u32) -> Option<Focused> {
        Some(Focused {
            password,
            text: password,
            enabled,
            offscreen,
            pid,
        })
    }

    fn text_box(enabled: bool, offscreen: bool, pid: u32) -> Option<Focused> {
        Some(Focused {
            password: false,
            text: true,
            enabled,
            offscreen,
            pid,
        })
    }

    #[test]
    fn classifies_the_login_screens_focus() {
        let logon_ui = [LOGON_UI, 1220];
        let box_ = element(true, true, false, LOGON_UI);
        assert_eq!(
            classify(Some("Winlogon"), box_, &logon_ui),
            Focus::PasswordBox
        );
        assert_eq!(
            classify(
                Some("WINLOGON"),
                element(true, true, false, 1220),
                &logon_ui
            ),
            Focus::PasswordBox,
            "the desktop's name compares without case"
        );
        assert_eq!(
            classify(Some("Winlogon"), text_box(true, false, LOGON_UI), &logon_ui),
            Focus::TextBox,
            "a user name box"
        );
        for (other, why) in [
            (element(true, false, false, LOGON_UI), "disabled"),
            (element(true, true, true, LOGON_UI), "offscreen"),
            (element(false, true, false, LOGON_UI), "a button"),
            (text_box(false, false, LOGON_UI), "a disabled text box"),
            (text_box(true, true, LOGON_UI), "an offscreen text box"),
        ] {
            assert_eq!(
                classify(Some("Winlogon"), other, &logon_ui),
                Focus::OtherControl,
                "{why}"
            );
        }
        assert_eq!(
            classify(
                Some("Winlogon"),
                element(true, true, false, 3300),
                &logon_ui
            ),
            Focus::Nothing,
            "consent.exe's password box"
        );
        assert_eq!(
            classify(Some("Winlogon"), text_box(true, false, 3300), &logon_ui),
            Focus::Nothing,
            "consent.exe's user name box"
        );
        assert_eq!(classify(Some("Default"), box_, &logon_ui), Focus::Nothing);
        assert_eq!(classify(None, box_, &logon_ui), Focus::Nothing);
        assert_eq!(classify(Some("Winlogon"), None, &logon_ui), Focus::Nothing);
        assert_eq!(classify(Some("Winlogon"), box_, &[]), Focus::Nothing);
    }

    #[cfg(not(windows))]
    #[test]
    fn login_focus_is_unavailable_outside_windows() {
        let error = focus(Params { wait_ms: 3000 }).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert_eq!(
            focus(Params { wait_ms: 10001 }).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
    }

    #[test]
    fn one_read_and_one_display_change_at_a_time() {
        let first = Turn::read().unwrap();
        assert_eq!(Turn::read().err().unwrap().code, RpcError::BUSY);
        let change = Turn::change().expect("a change beside a sign-in's read");
        let busy = Turn::change().err().unwrap();
        assert_eq!(
            (busy.code, busy.message.as_str()),
            (
                RpcError::BUSY,
                "another display change on the Winlogon desktop is running"
            )
        );
        drop(first);
        assert!(Turn::read().is_ok());
        assert_eq!(Turn::change().err().unwrap().code, RpcError::BUSY);
        drop(change);
        assert!(Turn::change().is_ok());
    }

    // As LocalSystem outside the agent's job, with the login screen's password box shown (CONTRIBUTING).
    #[cfg(windows)]
    #[test]
    #[ignore]
    fn reads_the_password_box_as_localsystem() {
        let started = Instant::now();
        let answer = focus(Params { wait_ms: 5000 }).unwrap();
        assert_eq!(
            answer.focus,
            Focus::PasswordBox,
            "after {:?}",
            started.elapsed()
        );
        assert!(started.elapsed() < Duration::from_secs(15));
    }
}
