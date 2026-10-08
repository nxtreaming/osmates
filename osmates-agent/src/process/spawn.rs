use std::io;
#[cfg(unix)]
use std::os::unix::process::CommandExt;
#[cfg(windows)]
use std::os::windows::process::CommandExt;
#[cfg(unix)]
use std::path::Path;
use std::process::{Child, Command};

use super::{Signal, StartParams};
use crate::protocol::RpcError;
#[cfg(unix)]
use crate::users::Account;

#[cfg(unix)]
pub const DEFAULT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Exit {
    pub code: Option<i32>,
    pub signal: Option<i32>,
}

// A clean environment for the account the process runs as, in its home unless the request names a directory.
#[cfg(unix)]
pub fn prepare(command: &mut Command, params: &StartParams) -> Result<(), RpcError> {
    let current = Account::current()
        .map_err(|error| RpcError::system("cannot read the agent's account", &error))?;
    let account = match &params.user {
        Some(name) => Account::named(name)
            .map_err(|error| RpcError::system("cannot read the account database", &error))?
            .ok_or_else(|| RpcError::invalid_params(format!("there is no user \"{name}\"")))?,
        None => current.clone(),
    };
    let directory = match &params.cwd {
        Some(directory) => directory.as_str(),
        None if Path::new(&account.home).is_dir() => &account.home,
        None => "/",
    };
    command
        .env_clear()
        .env("PATH", DEFAULT_PATH)
        .env("HOME", &account.home)
        .env("USER", &account.name)
        .env("LOGNAME", &account.name)
        .env("SHELL", &account.shell)
        .env("LANG", "C.UTF-8")
        .envs(&params.env)
        .current_dir(directory)
        // Own process group, so a timeout or a release reaches everything the process started.
        .process_group(0);
    if account.uid != current.uid {
        let groups = account
            .groups()
            .map_err(|error| RpcError::system("cannot read the account's groups", &error))?;
        let (uid, gid) = (account.uid, account.gid);
        // SAFETY: runs between fork and exec and makes only async-signal-safe system calls.
        unsafe {
            command.pre_exec(move || {
                if libc::setgroups(groups.len() as _, groups.as_ptr()) != 0
                    || libc::setgid(gid) != 0
                    || libc::setuid(uid) != 0
                {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
    }
    Ok(())
}

// The service's own environment, which Windows programs need much of, in the system drive's root unless the
// request names a directory. Another account would need its password.
#[cfg(windows)]
pub fn prepare(command: &mut Command, params: &StartParams) -> Result<(), RpcError> {
    if params.user.is_some() {
        return Err(RpcError::invalid_params(
            "processes in Windows guests run as LocalSystem; another account needs its password",
        ));
    }
    let drive = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".to_string());
    let directory = params.cwd.clone().unwrap_or(format!("{drive}\\"));
    command
        .envs(&params.env)
        .current_dir(directory)
        .creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW);
    Ok(())
}

// Leaves the process a zombie, so the id of its group cannot name another group until `Child::wait` reaps it.
#[cfg(unix)]
pub fn wait(child: &mut Child) -> io::Result<Exit> {
    // SAFETY: `siginfo_t` is plain data, which waitid fills in.
    let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
    loop {
        // SAFETY: `info` is valid for the call.
        let result = unsafe {
            libc::waitid(
                libc::P_PID,
                child.id(),
                &mut info,
                libc::WEXITED | libc::WNOWAIT,
            )
        };
        if result == 0 {
            break;
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
    // SAFETY: waitid filled in the state of a child that ended.
    let status = unsafe { info.si_status() };
    Ok(if info.si_code == libc::CLD_EXITED {
        Exit {
            code: Some(status),
            signal: None,
        }
    } else {
        Exit {
            code: None,
            signal: Some(status),
        }
    })
}

#[cfg(windows)]
pub fn wait(child: &mut Child) -> io::Result<Exit> {
    Ok(Exit {
        code: child.wait()?.code(),
        signal: None,
    })
}

#[cfg(unix)]
pub struct Group(libc::pid_t);

#[cfg(unix)]
impl Group {
    pub fn of(child: &Child) -> io::Result<Group> {
        Ok(Group(child.id() as libc::pid_t))
    }

    pub fn signal(&self, signal: Signal) -> io::Result<()> {
        let number = match signal {
            Signal::Interrupt => libc::SIGINT,
            Signal::Terminate => libc::SIGTERM,
            Signal::Kill => libc::SIGKILL,
        };
        // SAFETY: no memory requirements.
        if unsafe { libc::kill(-self.0, number) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn kill(&self) {
        let _ = self.signal(Signal::Kill);
    }
}

// A job object with the process and the processes it starts. There is no console to send Ctrl-C to, so every
// signal terminates the job.
#[cfg(windows)]
pub struct Group(windows_sys::Win32::Foundation::HANDLE);

// SAFETY: a job handle can be used from any thread.
#[cfg(windows)]
unsafe impl Send for Group {}
#[cfg(windows)]
unsafe impl Sync for Group {}

#[cfg(windows)]
impl Group {
    pub fn of(child: &Child) -> io::Result<Group> {
        use std::os::windows::io::AsRawHandle;
        use windows_sys::Win32::System::JobObjects::{AssignProcessToJobObject, CreateJobObjectW};
        // SAFETY: an unnamed job with default security.
        let job = unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) };
        if job.is_null() {
            return Err(io::Error::last_os_error());
        }
        let group = Group(job);
        // SAFETY: both handles are open.
        if unsafe { AssignProcessToJobObject(group.0, child.as_raw_handle()) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(group)
    }

    pub fn signal(&self, _: Signal) -> io::Result<()> {
        // SAFETY: the job is open; a job whose processes ended has nothing to end.
        if unsafe { windows_sys::Win32::System::JobObjects::TerminateJobObject(self.0, 1) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn kill(&self) {
        let _ = self.signal(Signal::Kill);
    }
}

#[cfg(windows)]
impl Drop for Group {
    fn drop(&mut self) {
        // SAFETY: the job is open and owned here; closing it leaves its processes running.
        unsafe { windows_sys::Win32::Foundation::CloseHandle(self.0) };
    }
}
