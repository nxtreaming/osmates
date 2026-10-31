// The agent as the Windows service OSMatesAgent, which runs as LocalSystem from Program Files (ADR-0028), and the
// service control manager and files that `install` puts a new agent in its place with (install.rs, ADR-0040).

use std::cell::OnceCell;
use std::ffi::{OsStr, c_void};
use std::fs::File;
use std::io::{self, Write};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Path, PathBuf};
use std::ptr;
use std::sync::atomic::{AtomicPtr, Ordering};
use std::sync::{Condvar, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use windows_sys::Win32::Foundation::{
    ERROR_CALL_NOT_IMPLEMENTED, ERROR_INSUFFICIENT_BUFFER, ERROR_SERVICE_ALREADY_RUNNING,
    ERROR_SERVICE_CANNOT_ACCEPT_CTRL, ERROR_SERVICE_DOES_NOT_EXIST, ERROR_SERVICE_NOT_ACTIVE,
    GetLastError, NO_ERROR, WAIT_OBJECT_0,
};
use windows_sys::Win32::Storage::FileSystem::{
    MOVEFILE_REPLACE_EXISTING, MOVEFILE_WRITE_THROUGH, MoveFileExW,
};
use windows_sys::Win32::System::Services::{
    ChangeServiceConfig2W, ChangeServiceConfigW, CloseServiceHandle, ControlService,
    CreateServiceW, OpenSCManagerW, OpenServiceW, QUERY_SERVICE_CONFIGW, QueryServiceConfig2W,
    QueryServiceConfigW, QueryServiceStatus, QueryServiceStatusEx, RegisterServiceCtrlHandlerExW,
    SC_ACTION, SC_ACTION_RESTART, SC_HANDLE, SC_MANAGER_ALL_ACCESS, SC_STATUS_PROCESS_INFO,
    SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP, SERVICE_ALL_ACCESS, SERVICE_AUTO_START,
    SERVICE_CONFIG_DESCRIPTION, SERVICE_CONFIG_FAILURE_ACTIONS, SERVICE_CONTINUE_PENDING,
    SERVICE_CONTROL_INTERROGATE, SERVICE_CONTROL_SHUTDOWN, SERVICE_CONTROL_STOP,
    SERVICE_DESCRIPTIONW, SERVICE_ERROR_NORMAL, SERVICE_FAILURE_ACTIONSW, SERVICE_NO_CHANGE,
    SERVICE_PAUSE_PENDING, SERVICE_PAUSED, SERVICE_RUNNING, SERVICE_STATUS, SERVICE_STATUS_HANDLE,
    SERVICE_STATUS_PROCESS, SERVICE_STOP_PENDING, SERVICE_STOPPED, SERVICE_TABLE_ENTRYW,
    SERVICE_WIN32_OWN_PROCESS, SetServiceStatus, StartServiceCtrlDispatcherW, StartServiceW,
};
use windows_sys::Win32::System::Threading::{
    OpenProcess, PROCESS_SYNCHRONIZE, WaitForSingleObject,
};

use crate::install::{self, Installation, SystemClock};
use crate::{identity, serial, update};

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
    // Programs' requests queue in the agent from the start, before the host connects (ADR-0131).
    crate::host::listen_windows::listen();
    thread::spawn(|| serial::run(update::this_agent()));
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

// Puts this executable in Program Files as the service, over a running one (install.rs).
pub fn install() -> io::Result<()> {
    let program_files = std::env::var_os("ProgramFiles")
        .ok_or_else(|| io::Error::other("ProgramFiles is not set"))?;
    let directory = PathBuf::from(program_files).join("OSMates");
    let program = std::env::current_exe()?;
    if program
        .as_os_str()
        .eq_ignore_ascii_case(directory.join(install::TARGET).as_os_str())
    {
        return Err(io::Error::other(
            "install runs from another copy of the agent, such as the answer disc's",
        ));
    }
    Installation {
        service: &Manager::default(),
        files: &WindowsFiles,
        clock: &SystemClock,
        path: &MachineEnvironment,
        directory: &directory,
        program: &program,
        build: identity::build(),
    }
    .run()
    .map_err(io::Error::other)
}

// The machine's environment in the registry, which programs started with an environment built from it read (ADR-0131).
struct MachineEnvironment;

const ENVIRONMENT_KEY: &str = r"SYSTEM\CurrentControlSet\Control\Session Manager\Environment";

impl install::MachinePath for MachineEnvironment {
    fn read(&self) -> io::Result<Option<(String, u32)>> {
        use windows_sys::Win32::Foundation::{ERROR_FILE_NOT_FOUND, ERROR_SUCCESS};
        use windows_sys::Win32::System::Registry::{
            HKEY_LOCAL_MACHINE, RRF_NOEXPAND, RRF_RT_REG_EXPAND_SZ, RRF_RT_REG_SZ, RegGetValueW,
        };
        let (key, name) = (wide(ENVIRONMENT_KEY), wide("Path"));
        let flags = RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND;
        let mut size = 0u32;
        let mut kind = 0u32;
        // SAFETY: a null buffer asks for the size.
        let result = unsafe {
            RegGetValueW(
                HKEY_LOCAL_MACHINE,
                key.as_ptr(),
                name.as_ptr(),
                flags,
                &mut kind,
                ptr::null_mut(),
                &mut size,
            )
        };
        if result == ERROR_FILE_NOT_FOUND {
            return Ok(None);
        }
        if result != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(result as i32));
        }
        let mut value = vec![0u16; (size as usize).div_ceil(2) + 1];
        let mut size = (value.len() * 2) as u32;
        // SAFETY: `value` holds `size` bytes.
        let result = unsafe {
            RegGetValueW(
                HKEY_LOCAL_MACHINE,
                key.as_ptr(),
                name.as_ptr(),
                flags,
                &mut kind,
                value.as_mut_ptr().cast(),
                &mut size,
            )
        };
        if result != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(result as i32));
        }
        let end = value
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(value.len());
        Ok(Some((String::from_utf16_lossy(&value[..end]), kind)))
    }

    fn expand(&self, text: &str) -> String {
        use windows_sys::Win32::System::Environment::ExpandEnvironmentStringsW;
        let source = wide(text);
        // SAFETY: a null buffer asks for the size.
        let size = unsafe { ExpandEnvironmentStringsW(source.as_ptr(), ptr::null_mut(), 0) };
        if size == 0 {
            return text.to_string();
        }
        let mut expanded = vec![0u16; size as usize];
        // SAFETY: `expanded` holds `size` units.
        let written =
            unsafe { ExpandEnvironmentStringsW(source.as_ptr(), expanded.as_mut_ptr(), size) };
        if written == 0 || written > size {
            return text.to_string();
        }
        let end = expanded
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(expanded.len());
        String::from_utf16_lossy(&expanded[..end])
    }

    fn write(&self, value: &str, kind: u32) -> io::Result<()> {
        use windows_sys::Win32::Foundation::ERROR_SUCCESS;
        use windows_sys::Win32::System::Registry::{HKEY_LOCAL_MACHINE, RegSetKeyValueW};
        let (key, name, value) = (wide(ENVIRONMENT_KEY), wide("Path"), wide(value));
        // SAFETY: the strings are NUL-terminated, and `value` holds its bytes.
        let result = unsafe {
            RegSetKeyValueW(
                HKEY_LOCAL_MACHINE,
                key.as_ptr(),
                name.as_ptr(),
                kind,
                value.as_ptr().cast(),
                (value.len() * 2) as u32,
            )
        };
        if result != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(result as i32));
        }
        Ok(())
    }
}

// Opened at the first call, so that `install` handles a refusal to open it as any call's.
#[derive(Default)]
struct Manager(OnceCell<Handle>);

impl Manager {
    fn manager(&self) -> io::Result<&Handle> {
        if let Some(manager) = self.0.get() {
            return Ok(manager);
        }
        let manager = Handle::open_manager()?;
        Ok(self.0.get_or_init(|| manager))
    }

    fn service(&self) -> io::Result<Handle> {
        self.manager()?.open_service()
    }
}

impl install::ServiceManager for Manager {
    type Config = Config;
    type Process = OwnedHandle;

    fn exists(&self) -> io::Result<bool> {
        match self.service() {
            Ok(_) => Ok(true),
            Err(error) if error.raw_os_error() == Some(ERROR_SERVICE_DOES_NOT_EXIST as i32) => {
                Ok(false)
            }
            Err(error) => Err(error),
        }
    }

    fn config(&self) -> io::Result<Config> {
        Config::read(&self.service()?)
    }

    // Windows gives the process id only while the service runs.
    fn process(&self) -> io::Result<Option<OwnedHandle>> {
        let service = self.service()?;
        let mut status = SERVICE_STATUS_PROCESS::default();
        let mut needed = 0;
        // SAFETY: `status` is a SERVICE_STATUS_PROCESS of the size passed.
        if unsafe {
            QueryServiceStatusEx(
                service.0,
                SC_STATUS_PROCESS_INFO,
                (&raw mut status).cast(),
                size_of::<SERVICE_STATUS_PROCESS>() as u32,
                &mut needed,
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        let running = matches!(
            status.dwCurrentState,
            SERVICE_RUNNING | SERVICE_PAUSED | SERVICE_PAUSE_PENDING | SERVICE_CONTINUE_PENDING
        );
        if !running || status.dwProcessId == 0 {
            return Ok(None);
        }
        // SAFETY: no memory requirements.
        let process = unsafe { OpenProcess(PROCESS_SYNCHRONIZE, 0, status.dwProcessId) };
        if process.is_null() {
            return Ok(None);
        }
        // SAFETY: OpenProcess opened the handle, which nothing else owns.
        Ok(Some(unsafe { OwnedHandle::from_raw_handle(process) }))
    }

    fn stop(&self, timeout: Duration) -> io::Result<()> {
        self.service()?.stop(timeout)
    }

    fn wait(&self, process: &OwnedHandle, timeout: Duration) -> bool {
        let milliseconds = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX);
        // SAFETY: the handle is open.
        unsafe { WaitForSingleObject(process.as_raw_handle(), milliseconds) == WAIT_OBJECT_0 }
    }

    fn create(&self, program: &Path) -> io::Result<()> {
        self.manager()?.create_service(program).map(drop)
    }

    fn configure(&self, program: &Path) -> io::Result<()> {
        Config::of_this_build(program).apply(&self.service()?)
    }

    fn restore(&self, config: &Config) -> io::Result<()> {
        config.apply(&self.service()?)
    }

    fn start(&self) -> io::Result<()> {
        let service = self.service()?;
        // SAFETY: no arguments.
        if unsafe { StartServiceW(service.0, 0, ptr::null()) } == 0 {
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(ERROR_SERVICE_ALREADY_RUNNING as i32) {
                return Err(error);
            }
        }
        Ok(())
    }
}

// The settings a build gives the service, kept to put back with the old agent. Strings end with a NUL.
struct Config {
    command: Vec<u16>,
    start_type: u32,
    error_control: u32,
    display_name: Vec<u16>,
    description: Vec<u16>,
    reset_period: u32,
    actions: Vec<SC_ACTION>,
}

impl Config {
    // An automatic service of its own process, restarted 5 seconds after it fails.
    fn of_this_build(program: &Path) -> Config {
        Config {
            command: wide(&format!("\"{}\" service", program.display())),
            start_type: SERVICE_AUTO_START,
            error_control: SERVICE_ERROR_NORMAL,
            display_name: wide(DISPLAY_NAME),
            description: wide(DESCRIPTION),
            reset_period: 24 * 60 * 60,
            actions: vec![
                SC_ACTION {
                    Type: SC_ACTION_RESTART,
                    Delay: 5000,
                };
                3
            ],
        }
    }

    fn read(service: &Handle) -> io::Result<Config> {
        // SAFETY: `query` passes a buffer of the size it says.
        let config = query(|buffer, size, needed| unsafe {
            QueryServiceConfigW(service.0, buffer.cast(), size, needed)
        })?;
        let description = query(|buffer, size, needed| unsafe {
            QueryServiceConfig2W(service.0, SERVICE_CONFIG_DESCRIPTION, buffer, size, needed)
        })?;
        let failures = query(|buffer, size, needed| unsafe {
            QueryServiceConfig2W(
                service.0,
                SERVICE_CONFIG_FAILURE_ACTIONS,
                buffer,
                size,
                needed,
            )
        })?;
        // SAFETY: each buffer holds the structure its query returns, whose pointers point into the same buffer.
        unsafe {
            let config = &*config.as_ptr().cast::<QUERY_SERVICE_CONFIGW>();
            let description = &*description.as_ptr().cast::<SERVICE_DESCRIPTIONW>();
            let failures = &*failures.as_ptr().cast::<SERVICE_FAILURE_ACTIONSW>();
            Ok(Config {
                command: copy(config.lpBinaryPathName),
                start_type: config.dwStartType,
                error_control: config.dwErrorControl,
                display_name: copy(config.lpDisplayName),
                description: copy(description.lpDescription),
                reset_period: failures.dwResetPeriod,
                actions: if failures.lpsaActions.is_null() {
                    Vec::new()
                } else {
                    std::slice::from_raw_parts(failures.lpsaActions, failures.cActions as usize)
                        .to_vec()
                },
            })
        }
    }

    fn apply(&self, service: &Handle) -> io::Result<()> {
        // SAFETY: the strings end with a NUL; null pointers leave the rest as it is.
        if unsafe {
            ChangeServiceConfigW(
                service.0,
                SERVICE_NO_CHANGE,
                self.start_type,
                self.error_control,
                self.command.as_ptr(),
                ptr::null(),
                ptr::null_mut(),
                ptr::null(),
                ptr::null(),
                ptr::null(),
                self.display_name.as_ptr(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        let mut text = self.description.clone();
        let description = SERVICE_DESCRIPTIONW {
            lpDescription: text.as_mut_ptr(),
        };
        // An empty list, unlike a null one, removes the actions.
        let mut actions = self.actions.clone();
        let failures = SERVICE_FAILURE_ACTIONSW {
            dwResetPeriod: self.reset_period,
            cActions: actions.len() as u32,
            lpsaActions: actions.as_mut_ptr(),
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
        Ok(())
    }
}

// Calls a query once for the size it needs and again with a buffer of that size.
fn query(call: impl Fn(*mut u8, u32, &mut u32) -> i32) -> io::Result<Vec<u64>> {
    let mut needed = 0;
    if call(ptr::null_mut(), 0, &mut needed) == 0 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() != Some(ERROR_INSUFFICIENT_BUFFER as i32) {
            return Err(error);
        }
    }
    // u64 elements keep the structure aligned.
    let mut buffer = vec![0u64; (needed as usize).div_ceil(8).max(1)];
    let size = (buffer.len() * 8) as u32;
    if call(buffer.as_mut_ptr().cast(), size, &mut needed) == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(buffer)
}

// SAFETY: `text` is null or a NUL-terminated UTF-16 string.
unsafe fn copy(text: *const u16) -> Vec<u16> {
    if text.is_null() {
        return vec![0];
    }
    let mut length = 0;
    // SAFETY: the string ends with a NUL, which stops the count.
    while unsafe { *text.add(length) } != 0 {
        length += 1;
    }
    // SAFETY: `length` characters and the NUL.
    unsafe { std::slice::from_raw_parts(text, length + 1) }.to_vec()
}

struct WindowsFiles;

impl install::Files for WindowsFiles {
    fn create_dir_all(&self, path: &Path) -> io::Result<()> {
        std::fs::create_dir_all(path)
    }

    // Not CopyFile, which keeps the read-only attribute of a file on the answer disc; such a copy could not be
    // flushed, nor replaced by the next update.
    fn copy(&self, from: &Path, to: &Path) -> io::Result<()> {
        let mut source = File::open(from)?;
        let mut copy = File::create(to)?;
        io::copy(&mut source, &mut copy)?;
        copy.sync_all()
    }

    fn replace(&self, from: &Path, to: &Path) -> io::Result<()> {
        let (from, to) = (wide_path(from), wide_path(to));
        // SAFETY: both paths end with a NUL.
        if unsafe {
            MoveFileExW(
                from.as_ptr(),
                to.as_ptr(),
                MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH,
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn exists(&self, path: &Path) -> bool {
        path.exists()
    }

    fn remove(&self, path: &Path) -> io::Result<()> {
        std::fs::remove_file(path)
    }

    fn write(&self, path: &Path, contents: &[u8]) -> io::Result<()> {
        let mut file = File::create(path)?;
        file.write_all(contents)?;
        file.sync_all()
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

    fn create_service(&self, program: &Path) -> io::Result<Handle> {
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
        Config::of_this_build(program).apply(&service)?;
        Ok(service)
    }

    fn stop(&self, timeout: Duration) -> io::Result<()> {
        let mut status = SERVICE_STATUS::default();
        // SAFETY: `status` is valid for the call.
        if unsafe { ControlService(self.0, SERVICE_CONTROL_STOP, &mut status) } == 0 {
            // SAFETY: no memory requirements.
            match unsafe { GetLastError() } {
                ERROR_SERVICE_NOT_ACTIVE => return Ok(()),
                // Already stopping, or still starting.
                ERROR_SERVICE_CANNOT_ACCEPT_CTRL => {}
                error => return Err(io::Error::from_raw_os_error(error as i32)),
            }
        }
        let deadline = Instant::now() + timeout;
        loop {
            // SAFETY: `status` is valid for the call.
            if unsafe { QueryServiceStatus(self.0, &mut status) } == 0 {
                return Err(io::Error::last_os_error());
            }
            if status.dwCurrentState == SERVICE_STOPPED {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::TimedOut,
                    format!("it did not stop within {} seconds", timeout.as_secs()),
                ));
            }
            thread::sleep(Duration::from_millis(200));
        }
    }
}

fn wide_path(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain([0]).collect()
}

pub fn wide(text: &str) -> Vec<u16> {
    OsStr::new(text).encode_wide().chain([0]).collect()
}
