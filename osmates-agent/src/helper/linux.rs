// Linux's session helper (ADR-0146): the agent's own executable as the user at seat0's screen, since a session bus
// admits only its owner; it ends when its socket closes, after ten idle minutes, or for another session or user.

use std::collections::{BTreeMap, HashMap};
use std::io::{self, Read};
use std::os::unix::net::UnixStream;
#[cfg(target_os = "linux")]
use std::process::Child;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use osmates_agent::helper_wire::{Answer, Calls, Inbox, call_frames};
use osmates_agent::tree::walk::Job;
use serde_json::Value;

use super::write_frame;
use crate::accessibility::queue::Queue;
use crate::accessibility::{ActParams, TreeParams};
use crate::desktop::{Screen, SessionType};
use crate::protocol::RpcError;
use crate::users::Account;

const WRITE_WAIT: Duration = Duration::from_secs(10);

pub type Outcome = Result<(Value, Vec<u8>), RpcError>;

pub fn kind(session_type: SessionType) -> &'static str {
    match session_type {
        SessionType::X11 => "x11",
        SessionType::Wayland => "wayland",
    }
}

// How the root agent starts a helper: its own executable as the screen's user, in the session's environment.
#[derive(Debug, Clone, PartialEq)]
pub struct Plan {
    pub program: String,
    pub arguments: Vec<String>,
    pub account: Account,
    pub directory: String,
    pub environment: BTreeMap<String, String>,
}

pub fn plan(
    program: &str,
    screen: &Screen,
    account: &Account,
    environment: BTreeMap<String, String>,
    home_exists: bool,
) -> Plan {
    Plan {
        program: program.to_string(),
        arguments: vec!["session".to_string(), kind(screen.session_type).to_string()],
        account: account.clone(),
        directory: if home_exists {
            account.home.clone()
        } else {
            "/".to_string()
        },
        environment,
    }
}

// A started helper: the agent's end of the socket pair and, in Linux, the process.
pub struct Launched {
    pub stream: UnixStream,
    #[cfg(target_os = "linux")]
    pub child: Option<Child>,
}

pub trait Launch: Send + Sync {
    fn launch(&self, screen: &Screen) -> Result<Launched, RpcError>;
}

// One helper of a session, and the calls it owes.
struct Helper {
    session: String,
    user: String,
    writer: Mutex<UnixStream>,
    waiting: Mutex<HashMap<u64, mpsc::Sender<Outcome>>>,
    next: AtomicU64,
    ended: AtomicBool,
    #[cfg(target_os = "linux")]
    child: Mutex<Option<Child>>,
}

impl Helper {
    fn start(screen: &Screen, launched: Launched) -> Result<Arc<Helper>, RpcError> {
        let reader = launched
            .stream
            .try_clone()
            .map_err(|error| RpcError::system("cannot use the session helper's socket", &error))?;
        let _ = launched.stream.set_write_timeout(Some(WRITE_WAIT));
        let helper = Arc::new(Helper {
            session: screen.session.clone(),
            user: screen.user.clone(),
            writer: Mutex::new(launched.stream),
            waiting: Mutex::new(HashMap::new()),
            next: AtomicU64::new(1),
            ended: AtomicBool::new(false),
            #[cfg(target_os = "linux")]
            child: Mutex::new(launched.child),
        });
        let reading = Arc::clone(&helper);
        thread::Builder::new()
            .name("session helper".into())
            .spawn(move || reading.read(reader))
            .map_err(|error| {
                RpcError::system("cannot start the session helper's reader", &error)
            })?;
        Ok(helper)
    }

    fn serves(&self, screen: &Screen) -> bool {
        !self.ended.load(Ordering::SeqCst)
            && self.session == screen.session
            && self.user == screen.user
    }

    fn waiting(&self) -> MutexGuard<'_, HashMap<u64, mpsc::Sender<Outcome>>> {
        self.waiting
            .lock()
            .expect("the waiting lock is never poisoned")
    }

    // Answers until the helper's socket closes or breaks the wire.
    fn read(&self, mut stream: UnixStream) {
        let mut inbox = Inbox::default();
        let mut buffer = [0u8; 64 * 1024];
        'reading: loop {
            loop {
                match inbox.next() {
                    Ok(Some((json, data))) => {
                        let Ok(answer) = serde_json::from_slice::<Answer>(&json) else {
                            break 'reading;
                        };
                        if let Some(sender) = self.waiting().remove(&answer.id) {
                            let _ = sender.send(answer.outcome().map(|result| (result, data)));
                        }
                    }
                    Ok(None) => break,
                    Err(_) => break 'reading,
                }
            }
            match stream.read(&mut buffer) {
                Ok(0) | Err(_) => break,
                Ok(read) => inbox.push(&buffer[..read]),
            }
        }
        self.finish();
    }

    // What it owed fails; its process is ended and reaped.
    fn finish(&self) {
        self.ended.store(true, Ordering::SeqCst);
        let owed: Vec<_> = self.waiting().drain().collect();
        for (_, sender) in owed {
            let _ = sender.send(Err(RpcError::failed(format!(
                "the session helper of {} ended",
                self.user
            ))));
        }
        #[cfg(target_os = "linux")]
        if let Some(mut child) = self
            .child
            .lock()
            .expect("the child lock is never poisoned")
            .take()
        {
            // SAFETY: the helper leads a process group of its own.
            unsafe { libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL) };
            let _ = child.wait();
        }
    }

    fn end(&self) {
        let _ = self
            .writer
            .lock()
            .expect("the writer lock is never poisoned")
            .shutdown(std::net::Shutdown::Both);
        self.finish();
    }

    fn call(&self, method: &str, params: Value, wait: Duration) -> Outcome {
        let id = self.next.fetch_add(1, Ordering::SeqCst);
        let (sender, answer) = mpsc::channel();
        self.waiting().insert(id, sender);
        if self.ended.load(Ordering::SeqCst) {
            self.waiting().remove(&id);
            return Err(RpcError::failed(format!(
                "the session helper of {} ended",
                self.user
            )));
        }
        let sent = {
            let mut writer = self
                .writer
                .lock()
                .expect("the writer lock is never poisoned");
            call_frames(id, method, params, &[])
                .iter()
                .try_for_each(|(json, data)| write_frame(&mut writer, json, data))
        };
        if let Err(error) = sent {
            self.waiting().remove(&id);
            return Err(RpcError::failed(format!(
                "cannot write to the session helper of {}: {error}",
                self.user
            )));
        }
        let outcome = answer.recv_timeout(wait);
        self.waiting().remove(&id);
        match outcome {
            Ok(outcome) => outcome,
            Err(mpsc::RecvTimeoutError::Timeout) => Err(RpcError::failed(format!(
                "the session helper of {} did not answer in time",
                self.user
            ))),
            Err(mpsc::RecvTimeoutError::Disconnected) => Err(RpcError::failed(format!(
                "the session helper of {} ended",
                self.user
            ))),
        }
    }
}

// The agent's helper, one at a time: the screen's session's, started at its first call.
pub struct Helpers<L: Launch> {
    launch: L,
    current: Mutex<Option<Arc<Helper>>>,
}

impl<L: Launch> Helpers<L> {
    pub fn new(launch: L) -> Helpers<L> {
        Helpers {
            launch,
            current: Mutex::new(None),
        }
    }

    fn current(&self) -> MutexGuard<'_, Option<Arc<Helper>>> {
        self.current
            .lock()
            .expect("the helpers' lock is never poisoned")
    }

    // A new session or user at the screen ends the old helper, and its refs with it; a locked screen answers -32008
    // before the helper and keeps it, with its refs.
    pub fn ask(&self, screen: &Screen, method: &str, params: Value, wait: Duration) -> Outcome {
        self.keep_only(screen);
        if screen.locked {
            return Err(RpcError::screen_locked(&screen.user));
        }
        self.call(screen, method, params, wait)
    }

    fn keep_only(&self, screen: &Screen) {
        let mut current = self.current();
        if current
            .as_ref()
            .is_some_and(|helper| !helper.serves(screen))
            && let Some(old) = current.take()
        {
            old.end();
        }
    }

    #[cfg(test)]
    pub fn running(&self) -> bool {
        self.current()
            .as_ref()
            .is_some_and(|helper| !helper.ended.load(Ordering::SeqCst))
    }

    fn call(&self, screen: &Screen, method: &str, params: Value, wait: Duration) -> Outcome {
        let helper = {
            let mut current = self.current();
            match current.as_ref() {
                Some(helper) if helper.serves(screen) => Arc::clone(helper),
                _ => {
                    if let Some(old) = current.take() {
                        old.end();
                    }
                    let started = Helper::start(screen, self.launch.launch(screen)?)?;
                    *current = Some(Arc::clone(&started));
                    started
                }
            }
        };
        helper.call(method, params, wait)
    }
}

#[cfg(target_os = "linux")]
pub use platform::{helpers, serve_session};

#[cfg(target_os = "linux")]
mod platform {
    use std::os::fd::{FromRawFd, OwnedFd};
    use std::os::unix::process::CommandExt;
    use std::path::Path;
    use std::process::{Command, Stdio};
    use std::sync::OnceLock;

    use osmates_agent::tree::atspi::source::Reads;
    use osmates_agent::tree::walk::KEEP;

    use super::*;

    const START_WAIT: Duration = Duration::from_secs(5);

    // Starts `osmates-agent session <kind>` as the screen's user, a process group of its own with one end of a socket
    // pair as its standard input and output; it stays in the agent's unit.
    pub struct Session;

    impl Launch for Session {
        fn launch(&self, screen: &Screen) -> Result<Launched, RpcError> {
            let deadline = Instant::now() + START_WAIT;
            let (account, environment) =
                crate::desktop::session(screen, &BTreeMap::new(), deadline)?;
            crate::accessibility::session_bus(&environment)?;
            let program = std::env::current_exe()
                .map_err(|error| RpcError::system("cannot find the agent's executable", &error))?;
            let plan = plan(
                &program.to_string_lossy(),
                screen,
                &account,
                environment,
                Path::new(&account.home).is_dir(),
            );
            let (ours, theirs) = UnixStream::pair().map_err(|error| {
                RpcError::system("cannot make the session helper's socket", &error)
            })?;
            let output = theirs.try_clone().map_err(|error| {
                RpcError::system("cannot make the session helper's socket", &error)
            })?;
            let mut command = Command::new(&plan.program);
            command
                .args(&plan.arguments)
                .env_clear()
                .envs(&plan.environment)
                .current_dir(&plan.directory)
                .process_group(0)
                .stdin(Stdio::from(OwnedFd::from(theirs)))
                .stdout(Stdio::from(OwnedFd::from(output)))
                .stderr(Stdio::inherit());
            crate::process::unix::drop_to(&mut command, &plan.account)?;
            let child = command
                .spawn()
                .map_err(|error| RpcError::system("cannot start the session helper", &error))?;
            Ok(Launched {
                stream: ours,
                child: Some(child),
            })
        }
    }

    pub fn helpers() -> &'static Helpers<Session> {
        static HELPERS: OnceLock<Helpers<Session>> = OnceLock::new();
        HELPERS.get_or_init(|| Helpers::new(Session))
    }

    // `session x11|wayland`: the helper's process, as the screen's user.
    pub fn serve_session(wayland: bool) -> u8 {
        // SAFETY: the agent gave this process one end of a socket pair as its standard input, which nothing else owns.
        let stream = UnixStream::from(unsafe { OwnedFd::from_raw_fd(0) });
        let worker = move || {
            use std::hash::{BuildHasher, Hasher, RandomState};
            let seed = RandomState::new().build_hasher().finish();
            let connect = move || crate::accessibility::linux::connect(wayland);
            let mut reads = Reads::new(connect, wayland, seed);
            move |job: Job, arrived: Instant| reads.serve(job, arrived)
        };
        match serve(stream, worker, KEEP) {
            Ok(code) => code,
            Err(error) => {
                eprintln!("The session helper stopped: {error}");
                1
            }
        }
    }
}

// The helper's side: calls from the socket go to the accessibility thread's queue, and a thread answers what it
// finished. It ends with 0 when the socket closes or nothing came for `keep`, and with 1 when an app holds the thread
// two seconds past a request's deadline.
pub fn serve<W, M>(stream: UnixStream, make: M, keep: Duration) -> io::Result<u8>
where
    M: FnOnce() -> W + Send + 'static,
    W: FnMut(Job, Instant) -> Result<Value, RpcError>,
{
    let writer = Arc::new(Mutex::new(stream.try_clone()?));
    let _ = stream.set_read_timeout(None);
    let state = Arc::new(Served {
        owed: Mutex::new(HashMap::new()),
        last: Mutex::new(Instant::now()),
        wake: Condvar::new(),
        notified: Mutex::new(false),
        next: AtomicU64::new(0),
        closed: AtomicBool::new(false),
    });
    let woken = Arc::clone(&state);
    let queue = Arc::new(Queue::start(make, move || woken.wake_up())?);
    let (ended, end) = mpsc::channel();
    {
        let (state, queue, writer, ended) = (
            Arc::clone(&state),
            Arc::clone(&queue),
            Arc::clone(&writer),
            ended.clone(),
        );
        thread::Builder::new()
            .name("answers".into())
            .spawn(move || {
                let _ = ended.send(state.answers(&queue, &writer, keep));
            })?;
    }
    {
        let (state, queue, writer) = (Arc::clone(&state), Arc::clone(&queue), Arc::clone(&writer));
        thread::Builder::new().name("calls".into()).spawn(move || {
            state.calls(stream, &queue, &writer);
            state.closed.store(true, Ordering::SeqCst);
            state.wake_up();
            let _ = ended.send(0);
        })?;
    }
    Ok(end.recv().unwrap_or(1))
}

struct Served {
    // Each queued job's call id.
    owed: Mutex<HashMap<u64, u64>>,
    last: Mutex<Instant>,
    wake: Condvar,
    notified: Mutex<bool>,
    next: AtomicU64,
    // The socket closed: the answers' thread ends too.
    closed: AtomicBool,
}

fn answer(writer: &Mutex<UnixStream>, id: u64, outcome: &Result<Value, RpcError>) {
    let json = serde_json::to_vec(&Answer::new(id, outcome)).expect("an answer always serialises");
    let mut writer = writer.lock().expect("the writer lock is never poisoned");
    let _ = write_frame(&mut writer, &json, &[]);
}

fn job(method: &str, params: Value) -> Result<(Job, Duration), RpcError> {
    match method {
        "tree" => {
            let params: TreeParams = serde_json::from_value(params)?;
            let timeout = Duration::from_millis(params.timeout_ms);
            Ok((Job::Tree(params), timeout))
        }
        "act" => {
            let params: ActParams = serde_json::from_value(params)?;
            let timeout = Duration::from_millis(params.timeout_ms);
            Ok((Job::Act(params), timeout))
        }
        method => Err(RpcError::new(
            RpcError::METHOD_NOT_FOUND,
            format!("the session helper has no method {method}"),
        )),
    }
}

// Ten minutes after its last request the helper has nothing left to keep.
pub fn idle(last: Instant, now: Instant, keep: Duration) -> bool {
    now.saturating_duration_since(last) >= keep
}

impl Served {
    fn wake_up(&self) {
        *self
            .notified
            .lock()
            .expect("the wake lock is never poisoned") = true;
        self.wake.notify_one();
    }

    fn calls(&self, mut stream: UnixStream, queue: &Queue<Job>, writer: &Mutex<UnixStream>) {
        let mut inbox = Inbox::default();
        let mut calls = Calls::default();
        let mut buffer = [0u8; 64 * 1024];
        loop {
            loop {
                let (json, data) = match inbox.next() {
                    Ok(Some(frame)) => frame,
                    Ok(None) => break,
                    Err(_) => return,
                };
                let (call, _) = match calls.take(&json, data) {
                    Ok(Some(whole)) => whole,
                    Ok(None) => continue,
                    Err(_) => return,
                };
                let arrived = Instant::now();
                *self.last.lock().expect("the last lock is never poisoned") = arrived;
                let submitted = job(&call.method, call.params).and_then(|(job, timeout)| {
                    let number = self.next.fetch_add(1, Ordering::SeqCst);
                    let mut owed = self.owed.lock().expect("the owed lock is never poisoned");
                    queue.submit(number, job, arrived, timeout)?;
                    owed.insert(number, call.id);
                    Ok(())
                });
                match submitted {
                    Ok(()) => self.wake_up(),
                    Err(error) => answer(writer, call.id, &Err(error)),
                }
            }
            match stream.read(&mut buffer) {
                Ok(0) | Err(_) => return,
                Ok(read) => inbox.push(&buffer[..read]),
            }
        }
    }

    fn answers(&self, queue: &Queue<Job>, writer: &Mutex<UnixStream>, keep: Duration) -> u8 {
        loop {
            let now = Instant::now();
            let last = *self.last.lock().expect("the last lock is never poisoned");
            let until = queue
                .next_deadline()
                .map_or(last + keep, |deadline| deadline.min(last + keep));
            {
                let mut notified = self
                    .notified
                    .lock()
                    .expect("the wake lock is never poisoned");
                if !*notified {
                    notified = self
                        .wake
                        .wait_timeout(notified, until.saturating_duration_since(now))
                        .expect("the wake lock is never poisoned")
                        .0;
                }
                *notified = false;
            }
            if self.closed.load(Ordering::SeqCst) {
                return 0;
            }
            let now = Instant::now();
            for (number, outcome) in queue.poll(now) {
                let id = self
                    .owed
                    .lock()
                    .expect("the owed lock is never poisoned")
                    .remove(&number);
                if let Some(id) = id {
                    answer(writer, id, &outcome);
                }
            }
            if queue.stuck(now) {
                let stuck = RpcError::failed("an app in the guest is not answering AT-SPI");
                for number in queue.abandon() {
                    let id = self
                        .owed
                        .lock()
                        .expect("the owed lock is never poisoned")
                        .remove(&number);
                    if let Some(id) = id {
                        answer(writer, id, &Err(stuck.clone()));
                    }
                }
                return 1;
            }
            let last = *self.last.lock().expect("the last lock is never poisoned");
            if idle(last, now, keep)
                && self
                    .owed
                    .lock()
                    .expect("the owed lock is never poisoned")
                    .is_empty()
            {
                return 0;
            }
        }
    }
}

#[cfg(test)]
mod tests;
