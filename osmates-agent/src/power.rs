use crate::protocol::RpcError;

// Answers once Windows has taken the shutdown, or already shuts down (ADR-0049).
#[cfg(windows)]
pub fn off() -> Result<(), RpcError> {
    use std::time::{Duration, Instant};
    use std::{io, ptr, thread};
    use windows_sys::Win32::Foundation::{
        ERROR_NOT_READY, ERROR_SHUTDOWN_IN_PROGRESS, ERROR_SUCCESS,
    };
    use windows_sys::Win32::Security::SE_SHUTDOWN_NAME;
    use windows_sys::Win32::System::Shutdown::{
        InitiateShutdownW, SHTDN_REASON_FLAG_PLANNED, SHTDN_REASON_MAJOR_OTHER,
        SHTDN_REASON_MINOR_OTHER, SHUTDOWN_FORCE_OTHERS, SHUTDOWN_FORCE_SELF,
        SHUTDOWN_GRACE_OVERRIDE, SHUTDOWN_POWEROFF,
    };

    // Windows answers ERROR_NOT_READY with fast user switching on and nobody signed in. The retry follows the advice
    // InitiateSystemShutdownEx gave on XP and Server 2003 for a request during a logon.
    const NOT_READY_FOR: Duration = Duration::from_secs(3);
    const RETRY_AFTER: Duration = Duration::from_millis(250);

    crate::privilege::enable(SE_SHUTDOWN_NAME)
        .map_err(|error| RpcError::system("cannot enable the shutdown privilege", &error))?;
    // A service in session 0 needs both FORCE flags: without FORCE_OTHERS the call fails while a user is signed in,
    // and without FORCE_SELF its own session's shutdown is not guaranteed.
    let flags =
        SHUTDOWN_POWEROFF | SHUTDOWN_FORCE_OTHERS | SHUTDOWN_FORCE_SELF | SHUTDOWN_GRACE_OVERRIDE;
    let reason = SHTDN_REASON_MAJOR_OTHER | SHTDN_REASON_MINOR_OTHER | SHTDN_REASON_FLAG_PLANNED;
    let started = Instant::now();
    loop {
        // SAFETY: the null machine name is this machine, and the null message shows none.
        let code = unsafe { InitiateShutdownW(ptr::null(), ptr::null(), 0, flags, reason) };
        match code {
            ERROR_SUCCESS | ERROR_SHUTDOWN_IN_PROGRESS => return Ok(()),
            ERROR_NOT_READY if started.elapsed() + RETRY_AFTER <= NOT_READY_FOR => {
                thread::sleep(RETRY_AFTER);
            }
            _ => {
                return Err(RpcError::system(
                    "Windows did not start to shut down",
                    &io::Error::from_raw_os_error(code as i32),
                ));
            }
        }
    }
}

// macOS kept running past the grace after Virtualization.framework's press of the power button (ADR-0073). launchd
// ends every process for shutdown(8), apps without asking to save, as Windows' close at power/off.
#[cfg(target_os = "macos")]
pub fn off() -> Result<(), RpcError> {
    shut_down_with(std::path::Path::new("/sbin/shutdown"))
}

// Answers once `program` has taken the shutdown.
#[cfg(target_os = "macos")]
fn shut_down_with(program: &std::path::Path) -> Result<(), RpcError> {
    use std::process::{Command, Stdio};
    let output = Command::new(program)
        .args(["-h", "now"])
        .stdin(Stdio::null())
        .output()
        .map_err(|error| RpcError::system("cannot run shutdown", &error))?;
    if output.status.success() {
        return Ok(());
    }
    let said = String::from_utf8_lossy(&output.stderr);
    let last = said.lines().rev().find(|line| !line.trim().is_empty());
    Err(RpcError::new(
        RpcError::SYSTEM_ERROR,
        format!(
            "shutdown failed ({}): {}",
            output.status,
            last.unwrap_or("it said nothing").trim()
        ),
    ))
}

// logind powers Linux off at the press of the power button.
#[cfg(target_os = "linux")]
pub fn off() -> Result<(), RpcError> {
    Err(RpcError::unavailable(
        "the agent leaves Linux's shutdown to the power button",
    ))
}

// Stand-ins for shutdown(8): the real one would shut the Mac down.
#[cfg(all(test, target_os = "macos"))]
mod tests {
    use std::path::Path;

    use super::shut_down_with;
    use crate::protocol::RpcError;

    #[test]
    fn answers_once_shutdown_takes_it() {
        assert_eq!(shut_down_with(Path::new("/usr/bin/true")), Ok(()));
    }

    #[test]
    fn says_why_shutdown_did_not_take_it() {
        let refused = shut_down_with(Path::new("/usr/bin/false")).unwrap_err();
        assert_eq!(refused.code, RpcError::SYSTEM_ERROR);
        assert!(
            refused
                .message
                .starts_with("shutdown failed (exit status: 1)"),
            "{}",
            refused.message
        );
        let missing = shut_down_with(Path::new("/nonexistent/shutdown")).unwrap_err();
        assert_eq!(missing.code, RpcError::SYSTEM_ERROR);
        assert!(
            missing.message.starts_with("cannot run shutdown: "),
            "{}",
            missing.message
        );
    }
}
