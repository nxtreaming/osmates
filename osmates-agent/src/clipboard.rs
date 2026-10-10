#[cfg(any(target_os = "macos", windows))]
use std::io;
#[cfg(target_os = "macos")]
use std::io::{Read, Write};
#[cfg(target_os = "macos")]
use std::os::unix::process::CommandExt;
#[cfg(target_os = "macos")]
use std::process::{Command, Stdio};
#[cfg(windows)]
use std::ptr;
#[cfg(any(target_os = "macos", windows))]
use std::thread;
#[cfg(any(target_os = "macos", windows))]
use std::time::{Duration, Instant};

use serde::Deserialize;

use crate::protocol::RpcError;
#[cfg(target_os = "macos")]
use crate::session;

#[cfg(target_os = "macos")]
const LIMIT: Duration = Duration::from_secs(10);

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Params {
    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub text: String,
}

#[cfg(target_os = "linux")]
pub fn set(_: Params) -> Result<(), RpcError> {
    Err(RpcError::unavailable(
        "the agent cannot set the clipboard in Linux guests",
    ))
}

// The pasteboard belongs to the user's login session, which launchctl runs pbcopy in.
#[cfg(target_os = "macos")]
pub fn set(params: Params) -> Result<(), RpcError> {
    let (user, uid) = session::console_user().ok_or_else(|| RpcError::not_signed_in(None))?;
    let uid = uid.to_string();
    let mut child = Command::new("/bin/launchctl")
        .args([
            "asuser",
            &uid,
            "/usr/bin/sudo",
            "-u",
            &user,
            "/usr/bin/pbcopy",
        ])
        // pbcopy reads its input in the locale's encoding.
        .env("LANG", "en_US.UTF-8")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()
        .map_err(|error| RpcError::system("cannot run pbcopy", &error))?;
    let mut input = child.stdin.take().expect("stdin is piped");
    // A program that stops reading closes the pipe, which ends this write.
    thread::spawn(move || {
        let _ = input.write_all(params.text.as_bytes());
    });
    let deadline = Instant::now() + LIMIT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                // SAFETY: no memory requirements; the group's leader is not reaped yet.
                unsafe { libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL) };
                let _ = child.wait();
                let error = io::Error::new(io::ErrorKind::TimedOut, "pbcopy did not finish");
                return Err(RpcError::system("cannot set the clipboard", &error));
            }
            Err(error) => return Err(RpcError::system("cannot wait for pbcopy", &error)),
        }
    };
    if !status.success() {
        let mut message = String::new();
        let _ = child
            .stderr
            .take()
            .expect("stderr is piped")
            .read_to_string(&mut message);
        let error = io::Error::other(format!("pbcopy {status}: {}", message.trim()));
        return Err(RpcError::system("cannot set the clipboard", &error));
    }
    Ok(())
}

// The clipboard belongs to the user's session, where the session helper runs set_here_text (helper.rs). Nobody
// signed in at the screen is -32008.
#[cfg(windows)]
pub fn set(params: Params) -> Result<(), RpcError> {
    let (token, _screen) = crate::session::screen(None)?;
    crate::helper::Helper::start(&token)?.clipboard(&params.text)
}

#[cfg(windows)]
pub fn set_here_text(text: &str) -> io::Result<()> {
    use windows_sys::Win32::System::DataExchange::CloseClipboard;
    let units: Vec<u16> = text.encode_utf16().chain([0]).collect();
    open_clipboard()?;
    let outcome = replace_clipboard(&units);
    // SAFETY: this thread opened the clipboard.
    unsafe { CloseClipboard() };
    outcome
}

// Another program may hold the clipboard for a moment.
#[cfg(windows)]
fn open_clipboard() -> io::Result<()> {
    use windows_sys::Win32::System::DataExchange::OpenClipboard;
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        // SAFETY: no memory requirements.
        if unsafe { OpenClipboard(ptr::null_mut()) } != 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if Instant::now() >= deadline {
            return Err(error);
        }
        thread::sleep(Duration::from_millis(50));
    }
}

#[cfg(windows)]
fn replace_clipboard(units: &[u16]) -> io::Result<()> {
    use windows_sys::Win32::Foundation::GlobalFree;
    use windows_sys::Win32::System::DataExchange::{EmptyClipboard, SetClipboardData};
    use windows_sys::Win32::System::Memory::{
        GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock,
    };
    use windows_sys::Win32::System::Ole::CF_UNICODETEXT;
    // SAFETY: this thread has the clipboard open.
    if unsafe { EmptyClipboard() } == 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: no memory requirements; the memory is freed below unless the clipboard takes it.
    let memory = unsafe { GlobalAlloc(GMEM_MOVEABLE, size_of_val(units)) };
    if memory.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `memory` holds `units.len()` UTF-16 units, and stays locked while they are copied in.
    let taken = unsafe {
        let target = GlobalLock(memory);
        !target.is_null() && {
            ptr::copy_nonoverlapping(units.as_ptr(), target.cast(), units.len());
            GlobalUnlock(memory);
            !SetClipboardData(u32::from(CF_UNICODETEXT), memory).is_null()
        }
    };
    if !taken {
        let error = io::Error::last_os_error();
        // SAFETY: the clipboard did not take the memory.
        unsafe { GlobalFree(memory) };
        return Err(error);
    }
    Ok(())
}
