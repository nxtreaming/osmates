// macOS's session helper and its channel (ADR-0081). The LaunchDaemon listens on a Unix socket in a folder only root
// writes. The LaunchAgent com.osmates.agent.session runs the same executable with `session` in each Aqua session,
// where AX answers it, and connects back with hello. The wire is the resident helper's of Windows (wire.rs).

use std::collections::{HashMap, HashSet};
use std::ffi::{CString, c_void};
use std::fs;
use std::io::{self, Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::{UnixListener, UnixStream};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::wire::{Answer, Call, Calls, Inbox, call_frames, header};
use crate::accessibility::queue::Queue;
use crate::accessibility::walk::{Job, KEEP};
use crate::accessibility::{ActParams, TreeParams};
use crate::cf::{self, Cf};
use crate::protocol::RpcError;
use crate::users::Account;

pub const FOLDER: &str = "/var/run/com.osmates.agent";
const SOCKET: &str = "session";
// A request waits at most this long for the user's helper to connect, and a state read for its answer.
const HELPER_WAIT: Duration = Duration::from_secs(5);
const STATE_WAIT: Duration = Duration::from_secs(1);
const HELLO_WAIT: Duration = Duration::from_secs(10);
const WRITE_WAIT: Duration = Duration::from_secs(10);
const FIRST_RETRY: Duration = Duration::from_secs(1);
const LAST_RETRY: Duration = Duration::from_secs(30);
// After asking, the helper looks for the person's answer this often, for this long.
const TRUST_POLL: Duration = Duration::from_secs(2);
const TRUST_POLLING: Duration = Duration::from_secs(600);
// A state read, which the daemon makes every 2 seconds, starts a new process at most this often.
const TRUST_RECHECK: Duration = Duration::from_secs(10);
const TRUST_CHECK_WAIT: Duration = Duration::from_secs(2);
const TRUST_CHECKS: TrustChecks = TrustChecks {
    every: TRUST_POLL,
    until: TRUST_POLLING,
    recheck: TRUST_RECHECK,
};
const HELLO_ID: u64 = 1;
const RESTART_ID: u64 = 0;

pub type Outcome = Result<(Value, Vec<u8>), RpcError>;

#[derive(Clone, Copy)]
struct TrustChecks {
    every: Duration,
    until: Duration,
    recheck: Duration,
}

fn failed(message: String) -> RpcError {
    RpcError::new(RpcError::SYSTEM_ERROR, message)
}

fn not_running(user: &str) -> RpcError {
    failed(format!("the session helper of {user} is not running"))
}

fn write_frame(stream: &mut UnixStream, json: &[u8], data: &[u8]) -> io::Result<()> {
    let mut frame = Vec::with_capacity(8 + json.len() + data.len());
    frame.extend_from_slice(&header(json, data));
    frame.extend_from_slice(json);
    frame.extend_from_slice(data);
    stream.write_all(&frame)
}

fn write_call(
    stream: &mut UnixStream,
    id: u64,
    method: &str,
    params: Value,
    data: &[u8],
) -> io::Result<()> {
    call_frames(id, method, params, data)
        .iter()
        .try_for_each(|(json, chunk)| write_frame(stream, json, chunk))
}

fn write_answer(
    stream: &mut UnixStream,
    id: u64,
    outcome: &Result<Value, RpcError>,
) -> io::Result<()> {
    let json = serde_json::to_vec(&Answer::new(id, outcome)).expect("an answer always serialises");
    write_frame(stream, &json, &[])
}

// Frames from a socket.
struct Reader {
    stream: UnixStream,
    inbox: Inbox,
}

impl Reader {
    fn new(stream: UnixStream) -> Reader {
        Reader {
            stream,
            inbox: Inbox::default(),
        }
    }

    fn next(&mut self) -> io::Result<(Vec<u8>, Vec<u8>)> {
        let mut buffer = [0u8; 64 * 1024];
        loop {
            if let Some(frame) = self.inbox.next().map_err(io::Error::other)? {
                return Ok(frame);
            }
            let read = self.stream.read(&mut buffer)?;
            if read == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            self.inbox.push(&buffer[..read]);
        }
    }
}

enum Message {
    Call(Call),
    Answer(Answer),
}

fn message(json: &[u8]) -> Result<Message, String> {
    let value: Value = serde_json::from_slice(json).map_err(|error| error.to_string())?;
    let parsed = if value.get("method").is_some() {
        serde_json::from_value(value).map(Message::Call)
    } else {
        serde_json::from_value(value).map(Message::Answer)
    };
    parsed.map_err(|error| error.to_string())
}

// What the helper says first: its build and whether macOS trusts it.
#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct Hello {
    build: String,
    allowed: bool,
}

pub fn hello_line(user: &str, build: &str, allowed: bool) -> String {
    let short: String = build
        .chars()
        .filter(char::is_ascii_hexdigit)
        .take(8)
        .collect();
    format!(
        "The session helper of {user}: build {short}, accessibility {}",
        if allowed { "allowed" } else { "not allowed" }
    )
}

// The peer of a connection to the daemon's socket.
#[derive(Debug, Clone, PartialEq)]
pub struct Facts {
    pub uid: u32,
    // Its code, by its audit token, passes SecCodeCheckValidity against the daemon's own designated requirement.
    pub signed: bool,
    // Where its code is: the bundle of a bundle's executable.
    pub path: Option<PathBuf>,
}

// setValue carries what the agent types, passwords too, so only this agent's code, signed as it is, running as a user,
// may be the helper.
pub fn admit(facts: &Facts, own: &Path) -> Result<(), &'static str> {
    if facts.uid == 0 {
        return Err("it runs as root");
    }
    if !facts.signed {
        return Err("its code fails this agent's signature check");
    }
    if facts.path.as_deref() != Some(own) {
        return Err("it is not this agent's code");
    }
    Ok(())
}

#[link(name = "Security", kind = "framework")]
unsafe extern "C" {
    fn SecCodeCopySelf(flags: u32, code: *mut *const c_void) -> i32;
    fn SecCodeCopyDesignatedRequirement(
        code: *const c_void,
        flags: u32,
        requirement: *mut *const c_void,
    ) -> i32;
    fn SecCodeCopyGuestWithAttributes(
        host: *const c_void,
        attributes: *const c_void,
        flags: u32,
        guest: *mut *const c_void,
    ) -> i32;
    fn SecCodeCheckValidity(code: *const c_void, flags: u32, requirement: *const c_void) -> i32;
    fn SecCodeCopyPath(code: *const c_void, flags: u32, path: *mut *const c_void) -> i32;
    static kSecGuestAttributeAudit: *const c_void;
}

// The daemon's own code: its designated requirement and where it is.
struct Own {
    requirement: Cf,
    path: PathBuf,
}

// SAFETY: a SecRequirement is immutable once made, and only read.
unsafe impl Send for Own {}
// SAFETY: as above.
unsafe impl Sync for Own {}

fn own() -> Option<&'static Own> {
    static OWN: OnceLock<Option<Own>> = OnceLock::new();
    OWN.get_or_init(|| {
        let mut code = std::ptr::null();
        // SAFETY: the code comes back owned.
        if unsafe { SecCodeCopySelf(0, &mut code) } != 0 {
            return None;
        }
        // SAFETY: as above.
        let code = unsafe { Cf::owned(code) }?;
        let mut requirement = std::ptr::null();
        // SAFETY: a valid code object; the requirement comes back owned.
        if unsafe { SecCodeCopyDesignatedRequirement(code.raw(), 0, &mut requirement) } != 0 {
            return None;
        }
        Some(Own {
            // SAFETY: as above.
            requirement: unsafe { Cf::owned(requirement) }?,
            path: code_path(&code)?,
        })
    })
    .as_ref()
}

fn code_path(code: &Cf) -> Option<PathBuf> {
    let mut url = std::ptr::null();
    // SAFETY: a valid code object; the URL comes back owned.
    if unsafe { SecCodeCopyPath(code.raw(), 0, &mut url) } != 0 {
        return None;
    }
    // SAFETY: as above.
    unsafe { Cf::owned(url) }?.path().map(PathBuf::from)
}

fn guest_code(token: &[u32; 8]) -> Option<Cf> {
    let token = cf::data(
        &token
            .iter()
            .flat_map(|word| word.to_ne_bytes())
            .collect::<Vec<_>>(),
    );
    // SAFETY: the key is the framework's constant.
    let attributes = cf::dictionary(&[(unsafe { kSecGuestAttributeAudit }, token.raw())]);
    let mut guest = std::ptr::null();
    // SAFETY: a valid attributes dictionary; the guest comes back owned.
    if unsafe { SecCodeCopyGuestWithAttributes(std::ptr::null(), attributes.raw(), 0, &mut guest) }
        != 0
    {
        return None;
    }
    // SAFETY: as above.
    unsafe { Cf::owned(guest) }
}

// SecCodeCheckValidity fails (errSecCSStaticCodeChanged) when the file on disk no longer matches the running code, as
// after an update.
fn passes(code: &Cf, own: &Own) -> bool {
    // SAFETY: a valid code object and requirement.
    unsafe { SecCodeCheckValidity(code.raw(), 0, own.requirement.raw()) == 0 }
}

fn socket_option<T>(stream: &UnixStream, option: i32, value: &mut T) -> io::Result<()> {
    let mut length = size_of::<T>() as libc::socklen_t;
    // SAFETY: `value` holds `length` bytes.
    let result = unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            option,
            (value as *mut T).cast(),
            &mut length,
        )
    };
    if result != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

pub fn peer_uid(stream: &UnixStream) -> io::Result<u32> {
    // SAFETY: zeroed is a valid xucred.
    let mut credentials: libc::xucred = unsafe { std::mem::zeroed() };
    socket_option(stream, libc::LOCAL_PEERCRED, &mut credentials)?;
    Ok(credentials.cr_uid)
}

pub fn facts(stream: &UnixStream) -> io::Result<Facts> {
    let uid = peer_uid(stream)?;
    let mut token = [0u32; 8];
    socket_option(stream, libc::LOCAL_PEERTOKEN, &mut token)?;
    let code = guest_code(&token);
    Ok(Facts {
        uid,
        signed: code
            .as_ref()
            .zip(own())
            .is_some_and(|(code, own)| passes(code, own)),
        path: code.as_ref().and_then(code_path),
    })
}

fn is_ready(meta: &fs::Metadata, owner: u32) -> bool {
    meta.is_dir() && meta.uid() == owner && meta.mode() & 0o7777 == 0o755
}

// The socket's folder, held open.
pub struct Folder {
    path: PathBuf,
    directory: fs::File,
}

// /var/run is writable by group daemon, so the folder is made again unless it is a real directory of `owner`'s with
// mode 0755, and set up through a descriptor opened without following a link.
pub fn prepare(path: &Path, owner: u32) -> io::Result<Folder> {
    let fresh = match fs::symlink_metadata(path) {
        Ok(meta) if is_ready(&meta, owner) => false,
        Ok(meta) if meta.is_dir() => {
            fs::remove_dir_all(path)?;
            true
        }
        Ok(_) => {
            fs::remove_file(path)?;
            true
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => true,
        Err(error) => return Err(error),
    };
    if fresh {
        fs::DirBuilder::new().mode(0o755).create(path)?;
    }
    let directory = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?;
    if fresh {
        directory.set_permissions(fs::Permissions::from_mode(0o755))?;
        if owner == 0 {
            std::os::unix::fs::fchown(&directory, Some(0), Some(0))?;
        }
    }
    if !is_ready(&directory.metadata()?, owner) {
        return Err(io::Error::other(format!(
            "{} is not a folder of uid {owner} with mode 0755",
            path.display()
        )));
    }
    Ok(Folder {
        path: path.to_path_buf(),
        directory,
    })
}

impl Folder {
    // Any user may connect: the daemon checks each peer. Names resolve through the folder held open.
    pub fn bind(&self, name: &str) -> io::Result<UnixListener> {
        let entry = CString::new(name).map_err(io::Error::other)?;
        let folder = self.directory.as_raw_fd();
        // SAFETY: the descriptor is open and the name NUL-terminated.
        if unsafe { libc::unlinkat(folder, entry.as_ptr(), 0) } != 0 {
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::NotFound {
                return Err(error);
            }
        }
        let named = fs::symlink_metadata(&self.path)?;
        let held = self.directory.metadata()?;
        if !named.is_dir() || (named.dev(), named.ino()) != (held.dev(), held.ino()) {
            return Err(io::Error::other(format!(
                "{} is no longer the folder it was",
                self.path.display()
            )));
        }
        let listener = UnixListener::bind(self.path.join(name))?;
        // SAFETY: as above.
        if unsafe { libc::fchmodat(folder, entry.as_ptr(), 0o666, libc::AT_SYMLINK_NOFOLLOW) } != 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(listener)
    }
}

// One helper's connection to the daemon.
struct Connection {
    uid: u32,
    user: String,
    generation: u64,
    writer: Mutex<UnixStream>,
}

struct Waiting {
    uid: u32,
    method: String,
    params: Value,
    data: Vec<u8>,
    sender: mpsc::Sender<Outcome>,
    deadline: Instant,
    generation: u64,
}

#[derive(Default)]
struct State {
    connections: HashMap<u32, Arc<Connection>>,
    waiting: HashMap<u64, Waiting>,
    // Connections whose helper said restart: their calls go to the next helper of the user.
    restarting: HashSet<u64>,
    refused: HashSet<u32>,
    next_call: u64,
    next_generation: u64,
}

// The daemon's helpers, one per user, and the calls they owe.
#[derive(Default)]
pub struct Registry {
    state: Mutex<State>,
    changed: Condvar,
}

fn registry() -> &'static Registry {
    static REGISTRY: OnceLock<Registry> = OnceLock::new();
    REGISTRY.get_or_init(Registry::default)
}

impl Registry {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .expect("the registry's lock is never poisoned")
    }

    // Logged once per user.
    fn first_refusal(&self, uid: u32) -> bool {
        self.state().refused.insert(uid)
    }

    // A newer helper of a user replaces the older; calls left at a restart go to it.
    fn admit(&self, uid: u32, user: &str, writer: UnixStream) -> Arc<Connection> {
        let _ = writer.set_write_timeout(Some(WRITE_WAIT));
        let mut state = self.state();
        state.next_generation += 1;
        let connection = Arc::new(Connection {
            uid,
            user: user.to_string(),
            generation: state.next_generation,
            writer: Mutex::new(writer),
        });
        if let Some(older) = state.connections.insert(uid, Arc::clone(&connection)) {
            let _ = older
                .writer
                .lock()
                .expect("the writer lock is never poisoned")
                .shutdown(std::net::Shutdown::Both);
        }
        let now = Instant::now();
        let restarted: Vec<u64> = state
            .waiting
            .iter()
            .filter(|(_, waiting)| {
                waiting.uid == uid
                    && state.restarting.contains(&waiting.generation)
                    && waiting.deadline > now
            })
            .map(|(id, _)| *id)
            .collect();
        for id in restarted {
            if let Some(waiting) = state.waiting.get_mut(&id) {
                waiting.generation = connection.generation;
                let mut writer = connection
                    .writer
                    .lock()
                    .expect("the writer lock is never poisoned");
                let _ = write_call(
                    &mut writer,
                    id,
                    &waiting.method,
                    waiting.params.clone(),
                    &waiting.data,
                );
            }
        }
        let owing: HashSet<u64> = state
            .waiting
            .values()
            .map(|waiting| waiting.generation)
            .collect();
        state
            .restarting
            .retain(|generation| owing.contains(generation));
        drop(state);
        self.changed.notify_all();
        connection
    }

    fn answer(&self, generation: u64, answer: Answer, data: Vec<u8>) {
        let mut state = self.state();
        let ours = state
            .waiting
            .get(&answer.id)
            .is_some_and(|waiting| waiting.generation == generation);
        if ours && let Some(waiting) = state.waiting.remove(&answer.id) {
            let _ = waiting
                .sender
                .send(answer.outcome().map(|result| (result, data)));
        }
    }

    fn restart(&self, generation: u64) {
        self.state().restarting.insert(generation);
    }

    // A helper that ended without restart fails what it owed.
    fn end(&self, connection: &Connection) {
        let mut state = self.state();
        if state
            .connections
            .get(&connection.uid)
            .is_some_and(|current| current.generation == connection.generation)
        {
            state.connections.remove(&connection.uid);
        }
        if state.restarting.contains(&connection.generation) {
            return;
        }
        let owed: Vec<u64> = state
            .waiting
            .iter()
            .filter(|(_, waiting)| waiting.generation == connection.generation)
            .map(|(id, _)| *id)
            .collect();
        for id in owed {
            if let Some(waiting) = state.waiting.remove(&id) {
                let _ = waiting.sender.send(Err(failed(format!(
                    "the session helper of {} ended",
                    connection.user
                ))));
            }
        }
    }

    fn connected(&self, uid: u32) -> Option<Arc<Connection>> {
        self.state().connections.get(&uid).cloned()
    }

    fn wait_for(&self, uid: u32, wait: Duration) -> bool {
        let deadline = Instant::now() + wait;
        let mut state = self.state();
        loop {
            if state.connections.contains_key(&uid) {
                return true;
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return false;
            }
            state = self
                .changed
                .wait_timeout(state, left)
                .expect("the registry's lock is never poisoned")
                .0;
        }
    }

    fn call(
        &self,
        uid: u32,
        user: &str,
        method: &str,
        params: Value,
        data: &[u8],
        wait: Duration,
    ) -> Outcome {
        let connection = self.connected(uid).ok_or_else(|| not_running(user))?;
        let (sender, answer) = mpsc::channel();
        let deadline = Instant::now() + wait;
        let id = {
            let mut state = self.state();
            state.next_call += 1;
            let id = state.next_call + HELLO_ID;
            state.waiting.insert(
                id,
                Waiting {
                    uid,
                    method: method.to_string(),
                    params: params.clone(),
                    data: data.to_vec(),
                    sender,
                    deadline,
                    generation: connection.generation,
                },
            );
            id
        };
        let sent = {
            let mut writer = connection
                .writer
                .lock()
                .expect("the writer lock is never poisoned");
            write_call(&mut writer, id, method, params, data)
        };
        if let Err(error) = sent {
            self.state().waiting.remove(&id);
            return Err(failed(format!(
                "cannot write to the session helper of {user}: {error}"
            )));
        }
        let outcome = answer.recv_timeout(deadline.saturating_duration_since(Instant::now()));
        self.state().waiting.remove(&id);
        match outcome {
            Ok(outcome) => outcome,
            Err(_) => Err(failed(format!(
                "the session helper of {user} did not answer in time"
            ))),
        }
    }

    // A connection whose peer passed the check: hello first, then answers and restart.
    fn serve(&self, stream: UnixStream, uid: u32) -> io::Result<()> {
        let mut writer = stream.try_clone()?;
        stream.set_read_timeout(Some(HELLO_WAIT))?;
        let mut reader = Reader::new(stream.try_clone()?);
        let (json, _) = reader.next()?;
        let hello = match message(&json) {
            Ok(Message::Call(call)) if call.method == "hello" => {
                serde_json::from_value::<Hello>(call.params).map_err(io::Error::other)?
            }
            _ => {
                return Err(io::Error::other(
                    "a session helper said something before hello",
                ));
            }
        };
        stream.set_read_timeout(None)?;
        let user = user_name(uid);
        write_answer(&mut writer, HELLO_ID, &Ok(json!({})))?;
        eprintln!("{}", hello_line(&user, &hello.build, hello.allowed));
        let connection = self.admit(uid, &user, writer);
        let served = (|| loop {
            let (json, data) = reader.next()?;
            match message(&json).map_err(io::Error::other)? {
                Message::Answer(answer) => self.answer(connection.generation, answer, data),
                Message::Call(call) if call.method == "restart" => {
                    self.restart(connection.generation)
                }
                Message::Call(call) => {
                    let refused = RpcError::new(
                        RpcError::METHOD_NOT_FOUND,
                        format!(
                            "the agent has no method \"{}\" for its session helper",
                            call.method
                        ),
                    );
                    let mut writer = connection
                        .writer
                        .lock()
                        .expect("the writer lock is never poisoned");
                    write_answer(&mut writer, call.id, &Err(refused))?;
                }
            }
        })();
        self.end(&connection);
        served
    }

    fn accept(
        &self,
        stream: UnixStream,
        check: impl FnOnce(&UnixStream) -> io::Result<Facts>,
        own: &Path,
    ) {
        let facts = match check(&stream) {
            Ok(facts) => facts,
            Err(error) => return eprintln!("Cannot read a session helper's peer: {error}"),
        };
        if let Err(reason) = admit(&facts, own) {
            if self.first_refusal(facts.uid) {
                eprintln!("Refused a session helper of uid {}: {reason}", facts.uid);
            }
            return;
        }
        let _ = self.serve(stream, facts.uid);
    }
}

fn user_name(uid: u32) -> String {
    Account::with_uid(uid)
        .ok()
        .flatten()
        .map_or_else(|| format!("uid {uid}"), |account| account.name)
}

fn own_executable() -> Option<PathBuf> {
    std::env::current_exe()
        .ok()
        .and_then(|path| fs::canonicalize(path).ok())
}

// The daemon's side: the folder, the socket and a thread per helper.
pub fn listen() {
    let started = thread::Builder::new()
        .name("session helpers".into())
        .spawn(|| {
            let Some(own) = own() else {
                return eprintln!("Cannot read the agent's own code for its session helpers");
            };
            let listener =
                match prepare(Path::new(FOLDER), 0).and_then(|folder| folder.bind(SOCKET)) {
                    Ok(listener) => listener,
                    Err(error) => {
                        return eprintln!("Cannot listen for session helpers in {FOLDER}: {error}");
                    }
                };
            for stream in listener.incoming() {
                match stream {
                    Ok(stream) => {
                        thread::spawn(move || registry().accept(stream, facts, &own.path));
                    }
                    Err(error) => eprintln!("Cannot accept a session helper: {error}"),
                }
            }
        });
    if let Err(error) = started {
        eprintln!("Cannot start the session helpers' thread: {error}");
    }
}

// The session helper of the user at the screen, once it is connected.
pub struct Resident {
    uid: u32,
    user: String,
}

fn resident(
    registry: &Registry,
    console: Option<(String, u32)>,
    wait: Duration,
) -> Result<Resident, RpcError> {
    let (user, uid) = console.ok_or_else(|| RpcError::not_signed_in(None))?;
    if !registry.wait_for(uid, wait.min(HELPER_WAIT)) {
        return Err(not_running(&user));
    }
    Ok(Resident { uid, user })
}

impl Resident {
    pub fn current(wait: Duration) -> Result<Resident, RpcError> {
        resident(registry(), crate::session::console_user(), wait)
    }

    pub fn call(&self, method: &str, params: Value, data: &[u8], wait: Duration) -> Outcome {
        registry().call(self.uid, &self.user, method, params, data, wait)
    }
}

fn read_allowed(registry: &Registry, uid: u32, user: &str) -> Option<bool> {
    registry.connected(uid)?;
    let (state, _) = registry
        .call(uid, user, "state", json!({}), &[], STATE_WAIT)
        .ok()?;
    state.get("allowed")?.as_bool()
}

// Whether macOS lets the helper of `uid` use accessibility features, asked of the helper now; None without one.
pub fn allowed(uid: u32, user: &str) -> Option<bool> {
    read_allowed(registry(), uid, user)
}

// What the helper's process needs of macOS, which the tests fake.
pub trait Host: Send + Sync + 'static {
    // An error when AX cannot be loaded, naming what is missing.
    fn trusted(&self) -> Result<bool, RpcError>;
    // What a process of the helper's code started now reads: macOS 27.2 keeps a process's first answer, so a grant
    // made later shows only in a new process.
    fn trusted_in_a_new_process(&self) -> bool;
    // macOS's request to the person.
    fn ask(&self);
    // Ends the process for launchd to start the next, which reads its trust anew.
    fn restart(&self);
    // Ends the process, which launchd starts again within a second.
    fn end(&self, code: i32);
    // The accessibility thread's worker, made on that thread.
    fn accessibility(&self) -> Worker;
}

pub type Worker = Box<dyn FnMut(Job, Instant) -> Result<Value, RpcError>>;

// A call the AX queue holds: the connection it came on and its id there. A daemon that restarts numbers its calls
// again, so an answer goes back only on the connection that asked.
struct Owed {
    connection: u64,
    id: u64,
}

// The helper's side of one login session: the connection of the moment, macOS's trust and the AX thread.
pub struct Session<H: Host> {
    host: Arc<H>,
    started_trusted: bool,
    asked: AtomicBool,
    checked: Mutex<Option<Instant>>,
    writer: Mutex<Option<(u64, UnixStream)>>,
    connections: AtomicU64,
    queue: Mutex<Option<Arc<Queue<Job>>>>,
    owed: Mutex<HashMap<u64, Owed>>,
    jobs: AtomicU64,
    notified: Mutex<bool>,
    wake: Condvar,
    last_request: Mutex<Option<Instant>>,
    checks: TrustChecks,
    keep: Duration,
}

impl<H: Host> Session<H> {
    pub fn new(host: H) -> Arc<Session<H>> {
        Session::timed(host, TRUST_CHECKS, KEEP)
    }

    fn timed(host: H, checks: TrustChecks, keep: Duration) -> Arc<Session<H>> {
        let started_trusted = matches!(host.trusted(), Ok(true));
        Arc::new(Session {
            host: Arc::new(host),
            started_trusted,
            asked: AtomicBool::new(false),
            checked: Mutex::new(None),
            writer: Mutex::new(None),
            connections: AtomicU64::new(0),
            queue: Mutex::new(None),
            owed: Mutex::new(HashMap::new()),
            jobs: AtomicU64::new(0),
            notified: Mutex::new(false),
            wake: Condvar::new(),
            last_request: Mutex::new(None),
            checks,
            keep,
        })
    }

    fn answer(&self, connection: u64, id: u64, outcome: Result<Value, RpcError>) {
        let mut writer = self
            .writer
            .lock()
            .expect("the writer lock is never poisoned");
        if let Some((current, writer)) = writer.as_mut()
            && *current == connection
        {
            let _ = write_answer(writer, id, &outcome);
        }
    }

    fn answer_job(&self, job: u64, outcome: Result<Value, RpcError>) {
        let owed = self
            .owed
            .lock()
            .expect("the owed lock is never poisoned")
            .remove(&job);
        if let Some(Owed { connection, id }) = owed {
            self.answer(connection, id, outcome);
        }
    }

    // AX runs only in a process trusted from its start: the daemon sends what this one owes to the next.
    fn restart(&self) {
        if let Some((_, writer)) = self
            .writer
            .lock()
            .expect("the writer lock is never poisoned")
            .as_mut()
        {
            let _ = write_call(writer, RESTART_ID, "restart", json!({}), &[]);
        }
        self.host.restart();
    }

    // A helper that started untrusted is allowed once it reads so, or a new process of its code does.
    fn granted(&self, trusted: bool) -> bool {
        !self.started_trusted && (trusted || self.host.trusted_in_a_new_process())
    }

    // The daemon waits STATE_WAIT for a state read, less than a new process may take: the process runs on a thread of
    // its own, at most once per `recheck`, and restarts the helper when it reads the grant.
    fn recheck(self: &Arc<Self>) {
        if self.started_trusted {
            return;
        }
        {
            let mut checked = self
                .checked
                .lock()
                .expect("the check lock is never poisoned");
            if checked.is_some_and(|at| at.elapsed() < self.checks.recheck) {
                return;
            }
            *checked = Some(Instant::now());
        }
        let session = Arc::clone(self);
        thread::spawn(move || {
            if session.host.trusted_in_a_new_process() {
                session.restart();
            }
        });
    }

    fn poll_trust(self: &Arc<Self>) {
        let session = Arc::clone(self);
        thread::spawn(move || {
            let TrustChecks { every, until, .. } = session.checks;
            let started = Instant::now();
            while started.elapsed() < until {
                thread::sleep(every);
                if session
                    .host
                    .trusted()
                    .is_ok_and(|trusted| session.granted(trusted))
                {
                    return session.restart();
                }
            }
        });
    }

    fn queue(self: &Arc<Self>) -> Result<Arc<Queue<Job>>, RpcError> {
        let mut queue = self.queue.lock().expect("the queue lock is never poisoned");
        if let Some(queue) = queue.as_ref() {
            return Ok(Arc::clone(queue));
        }
        let host = Arc::clone(&self.host);
        let woken = Arc::clone(self);
        let started = Arc::new(
            Queue::start(move || host.accessibility(), move || woken.wake_up())
                .map_err(|error| RpcError::system("cannot start the AX thread", &error))?,
        );
        let session = Arc::clone(self);
        let answering = Arc::clone(&started);
        thread::Builder::new()
            .name("answers".into())
            .spawn(move || session.answers(&answering))
            .map_err(|error| RpcError::system("cannot start the answers' thread", &error))?;
        *queue = Some(Arc::clone(&started));
        Ok(started)
    }

    fn wake_up(&self) {
        *self
            .notified
            .lock()
            .expect("the wake lock is never poisoned") = true;
        self.wake.notify_one();
    }

    fn submit(
        self: &Arc<Self>,
        owed: Option<Owed>,
        job: Job,
        arrived: Instant,
        timeout: Duration,
    ) -> Result<(), RpcError> {
        let queue = self.queue()?;
        let number = self.jobs.fetch_add(1, Ordering::SeqCst);
        let mut held = self.owed.lock().expect("the owed lock is never poisoned");
        queue.submit(number, job, arrived, timeout)?;
        if let Some(owed) = owed {
            held.insert(number, owed);
        }
        Ok(())
    }

    // Answers what the AX thread finished, -32003 for what waited past its deadline, and ends the helper when a call
    // runs 2 seconds past its deadline: an app the messaging timeout does not bound holds the thread.
    fn answers(self: &Arc<Self>, queue: &Queue<Job>) {
        let mut forgotten = true;
        loop {
            let last = *self
                .last_request
                .lock()
                .expect("the request lock is never poisoned");
            if last.is_some() {
                forgotten &= last.is_some_and(|last| last.elapsed() >= self.keep);
            }
            let now = Instant::now();
            let until = [
                queue.next_deadline(),
                last.map(|last| last + self.keep).filter(|_| !forgotten),
            ]
            .into_iter()
            .flatten()
            .min()
            .unwrap_or(now + self.keep);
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
            for (job, outcome) in queue.poll(Instant::now()) {
                self.answer_job(job, outcome);
            }
            if queue.stuck(Instant::now()) {
                let stuck = failed("an app in the guest is not answering AX".to_string());
                for job in queue.abandon() {
                    self.answer_job(job, Err(stuck.clone()));
                }
                return self.host.end(1);
            }
            if !forgotten && last.is_some_and(|last| last.elapsed() >= self.keep) {
                forgotten = self
                    .submit(None, Job::Forget, Instant::now(), Duration::from_secs(5))
                    .is_ok();
            }
        }
    }

    fn accessibility(self: &Arc<Self>, connection: u64, call: Call) {
        let trusted = match self.host.trusted() {
            Ok(trusted) => trusted,
            Err(error) => return self.answer(connection, call.id, Err(error)),
        };
        if self.granted(trusted) {
            return self.restart();
        }
        if !trusted {
            if !self.asked.swap(true, Ordering::SeqCst) {
                self.host.ask();
                self.poll_trust();
            }
            return self.answer(connection, call.id, Err(RpcError::permission_missing()));
        }
        let arrived = Instant::now();
        *self
            .last_request
            .lock()
            .expect("the request lock is never poisoned") = Some(arrived);
        let owed = Owed {
            connection,
            id: call.id,
        };
        let submitted = job(&call.method, call.params)
            .and_then(|(job, timeout)| self.submit(Some(owed), job, arrived, timeout));
        match submitted {
            // The answers' thread waits for the deadline of what is now queued.
            Ok(()) => self.wake_up(),
            Err(error) => self.answer(connection, call.id, Err(error)),
        }
    }

    // One connection, until the daemon closes it. The reader keeps what came after hello's answer.
    fn serve(self: &Arc<Self>, mut reader: Reader) -> io::Result<()> {
        let connection = self.connections.fetch_add(1, Ordering::SeqCst);
        *self
            .writer
            .lock()
            .expect("the writer lock is never poisoned") =
            Some((connection, reader.stream.try_clone()?));
        let mut calls = Calls::default();
        let served = (|| loop {
            let (json, data) = reader.next()?;
            let Some((call, _)) = calls.take(&json, data).map_err(io::Error::other)? else {
                continue;
            };
            match call.method.as_str() {
                "state" => match self.host.trusted() {
                    Ok(trusted) => {
                        self.answer(connection, call.id, Ok(json!({ "allowed": trusted })));
                        if trusted && !self.started_trusted {
                            self.restart();
                        } else if !trusted {
                            self.recheck();
                        }
                    }
                    Err(error) => self.answer(connection, call.id, Err(error)),
                },
                "tree" | "act" => self.accessibility(connection, call),
                method => self.answer(
                    connection,
                    call.id,
                    Err(RpcError::new(
                        RpcError::METHOD_NOT_FOUND,
                        format!("the session helper has no method \"{method}\""),
                    )),
                ),
            }
        })();
        *self
            .writer
            .lock()
            .expect("the writer lock is never poisoned") = None;
        served
    }

    // A connection the daemon took: its uid is root's, and it answered hello.
    fn connect(&self, path: &Path, server: u32, build: &str) -> Result<Reader, String> {
        let mut stream = UnixStream::connect(path).map_err(|error| error.to_string())?;
        let owner = peer_uid(&stream).map_err(|error| error.to_string())?;
        if owner != server {
            return Err(format!("the socket is uid {owner}'s, not the agent's"));
        }
        stream
            .set_read_timeout(Some(HELLO_WAIT))
            .map_err(|error| error.to_string())?;
        let hello = serde_json::to_value(Hello {
            build: build.to_string(),
            allowed: matches!(self.host.trusted(), Ok(true)),
        })
        .expect("hello always serialises");
        write_call(&mut stream, HELLO_ID, "hello", hello, &[])
            .map_err(|error| error.to_string())?;
        let mut reader = Reader::new(stream);
        let (json, _) = reader.next().map_err(|error| error.to_string())?;
        match message(&json)? {
            Message::Answer(answer) if answer.id == HELLO_ID => {
                answer.outcome().map_err(|error| error.message)?;
            }
            _ => return Err("the agent did not answer hello".to_string()),
        }
        reader
            .stream
            .set_read_timeout(None)
            .map_err(|error| error.to_string())?;
        Ok(reader)
    }
}

fn job(method: &str, params: Value) -> Result<(Job, Duration), RpcError> {
    Ok(if method == "tree" {
        let params: TreeParams = serde_json::from_value(params)?;
        let timeout = Duration::from_millis(params.timeout_ms);
        (Job::Tree(params), timeout)
    } else {
        let params: ActParams = serde_json::from_value(params)?;
        let timeout = Duration::from_millis(params.timeout_ms);
        (Job::Act(params), timeout)
    })
}

// The executable's file: a package that replaces it gives it another inode.
pub fn file_identity(path: &Path) -> Option<(u64, u64)> {
    fs::metadata(path).ok().map(|meta| (meta.dev(), meta.ino()))
}

// Connects until the executable changes on disk, waiting longer after each refusal, from a second to 30.
fn keep_connected<T>(
    mut changed: impl FnMut() -> bool,
    mut connect: impl FnMut() -> Result<T, String>,
    mut sleep: impl FnMut(Duration),
    mut serve: impl FnMut(T),
) -> u8 {
    let mut retry = FIRST_RETRY;
    loop {
        if changed() {
            return 0;
        }
        match connect() {
            Ok(connection) => {
                retry = FIRST_RETRY;
                serve(connection);
                continue;
            }
            Err(_) => sleep(retry),
        }
        retry = (retry * 2).min(LAST_RETRY);
    }
}

struct System {
    uid: u32,
    user: String,
}

impl Host for System {
    fn trusted(&self) -> Result<bool, RpcError> {
        crate::accessibility::macos::trusted()
    }

    // `session trusted`, a child, which keeps the helper's responsible code.
    fn trusted_in_a_new_process(&self) -> bool {
        use std::process::{Command, Stdio};
        let Some(executable) = own_executable() else {
            return false;
        };
        let spawned = Command::new(executable)
            .args(["session", "trusted"])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn();
        let Ok(mut child) = spawned else {
            return false;
        };
        let deadline = Instant::now() + TRUST_CHECK_WAIT;
        loop {
            match child.try_wait() {
                Ok(Some(status)) => return status.code() == Some(0),
                Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(10)),
                _ => {
                    let _ = child.kill();
                    let _ = child.wait();
                    return false;
                }
            }
        }
    }

    // Reached only after trusted() loaded AX.
    fn ask(&self) {
        let _ = crate::accessibility::macos::ask();
    }

    // launchd's KeepAlive starts the next within its ThrottleInterval, as for a changed executable.
    fn restart(&self) {
        std::process::exit(0);
    }

    fn end(&self, code: i32) {
        std::process::exit(code);
    }

    fn accessibility(&self) -> Worker {
        use std::hash::{BuildHasher, Hasher, RandomState};
        let seed = RandomState::new().build_hasher().finish();
        match crate::accessibility::macos::accessibility(self.uid, self.user.clone(), seed) {
            Ok(mut accessibility) => {
                Box::new(move |job, arrived| accessibility.serve(job, arrived))
            }
            Err(error) => Box::new(move |_, _| Err(error.clone())),
        }
    }
}

// `session trusted`, which the helper starts: 0 when macOS trusts this new process, 1 when not, 2 without AX.
pub fn report_trust() -> u8 {
    match crate::accessibility::macos::trusted() {
        Ok(true) => 0,
        Ok(false) => 1,
        Err(_) => 2,
    }
}

// The LaunchAgent's process, in the user's session: it ends with 0 once its executable changed on disk, for launchd to
// start the new one.
pub fn serve_session() -> u8 {
    let Some(executable) = own_executable() else {
        eprintln!("Cannot find the session helper's own executable");
        return 1;
    };
    let identity = file_identity(&executable);
    // SAFETY: no memory requirements.
    let uid = unsafe { libc::getuid() };
    let session = Session::new(System {
        uid,
        user: user_name(uid),
    });
    let build = crate::identity::Identity::current().build;
    let socket = Path::new(FOLDER).join(SOCKET);
    keep_connected(
        || file_identity(&executable) != identity,
        || session.connect(&socket, 0, &build),
        thread::sleep,
        |reader| {
            let _ = session.serve(reader);
        },
    )
}

#[cfg(test)]
mod tests;
