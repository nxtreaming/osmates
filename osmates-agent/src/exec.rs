use std::collections::BTreeMap;
use std::io::{self, Read, Write};
#[cfg(unix)]
use std::os::unix::process::{CommandExt, ExitStatusExt};
#[cfg(windows)]
use std::os::windows::process::CommandExt;
#[cfg(unix)]
use std::path::Path;
use std::process::{Child, Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;
#[cfg(unix)]
use crate::users::Account;

pub const MAX_TIMEOUT: Duration = Duration::from_secs(60 * 60);

// Both streams at this size, base64 encoded, still fit in one message.
pub const MAX_OUTPUT: usize = 256 * 1024;

#[cfg(unix)]
const DEFAULT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

const KILL_GRACE: Duration = Duration::from_secs(1);

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Params {
    pub argv: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    pub cwd: Option<String>,
    pub user: Option<String>,
    pub stdin: Option<String>,
    pub timeout_ms: u64,
    pub output_limit: usize,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Outcome {
    pub exit_code: Option<i32>,
    pub signal: Option<i32>,
    pub stdout: String,
    pub stderr: String,
    pub stdout_truncated: bool,
    pub stderr_truncated: bool,
    pub timed_out: bool,
}

pub fn run(params: Params) -> Result<Outcome, RpcError> {
    let Some(program) = params.argv.first() else {
        return Err(RpcError::invalid_params("argv is empty"));
    };
    let timeout = Duration::from_millis(params.timeout_ms);
    if timeout.is_zero() || timeout > MAX_TIMEOUT {
        return Err(RpcError::invalid_params(format!(
            "timeoutMs must be between 1 and {}",
            MAX_TIMEOUT.as_millis()
        )));
    }
    if params.output_limit > MAX_OUTPUT {
        return Err(RpcError::invalid_params(format!(
            "outputLimit must be at most {MAX_OUTPUT}"
        )));
    }
    let input = match &params.stdin {
        Some(text) => Some(
            BASE64
                .decode(text)
                .map_err(|error| RpcError::invalid_params(format!("stdin: {error}")))?,
        ),
        None => None,
    };

    let mut command = Command::new(program);
    command
        .args(&params.argv[1..])
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    prepare(&mut command, &params)?;

    let deadline = Instant::now() + timeout;
    let mut child = command
        .spawn()
        .map_err(|error| RpcError::system(&format!("cannot run {program}"), &error))?;
    let group = match Group::of(&child) {
        Ok(group) => group,
        Err(error) => {
            let _ = child.kill();
            let _ = child.wait();
            return Err(RpcError::system(&format!("cannot watch {program}"), &error));
        }
    };
    if let (Some(mut pipe), Some(input)) = (child.stdin.take(), input) {
        // A command that never reads stdin closes the pipe, which ends this write.
        thread::spawn(move || {
            let _ = pipe.write_all(&input);
        });
    }
    let mut stdout = Capture::start(
        child.stdout.take().expect("stdout is piped"),
        params.output_limit,
    );
    let mut stderr = Capture::start(
        child.stderr.take().expect("stderr is piped"),
        params.output_limit,
    );
    let (exited, exit) = mpsc::channel();
    thread::spawn(move || {
        let _ = exited.send(child.wait());
    });

    let mut timed_out = false;
    let status = match exit.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
        Ok(status) => status,
        Err(RecvTimeoutError::Timeout) => {
            timed_out = true;
            group.kill();
            exit.recv().expect("the waiting thread always sends")
        }
        Err(RecvTimeoutError::Disconnected) => unreachable!("the waiting thread always sends"),
    }
    .map_err(|error| RpcError::system(&format!("cannot wait for {program}"), &error))?;

    // Output can stay open after the command exits, held by a process it started in the background.
    if !(stdout.wait_until(deadline) && stderr.wait_until(deadline)) {
        timed_out = true;
        group.kill();
        let grace = Instant::now() + KILL_GRACE;
        stdout.wait_until(grace);
        stderr.wait_until(grace);
    }
    let (stdout, stdout_truncated) = stdout.take();
    let (stderr, stderr_truncated) = stderr.take();
    Ok(Outcome {
        exit_code: status.code(),
        signal: signal(&status),
        stdout: BASE64.encode(stdout),
        stderr: BASE64.encode(stderr),
        stdout_truncated,
        stderr_truncated,
        timed_out,
    })
}

// A clean environment for the account the command runs as, in its home unless the request names a directory.
#[cfg(unix)]
fn prepare(command: &mut Command, params: &Params) -> Result<(), RpcError> {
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
        // Own process group, so a timeout kills everything the command started.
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
fn prepare(command: &mut Command, params: &Params) -> Result<(), RpcError> {
    if params.user.is_some() {
        return Err(RpcError::invalid_params(
            "commands in Windows guests run as LocalSystem; another account needs its password",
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

#[cfg(unix)]
fn signal(status: &ExitStatus) -> Option<i32> {
    status.signal()
}

#[cfg(windows)]
fn signal(_: &ExitStatus) -> Option<i32> {
    None
}

// What a timeout kills: the command's process group.
#[cfg(unix)]
struct Group(libc::pid_t);

#[cfg(unix)]
impl Group {
    fn of(child: &Child) -> io::Result<Group> {
        Ok(Group(child.id() as libc::pid_t))
    }

    fn kill(&self) {
        // SAFETY: no memory requirements; a group that already ended fails with ESRCH.
        unsafe {
            libc::kill(-self.0, libc::SIGKILL);
        }
    }
}

// What a timeout kills: a job object with the command and the processes it starts.
#[cfg(windows)]
struct Group(windows_sys::Win32::Foundation::HANDLE);

#[cfg(windows)]
impl Group {
    fn of(child: &Child) -> io::Result<Group> {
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

    fn kill(&self) {
        // SAFETY: the job is open; a job whose processes ended has nothing to end.
        unsafe { windows_sys::Win32::System::JobObjects::TerminateJobObject(self.0, 1) };
    }
}

#[cfg(windows)]
impl Drop for Group {
    fn drop(&mut self) {
        // SAFETY: the job is open and owned here; closing it leaves its processes running.
        unsafe { windows_sys::Win32::Foundation::CloseHandle(self.0) };
    }
}

struct Capture {
    output: Arc<Mutex<(Vec<u8>, bool)>>,
    finished: mpsc::Receiver<()>,
    done: bool,
}

impl Capture {
    fn start(mut stream: impl Read + Send + 'static, limit: usize) -> Capture {
        let output = Arc::new(Mutex::new((Vec::new(), false)));
        let (finish, finished) = mpsc::channel();
        let shared = Arc::clone(&output);
        thread::spawn(move || {
            let mut buffer = [0u8; 16 * 1024];
            loop {
                let count = match stream.read(&mut buffer) {
                    Ok(0) => break,
                    Ok(count) => count,
                    Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                };
                let mut output = shared.lock().expect("the capture lock is never poisoned");
                let room = limit - output.0.len();
                output.0.extend_from_slice(&buffer[..count.min(room)]);
                output.1 |= count > room;
            }
            let _ = finish.send(());
        });
        Capture {
            output,
            finished,
            done: false,
        }
    }

    fn wait_until(&mut self, deadline: Instant) -> bool {
        self.done = self.done
            || self
                .finished
                .recv_timeout(deadline.saturating_duration_since(Instant::now()))
                .is_ok();
        self.done
    }

    fn take(self) -> (Vec<u8>, bool) {
        std::mem::take(
            &mut *self
                .output
                .lock()
                .expect("the capture lock is never poisoned"),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params(argv: &[&str]) -> Params {
        Params {
            argv: argv.iter().map(|argument| argument.to_string()).collect(),
            env: BTreeMap::new(),
            cwd: None,
            user: None,
            stdin: None,
            timeout_ms: 10_000,
            output_limit: 1024,
        }
    }

    fn text(base64: &str) -> String {
        String::from_utf8(BASE64.decode(base64).unwrap()).unwrap()
    }

    #[test]
    fn runs_a_program_with_its_arguments() {
        let outcome = run(params(&["sh", "-c", "echo out; echo err >&2; exit 3"])).unwrap();
        assert_eq!(outcome.exit_code, Some(3));
        assert_eq!(outcome.signal, None);
        assert_eq!(text(&outcome.stdout), "out\n");
        assert_eq!(text(&outcome.stderr), "err\n");
        assert!(!outcome.timed_out);
    }

    #[test]
    fn arguments_are_not_interpreted_by_a_shell() {
        let outcome = run(params(&["echo", "$HOME", "; true"])).unwrap();
        assert_eq!(text(&outcome.stdout), "$HOME ; true\n");
    }

    #[test]
    fn passes_input_environment_and_directory() {
        let mut request = params(&["sh", "-c", "cat; echo \" $GREETING\"; pwd"]);
        request.stdin = Some(BASE64.encode("hello"));
        request.env.insert("GREETING".into(), "hi".into());
        request.cwd = Some("/".into());
        let outcome = run(request).unwrap();
        assert_eq!(text(&outcome.stdout), "hello hi\n/\n");
    }

    #[test]
    fn the_environment_starts_clean() {
        let outcome = run(params(&[
            "sh",
            "-c",
            "echo \"$PATH|$LANG|${CARGO:-unset}\"",
        ]))
        .unwrap();
        assert_eq!(
            text(&outcome.stdout),
            format!("{DEFAULT_PATH}|C.UTF-8|unset\n")
        );
    }

    #[test]
    fn keeps_only_the_output_limit() {
        let mut request = params(&["sh", "-c", "head -c 100000 /dev/zero"]);
        request.output_limit = 10;
        let outcome = run(request).unwrap();
        assert_eq!(BASE64.decode(&outcome.stdout).unwrap().len(), 10);
        assert!(outcome.stdout_truncated);
        assert!(!outcome.stderr_truncated);
        assert_eq!(outcome.exit_code, Some(0));
    }

    #[test]
    fn kills_a_command_that_runs_too_long() {
        let mut request = params(&["sh", "-c", "echo started; sleep 30"]);
        request.timeout_ms = 300;
        let started = Instant::now();
        let outcome = run(request).unwrap();
        assert!(started.elapsed() < Duration::from_secs(5));
        assert!(outcome.timed_out);
        assert_eq!(outcome.signal, Some(libc::SIGKILL));
        assert_eq!(text(&outcome.stdout), "started\n");
    }

    #[test]
    fn kills_background_processes_that_keep_the_output_open() {
        let mut request = params(&["sh", "-c", "sleep 30 & echo done"]);
        request.timeout_ms = 300;
        let started = Instant::now();
        let outcome = run(request).unwrap();
        assert!(started.elapsed() < Duration::from_secs(5));
        assert_eq!(outcome.exit_code, Some(0));
        assert!(outcome.timed_out);
        assert_eq!(text(&outcome.stdout), "done\n");
    }

    #[test]
    fn a_missing_program_is_a_system_error() {
        let error = run(params(&["osmates-no-such-program"])).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(
            error
                .message
                .starts_with("cannot run osmates-no-such-program")
        );
    }

    #[test]
    fn refuses_invalid_requests() {
        assert_eq!(run(params(&[])).unwrap_err().code, RpcError::INVALID_PARAMS);
        let mut request = params(&["true"]);
        request.timeout_ms = 0;
        assert_eq!(run(request).unwrap_err().code, RpcError::INVALID_PARAMS);
        let mut request = params(&["true"]);
        request.output_limit = MAX_OUTPUT + 1;
        assert_eq!(run(request).unwrap_err().code, RpcError::INVALID_PARAMS);
        let mut request = params(&["true"]);
        request.user = Some("osmates-no-such-user".into());
        assert_eq!(run(request).unwrap_err().code, RpcError::INVALID_PARAMS);
    }
}
