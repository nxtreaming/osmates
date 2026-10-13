use std::io;
use std::ptr;

use windows_sys::Win32::Foundation::{CloseHandle, ERROR_NOT_ALL_ASSIGNED, GetLastError, LUID};
use windows_sys::Win32::Security::{
    AdjustTokenPrivileges, LUID_AND_ATTRIBUTES, LookupPrivilegeValueW, SE_PRIVILEGE_ENABLED,
    TOKEN_ADJUST_PRIVILEGES, TOKEN_PRIVILEGES,
};
use windows_sys::Win32::System::Threading::{GetCurrentProcess, OpenProcessToken};
use windows_sys::core::PCWSTR;

// LocalSystem's token holds SeShutdownPrivilege and SeSystemtimePrivilege disabled until the process enables them.
pub fn enable(name: PCWSTR) -> io::Result<()> {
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
        LookupPrivilegeValueW(ptr::null(), name, &mut privileges.Privileges[0].Luid) != 0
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
    Ok(())
}
