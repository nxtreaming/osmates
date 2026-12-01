// The controls of the user's windows, through the session helper: UI Automation in Windows (ADR-0058), AX in macOS
// (ADR-0081) and AT-SPI on a Linux desktop (ADR-0146). `accessibility/tree` lists them in one flat preorder array,
// each with a ref; `accessibility/act` acts on a ref. The walk, refs and AT-SPI's rules are the library's (tree.rs).

#[cfg(any(target_os = "macos", test))]
pub mod ax;
#[cfg(target_os = "linux")]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
pub mod queue;
#[cfg(any(windows, test))]
pub mod uia;
#[cfg(test)]
pub mod walk_tests;
#[cfg(windows)]
pub mod windows;

#[cfg(test)]
pub use osmates_agent::tree::refs;
pub use osmates_agent::tree::{ActParams, TreeParams};
#[cfg(any(windows, target_os = "macos", test))]
pub use osmates_agent::tree::{Action, Scope};

// The macOS integration base pins helper/macos.rs, which imports these from here.
#[cfg(target_os = "macos")]
pub mod walk {
    pub use osmates_agent::tree::walk::{Job, KEEP};
}

use serde_json::Value;

use crate::protocol::RpcError;

pub fn tree(params: TreeParams) -> Result<Value, RpcError> {
    params.check()?;
    let timeout = params.timeout_ms;
    ask("tree", serde_json::to_value(&params)?, timeout)
}

pub fn act(params: ActParams) -> Result<Value, RpcError> {
    params.check()?;
    let timeout = params.timeout_ms;
    ask("act", serde_json::to_value(&params)?, timeout)
}

// A lock or a prompt keeps the refs the helper holds: in Windows and Linux the request answers -32008 before it reaches
// the helper, and in macOS the helper answers it, since no public API tells a daemon the screen is locked.
#[cfg(windows)]
fn ask(method: &str, params: Value, timeout_ms: u64) -> Result<Value, RpcError> {
    crate::session::require_unlocked()?;
    crate::session::require_user_desktop()?;
    let wait = helper_wait(timeout_ms);
    match crate::helper::Resident::current()?.call(method, params, &[], wait) {
        Ok((result, _)) => Ok(result),
        Err(error) if error.code == RpcError::SYSTEM_ERROR => {
            crate::session::require_unlocked()?;
            crate::session::require_user_desktop()?;
            Err(error)
        }
        Err(error) => Err(error),
    }
}

#[cfg(target_os = "macos")]
fn ask(method: &str, params: Value, timeout_ms: u64) -> Result<Value, RpcError> {
    let wait = helper_wait(timeout_ms);
    let (result, _) = crate::helper::Resident::current(wait)?.call(method, params, &[], wait)?;
    Ok(result)
}

// seat0's screen, checked at every request; the helper runs as its user (ADR-0146 point 2 and 3).
#[cfg(target_os = "linux")]
fn ask(method: &str, params: Value, timeout_ms: u64) -> Result<Value, RpcError> {
    let deadline = std::time::Instant::now() + SCREEN_WAIT;
    let at_screen = crate::desktop::screen(deadline)?;
    let screen = desktop_screen(at_screen, || {
        crate::desktop::display_manager_enabled(deadline)
    })?;
    let (result, _) =
        crate::helper::linux::helpers().ask(&screen, method, params, helper_wait(timeout_ms))?;
    Ok(result)
}

#[cfg(target_os = "linux")]
const SCREEN_WAIT: std::time::Duration = std::time::Duration::from_secs(2);

fn helper_wait(timeout_ms: u64) -> std::time::Duration {
    std::time::Duration::from_millis(timeout_ms) + std::time::Duration::from_secs(3)
}

#[cfg(any(target_os = "linux", all(test, unix)))]
pub const NO_DESKTOP: &str = "a Linux guest without a desktop has no accessibility tree";
#[cfg(any(target_os = "linux", all(test, unix)))]
pub const NO_SESSION_BUS: &str = "the desktop has no session bus; it needs dbus-user-session";

// A user's graphical session at seat0, or why there is no tree: -32007 without a desktop, -32008 at a login screen or
// before the autologin while a display manager is enabled.
#[cfg(any(target_os = "linux", all(test, unix)))]
pub fn desktop_screen(
    at_screen: crate::desktop::AtScreen,
    display_manager: impl FnOnce() -> bool,
) -> Result<crate::desktop::Screen, RpcError> {
    use crate::desktop::AtScreen;
    match at_screen {
        AtScreen::User(screen) => Ok(screen),
        AtScreen::Greeter => Err(crate::desktop::login_screen()),
        AtScreen::Nobody if display_manager() => Err(RpcError::not_signed_in(None)),
        AtScreen::Nobody => Err(RpcError::unavailable(NO_DESKTOP)),
    }
}

// The session's environment names its bus, from the socket at /run/user/<uid>/bus or the user's manager.
#[cfg(any(target_os = "linux", all(test, unix)))]
pub fn session_bus(
    environment: &std::collections::BTreeMap<String, String>,
) -> Result<(), RpcError> {
    if environment.contains_key("DBUS_SESSION_BUS_ADDRESS") {
        Ok(())
    } else {
        Err(RpcError::unavailable(NO_SESSION_BUS))
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::desktop::{AtScreen, Screen, SessionType};
    use std::collections::BTreeMap;

    fn xfce(locked: bool) -> Screen {
        Screen {
            user: "dat".into(),
            session_type: SessionType::X11,
            display: Some(":0".into()),
            session: "2".into(),
            locked,
        }
    }

    #[test]
    fn a_linux_guest_without_a_desktop_has_no_tree() {
        let error = desktop_screen(AtScreen::Nobody, || false).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert_eq!(error.message, NO_DESKTOP);
    }

    #[test]
    fn nobody_at_a_linux_screen_is_32008() {
        let before_autologin = desktop_screen(AtScreen::Nobody, || true).unwrap_err();
        assert_eq!(
            (before_autologin.code, before_autologin.data),
            (RpcError::NOT_SIGNED_IN, None)
        );
        let greeter = desktop_screen(AtScreen::Greeter, || unreachable!()).unwrap_err();
        assert_eq!(greeter.code, RpcError::NOT_SIGNED_IN);
        assert_eq!(greeter.message, crate::desktop::LOGIN_SCREEN);
        assert_eq!(greeter.data.unwrap()["loginScreen"], true);
        assert_eq!(
            desktop_screen(AtScreen::User(xfce(false)), || unreachable!()).unwrap(),
            xfce(false)
        );
    }

    #[test]
    fn a_desktop_without_a_session_bus_says_so() {
        let error = session_bus(&BTreeMap::new()).unwrap_err();
        assert_eq!(
            (error.code, error.message.as_str()),
            (RpcError::UNAVAILABLE, NO_SESSION_BUS)
        );
        let with = BTreeMap::from([(
            "DBUS_SESSION_BUS_ADDRESS".to_string(),
            "unix:path=/run/user/501/bus".to_string(),
        )]);
        assert!(session_bus(&with).is_ok());
    }
}
