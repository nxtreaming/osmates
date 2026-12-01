// Programs on the desktop of the user at the screen (ADR-0041): the daemon makes their pipes and sends the program's
// ends to the user's helper, which starts the program in its session and keeps its end until the daemon reaps it.

use super::*;

// What a desktop start asks of the helper; the daemon sends the program's three descriptors with it.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct DesktopStart {
    argv: Vec<String>,
    env: std::collections::BTreeMap<String, String>,
    cwd: Option<String>,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct ChildWait {
    pub(super) pid: u32,
    #[serde(default)]
    pub(super) wait_ms: u64,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct ChildReap {
    pub(super) pid: u32,
}

// A program the helper started on the desktop. Its end is kept as a zombie until the daemon reaps it, so that its
// process group's id names no other group while the daemon may signal it.
pub(super) struct Child {
    pub(super) process: std::process::Child,
    pub(super) exit: Option<Exit>,
    pub(super) released: bool,
}

#[derive(Default)]
pub(super) struct Children {
    running: Mutex<HashMap<u32, Child>>,
    changed: Condvar,
}

impl Children {
    pub(super) fn lock(&self) -> MutexGuard<'_, HashMap<u32, Child>> {
        self.running
            .lock()
            .expect("the children's lock is never poisoned")
    }

    pub(super) fn ended(&self, pid: u32, exit: Exit) {
        let mut running = self.lock();
        if let Some(child) = running.get_mut(&pid) {
            child.exit = Some(exit);
            if child.released {
                reap(&mut running, pid);
            }
        }
        self.changed.notify_all();
    }

    pub(super) fn release(&self, pid: u32) {
        let mut running = self.lock();
        if let Some(child) = running.get_mut(&pid) {
            child.released = true;
            if child.exit.is_some() {
                reap(&mut running, pid);
            }
        }
    }

    pub(super) fn release_all(&self) {
        let pids: Vec<u32> = self.lock().keys().copied().collect();
        for pid in pids {
            self.release(pid);
        }
    }

    pub(super) fn wait(&self, pid: u32, wait: Duration) -> Result<Value, RpcError> {
        let running = self.lock();
        let (running, _) = self
            .changed
            .wait_timeout_while(running, wait, |running| {
                running.get(&pid).is_some_and(|child| child.exit.is_none())
            })
            .expect("the children's lock is never poisoned");
        let child = running.get(&pid).ok_or_else(|| {
            RpcError::invalid_params(format!("the helper started no program {pid}"))
        })?;
        Ok(match child.exit {
            Some(exit) => json!({ "exited": true, "code": exit.code, "signal": exit.signal }),
            None => json!({ "exited": false }),
        })
    }
}

fn reap(running: &mut HashMap<u32, Child>, pid: u32) {
    if let Some(mut child) = running.remove(&pid) {
        let _ = child.process.wait();
    }
}

// The program as the helper's user, in its session, with that account's environment and the user's temporary folder.
pub(super) fn spawn_desktop(
    start: &DesktopStart,
    [stdin, stdout, stderr]: [OwnedFd; MAX_DESCRIPTORS],
) -> Result<std::process::Child, RpcError> {
    let account = Account::current()
        .map_err(|error| RpcError::system("cannot read the helper's account", &error))?;
    let mut environment = crate::process::unix::account_environment(&account);
    if let Some(temporary) = crate::clipboard::macos::user_temporary_folder() {
        environment.insert("TMPDIR".to_string(), temporary);
    }
    environment.extend(start.env.clone());
    let Some(program) = start.argv.first() else {
        return Err(RpcError::invalid_params("argv is empty"));
    };
    // `osmates-agent` is the agent's own executable, as for the clipboard's archive (ADR-0045 point 5).
    let program = match (program.as_str(), own_executable()) {
        ("osmates-agent", Some(own)) => own,
        _ => PathBuf::from(program),
    };
    let directory = match &start.cwd {
        Some(directory) => PathBuf::from(directory),
        None if Path::new(&account.home).is_dir() => PathBuf::from(&account.home),
        None => PathBuf::from("/"),
    };
    Command::new(&program)
        .args(&start.argv[1..])
        .env_clear()
        .envs(&environment)
        .current_dir(directory)
        .process_group(0)
        .stdin(Stdio::from(stdin))
        .stdout(Stdio::from(stdout))
        .stderr(Stdio::from(stderr))
        .spawn()
        .map_err(|error| RpcError::system(&format!("cannot run {}", program.display()), &error))
}

// A desktop program the helper of `uid` started, which the daemon follows through it.
pub struct Desktop {
    pub(super) uid: u32,
    pub(super) user: String,
    pub(super) pid: u32,
}

pub struct DesktopStarted {
    pub desktop: Desktop,
    pub pid: u32,
    pub stdin: Option<io::PipeWriter>,
    pub stdout: io::PipeReader,
    pub stderr: io::PipeReader,
}

// The program runs in the session of the user at the screen, started by that user's helper with the three pipes'
// ends the daemon sends it (ADR-0041).
pub fn start_desktop(params: &StartParams) -> Result<DesktopStarted, RpcError> {
    let helper = Resident::current(HELPER_WAIT)?;
    if params
        .user
        .as_deref()
        .is_some_and(|user| user != helper.user)
    {
        return Err(RpcError::not_signed_in(Some(&helper.user)));
    }
    start_through(registry(), &helper, params)
}

pub(super) fn start_through(
    registry: &Registry,
    helper: &Resident,
    params: &StartParams,
) -> Result<DesktopStarted, RpcError> {
    let pipe = || io::pipe().map_err(|error| RpcError::system("cannot make a pipe", &error));
    let (stdin_child, stdin): (OwnedFd, Option<io::PipeWriter>) = if params.stdin {
        let (reader, writer) = pipe()?;
        (reader.into(), Some(writer))
    } else {
        let null = fs::File::open("/dev/null")
            .map_err(|error| RpcError::system("cannot open /dev/null", &error))?;
        (null.into(), None)
    };
    let (stdout, stdout_child) = pipe()?;
    let (stderr, stderr_child) = pipe()?;
    let start = DesktopStart {
        argv: params.argv.clone(),
        env: params.env.clone(),
        cwd: params.cwd.clone(),
    };
    let descriptors = [
        stdin_child.as_raw_fd(),
        stdout_child.as_raw_fd(),
        stderr_child.as_raw_fd(),
    ];
    let (answer, _) = registry.call_with(
        helper.uid,
        &helper.user,
        "start",
        serde_json::to_value(&start).expect("a start always serialises"),
        &[],
        &descriptors,
        START_WAIT,
    )?;
    let pid = answer
        .get("pid")
        .and_then(Value::as_u64)
        .and_then(|pid| u32::try_from(pid).ok())
        .filter(|&pid| pid > 1)
        .ok_or_else(|| {
            RpcError::failed(format!("the session helper of {} sent no pid", helper.user))
        })?;
    Ok(DesktopStarted {
        desktop: Desktop {
            uid: helper.uid,
            user: helper.user.clone(),
            pid,
        },
        pid,
        stdin,
        stdout,
        stderr,
    })
}

impl Desktop {
    // Through the helper, which holds the program's end; a helper that no longer knows it, after a restart, leaves
    // only its end, without a code.
    pub fn wait(&self) -> Exit {
        self.wait_through(registry())
    }

    pub(super) fn wait_through(&self, registry: &Registry) -> Exit {
        loop {
            let asked = json!({ "pid": self.pid, "waitMs": MAX_CHILD_WAIT.as_millis() as u64 });
            match registry.call(self.uid, &self.user, "wait", asked, &[], CHILD_EXCHANGE) {
                Ok((answer, _)) if answer.get("exited") == Some(&Value::Bool(true)) => {
                    let number = |key: &str| {
                        answer
                            .get(key)
                            .and_then(Value::as_i64)
                            .and_then(|value| i32::try_from(value).ok())
                    };
                    return Exit {
                        code: number("code"),
                        signal: number("signal"),
                    };
                }
                Ok(_) => {}
                Err(error)
                    if error.code != RpcError::INVALID_PARAMS
                        && registry.connected(self.uid).is_some() =>
                {
                    thread::sleep(FIRST_RETRY);
                }
                Err(_) => {
                    wait_for_end(self.pid);
                    return Exit::default();
                }
            }
        }
    }

    pub fn reap(&self) {
        let _ = registry().call(
            self.uid,
            &self.user,
            "reap",
            json!({ "pid": self.pid }),
            &[],
            STATE_WAIT,
        );
    }
}

// Returns once the process has ended; the root daemon may watch any process, but learns the code only of its own.
fn wait_for_end(pid: u32) {
    // SAFETY: no memory requirements.
    let queue = unsafe { libc::kqueue() };
    if queue < 0 {
        // SAFETY: signal 0 only asks whether the process is there.
        while unsafe { libc::kill(pid as libc::pid_t, 0) } == 0 {
            thread::sleep(FIRST_RETRY);
        }
        return;
    }
    // SAFETY: the queue is open and closed here; the change names a process to watch for its end.
    unsafe {
        let queue = OwnedFd::from_raw_fd(queue);
        let change = libc::kevent {
            ident: pid as usize,
            filter: libc::EVFILT_PROC,
            flags: libc::EV_ADD | libc::EV_ONESHOT,
            fflags: libc::NOTE_EXIT,
            data: 0,
            udata: std::ptr::null_mut(),
        };
        let mut event: libc::kevent = std::mem::zeroed();
        loop {
            let result = libc::kevent(
                queue.as_raw_fd(),
                &change,
                1,
                &mut event,
                1,
                std::ptr::null(),
            );
            if result >= 0 || io::Error::last_os_error().kind() != io::ErrorKind::Interrupted {
                break;
            }
        }
    }
}
