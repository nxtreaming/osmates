#[cfg(target_os = "macos")]
use std::ffi::c_void;
#[cfg(any(target_os = "macos", windows))]
use std::io;
#[cfg(any(target_os = "macos", windows))]
use std::ptr;
#[cfg(target_os = "linux")]
use std::time::{Duration, Instant};

use serde::Serialize;

use crate::protocol::RpcError;

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct State {
    pub graphical: bool,
    pub user: Option<String>,
    pub login_screen: bool,
    pub locked: Option<bool>,
    pub dialogs: Vec<&'static str>,
    // Windows' local time less UTC, in seconds, which the host keeps the machine's clock at (ADR-0065).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub utc_offset: Option<i32>,
    // Whether macOS lets the console user's session helper use accessibility features, asked of it now (ADR-0081).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub accessibility: Option<&'static str>,
    // The bytes of memory macOS can use, hw.memsize_usable: some updates inside a guest leave it a fraction of the
    // machine's (ADR-0177).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usable_memory: Option<u64>,
}

#[cfg(target_os = "macos")]
pub fn read() -> Result<State, RpcError> {
    let console = console_user();
    // SecurityAgent asks for an administrator's password, and quits some seconds after the prompt closes. The
    // system's other alerts, as when an app asks to use protected files, come from a process that stays.
    let authorizing = running("SecurityAgent")
        .map_err(|error| RpcError::system("cannot list the processes", &error))?;
    let allowed = console
        .as_ref()
        .and_then(|(name, uid)| crate::helper::macos::allowed(*uid, name));
    let user = console.map(|(name, _)| name);
    Ok(State {
        graphical: true,
        login_screen: user.is_none(),
        user,
        // No public API tells a daemon whether the screen is locked.
        locked: None,
        dialogs: if authorizing {
            vec!["authorization"]
        } else {
            Vec::new()
        },
        utc_offset: None,
        accessibility: permission(allowed),
        usable_memory: usable_memory(),
    })
}

#[cfg(target_os = "macos")]
fn usable_memory() -> Option<u64> {
    let mut bytes = 0u64;
    let mut length = size_of::<u64>();
    // SAFETY: `bytes` holds `length` bytes, and the name is NUL-terminated.
    let found = unsafe {
        libc::sysctlbyname(
            c"hw.memsize_usable".as_ptr(),
            (&raw mut bytes).cast(),
            &mut length,
            ptr::null_mut(),
            0,
        )
    } == 0;
    usable(found.then_some((bytes, length)))
}

// A value that is not a whole u64, or zero, says nothing.
#[cfg(any(target_os = "macos", test))]
fn usable(read: Option<(u64, usize)>) -> Option<u64> {
    read.filter(|&(bytes, length)| length == size_of::<u64>() && bytes > 0)
        .map(|(bytes, _)| bytes)
}

// None without a helper to ask.
#[cfg(any(target_os = "macos", test))]
fn permission(allowed: Option<bool>) -> Option<&'static str> {
    allowed.map(|allowed| if allowed { "allowed" } else { "notAllowed" })
}

#[cfg(target_os = "macos")]
#[link(name = "SystemConfiguration", kind = "framework")]
unsafe extern "C" {
    fn SCDynamicStoreCopyConsoleUser(
        store: *const c_void,
        uid: *mut libc::uid_t,
        gid: *mut libc::gid_t,
    ) -> *const c_void;
}

// The account signed in at the screen; the login window has an account of its own (Apple QA1133).
#[cfg(target_os = "macos")]
pub fn console_user() -> Option<(String, libc::uid_t)> {
    let (mut uid, mut gid) = (0, 0);
    // SAFETY: a null store opens a session for the call; the name comes back owned.
    let name = unsafe {
        crate::cf::Cf::owned(SCDynamicStoreCopyConsoleUser(
            ptr::null(),
            &mut uid,
            &mut gid,
        ))
    }?
    .text()?;
    (name != "loginwindow").then_some((name, uid))
}

#[cfg(target_os = "macos")]
fn running(program: &str) -> io::Result<bool> {
    // SAFETY: a null buffer asks for the number of processes.
    let count = unsafe { libc::proc_listallpids(ptr::null_mut(), 0) };
    if count < 0 {
        return Err(io::Error::last_os_error());
    }
    // Room for processes that start between the two calls.
    let mut pids = vec![0 as libc::pid_t; count as usize + 64];
    let size = std::mem::size_of_val(pids.as_slice()) as libc::c_int;
    // SAFETY: `pids` holds `size` bytes.
    let count = unsafe { libc::proc_listallpids(pids.as_mut_ptr().cast(), size) };
    if count < 0 {
        return Err(io::Error::last_os_error());
    }
    pids.truncate(count as usize);
    Ok(pids.into_iter().any(|pid| {
        let mut name = [0u8; 64];
        // SAFETY: `name` holds `name.len()` bytes.
        let length = unsafe { libc::proc_name(pid, name.as_mut_ptr().cast(), name.len() as u32) };
        length > 0 && &name[..length as usize] == program.as_bytes()
    }))
}

// The host waits as long for a heartbeat's answer (ADR-0071): a helper that has not answered by then holds no thread.
#[cfg(target_os = "linux")]
const LINUX_WAIT: Duration = Duration::from_secs(5 * 60);

// logind's view of the first seat, where a graphical session runs on the machine's display.
#[cfg(target_os = "linux")]
pub fn read() -> Result<State, RpcError> {
    let deadline = Instant::now() + LINUX_WAIT;
    let session = loginctl(
        &["show-seat", "seat0", "-p", "ActiveSession", "--value"],
        deadline,
    )
    .filter(|session| !session.is_empty());
    let properties = match &session {
        Some(session) => loginctl(
            &[
                "show-session",
                session,
                "-p",
                "Name",
                "-p",
                "Class",
                "-p",
                "Type",
                "-p",
                "State",
                "-p",
                "Remote",
                "-p",
                "LockedHint",
            ],
            deadline,
        )
        .unwrap_or_default(),
        None => String::new(),
    };
    Ok(linux_state(
        &properties,
        crate::desktop::display_manager_enabled(deadline),
    ))
}

// A guest whose display manager is enabled is graphical from the agent's first answer: a login screen until its
// greeter or autologin's session is active (ADR-0136). logind makes a session seat0's active one while it still opens,
// before the user's manager has started: its user is named once desktop programs can run as them.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn linux_state(properties: &str, display_manager: bool) -> State {
    let property = |name: &str| {
        properties
            .lines()
            .find_map(|line| line.strip_prefix(name)?.strip_prefix('='))
    };
    let session_graphical = matches!(property("Type"), Some("x11" | "wayland" | "mir"));
    let graphical = session_graphical || display_manager;
    let user = match crate::desktop::at_screen_of(properties) {
        crate::desktop::AtScreen::User(screen) => Some(screen.user),
        _ => None,
    };
    let locked = match property("LockedHint") {
        Some("yes") if user.is_some() => Some(true),
        Some("no") if user.is_some() => Some(false),
        _ => None,
    };
    State {
        graphical,
        login_screen: graphical && user.is_none(),
        user,
        locked,
        dialogs: Vec::new(),
        utc_offset: None,
        accessibility: None,
        usable_memory: None,
    }
}

#[cfg(target_os = "linux")]
pub fn loginctl(arguments: &[&str], deadline: Instant) -> Option<String> {
    let mut argv = vec!["loginctl"];
    argv.extend_from_slice(arguments);
    crate::desktop::run_within(&argv, deadline)
        .ok()
        .map(|output| output.trim().to_string())
}

#[cfg(windows)]
pub fn read() -> Result<State, RpcError> {
    let mut state = match console_session() {
        None => on_screen(None, None, false, false),
        Some(session) => {
            let (user, locked, attached) = session_user(session)
                .map_err(|error| RpcError::system("cannot read the console session", &error))?;
            let [logon_ui, elevating] = running_in(["LogonUI.exe", "consent.exe"], session)
                .map_err(|error| RpcError::system("cannot list the processes", &error))?;
            on_screen(user, locked, logon_ui && attached, elevating)
        }
    };
    state.utc_offset = crate::clock::utc_offset();
    Ok(state)
}

// The login screen as session/state reports it, for a display change there (ADR-0190).
#[cfg(windows)]
pub fn login_screen_shows(session: u32) -> Result<bool, RpcError> {
    let (user, locked, attached) = session_user(session)
        .map_err(|error| RpcError::system("cannot read the console session", &error))?;
    let [logon_ui] = running_in(["LogonUI.exe"], session)
        .map_err(|error| RpcError::system("cannot list the processes", &error))?;
    Ok(on_screen(user, locked, logon_ui && attached, false).login_screen)
}

// LogonUI draws the login and lock screens. Before it runs, as while Windows sets up a clone's new devices and
// restarts, nobody is signed in and no login screen shows either, so nothing typed would reach one. A sign-out leaves
// its session's LogonUI drawing "Signing out" without a user, unlocked, for a moment before the console moves to a new
// session; a login screen's session is locked.
#[cfg(any(windows, test))]
fn on_screen(user: Option<String>, locked: Option<bool>, logon_ui: bool, elevating: bool) -> State {
    State {
        graphical: true,
        login_screen: user.is_none() && logon_ui && locked != Some(false),
        locked: user.as_ref().and(locked),
        user,
        dialogs: if elevating {
            vec!["elevation"]
        } else {
            Vec::new()
        },
        utc_offset: None,
        accessibility: None,
        usable_memory: None,
    }
}

// Windows denies the clipboard to the user's desktop while the screen is locked, with the error it gives while
// another program has the clipboard open.
#[cfg(any(windows, test))]
fn unlocked(user: Option<&str>, locked: Option<bool>) -> Result<(), RpcError> {
    match (user, locked) {
        (Some(user), Some(true)) => Err(RpcError::screen_locked(user)),
        _ => Ok(()),
    }
}

#[cfg(windows)]
pub fn require_unlocked() -> Result<(), RpcError> {
    let Some(session) = console_session() else {
        return Ok(());
    };
    let (user, locked, _) = session_user(session)
        .map_err(|error| RpcError::system("cannot read the console session", &error))?;
    unlocked(user.as_deref(), locked)
}

// While consent.exe runs in the console session, the secure desktop shows its prompt, which no program of the user's
// can read; the user's own desktop shows nothing of it (ADR-0058).
#[cfg(any(windows, test))]
fn on_user_desktop(user: Option<&str>, elevating: bool) -> Result<(), RpcError> {
    match (user, elevating) {
        (Some(user), true) => Err(RpcError::prompt_shows(user)),
        _ => Ok(()),
    }
}

#[cfg(windows)]
pub fn require_user_desktop() -> Result<(), RpcError> {
    let Some(session) = console_session() else {
        return Ok(());
    };
    let (user, _, _) = session_user(session)
        .map_err(|error| RpcError::system("cannot read the console session", &error))?;
    let [elevating] = running_in(["consent.exe"], session)
        .map_err(|error| RpcError::system("cannot list the processes", &error))?;
    on_user_desktop(user.as_deref(), elevating)
}

// None while no session is attached to the console, as when one user switches to another.
#[cfg(windows)]
pub fn console_session() -> Option<u32> {
    // SAFETY: no memory requirements.
    let session =
        unsafe { windows_sys::Win32::System::RemoteDesktop::WTSGetActiveConsoleSessionId() };
    (session != u32::MAX).then_some(session)
}

// The session's user, whether it is locked, and whether it still has the console. LogonUI also runs while a session is
// locked, so only its flags tell. A session that a sign-out ends is disconnected and then down for a moment, and its
// LogonUI still runs, after the console has left it.
#[cfg(windows)]
fn session_user(session: u32) -> io::Result<(Option<String>, Option<bool>, bool)> {
    use windows_sys::Win32::System::RemoteDesktop::{
        WTS_CURRENT_SERVER_HANDLE, WTS_SESSIONSTATE_LOCK, WTS_SESSIONSTATE_UNLOCK, WTSActive,
        WTSConnectQuery, WTSConnected, WTSFreeMemory, WTSINFOEXW, WTSQuerySessionInformationW,
        WTSSessionInfoEx,
    };
    let mut buffer = ptr::null_mut();
    let mut size = 0;
    // SAFETY: the buffer is released with WTSFreeMemory below.
    let queried = unsafe {
        WTSQuerySessionInformationW(
            WTS_CURRENT_SERVER_HANDLE,
            session,
            WTSSessionInfoEx,
            &mut buffer,
            &mut size,
        )
    } != 0;
    if !queried {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: for WTSSessionInfoEx the buffer holds a WTSINFOEXW, whose only level is 1.
    let info = unsafe { (*buffer.cast::<WTSINFOEXW>()).Data.WTSInfoExLevel1 };
    // SAFETY: the buffer came from WTSQuerySessionInformationW and is released once.
    unsafe { WTSFreeMemory(buffer.cast()) };
    let name = wide_text(&info.UserName);
    let locked = match info.SessionFlags as u32 {
        WTS_SESSIONSTATE_LOCK => Some(true),
        WTS_SESSIONSTATE_UNLOCK => Some(false),
        _ => None,
    };
    let attached = [WTSActive, WTSConnected, WTSConnectQuery].contains(&info.SessionState);
    Ok(((!name.is_empty()).then_some(name), locked, attached))
}

// Each process of a snapshot, by its id and its executable's name, until `each` breaks.
#[cfg(windows)]
fn processes(mut each: impl FnMut(u32, &str) -> std::ops::ControlFlow<()>) -> io::Result<()> {
    use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::System::Diagnostics::ToolHelp::{
        CreateToolhelp32Snapshot, PROCESSENTRY32W, Process32FirstW, Process32NextW,
        TH32CS_SNAPPROCESS,
    };
    // SAFETY: no memory requirements; the snapshot is closed below.
    let snapshot = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
    if snapshot == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    let mut entry = PROCESSENTRY32W {
        dwSize: size_of::<PROCESSENTRY32W>() as u32,
        ..Default::default()
    };
    // SAFETY: the snapshot is open, and `entry` says its size.
    let mut more = unsafe { Process32FirstW(snapshot, &mut entry) } != 0;
    while more && each(entry.th32ProcessID, &wide_text(&entry.szExeFile)).is_continue() {
        // SAFETY: as above.
        more = unsafe { Process32NextW(snapshot, &mut entry) } != 0;
    }
    // SAFETY: the snapshot is open and owned here.
    unsafe { CloseHandle(snapshot) };
    Ok(())
}

#[cfg(windows)]
fn running_in<const N: usize>(programs: [&str; N], session: u32) -> io::Result<[bool; N]> {
    use std::ops::ControlFlow;
    use windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId;
    let mut found = [false; N];
    processes(|process, name| {
        if let Some(index) = programs
            .iter()
            .position(|program| name.eq_ignore_ascii_case(program))
        {
            let mut process_session = 0;
            // SAFETY: `process_session` is valid for the call.
            found[index] |= unsafe { ProcessIdToSessionId(process, &mut process_session) } != 0
                && process_session == session;
        }
        if found.iter().all(|&found| found) {
            ControlFlow::Break(())
        } else {
            ControlFlow::Continue(())
        }
    })?;
    Ok(found)
}

#[cfg(windows)]
pub fn pids_of(program: &str, session: u32) -> io::Result<Vec<u32>> {
    use windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId;
    let mut pids = Vec::new();
    processes(|process, name| {
        let mut process_session = 0;
        // SAFETY: `process_session` is valid for the call.
        if name.eq_ignore_ascii_case(program)
            && unsafe { ProcessIdToSessionId(process, &mut process_session) } != 0
            && process_session == session
        {
            pids.push(process);
        }
        std::ops::ControlFlow::Continue(())
    })?;
    Ok(pids)
}

// Every process's executable name, also of those that cannot be opened, such as dwm.exe.
#[cfg(windows)]
pub fn process_names() -> io::Result<std::collections::HashMap<u32, String>> {
    let mut names = std::collections::HashMap::new();
    processes(|process, name| {
        names.insert(process, name.to_string());
        std::ops::ControlFlow::Continue(())
    })?;
    Ok(names)
}

#[cfg(windows)]
fn wide_text(text: &[u16]) -> String {
    let length = text
        .iter()
        .position(|&unit| unit == 0)
        .unwrap_or(text.len());
    String::from_utf16_lossy(&text[..length])
}

// Who a desktop program may run as, decided apart from the system calls so it is tested on macOS. The identity comes
// from one token, so a sign-out between two reads cannot mismatch the name and the SID.
#[cfg(any(windows, test))]
pub struct Screen {
    pub sid: Vec<u8>,
    pub name: String,
}

#[cfg(any(windows, test))]
pub fn decide(at_screen: Option<&Screen>, requested: Option<&[u8]>) -> Result<(), RpcError> {
    let Some(screen) = at_screen else {
        return Err(RpcError::not_signed_in(None));
    };
    match requested {
        Some(sid) if sid != screen.sid.as_slice() => {
            Err(RpcError::not_signed_in(Some(&screen.name)))
        }
        _ => Ok(()),
    }
}

// An account Windows does not know is -32602; nobody or another user at the screen is -32008.
#[cfg(windows)]
pub fn screen(
    expected: Option<&str>,
) -> Result<(std::os::windows::io::OwnedHandle, Screen), RpcError> {
    let requested = expected.map(resolve_account).transpose()?;
    let Some((token, at_screen)) = console_identity()? else {
        decide(None, requested.as_deref())?;
        unreachable!("decide with no screen is an error");
    };
    decide(Some(&at_screen), requested.as_deref())?;
    Ok((token, at_screen))
}

#[cfg(windows)]
fn console_identity() -> Result<Option<(std::os::windows::io::OwnedHandle, Screen)>, RpcError> {
    use std::os::windows::io::{FromRawHandle, OwnedHandle};
    use windows_sys::Win32::Foundation::{ERROR_CTX_WINSTATION_NOT_FOUND, ERROR_NO_TOKEN};
    use windows_sys::Win32::System::RemoteDesktop::WTSQueryUserToken;
    let Some(session) = console_session() else {
        return Ok(None);
    };
    let mut token = ptr::null_mut();
    // SAFETY: `token` receives a handle, owned below.
    if unsafe { WTSQueryUserToken(session, &mut token) } == 0 {
        let error = io::Error::last_os_error();
        return match error.raw_os_error().map(|code| code as u32) {
            Some(ERROR_NO_TOKEN | ERROR_CTX_WINSTATION_NOT_FOUND) => Ok(None),
            _ => Err(RpcError::system("cannot read the user's token", &error)),
        };
    }
    // SAFETY: WTSQueryUserToken opened the handle.
    let token = unsafe { OwnedHandle::from_raw_handle(token) };
    let (sid, name) =
        token_user(&token).map_err(|error| RpcError::system("cannot read the user", &error))?;
    Ok(Some((token, Screen { sid, name })))
}

#[cfg(windows)]
pub fn token_user(token: &std::os::windows::io::OwnedHandle) -> io::Result<(Vec<u8>, String)> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Security::{GetTokenInformation, TOKEN_USER, TokenUser};
    let mut size = 0;
    // SAFETY: a null buffer asks for the size.
    unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            TokenUser,
            ptr::null_mut(),
            0,
            &mut size,
        )
    };
    if size == 0 {
        return Err(io::Error::last_os_error());
    }
    let mut buffer = vec![0u8; size as usize];
    // SAFETY: `buffer` holds `size` bytes.
    if unsafe {
        GetTokenInformation(
            token.as_raw_handle(),
            TokenUser,
            buffer.as_mut_ptr().cast(),
            size,
            &mut size,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the buffer holds a TOKEN_USER whose SID pointer is into it.
    let sid_ptr = unsafe { (*buffer.as_ptr().cast::<TOKEN_USER>()).User.Sid };
    Ok((copy_sid(sid_ptr), account_name(sid_ptr)?))
}

#[cfg(windows)]
fn copy_sid(sid: windows_sys::Win32::Security::PSID) -> Vec<u8> {
    use windows_sys::Win32::Security::GetLengthSid;
    // SAFETY: `sid` is a valid SID.
    let length = unsafe { GetLengthSid(sid) } as usize;
    // SAFETY: the SID is `length` bytes.
    unsafe { std::slice::from_raw_parts(sid.cast::<u8>(), length) }.to_vec()
}

#[cfg(windows)]
fn account_name(sid: windows_sys::Win32::Security::PSID) -> io::Result<String> {
    use windows_sys::Win32::Security::{LookupAccountSidW, SID_NAME_USE};
    let (mut name_len, mut domain_len): (u32, u32) = (0, 0);
    let mut use_type: SID_NAME_USE = 0;
    // SAFETY: null buffers ask for the lengths.
    unsafe {
        LookupAccountSidW(
            ptr::null(),
            sid,
            ptr::null_mut(),
            &mut name_len,
            ptr::null_mut(),
            &mut domain_len,
            &mut use_type,
        )
    };
    let mut name = vec![0u16; name_len.max(1) as usize];
    let mut domain = vec![0u16; domain_len.max(1) as usize];
    // SAFETY: both buffers hold their reported lengths.
    if unsafe {
        LookupAccountSidW(
            ptr::null(),
            sid,
            name.as_mut_ptr(),
            &mut name_len,
            domain.as_mut_ptr(),
            &mut domain_len,
            &mut use_type,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(wide_text(&name))
}

// The SID of an account named `name`, `COMPUTER\name` or `DOMAIN\name`. An unknown account is -32602.
#[cfg(windows)]
fn resolve_account(name: &str) -> Result<Vec<u8>, RpcError> {
    use windows_sys::Win32::Foundation::ERROR_NONE_MAPPED;
    use windows_sys::Win32::Security::{LookupAccountNameW, SID_NAME_USE};
    let wide = crate::service::wide(name);
    let (mut sid_len, mut domain_len): (u32, u32) = (0, 0);
    let mut use_type: SID_NAME_USE = 0;
    // SAFETY: null buffers ask for the lengths.
    unsafe {
        LookupAccountNameW(
            ptr::null(),
            wide.as_ptr(),
            ptr::null_mut(),
            &mut sid_len,
            ptr::null_mut(),
            &mut domain_len,
            &mut use_type,
        )
    };
    if sid_len == 0 {
        let error = io::Error::last_os_error();
        return match error.raw_os_error().map(|code| code as u32) {
            Some(ERROR_NONE_MAPPED) => Err(RpcError::invalid_params(format!(
                "Windows has no account \"{name}\""
            ))),
            _ => Err(RpcError::system("cannot look up the account", &error)),
        };
    }
    let mut sid = vec![0u8; sid_len as usize];
    let mut domain = vec![0u16; domain_len.max(1) as usize];
    // SAFETY: both buffers hold their reported lengths.
    let found = unsafe {
        LookupAccountNameW(
            ptr::null(),
            wide.as_ptr(),
            sid.as_mut_ptr().cast(),
            &mut sid_len,
            domain.as_mut_ptr(),
            &mut domain_len,
            &mut use_type,
        )
    } != 0;
    if !found {
        let error = io::Error::last_os_error();
        return match error.raw_os_error().map(|code| code as u32) {
            Some(ERROR_NONE_MAPPED) => Err(RpcError::invalid_params(format!(
                "Windows has no account \"{name}\""
            ))),
            _ => Err(RpcError::system("cannot look up the account", &error)),
        };
    }
    Ok(sid)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checks_the_user_at_the_screen() {
        let screen = Screen {
            sid: vec![1, 5, 0, 0],
            name: "WIN\\dat".into(),
        };
        let nobody = decide(None, Some(&[1, 5, 0, 0])).unwrap_err();
        assert_eq!((nobody.code, nobody.data), (RpcError::NOT_SIGNED_IN, None));

        let other = decide(Some(&screen), Some(&[9, 9])).unwrap_err();
        assert_eq!(other.code, RpcError::NOT_SIGNED_IN);
        assert_eq!(other.data.unwrap()["user"], "WIN\\dat");

        assert!(decide(Some(&screen), Some(&[1, 5, 0, 0])).is_ok());
        assert!(decide(Some(&screen), None).is_ok());
    }

    #[test]
    fn a_windows_login_screen_is_logonui_without_a_user() {
        assert!(!on_screen(None, None, false, false).login_screen);
        assert!(on_screen(None, None, true, false).login_screen);
        assert!(on_screen(None, Some(true), true, false).login_screen);
        assert!(
            !on_screen(None, Some(false), true, false).login_screen,
            "a session a sign-out ends"
        );
        assert_eq!(on_screen(None, Some(true), true, false).locked, None);
        let locked = on_screen(Some("dat".into()), Some(true), true, true);
        assert!(!locked.login_screen);
        assert_eq!(
            (locked.locked, locked.dialogs),
            (Some(true), vec!["elevation"])
        );
    }

    #[test]
    fn a_locked_screen_names_its_user() {
        assert!(unlocked(Some("dat"), Some(false)).is_ok());
        assert!(unlocked(Some("dat"), None).is_ok());
        assert!(unlocked(None, Some(true)).is_ok());
        let locked = unlocked(Some("dat"), Some(true)).unwrap_err();
        assert_eq!(locked, RpcError::screen_locked("dat"));
    }

    #[test]
    fn a_prompt_keeps_the_users_desktop_out_of_reach() {
        assert!(on_user_desktop(Some("dat"), false).is_ok());
        assert!(on_user_desktop(None, true).is_ok());
        let prompt = on_user_desktop(Some("dat"), true).unwrap_err();
        assert_eq!(prompt, RpcError::prompt_shows("dat"));
        assert_eq!(
            prompt.data,
            Some(serde_json::json!({ "user": "dat", "prompt": "elevation" }))
        );
    }

    #[cfg(windows)]
    #[test]
    fn the_process_walk_names_every_process_and_finds_this_one_in_its_session() {
        use windows_sys::Win32::System::RemoteDesktop::ProcessIdToSessionId;
        let path = std::env::current_exe().unwrap();
        let name = path.file_name().unwrap().to_string_lossy().into_owned();
        let names = process_names().unwrap();
        assert!(
            names
                .get(&std::process::id())
                .is_some_and(|listed| listed.eq_ignore_ascii_case(&name)),
            "{name} in {names:?}"
        );
        assert!(
            names
                .values()
                .any(|listed| listed.eq_ignore_ascii_case("dwm.exe")),
            "{names:?}"
        );
        let mut session = 0;
        // SAFETY: `session` is valid for the call.
        assert!(unsafe { ProcessIdToSessionId(std::process::id(), &mut session) } != 0);
        assert_eq!(
            running_in([name.as_str(), "osmates-no-such-program.exe"], session).unwrap(),
            [true, false]
        );
        assert_eq!(running_in([name.as_str()], session).unwrap(), [true]);
        assert_eq!(running_in([name.as_str()], session + 1).unwrap(), [false]);
        assert!(
            pids_of(&name, session)
                .unwrap()
                .contains(&std::process::id())
        );
        assert!(pids_of(&name, session + 1).unwrap().is_empty());
    }

    #[test]
    fn session_state_reports_the_helpers_permission() {
        assert_eq!(permission(Some(true)), Some("allowed"));
        assert_eq!(permission(Some(false)), Some("notAllowed"));
        assert_eq!(permission(None), None);
        let mut state = on_screen(Some("dat".into()), Some(false), false, false);
        assert_eq!(
            serde_json::to_value(&state).unwrap().get("accessibility"),
            None
        );
        state.accessibility = permission(Some(false));
        assert_eq!(
            serde_json::to_value(&state).unwrap()["accessibility"],
            "notAllowed"
        );
    }

    #[test]
    fn session_state_reports_the_usable_memory() {
        assert_eq!(usable(Some((1_879_048_192, 8))), Some(1_879_048_192));
        assert_eq!(usable(Some((0, 8))), None, "zero says nothing");
        assert_eq!(usable(Some((1_879_048_192, 4))), None, "a short value");
        assert_eq!(usable(None), None);
        let mut state = on_screen(Some("dat".into()), Some(false), false, false);
        assert_eq!(
            serde_json::to_value(&state).unwrap().get("usableMemory"),
            None
        );
        state.usable_memory = usable(Some((1_879_048_192, 8)));
        assert_eq!(
            serde_json::to_value(&state).unwrap()["usableMemory"],
            1_879_048_192u64
        );
    }

    #[cfg(unix)]
    #[test]
    fn graphical_while_a_display_manager_is_enabled() {
        let console = linux_state("", false);
        assert!(!console.graphical && !console.login_screen);
        let booting = linux_state("", true);
        assert!(booting.graphical && booting.login_screen && booting.user.is_none());
        let greeter = linux_state(
            "Name=lightdm\nClass=greeter\nType=x11\nState=active\n",
            true,
        );
        assert!(greeter.graphical && greeter.login_screen && greeter.user.is_none());
        let signed_in = linux_state(
            "Name=dat\nClass=user\nType=x11\nState=active\nRemote=no\nLockedHint=no\n",
            true,
        );
        assert_eq!(
            (
                signed_in.user.as_deref(),
                signed_in.login_screen,
                signed_in.locked
            ),
            (Some("dat"), false, Some(false))
        );
        let tty = linux_state("Name=dat\nClass=user\nType=tty\nState=active\n", true);
        assert!(tty.graphical && tty.login_screen && tty.user.is_none());
    }

    // The autologin's session is seat0's active one from its start, and desktop programs run as its user only once
    // it is active, including with `osmates run --desktop`.
    #[cfg(unix)]
    #[test]
    fn a_session_that_still_opens_names_no_user() {
        for state in ["opening", "online", "closing"] {
            let session = linux_state(
                &format!(
                    "Name=dat\nClass=user\nType=x11\nState={state}\nRemote=no\nLockedHint=no\n"
                ),
                true,
            );
            assert!(session.graphical && session.login_screen, "{state}");
            assert_eq!((session.user, session.locked), (None, None), "{state}");
        }
        let remote = linux_state(
            "Name=dat\nClass=user\nType=x11\nState=active\nRemote=yes\n",
            true,
        );
        assert!(remote.user.is_none() && remote.login_screen);
    }

    #[test]
    fn describes_the_screen() {
        let state = read().unwrap();
        assert_eq!(state.login_screen, state.graphical && state.user.is_none());
        #[cfg(target_os = "macos")]
        assert!(state.usable_memory.is_some_and(|bytes| bytes > 0));
        assert!(
            state
                .dialogs
                .iter()
                .all(|dialog| ["elevation", "authorization"].contains(dialog))
        );
    }
}
