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

// Linux powers off at the press of the power button, and a macOS guest at Virtualization.framework's request.
#[cfg(not(windows))]
pub fn off() -> Result<(), RpcError> {
    Err(RpcError::unavailable(
        "the agent shuts down Windows guests only",
    ))
}
