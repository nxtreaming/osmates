use serde::Deserialize;

use crate::protocol::RpcError;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Params {
    pub seconds: i64,
    pub nanoseconds: u32,
}

pub fn set(params: Params) -> Result<(), RpcError> {
    if params.nanoseconds >= 1_000_000_000 {
        return Err(RpcError::invalid_params(
            "nanoseconds must be below 1000000000",
        ));
    }
    set_realtime(params.seconds, params.nanoseconds)
        .map_err(|error| RpcError::system("cannot set the clock", &error))
}

#[cfg(unix)]
fn set_realtime(seconds: i64, nanoseconds: u32) -> std::io::Result<()> {
    let time = libc::timespec {
        tv_sec: seconds,
        tv_nsec: nanoseconds as _,
    };
    // SAFETY: `time` is a valid timespec for the duration of the call.
    if unsafe { libc::clock_settime(libc::CLOCK_REALTIME, &time) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(())
}

// SetSystemTime takes UTC to the millisecond, and needs the system time privilege enabled in the agent's token.
#[cfg(windows)]
fn set_realtime(seconds: i64, nanoseconds: u32) -> std::io::Result<()> {
    use std::io;
    use std::ptr;
    use windows_sys::Win32::Foundation::{
        CloseHandle, ERROR_NOT_ALL_ASSIGNED, FILETIME, GetLastError, LUID, SYSTEMTIME,
    };
    use windows_sys::Win32::Security::{
        AdjustTokenPrivileges, LUID_AND_ATTRIBUTES, LookupPrivilegeValueW, SE_PRIVILEGE_ENABLED,
        SE_SYSTEMTIME_NAME, TOKEN_ADJUST_PRIVILEGES, TOKEN_PRIVILEGES,
    };
    use windows_sys::Win32::System::SystemInformation::SetSystemTime;
    use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
    use windows_sys::Win32::System::Time::FileTimeToSystemTime;

    // FILETIME counts 100-nanosecond intervals from 1601, 11644473600 seconds before 1970.
    let ticks = u64::try_from(seconds + 11_644_473_600)
        .map_err(|_| io::Error::from(io::ErrorKind::InvalidInput))?
        .checked_mul(10_000_000)
        .and_then(|ticks| ticks.checked_add(u64::from(nanoseconds / 100)))
        .ok_or_else(|| io::Error::from(io::ErrorKind::InvalidInput))?;
    let file_time = FILETIME {
        dwLowDateTime: ticks as u32,
        dwHighDateTime: (ticks >> 32) as u32,
    };
    let mut time = SYSTEMTIME::default();
    // SAFETY: both structures are valid for the call.
    if unsafe { FileTimeToSystemTime(&file_time, &mut time) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let mut token = ptr::null_mut();
    // SAFETY: `token` receives a handle that is closed below.
    if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES, &mut token) } == 0 {
        return Err(io::Error::last_os_error());
    }
    let mut privileges = TOKEN_PRIVILEGES {
        PrivilegeCount: 1,
        Privileges: [LUID_AND_ATTRIBUTES {
            Luid: LUID::default(),
            Attributes: SE_PRIVILEGE_ENABLED,
        }],
    };
    // SAFETY: the name is a NUL-terminated constant, and the structures are valid for the calls.
    let enabled = unsafe {
        LookupPrivilegeValueW(
            ptr::null(),
            SE_SYSTEMTIME_NAME,
            &mut privileges.Privileges[0].Luid,
        ) != 0
            && AdjustTokenPrivileges(token, 0, &privileges, 0, ptr::null_mut(), ptr::null_mut())
                != 0
            && GetLastError() != ERROR_NOT_ALL_ASSIGNED
    };
    let error = io::Error::last_os_error();
    // SAFETY: the token is open and owned here.
    unsafe { CloseHandle(token) };
    if !enabled {
        return Err(error);
    }
    // SAFETY: `time` is a valid SYSTEMTIME.
    if unsafe { SetSystemTime(&time) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn refuses_nanoseconds_beyond_a_second() {
        let error = set(Params {
            seconds: 0,
            nanoseconds: 1_000_000_000,
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
    }
}
