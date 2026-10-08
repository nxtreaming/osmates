// The agent as the Windows service OSMatesAgent, which runs as LocalSystem from Program Files (ADR-0028).

use std::ffi::{OsStr, c_void};
use std::io;
use std::os::windows::ffi::OsStrExt;
use std::path::PathBuf;
use std::ptr;
use std::sync::atomic::{AtomicPtr, Ordering};
use std::sync::{Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use windows_sys::Win32::Foundation::{
    ERROR_CALL_NOT_IMPLEMENTED, ERROR_SERVICE_DOES_NOT_EXIST, ERROR_SERVICE_NOT_ACTIVE,
    GetLastError, NO_ERROR,
};
use windows_sys::Win32::System::Services::{
    ChangeServiceConfig2W, CloseServiceHandle, ControlService, CreateServiceW, OpenSCManagerW,
    OpenServiceW, QueryServiceStatus, RegisterServiceCtrlHandlerExW, SC_ACTION, SC_ACTION_RESTART,
    SC_HANDLE, SC_MANAGER_ALL_ACCESS, SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP,
    SERVICE_ALL_ACCESS, SERVICE_AUTO_START, SERVICE_CONFIG_DESCRIPTION,
    SERVICE_CONFIG_FAILURE_ACTIONS, SERVICE_CONTROL_INTERROGATE, SERVICE_CONTROL_SHUTDOWN,
    SERVICE_CONTROL_STOP, SERVICE_DESCRIPTIONW, SERVICE_ERROR_NORMAL, SERVICE_FAILURE_ACTIONSW,
    SERVICE_RUNNING, SERVICE_STATUS, SERVICE_STATUS_HANDLE, SERVICE_STOP_PENDING, SERVICE_STOPPED,
    SERVICE_TABLE_ENTRYW, SERVICE_WIN32_OWN_PROCESS, SetServiceStatus, StartServiceCtrlDispatcherW,
    StartServiceW,
};

use crate::serial;

const NAME: &str = "OSMatesAgent";
const DISPLAY_NAME: &str = "OSMates Agent";
const DESCRIPTION: &str = "Runs commands, moves files and sets the clock for the OSMates host.";

static STATUS: AtomicPtr<c_void> = AtomicPtr::new(ptr::null_mut());
static STOPPING: (Mutex<bool>, Condvar) = (Mutex::new(false), Condvar::new());

// Hands the process to the service control manager, which calls `main`.
pub fn dispatch() -> io::Result<()> {
    let name = wide(NAME);
    let table = [
        SERVICE_TABLE_ENTRYW {
            lpServiceName: name.as_ptr().cast_mut(),
            lpServiceProc: Some(main),
        },
        SERVICE_TABLE_ENTRYW::default(),
    ];
    // SAFETY: the table ends with an empty entry, and `name` outlives the dispatcher.
    if unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

unsafe extern "system" fn main(_: u32, _: *mut windows_sys::core::PWSTR) {
    let name = wide(NAME);
    // SAFETY: `name` is a NUL-terminated string, and `control` takes no context.
    let status =
        unsafe { RegisterServiceCtrlHandlerExW(name.as_ptr(), Some(control), ptr::null()) };
    if status.is_null() {
        return;
    }
    STATUS.store(status, Ordering::SeqCst);
    report(SERVICE_RUNNING);
    thread::spawn(|| serial::run());
    let (stopping, stop) = &STOPPING;
    let mut stopping = stopping.lock().expect("the stop lock is never poisoned");
    while !*stopping {
        stopping = stop
            .wait(stopping)
            .expect("the stop lock is never poisoned");
    }
    // The dispatcher returns once the service is stopped, and the process ends with it, closing the port.
    report(SERVICE_STOPPED);
}

unsafe extern "system" fn control(control: u32, _: u32, _: *mut c_void, _: *mut c_void) -> u32 {
    match control {
        // The handler returns at once, and the service's main function reports it stopped.
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => {
            report(SERVICE_STOP_PENDING);
            let (stopping, stop) = &STOPPING;
            *stopping.lock().expect("the stop lock is never poisoned") = true;
            stop.notify_all();
            NO_ERROR
        }
        SERVICE_CONTROL_INTERROGATE => NO_ERROR,
        _ => ERROR_CALL_NOT_IMPLEMENTED,
    }
}

fn report(state: u32) {
    let status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: state,
        dwControlsAccepted: if state == SERVICE_RUNNING {
            SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN
        } else {
            0
        },
        ..Default::default()
    };
    let handle: SERVICE_STATUS_HANDLE = STATUS.load(Ordering::SeqCst);
    // SAFETY: the handle came from RegisterServiceCtrlHandlerExW, and `status` is valid for the call.
    unsafe { SetServiceStatus(handle, &status) };
}

// Copies this executable into Program Files and starts it as the service, replacing a running one.
pub fn install() -> io::Result<()> {
    let program_files = std::env::var_os("ProgramFiles")
        .ok_or_else(|| io::Error::other("ProgramFiles is not set"))?;
    let directory = PathBuf::from(program_files).join("OSMates");
    let target = directory.join("osmates-agent.exe");
    let manager = Handle::open_manager()?;
    let existing = manager.open_service().ok();
    if let Some(service) = &existing {
        service.stop()?;
    }
    std::fs::create_dir_all(&directory)?;
    copy(&std::env::current_exe()?, &target)?;
    let service = match existing {
        Some(service) => service,
        None => manager.create_service(&target)?,
    };
    // SAFETY: no arguments.
    if unsafe { StartServiceW(service.0, 0, ptr::null()) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

// A service that has just reported itself stopped may still hold its executable for a moment.
fn copy(source: &std::path::Path, target: &std::path::Path) -> io::Result<()> {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        match std::fs::copy(source, target) {
            Ok(_) => return Ok(()),
            Err(error) if Instant::now() >= deadline => return Err(error),
            Err(_) => thread::sleep(Duration::from_millis(250)),
        }
    }
}

struct Handle(SC_HANDLE);

impl Drop for Handle {
    fn drop(&mut self) {
        // SAFETY: the handle is open and owned here.
        unsafe { CloseServiceHandle(self.0) };
    }
}

impl Handle {
    fn open_manager() -> io::Result<Handle> {
        // SAFETY: the local machine's active database.
        let manager = unsafe { OpenSCManagerW(ptr::null(), ptr::null(), SC_MANAGER_ALL_ACCESS) };
        Handle::checked(manager)
    }

    fn checked(handle: SC_HANDLE) -> io::Result<Handle> {
        if handle.is_null() {
            return Err(io::Error::last_os_error());
        }
        Ok(Handle(handle))
    }

    fn open_service(&self) -> io::Result<Handle> {
        let name = wide(NAME);
        // SAFETY: `name` is a NUL-terminated string.
        Handle::checked(unsafe { OpenServiceW(self.0, name.as_ptr(), SERVICE_ALL_ACCESS) })
    }

    // An automatic service of its own process as LocalSystem, restarted when it fails.
    fn create_service(&self, program: &std::path::Path) -> io::Result<Handle> {
        let name = wide(NAME);
        let display_name = wide(DISPLAY_NAME);
        let command = wide(&format!("\"{}\" service", program.display()));
        // SAFETY: the strings are NUL-terminated, and null pointers leave the rest at their defaults.
        let service = Handle::checked(unsafe {
            CreateServiceW(
                self.0,
                name.as_ptr(),
                display_name.as_ptr(),
                SERVICE_ALL_ACCESS,
                SERVICE_WIN32_OWN_PROCESS,
                SERVICE_AUTO_START,
                SERVICE_ERROR_NORMAL,
                command.as_ptr(),
                ptr::null(),
                ptr::null_mut(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
            )
        })?;
        let mut description = wide(DESCRIPTION);
        let description = SERVICE_DESCRIPTIONW {
            lpDescription: description.as_mut_ptr(),
        };
        let mut restarts = [SC_ACTION {
            Type: SC_ACTION_RESTART,
            Delay: 5000,
        }; 3];
        let failures = SERVICE_FAILURE_ACTIONSW {
            dwResetPeriod: 24 * 60 * 60,
            cActions: restarts.len() as u32,
            lpsaActions: restarts.as_mut_ptr(),
            ..Default::default()
        };
        // SAFETY: both structures and what they point to are valid for the calls.
        if unsafe {
            ChangeServiceConfig2W(
                service.0,
                SERVICE_CONFIG_DESCRIPTION,
                (&raw const description).cast(),
            )
        } == 0
            || unsafe {
                ChangeServiceConfig2W(
                    service.0,
                    SERVICE_CONFIG_FAILURE_ACTIONS,
                    (&raw const failures).cast(),
                )
            } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(service)
    }

    fn stop(&self) -> io::Result<()> {
        let mut status = SERVICE_STATUS::default();
        // SAFETY: `status` is valid for the call.
        if unsafe { ControlService(self.0, SERVICE_CONTROL_STOP, &mut status) } == 0 {
            // SAFETY: no memory requirements.
            let error = unsafe { GetLastError() };
            if error == ERROR_SERVICE_NOT_ACTIVE || error == ERROR_SERVICE_DOES_NOT_EXIST {
                return Ok(());
            }
            return Err(io::Error::from_raw_os_error(error as i32));
        }
        let deadline = Instant::now() + Duration::from_secs(30);
        while status.dwCurrentState != SERVICE_STOPPED && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(200));
            // SAFETY: `status` is valid for the call.
            if unsafe { QueryServiceStatus(self.0, &mut status) } == 0 {
                return Err(io::Error::last_os_error());
            }
        }
        Ok(())
    }
}

pub fn wide(text: &str) -> Vec<u16> {
    OsStr::new(text).encode_wide().chain([0]).collect()
}
