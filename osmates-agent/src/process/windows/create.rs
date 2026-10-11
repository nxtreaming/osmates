// The one place a Windows program is created, so no path skips the handle list or the job.

use std::collections::BTreeMap;
use std::io;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::ptr;

use windows_sys::Win32::Foundation::{CloseHandle, GENERIC_READ, HANDLE, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Globalization::{CSTR_EQUAL, CSTR_LESS_THAN, CompareStringOrdinal};
use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, FILE_SHARE_READ, FILE_SHARE_WRITE, GetFullPathNameW, OPEN_EXISTING, SearchPathW,
};
use windows_sys::Win32::System::Environment::{FreeEnvironmentStringsW, GetEnvironmentStringsW};
use windows_sys::Win32::System::JobObjects::{
    CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE, JOBOBJECT_EXTENDED_LIMIT_INFORMATION,
    JobObjectExtendedLimitInformation, SetInformationJobObject,
};
use windows_sys::Win32::System::SystemInformation::{GetSystemDirectoryW, GetWindowsDirectoryW};
use windows_sys::Win32::System::Threading::{
    CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, CreateProcessW, DeleteProcThreadAttributeList,
    EXTENDED_STARTUPINFO_PRESENT, InitializeProcThreadAttributeList,
    PROC_THREAD_ATTRIBUTE_HANDLE_LIST, PROC_THREAD_ATTRIBUTE_JOB_LIST,
    PROC_THREAD_ATTRIBUTE_MACHINE_TYPE, PROCESS_INFORMATION, STARTF_USESTDHANDLES, STARTUPINFOEXW,
    STARTUPINFOW, UpdateProcThreadAttribute,
};

use crate::helper::StartRequest;
use crate::process::command_line::{self, Lookup};
use crate::process::environment;
use crate::protocol::RpcError;
use crate::service::wide;

pub const AGENT: &str = "osmates-agent";

pub struct Created {
    pub process: OwnedHandle,
    pub job: OwnedHandle,
    pub pid: u32,
}

// Inheritable handles valid in the creating process; stdin none is NUL.
pub struct Spec<'a> {
    pub argv: &'a [String],
    pub env: &'a BTreeMap<String, String>,
    pub cwd: &'a str,
    pub machine: Option<u16>,
    // The job ends with its last handle, until `keep_after_close`.
    pub kill_on_job_close: bool,
    pub stdin: Option<HANDLE>,
    pub stdout: HANDLE,
    pub stderr: HANDLE,
}

pub fn from_helper(request: &StartRequest) -> Result<Created, RpcError> {
    let profile = std::env::var("USERPROFILE").unwrap_or_else(|_| "C:\\".to_string());
    let cwd = request.cwd.as_deref().unwrap_or(&profile);
    create(&Spec {
        argv: &request.argv,
        env: &request.env,
        cwd,
        machine: request.machine,
        // A helper that exits before the agent holds the job takes the program with it.
        kill_on_job_close: true,
        stdin: request.stdin.map(|handle| handle as HANDLE),
        stdout: request.stdout as HANDLE,
        stderr: request.stderr as HANDLE,
    })
}

pub fn create(spec: &Spec) -> Result<Created, RpcError> {
    let base = current_environment();
    let resolved = resolve(&spec.argv[0], spec.cwd, &base, spec.env)?;
    command_line::refuse_batch(&resolved)?;
    let application = wide(&resolved);
    let mut command = command_line::command_line(spec.argv)?;
    let mut block = environment::block(&base, spec.env, ordinal);
    let cwd = wide(spec.cwd);

    let nul = match spec.stdin {
        Some(_) => None,
        None => Some(
            open_nul(GENERIC_READ).map_err(|error| RpcError::system("cannot open NUL", &error))?,
        ),
    };
    let stdin = spec
        .stdin
        .unwrap_or_else(|| nul.as_ref().expect("NUL is open").as_raw_handle());
    let handles = [stdin, spec.stdout, spec.stderr];

    let job = make_job(spec.kill_on_job_close)
        .map_err(|error| RpcError::system("cannot make a job", &error))?;
    let mut attributes = AttributeList::new(2 + usize::from(spec.machine.is_some()))
        .map_err(|error| RpcError::system("cannot make the attribute list", &error))?;
    attributes
        .set(
            PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
            handles.as_ptr().cast(),
            size_of_val(&handles),
        )
        .map_err(|error| RpcError::system("cannot set the handle list", &error))?;
    let job_raw = job.as_raw_handle();
    attributes
        .set(
            PROC_THREAD_ATTRIBUTE_JOB_LIST,
            (&raw const job_raw).cast(),
            size_of::<HANDLE>(),
        )
        .map_err(|error| RpcError::system("cannot set the job list", &error))?;
    if let Some(machine) = spec.machine.as_ref() {
        attributes
            .set(
                PROC_THREAD_ATTRIBUTE_MACHINE_TYPE,
                std::ptr::from_ref(machine).cast(),
                size_of::<u16>(),
            )
            .map_err(|error| RpcError::system("cannot set the machine type", &error))?;
    }

    let info = STARTUPINFOEXW {
        StartupInfo: STARTUPINFOW {
            cb: size_of::<STARTUPINFOEXW>() as u32,
            dwFlags: STARTF_USESTDHANDLES,
            hStdInput: stdin,
            hStdOutput: spec.stdout,
            hStdError: spec.stderr,
            ..Default::default()
        },
        lpAttributeList: attributes.as_ptr(),
    };
    let mut process = PROCESS_INFORMATION::default();
    // SAFETY: the strings, the environment, the handles and the attribute list outlive the call; `info` says its size.
    let created = unsafe {
        CreateProcessW(
            application.as_ptr(),
            command.as_mut_ptr(),
            ptr::null(),
            ptr::null(),
            1,
            EXTENDED_STARTUPINFO_PRESENT | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
            block.as_mut_ptr().cast(),
            cwd.as_ptr(),
            &info.StartupInfo,
            &mut process,
        )
    } != 0;
    if !created {
        let error = io::Error::last_os_error();
        return Err(RpcError::system(
            &format!("cannot run {}", spec.argv[0]),
            &error,
        ));
    }
    // SAFETY: CreateProcessW opened both handles; the thread's is not needed.
    unsafe { CloseHandle(process.hThread) };
    // SAFETY: CreateProcessW opened the process handle.
    Ok(Created {
        process: unsafe { OwnedHandle::from_raw_handle(process.hProcess) },
        job,
        pid: process.dwProcessId,
    })
}

// CompareStringOrdinal(ignore case), as Windows documents an environment block is sorted.
fn ordinal(a: &str, b: &str) -> std::cmp::Ordering {
    let a: Vec<u16> = a.encode_utf16().collect();
    let b: Vec<u16> = b.encode_utf16().collect();
    // SAFETY: both strings are valid for their lengths.
    match unsafe { CompareStringOrdinal(a.as_ptr(), a.len() as i32, b.as_ptr(), b.len() as i32, 1) }
    {
        CSTR_LESS_THAN => std::cmp::Ordering::Less,
        CSTR_EQUAL => std::cmp::Ordering::Equal,
        _ => std::cmp::Ordering::Greater,
    }
}

// `osmates-agent` is the agent's own executable, whose `archive` the host runs for the clipboard's files (ADR-0045).
fn resolve(
    program: &str,
    cwd: &str,
    base: &[(String, String)],
    overrides: &BTreeMap<String, String>,
) -> Result<String, RpcError> {
    if program == AGENT {
        return std::env::current_exe()
            .map(|path| path.to_string_lossy().into_owned())
            .map_err(|error| RpcError::system("cannot find the agent's executable", &error));
    }
    match command_line::classify(program) {
        Lookup::Absolute(path) => Ok(path),
        Lookup::WorkingDir(path) => full_path(&command_line::in_working_dir(&path, cwd)?)
            .map_err(|error| RpcError::system(&format!("cannot resolve {program}"), &error)),
        Lookup::Search(name) => {
            let path = merged_path(base, overrides);
            let system = system_directory();
            let windows = windows_directory();
            search(
                &name,
                &command_line::search_path(path.as_deref(), &system, &windows),
            )
            .ok_or_else(|| {
                RpcError::system(
                    &format!("cannot run {name}"),
                    &io::Error::from_raw_os_error(2),
                )
            })
        }
    }
}

fn merged_path(base: &[(String, String)], overrides: &BTreeMap<String, String>) -> Option<String> {
    overrides
        .iter()
        .find(|(name, _)| name.eq_ignore_ascii_case("path"))
        .map(|(_, value)| value.clone())
        .or_else(|| {
            base.iter()
                .find(|(name, _)| name.eq_ignore_ascii_case("path"))
                .map(|(_, value)| value.clone())
        })
}

fn current_environment() -> Vec<(String, String)> {
    // SAFETY: the block is freed below.
    let raw = unsafe { GetEnvironmentStringsW() };
    if raw.is_null() {
        return Vec::new();
    }
    let mut length = 0;
    // SAFETY: the block ends in two NULs.
    while unsafe { *raw.add(length) } != 0 || unsafe { *raw.add(length + 1) } != 0 {
        length += 1;
    }
    // SAFETY: the block spans `length + 1` units up to the second NUL.
    let units = unsafe { std::slice::from_raw_parts(raw, length + 1) };
    let pairs = environment::parse(units);
    // SAFETY: the block came from GetEnvironmentStringsW and is freed once.
    unsafe { FreeEnvironmentStringsW(raw) };
    pairs
}

fn search(name: &str, path: &str) -> Option<String> {
    let name = wide(name);
    let path = wide(path);
    let extension = wide(".exe");
    let mut buffer = vec![0u16; 1024];
    // SAFETY: the strings outlive the call; `buffer` holds its length.
    let length = unsafe {
        SearchPathW(
            path.as_ptr(),
            name.as_ptr(),
            extension.as_ptr(),
            buffer.len() as u32,
            buffer.as_mut_ptr(),
            ptr::null_mut(),
        )
    };
    (length > 0 && (length as usize) < buffer.len())
        .then(|| String::from_utf16_lossy(&buffer[..length as usize]))
}

fn full_path(path: &str) -> io::Result<String> {
    let wide = wide(path);
    let mut buffer = vec![0u16; 1024];
    // SAFETY: `wide` outlives the call; `buffer` holds its length.
    let length = unsafe {
        GetFullPathNameW(
            wide.as_ptr(),
            buffer.len() as u32,
            buffer.as_mut_ptr(),
            ptr::null_mut(),
        )
    };
    if length == 0 || length as usize >= buffer.len() {
        return Err(io::Error::last_os_error());
    }
    Ok(String::from_utf16_lossy(&buffer[..length as usize]))
}

fn system_directory() -> String {
    let mut buffer = [0u16; 260];
    // SAFETY: `buffer` holds its length.
    let length = unsafe { GetSystemDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) };
    String::from_utf16_lossy(&buffer[..length as usize])
}

fn windows_directory() -> String {
    let mut buffer = [0u16; 260];
    // SAFETY: `buffer` holds its length.
    let length = unsafe { GetWindowsDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) };
    String::from_utf16_lossy(&buffer[..length as usize])
}

fn open_nul(access: u32) -> io::Result<OwnedHandle> {
    let name = wide("NUL");
    let attributes = SECURITY_ATTRIBUTES {
        nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
        lpSecurityDescriptor: ptr::null_mut(),
        bInheritHandle: 1,
    };
    // SAFETY: `name` and `attributes` outlive the call.
    let handle = unsafe {
        CreateFileW(
            name.as_ptr(),
            access,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            &attributes,
            OPEN_EXISTING,
            0,
            ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: CreateFileW opened the handle.
    Ok(unsafe { OwnedHandle::from_raw_handle(handle) })
}

fn make_job(kill_on_job_close: bool) -> io::Result<OwnedHandle> {
    // SAFETY: an unnamed job with default security.
    let job = unsafe { CreateJobObjectW(ptr::null(), ptr::null()) };
    if job.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: CreateJobObjectW opened the handle.
    let job = unsafe { OwnedHandle::from_raw_handle(job) };
    if kill_on_job_close {
        set_limits(&job, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE)?;
    }
    Ok(job)
}

// Clears every limit, so the job's programs outlive its handles, as they outlive an agent restart.
pub fn keep_after_close(job: &OwnedHandle) -> io::Result<()> {
    set_limits(job, 0)
}

fn set_limits(job: &OwnedHandle, flags: u32) -> io::Result<()> {
    let mut limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
    limits.BasicLimitInformation.LimitFlags = flags;
    // SAFETY: the job is open, and `limits` is the structure the class names, of the size given.
    if unsafe {
        SetInformationJobObject(
            job.as_raw_handle(),
            JobObjectExtendedLimitInformation,
            (&raw const limits).cast(),
            size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

struct AttributeList {
    buffer: Vec<u8>,
}

impl AttributeList {
    fn new(count: usize) -> io::Result<AttributeList> {
        let mut size = 0;
        // SAFETY: a null list asks for the size it needs for `count` attributes.
        unsafe { InitializeProcThreadAttributeList(ptr::null_mut(), count as u32, 0, &mut size) };
        let mut list = AttributeList {
            buffer: vec![0u8; size],
        };
        // SAFETY: the buffer holds `size` bytes.
        if unsafe { InitializeProcThreadAttributeList(list.as_ptr(), count as u32, 0, &mut size) }
            == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(list)
    }

    fn set(
        &mut self,
        attribute: u32,
        value: *const std::ffi::c_void,
        size: usize,
    ) -> io::Result<()> {
        // SAFETY: `value` points at `size` bytes that outlive the process creation.
        if unsafe {
            UpdateProcThreadAttribute(
                self.as_ptr(),
                0,
                attribute as usize,
                value,
                size,
                ptr::null_mut(),
                ptr::null(),
            )
        } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn as_ptr(&mut self) -> *mut std::ffi::c_void {
        self.buffer.as_mut_ptr().cast()
    }
}

impl Drop for AttributeList {
    fn drop(&mut self) {
        // SAFETY: the list was initialized and is deleted once.
        unsafe { DeleteProcThreadAttributeList(self.buffer.as_mut_ptr().cast()) };
    }
}

// Windows only: `cargo test --no-run --target aarch64-pc-windows-gnullvm`, then the test binary in a guest.
#[cfg(test)]
mod tests {
    use super::*;
    use windows_sys::Win32::Foundation::{GENERIC_WRITE, WAIT_OBJECT_0, WAIT_TIMEOUT};
    use windows_sys::Win32::System::Threading::{TerminateProcess, WaitForSingleObject};

    fn ping(kill_on_job_close: bool) -> Created {
        let (stdout, stderr) = (
            open_nul(GENERIC_WRITE).unwrap(),
            open_nul(GENERIC_WRITE).unwrap(),
        );
        let argv = ["ping.exe", "-n", "30", "127.0.0.1"].map(String::from);
        create(&Spec {
            argv: &argv,
            env: &BTreeMap::new(),
            cwd: "C:\\",
            machine: None,
            kill_on_job_close,
            stdin: None,
            stdout: stdout.as_raw_handle(),
            stderr: stderr.as_raw_handle(),
        })
        .unwrap()
    }

    fn waits(process: &OwnedHandle, milliseconds: u32) -> u32 {
        // SAFETY: the process handle is open.
        unsafe { WaitForSingleObject(process.as_raw_handle(), milliseconds) }
    }

    #[test]
    fn a_helper_job_ends_with_its_last_handle_until_it_is_kept() {
        let Created { process, job, .. } = ping(true);
        assert_eq!(waits(&process, 500), WAIT_TIMEOUT);
        drop(job);
        assert_eq!(
            waits(&process, 5000),
            WAIT_OBJECT_0,
            "closing the job ended it"
        );

        let Created { process, job, .. } = ping(true);
        keep_after_close(&job).unwrap();
        drop(job);
        assert_eq!(
            waits(&process, 1000),
            WAIT_TIMEOUT,
            "a kept job outlives its handle"
        );
        // SAFETY: the process handle is open.
        unsafe { TerminateProcess(process.as_raw_handle(), 1) };

        let Created { process, job, .. } = ping(false);
        drop(job);
        assert_eq!(
            waits(&process, 1000),
            WAIT_TIMEOUT,
            "an agent's job outlives its handle"
        );
        // SAFETY: the process handle is open.
        unsafe { TerminateProcess(process.as_raw_handle(), 1) };
    }
}
