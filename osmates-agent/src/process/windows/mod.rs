pub mod create;

use std::fs::File;
use std::io;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::ptr;

use windows_sys::Win32::Foundation::{
    HANDLE_FLAG_INHERIT, INVALID_HANDLE_VALUE, SetHandleInformation, WAIT_OBJECT_0,
};
use windows_sys::Win32::System::JobObjects::TerminateJobObject;
use windows_sys::Win32::System::Pipes::CreatePipe;
use windows_sys::Win32::System::SystemInformation::{
    IMAGE_FILE_MACHINE_AMD64, IMAGE_FILE_MACHINE_ARM64,
};
use windows_sys::Win32::System::Threading::{GetExitCodeProcess, INFINITE, WaitForSingleObject};

use super::spawn::{Exit, Spawned};
use super::{Architecture, Signal, StartParams};
use crate::helper::Helper;
use crate::protocol::RpcError;
use crate::session;
use create::{Created, Spec};

// LocalSystem would need an account's password to run as it, so another account needs `desktop`.
pub fn spawn(params: &StartParams) -> Result<Spawned, RpcError> {
    if params.user.is_some() && !params.desktop {
        return Err(RpcError::invalid_params(
            "in Windows a program runs as LocalSystem unless it runs on the desktop; pass desktop with user",
        ));
    }
    let machine = machine_type(params.architecture);
    let stdin = params
        .stdin
        .then(|| pipe(true).map_err(|error| RpcError::system("cannot make a pipe", &error)))
        .transpose()?;
    let out = pipe(false).map_err(|error| RpcError::system("cannot make a pipe", &error))?;
    let err = pipe(false).map_err(|error| RpcError::system("cannot make a pipe", &error))?;
    let (stdin_parent, stdin_child) = split(stdin);

    let (process, group) = if params.desktop {
        start_on_desktop(params, machine, stdin_child, out.child, err.child)?
    } else {
        start_as_system(params, machine, &stdin_child, &out.child, &err.child)?
        // out.child, err.child and stdin_child drop here, closing the agent's child ends so the parent sees EOF.
    };

    Ok(Spawned {
        process: Process(process),
        group: Group(group),
        stdin: stdin_parent.map(|parent| Box::new(File::from(parent)) as Box<dyn io::Write + Send>),
        stdout: Box::new(File::from(out.parent)),
        stderr: Box::new(File::from(err.parent)),
    })
}

fn split(pipe: Option<Pipe>) -> (Option<OwnedHandle>, Option<OwnedHandle>) {
    match pipe {
        Some(pipe) => (Some(pipe.parent), Some(pipe.child)),
        None => (None, None),
    }
}

fn start_as_system(
    params: &StartParams,
    machine: Option<u16>,
    stdin: &Option<OwnedHandle>,
    stdout: &OwnedHandle,
    stderr: &OwnedHandle,
) -> Result<(OwnedHandle, OwnedHandle), RpcError> {
    let drive = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".to_string());
    let cwd = params.cwd.clone().unwrap_or(format!("{drive}\\"));
    for handle in stdin.iter().chain([stdout, stderr]) {
        inheritable(handle).map_err(|error| RpcError::system("cannot pass a pipe", &error))?;
    }
    let created = create::create(&Spec {
        argv: &params.argv,
        env: &params.env,
        cwd: &cwd,
        machine,
        kill_on_job_close: false,
        stdin: stdin.as_ref().map(OwnedHandle::as_raw_handle),
        stdout: stdout.as_raw_handle(),
        stderr: stderr.as_raw_handle(),
    })?;
    let Created { process, job, .. } = created;
    Ok((process, job))
}

fn start_on_desktop(
    params: &StartParams,
    machine: Option<u16>,
    stdin: Option<OwnedHandle>,
    stdout: OwnedHandle,
    stderr: OwnedHandle,
) -> Result<(OwnedHandle, OwnedHandle), RpcError> {
    let (token, _screen) = session::screen(params.user.as_deref())?;
    let helper = Helper::start(&token)?;
    let (process, job, _pid) = helper.start_program(
        &params.argv,
        &params.env,
        params.cwd.as_deref(),
        machine,
        stdin,
        stdout,
        stderr,
    )?;
    Ok((process, job))
}

fn machine_type(architecture: Option<Architecture>) -> Option<u16> {
    architecture.map(|architecture| match architecture {
        Architecture::Arm64 => IMAGE_FILE_MACHINE_ARM64,
        Architecture::X64 => IMAGE_FILE_MACHINE_AMD64,
    })
}

// The child end is inheritable only for a LocalSystem start, so no other program the agent starts can inherit it;
// the helper's copy is made inheritable as it is duplicated.
struct Pipe {
    parent: OwnedHandle,
    child: OwnedHandle,
}

fn pipe(child_reads: bool) -> io::Result<Pipe> {
    let (mut read, mut write) = (ptr::null_mut(), ptr::null_mut());
    // SAFETY: both handles are owned below.
    if unsafe { CreatePipe(&mut read, &mut write, ptr::null(), 0) } == 0 {
        return Err(io::Error::last_os_error());
    }
    if read == INVALID_HANDLE_VALUE || write == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: CreatePipe opened both handles.
    let (read, write) = unsafe {
        (
            OwnedHandle::from_raw_handle(read),
            OwnedHandle::from_raw_handle(write),
        )
    };
    let (parent, child) = if child_reads {
        (write, read)
    } else {
        (read, write)
    };
    Ok(Pipe { parent, child })
}

fn inheritable(handle: &OwnedHandle) -> io::Result<()> {
    // SAFETY: the handle is open.
    if unsafe {
        SetHandleInformation(
            handle.as_raw_handle(),
            HANDLE_FLAG_INHERIT,
            HANDLE_FLAG_INHERIT,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub struct Process(OwnedHandle);

impl Process {
    pub fn wait(&mut self) -> io::Result<Exit> {
        // SAFETY: the process handle is open.
        if unsafe { WaitForSingleObject(self.0.as_raw_handle(), INFINITE) } != WAIT_OBJECT_0 {
            return Err(io::Error::last_os_error());
        }
        let mut code = 0;
        // SAFETY: the process handle is open and `code` is valid.
        if unsafe { GetExitCodeProcess(self.0.as_raw_handle(), &mut code) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Exit {
            code: Some(code as i32),
            signal: None,
        })
    }

    pub fn reap(self) {}
}

// The job with the program and all it starts. There is no console to send Ctrl-C to, so every signal ends the job.
pub struct Group(OwnedHandle);

impl Group {
    pub fn signal(&self, _: Signal) -> io::Result<()> {
        // SAFETY: the job handle is open; a job whose processes ended has nothing to end.
        if unsafe { TerminateJobObject(self.0.as_raw_handle(), 1) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn kill(&self) {
        let _ = self.signal(Signal::Kill);
    }
}
