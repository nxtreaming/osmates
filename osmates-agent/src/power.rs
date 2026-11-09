use crate::protocol::RpcError;

// Answers once Windows has taken the shutdown, or already shuts down (ADR-0049). The call returns before Windows ends
// the services, this one among them, so the answer gets out.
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
// ends every process for shutdown(8), apps without asking to save, as Windows' close at power/off, and this agent with
// them, before an answer sent after it: so power/off answers first, and the server runs `shut_down` once it is out.
#[cfg(target_os = "macos")]
pub fn off() -> Result<(), RpcError> {
    // SAFETY: `geteuid` cannot fail.
    can_shut_down(unsafe { libc::geteuid() }, true)
}

// Omarchy ignores the power button, so systemd powers Linux off; a guest without systemd keeps the button (ADR-0156).
#[cfg(target_os = "linux")]
pub fn off() -> Result<(), RpcError> {
    // SAFETY: `geteuid` cannot fail.
    let uid = unsafe { libc::geteuid() };
    can_shut_down(uid, std::path::Path::new("/run/systemd/system").is_dir())
}

// shutdown(8) and systemctl take the request from root only.
#[cfg(unix)]
fn can_shut_down(uid: libc::uid_t, systemd: bool) -> Result<(), RpcError> {
    if !systemd {
        return Err(RpcError::unavailable(
            "the agent leaves the shutdown of a guest without systemd to the power button",
        ));
    }
    if uid == 0 {
        return Ok(());
    }
    Err(RpcError::new(
        RpcError::SYSTEM_ERROR,
        format!("only root can shut the guest down, and the agent runs as user {uid}"),
    ))
}

// Once power/off's answer is out, so a failure reaches only the agent's log.
#[cfg(unix)]
pub fn shut_down() {
    #[cfg(target_os = "macos")]
    let result = shut_down_with(
        "shutdown",
        std::path::Path::new("/sbin/shutdown"),
        &["-h", "now"],
    );
    #[cfg(target_os = "linux")]
    let result = shut_down_with(
        "systemctl",
        std::path::Path::new("systemctl"),
        &["poweroff", "--no-block"],
    );
    if let Err(error) = result {
        eprintln!("power/off: {}", error.message);
    }
}

#[cfg(unix)]
fn shut_down_with(name: &str, program: &std::path::Path, args: &[&str]) -> Result<(), RpcError> {
    use std::process::{Command, Stdio};
    let output = Command::new(program)
        .args(args)
        .stdin(Stdio::null())
        .output()
        .map_err(|error| RpcError::system(&format!("cannot run {name}"), &error))?;
    if output.status.success() {
        return Ok(());
    }
    let said = String::from_utf8_lossy(&output.stderr);
    let last = said.lines().rev().find(|line| !line.trim().is_empty());
    Err(RpcError::new(
        RpcError::SYSTEM_ERROR,
        format!(
            "{name} failed ({}): {}",
            output.status,
            last.unwrap_or("it said nothing").trim()
        ),
    ))
}

// Stand-ins for shutdown(8) and systemctl: the real ones would shut the host down.
#[cfg(all(test, unix))]
mod tests {
    use std::path::Path;

    use super::{can_shut_down, shut_down_with};
    use crate::protocol::RpcError;

    #[test]
    fn only_root_can_shut_down() {
        assert_eq!(can_shut_down(0, true), Ok(()));
        let refused = can_shut_down(501, true).unwrap_err();
        assert_eq!(refused.code, RpcError::SYSTEM_ERROR);
        assert_eq!(
            refused.message,
            "only root can shut the guest down, and the agent runs as user 501"
        );
    }

    // The host presses the power button then (ADR-0049).
    #[test]
    fn a_guest_without_systemd_keeps_the_power_button() {
        for uid in [0, 1000] {
            assert_eq!(
                can_shut_down(uid, false).unwrap_err().code,
                RpcError::UNAVAILABLE
            );
        }
    }

    #[test]
    fn shuts_down_once_the_program_takes_it() {
        assert_eq!(
            shut_down_with("shutdown", Path::new("/usr/bin/true"), &["-h", "now"]),
            Ok(())
        );
    }

    #[test]
    fn says_why_the_program_did_not_take_it() {
        let refused = shut_down_with("systemctl", Path::new("/usr/bin/false"), &[]).unwrap_err();
        assert_eq!(refused.code, RpcError::SYSTEM_ERROR);
        assert!(
            refused
                .message
                .starts_with("systemctl failed (exit status: 1)"),
            "{}",
            refused.message
        );
        let missing =
            shut_down_with("shutdown", Path::new("/nonexistent/shutdown"), &[]).unwrap_err();
        assert_eq!(missing.code, RpcError::SYSTEM_ERROR);
        assert!(
            missing.message.starts_with("cannot run shutdown: "),
            "{}",
            missing.message
        );
    }
}
