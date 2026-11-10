// macOS's session helper and its channel (ADR-0081). The LaunchDaemon listens on a Unix socket in a folder only root
// writes. The LaunchAgent com.osmates.agent.session runs the same executable with `session` in each Aqua session,
// where AX answers it, and connects back with hello. The wire is the resident helper's of Windows (helper_wire.rs).
// The helper is an NSApplication whose run loop holds the main thread, for the windows of drag and drop (ADR-0043);
// its connection runs beside it.

use std::collections::{HashMap, HashSet, VecDeque};
use std::ffi::c_void;
use std::fs;
use std::io::{self, Write};
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::wire::{self, Answer, Call, Calls, Inbox, call_frames};
use super::{failed, write_frame};
use crate::accessibility::queue::Queue;
use crate::accessibility::walk::{Job, KEEP};
use crate::accessibility::{ActParams, TreeParams};
use crate::cf::{self, Cf};
use crate::clipboard::macos::{Pasteboard, Service};
use crate::clipboard::{ReadParams, SetParams, WatchParams};
use crate::dragdrop::{Params as DropParams, ReadyParams, TakeParams};
use crate::local_folder::Folder;
use crate::process::Exit;
use crate::process::StartParams;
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
// The pasteboard thread loads AppKit before the helper says hello, for at most this long.
const LOAD_WAIT: Duration = Duration::from_secs(5);
// A program that clears the pasteboard and then writes it changes the count once; a watch hears of the change once
// the count has been still this long, as the writer has written by then.
const SETTLE: Duration = Duration::from_millis(300);
const POLL: Duration = Duration::from_millis(100);
const MAX_PARKED: usize = 64;
// A desktop start, and each wait for its end, which the helper holds up to MAX_CHILD_WAIT.
const START_WAIT: Duration = Duration::from_secs(10);
const MAX_CHILD_WAIT: Duration = Duration::from_secs(10);
const CHILD_EXCHANGE: Duration = Duration::from_secs(15);
const MAX_DESCRIPTORS: usize = 3;

pub type Outcome = Result<(Value, Vec<u8>), RpcError>;

#[derive(Clone, Copy)]
struct TrustChecks {
    every: Duration,
    until: Duration,
    recheck: Duration,
}

fn not_running(user: &str) -> RpcError {
    failed(format!("the session helper of {user} is not running"))
}

fn write_call(
    stream: &mut UnixStream,
    id: u64,
    method: &str,
    params: Value,
    data: &[u8],
) -> io::Result<()> {
    write_call_with(stream, id, method, params, data, &[])
}

// The descriptors go with the call's first byte, which the helper's reader takes them with.
fn write_call_with(
    stream: &mut UnixStream,
    id: u64,
    method: &str,
    params: Value,
    data: &[u8],
    descriptors: &[RawFd],
) -> io::Result<()> {
    let frames = call_frames(id, method, params, data);
    let mut frames = frames.iter();
    if let Some((json, chunk)) = frames.next() {
        send_with(stream, &wire::frame(json, chunk), descriptors)?;
    }
    frames.try_for_each(|(json, chunk)| write_frame(stream, json, chunk))
}

// Room for a start's three descriptors and more, which a reader closes.
const CONTROL_WORDS: usize = 16;

fn send_with(stream: &mut UnixStream, bytes: &[u8], descriptors: &[RawFd]) -> io::Result<()> {
    if descriptors.is_empty() || bytes.is_empty() {
        return stream.write_all(bytes);
    }
    let length = size_of_val(descriptors) as u32;
    let mut control = [0u64; CONTROL_WORDS];
    // SAFETY: CMSG_SPACE only computes.
    let space = unsafe { libc::CMSG_SPACE(length) } as usize;
    if space > size_of_val(&control) {
        return Err(io::Error::other("too many descriptors for one message"));
    }
    let mut part = libc::iovec {
        iov_base: bytes.as_ptr().cast_mut().cast(),
        iov_len: bytes.len(),
    };
    // SAFETY: zeroed is a valid msghdr, filled in below.
    let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
    message.msg_iov = &mut part;
    message.msg_iovlen = 1;
    message.msg_control = control.as_mut_ptr().cast();
    message.msg_controllen = space as libc::socklen_t;
    // SAFETY: the control buffer holds `space` bytes, as the header and the descriptors need.
    unsafe {
        let header = libc::CMSG_FIRSTHDR(&message);
        (*header).cmsg_level = libc::SOL_SOCKET;
        (*header).cmsg_type = libc::SCM_RIGHTS;
        (*header).cmsg_len = libc::CMSG_LEN(length);
        std::ptr::copy_nonoverlapping(
            descriptors.as_ptr(),
            libc::CMSG_DATA(header).cast::<RawFd>(),
            descriptors.len(),
        );
    }
    let sent = loop {
        // SAFETY: the message and its buffers are valid for the call.
        let sent = unsafe { libc::sendmsg(stream.as_raw_fd(), &message, 0) };
        if sent >= 0 {
            break sent as usize;
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    };
    stream.write_all(&bytes[sent..])
}

fn write_answer(
    stream: &mut UnixStream,
    id: u64,
    outcome: &Result<Value, RpcError>,
) -> io::Result<()> {
    let json = serde_json::to_vec(&Answer::new(id, outcome)).expect("an answer always serialises");
    write_frame(stream, &json, &[])
}

// Frames from a socket, and on the helper's side the descriptors that came with them, in order.
struct Reader {
    stream: UnixStream,
    inbox: Inbox,
    descriptors: Option<VecDeque<OwnedFd>>,
}

impl Reader {
    fn new(stream: UnixStream) -> Reader {
        Reader {
            stream,
            inbox: Inbox::default(),
            descriptors: None,
        }
    }

    fn with_descriptors(stream: UnixStream) -> Reader {
        Reader {
            descriptors: Some(VecDeque::new()),
            ..Reader::new(stream)
        }
    }

    fn next(&mut self) -> io::Result<(Vec<u8>, Vec<u8>)> {
        let mut buffer = [0u8; 64 * 1024];
        loop {
            if let Some(frame) = self.inbox.next().map_err(io::Error::other)? {
                return Ok(frame);
            }
            let read = self.receive(&mut buffer)?;
            if read == 0 {
                return Err(io::ErrorKind::UnexpectedEof.into());
            }
            self.inbox.push(&buffer[..read]);
        }
    }

    // A reader that takes none closes what came.
    fn receive(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let mut part = libc::iovec {
            iov_base: buffer.as_mut_ptr().cast(),
            iov_len: buffer.len(),
        };
        let mut control = [0u64; CONTROL_WORDS];
        // SAFETY: zeroed is a valid msghdr, filled in below.
        let mut message: libc::msghdr = unsafe { std::mem::zeroed() };
        message.msg_iov = &mut part;
        message.msg_iovlen = 1;
        message.msg_control = control.as_mut_ptr().cast();
        message.msg_controllen = size_of_val(&control) as libc::socklen_t;
        let read = loop {
            // SAFETY: the message and its buffers are valid for the call.
            let read = unsafe { libc::recvmsg(self.stream.as_raw_fd(), &mut message, 0) };
            if read >= 0 {
                break read as usize;
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
        };
        // SAFETY: recvmsg filled in the control buffer's headers, whose data are descriptors this process now owns.
        unsafe {
            let mut header = libc::CMSG_FIRSTHDR(&message);
            while !header.is_null() {
                if (*header).cmsg_level == libc::SOL_SOCKET
                    && (*header).cmsg_type == libc::SCM_RIGHTS
                {
                    let bytes = (*header).cmsg_len as usize - libc::CMSG_LEN(0) as usize;
                    let data = libc::CMSG_DATA(header).cast::<RawFd>();
                    for index in 0..bytes / size_of::<RawFd>() {
                        let descriptor = OwnedFd::from_raw_fd(data.add(index).read_unaligned());
                        libc::fcntl(descriptor.as_raw_fd(), libc::F_SETFD, libc::FD_CLOEXEC);
                        if let Some(kept) = self.descriptors.as_mut() {
                            kept.push_back(descriptor);
                        }
                    }
                }
                header = libc::CMSG_NXTHDR(&message, header);
            }
        }
        Ok(read)
    }

    fn take_descriptor(&mut self) -> Option<OwnedFd> {
        self.descriptors.as_mut()?.pop_front()
    }

    fn take_descriptors(&mut self) -> Option<[OwnedFd; MAX_DESCRIPTORS]> {
        let kept = self.descriptors.as_mut()?;
        if kept.len() < MAX_DESCRIPTORS {
            return None;
        }
        let taken: Vec<OwnedFd> = kept.drain(..MAX_DESCRIPTORS).collect();
        taken.try_into().ok()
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
    // A call with descriptors, as a desktop start, is not sent again: the helper that restarted may have run it.
    replays: bool,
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
            if state
                .waiting
                .get(&id)
                .is_some_and(|waiting| !waiting.replays)
            {
                if let Some(waiting) = state.waiting.remove(&id) {
                    let _ = waiting.sender.send(Err(failed(format!(
                        "the session helper of {user} restarted before it answered"
                    ))));
                }
                continue;
            }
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
        self.call_with(uid, user, method, params, data, &[], wait)
    }

    #[allow(clippy::too_many_arguments)]
    fn call_with(
        &self,
        uid: u32,
        user: &str,
        method: &str,
        params: Value,
        data: &[u8],
        descriptors: &[RawFd],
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
                    replays: descriptors.is_empty(),
                },
            );
            id
        };
        let sent = {
            let mut writer = connection
                .writer
                .lock()
                .expect("the writer lock is never poisoned");
            write_call_with(&mut writer, id, method, params, data, descriptors)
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
pub fn listen(folder: Arc<Folder>) {
    let started = thread::Builder::new()
        .name("session helpers".into())
        .spawn(move || {
            let Some(own) = own() else {
                return eprintln!("Cannot read the agent's own code for its session helpers");
            };
            let listener = match folder.bind(SOCKET, 0o666) {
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

    pub fn user(&self) -> &str {
        &self.user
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
    // `session locale`, a new process that reads the account's languages, region and keyboard, after setting them
    // when given values (ADR-0125).
    fn locale(&self, set: Option<Value>) -> Result<Value, RpcError>;
    // The pasteboard thread's pasteboard, made on that thread; an error names what did not load.
    fn pasteboard(&self) -> Result<Box<dyn Pasteboard>, RpcError>;
    // Where the files the host copies in are unpacked.
    fn staging_folder(&self) -> io::Result<PathBuf>;
    // -32008 locked while the lock screen covers the display, by AX's rule (ADR-0081 point 8).
    fn require_unlocked(&self) -> Result<(), RpcError>;
    // The windows of drag and drop on AppKit's main thread; an error names why there are none.
    fn surface(&self) -> Result<Arc<dyn Surface>, RpcError>;
    // OSMates Agent's capture program, which a view's capture runs (ADR-0174).
    fn capture_program(&self) -> Result<PathBuf, RpcError>;
    // macOS's request for Screen & System Audio Recording.
    fn ask_to_record(&self);
    fn drag_timing(&self) -> Timing {
        drags::TIMING
    }
}

pub type Worker = Box<dyn FnMut(Job, Instant) -> Result<Value, RpcError>>;

// A call the AX queue holds: the connection it came on and its id there. A daemon that restarts numbers its calls
// again, so an answer goes back only on the connection that asked.
struct Owed {
    connection: u64,
    id: u64,
}

// A clipboard call for the pasteboard thread, which serves them one at a time in the order they came.
enum Clip {
    Watch(Owed, WatchParams),
    Read(Owed, ReadParams),
    Set(Owed, SetParams, Vec<u8>),
}

// A watch that waits for a generation other than `after`.
struct Parked {
    owed: Owed,
    after: u64,
    until: Instant,
}

// The helper's side of one login session: the connection of the moment, macOS's trust and the AX thread.
pub struct Session<H: Host> {
    host: Arc<H>,
    started_trusted: bool,
    asked: AtomicBool,
    asked_to_record: AtomicBool,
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
    pasteboard: Mutex<Option<mpsc::Sender<Clip>>>,
    children: Arc<Children>,
    drags: OnceLock<Result<Arc<Drags>, RpcError>>,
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
            asked_to_record: AtomicBool::new(false),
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
            pasteboard: Mutex::new(None),
            children: Arc::new(Children::default()),
            drags: OnceLock::new(),
        })
    }

    fn drags(&self) -> Result<Arc<Drags>, RpcError> {
        self.drags
            .get_or_init(|| {
                let surface = self.host.surface()?;
                Ok(Arc::new(Drags::new(surface, self.host.drag_timing())))
            })
            .clone()
    }

    // Off the connection's thread: a drop waits for the host's press and the drag's end, and a take's window stays
    // after its answer until the drag ends on it.
    fn drag_and_drop(self: &Arc<Self>, connection: u64, call: Call) {
        let session = Arc::clone(self);
        thread::spawn(move || {
            let drags = match session.drags() {
                Ok(drags) => drags,
                Err(error) => return session.answer(connection, call.id, Err(error)),
            };
            match call.method.as_str() {
                "drop" => {
                    let outcome = serde_json::from_value::<DropParams>(call.params)
                        .map_err(RpcError::from)
                        .and_then(|params| {
                            session.host.require_unlocked()?;
                            drags.drop_files(params)
                        })
                        .map(|dropped| json!(dropped));
                    session.answer(connection, call.id, outcome);
                }
                "drag" => {
                    let outcome = serde_json::from_value::<TakeParams>(call.params)
                        .map_err(RpcError::from)
                        .and_then(|params| {
                            session.host.require_unlocked()?;
                            drags.take(params)
                        });
                    match outcome {
                        Ok((taken, linger)) => {
                            session.answer(connection, call.id, Ok(json!(taken)));
                            if let Some(linger) = linger {
                                drags.finish(linger);
                            }
                        }
                        Err(error) => session.answer(connection, call.id, Err(error)),
                    }
                }
                _ => {
                    let outcome = serde_json::from_value::<ReadyParams>(call.params)
                        .map_err(RpcError::from)
                        .and_then(|_| {
                            session.host.require_unlocked()?;
                            drags.ready()
                        })
                        .map(|()| json!({}));
                    session.answer(connection, call.id, outcome);
                }
            }
        });
    }

    fn answer(&self, connection: u64, id: u64, outcome: Result<Value, RpcError>) {
        self.answer_with(connection, id, outcome.map(|result| (result, Vec::new())));
    }

    // The bytes go after the answer's JSON in its frame.
    fn answer_with(&self, connection: u64, id: u64, outcome: Outcome) {
        let mut writer = self
            .writer
            .lock()
            .expect("the writer lock is never poisoned");
        if let Some((current, writer)) = writer.as_mut()
            && *current == connection
        {
            let (result, data) = match outcome {
                Ok((result, data)) => (Ok(result), data),
                Err(error) => (Err(error), Vec::new()),
            };
            let json =
                serde_json::to_vec(&Answer::new(id, &result)).expect("an answer always serialises");
            let _ = write_frame(writer, &json, &data);
        }
    }

    // Started once: in the helper's process before hello, in the tests at the first clipboard call. The receiver
    // hears once the pasteboard loaded or failed to.
    fn start_pasteboard(self: &Arc<Self>) -> Option<mpsc::Receiver<()>> {
        let mut pasteboard = self
            .pasteboard
            .lock()
            .expect("the pasteboard lock is never poisoned");
        if pasteboard.is_some() {
            return None;
        }
        let (requests, receiver) = mpsc::channel();
        let (report, reported) = mpsc::channel();
        let session = Arc::clone(self);
        let started = thread::Builder::new()
            .name("pasteboard".into())
            .spawn(move || session.serve_pasteboard(&receiver, &report));
        if started.is_ok() {
            *pasteboard = Some(requests);
        }
        Some(reported)
    }

    fn clipboard(self: &Arc<Self>, connection: u64, call: Call, data: Vec<u8>) {
        let owed = Owed {
            connection,
            id: call.id,
        };
        let request = match call.method.as_str() {
            "watch" => serde_json::from_value(call.params).map(|params| Clip::Watch(owed, params)),
            "read" => serde_json::from_value(call.params).map(|params| Clip::Read(owed, params)),
            _ => serde_json::from_value(call.params).map(|params| Clip::Set(owed, params, data)),
        };
        let request = match request {
            Ok(request) => request,
            Err(error) => return self.answer(connection, call.id, Err(error.into())),
        };
        self.start_pasteboard();
        let sent = self
            .pasteboard
            .lock()
            .expect("the pasteboard lock is never poisoned")
            .as_ref()
            .is_some_and(|requests| requests.send(request).is_ok());
        if !sent {
            self.answer(
                connection,
                call.id,
                Err(failed("cannot start the pasteboard's thread".to_string())),
            );
        }
    }

    // One thread keeps the pasteboard, whose calls are not thread safe, and polls its count while a watch waits.
    fn serve_pasteboard(&self, requests: &mpsc::Receiver<Clip>, report: &mpsc::Sender<()>) {
        // SAFETY: no memory requirements.
        unsafe {
            libc::pthread_set_qos_class_self_np(libc::qos_class_t::QOS_CLASS_USER_INITIATED, 0)
        };
        let loaded = self.host.pasteboard().and_then(|pasteboard| {
            let folder = self.host.staging_folder().map_err(|error| {
                RpcError::system("cannot make the clipboard's staging folder", &error)
            })?;
            Ok(Service::new(pasteboard, folder))
        });
        let _ = report.send(());
        let mut service = match loaded {
            Ok(service) => service,
            Err(error) => {
                for request in requests {
                    let (Clip::Watch(owed, _) | Clip::Read(owed, _) | Clip::Set(owed, _, _)) =
                        request;
                    self.answer(owed.connection, owed.id, Err(error.clone()));
                }
                return;
            }
        };
        let mut parked: Vec<Parked> = Vec::new();
        let mut settled = Instant::now();
        loop {
            let request = if parked.is_empty() {
                match requests.recv() {
                    Ok(request) => Some(request),
                    Err(_) => return,
                }
            } else {
                let now = Instant::now();
                let until = parked
                    .iter()
                    .map(|parked| {
                        if now < parked.until {
                            parked.until
                        } else {
                            parked.until + SETTLE
                        }
                    })
                    .chain((settled > now).then_some(settled))
                    .min()
                    .unwrap_or(now);
                match requests.recv_timeout(until.saturating_duration_since(now).min(POLL)) {
                    Ok(request) => Some(request),
                    Err(mpsc::RecvTimeoutError::Timeout) => None,
                    Err(mpsc::RecvTimeoutError::Disconnected) => return,
                }
            };
            if service.notice() {
                settled = Instant::now() + SETTLE;
            }
            match request {
                Some(Clip::Watch(owed, params)) => {
                    let settling = Instant::now() < settled;
                    if (params.after == Some(service.generation()) || settling)
                        && params.wait_ms > 0
                        && parked.len() < MAX_PARKED
                    {
                        parked.push(Parked {
                            owed,
                            after: service.generation(),
                            until: Instant::now() + Duration::from_millis(params.wait_ms),
                        });
                    } else {
                        let state = service.describe();
                        self.answer(owed.connection, owed.id, state);
                    }
                }
                Some(Clip::Read(owed, params)) => {
                    let outcome = service.read(&params);
                    self.answer_with(owed.connection, owed.id, outcome);
                }
                Some(Clip::Set(owed, params, data)) => {
                    let outcome = self
                        .host
                        .require_unlocked()
                        .and_then(|()| service.set(&params, &data));
                    self.answer(owed.connection, owed.id, outcome);
                }
                None => {}
            }
            let now = Instant::now();
            let still = now >= settled;
            let generation = service.generation();
            // At its time a watch still waits up to SETTLE for the pasteboard to be still, as its answer reads it.
            let due = |parked: &Parked| {
                (still && parked.after != generation)
                    || (now >= parked.until && (still || now >= parked.until + SETTLE))
            };
            if parked.iter().any(due) {
                let state = service.describe();
                let (answered, waiting): (Vec<Parked>, Vec<Parked>) =
                    parked.into_iter().partition(due);
                parked = waiting;
                for watch in answered {
                    self.answer(watch.owed.connection, watch.owed.id, state.clone());
                }
            }
        }
    }

    // The three descriptors came with the call.
    fn start(&self, connection: u64, call: Call, descriptors: Option<[OwnedFd; MAX_DESCRIPTORS]>) {
        let outcome = serde_json::from_value::<DesktopStart>(call.params)
            .map_err(RpcError::from)
            .and_then(|start| {
                let descriptors = descriptors.ok_or_else(|| {
                    RpcError::invalid_params("a start comes with the program's three descriptors")
                })?;
                spawn_desktop(&start, descriptors)
            })
            .map(|process| {
                let pid = process.id();
                self.children.lock().insert(
                    pid,
                    Child {
                        process,
                        exit: None,
                        released: false,
                    },
                );
                let children = Arc::clone(&self.children);
                thread::spawn(move || {
                    let exit = crate::process::unix::wait_without_reaping(pid).unwrap_or_default();
                    children.ended(pid, exit);
                });
                json!({ "pid": pid })
            });
        self.answer(connection, call.id, outcome);
    }

    // Off the connection's thread, as a wait lasts up to MAX_CHILD_WAIT.
    fn wait_for_child(self: &Arc<Self>, connection: u64, call: Call) {
        let session = Arc::clone(self);
        thread::spawn(move || {
            let outcome = serde_json::from_value::<ChildWait>(call.params)
                .map_err(RpcError::from)
                .and_then(|wait| {
                    session.children.wait(
                        wait.pid,
                        Duration::from_millis(wait.wait_ms).min(MAX_CHILD_WAIT),
                    )
                });
            session.answer(connection, call.id, outcome);
        });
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
            let Some((call, bytes)) = calls.take(&json, data).map_err(io::Error::other)? else {
                continue;
            };
            match call.method.as_str() {
                "watch" | "read" | "set" => self.clipboard(connection, call, bytes),
                "start" => {
                    let descriptors = reader.take_descriptors();
                    self.start(connection, call, descriptors);
                }
                "capture" => {
                    let descriptor = reader.take_descriptor();
                    self.capture(connection, call, descriptor);
                }
                "wait" => self.wait_for_child(connection, call),
                "reap" => {
                    let outcome = serde_json::from_value::<ChildReap>(call.params)
                        .map_err(RpcError::from)
                        .map(|reap| {
                            self.children.release(reap.pid);
                            json!({})
                        });
                    self.answer(connection, call.id, outcome);
                }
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
                "drop" | "drag" | "ready" => self.drag_and_drop(connection, call),
                // Off the connection's thread: the child takes up to CHILD_LIMIT.
                "locale" | "setLocale" => {
                    let session = Arc::clone(self);
                    let set = (call.method == "setLocale").then_some(call.params);
                    thread::spawn(move || {
                        let outcome = session.host.locale(set);
                        session.answer(connection, call.id, outcome);
                    });
                }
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
        // The daemon that started them follows them no more.
        self.children.release_all();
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
        let mut reader = Reader::with_descriptors(stream);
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

    fn locale(&self, set: Option<Value>) -> Result<Value, RpcError> {
        let executable = own_executable()
            .ok_or_else(|| failed("cannot find the helper's own executable".into()))?;
        let executable = executable.to_string_lossy();
        let input = set.map(|values| serde_json::to_vec(&values).expect("values always serialise"));
        let arguments: &[&str] = if input.is_some() {
            &["session", "locale", "--set"]
        } else {
            &["session", "locale"]
        };
        let ran = crate::locale::macos::run(
            &executable,
            arguments,
            input,
            crate::locale::macos::CHILD_LIMIT,
        )?;
        if !ran.status.success() {
            return Err(failed(format!(
                "the locale's child {}: {}",
                ran.status,
                crate::locale::output(&ran.errors)
            )));
        }
        let line = ran
            .output
            .split(|byte| *byte == b'\n')
            .next()
            .unwrap_or_default();
        serde_json::from_slice(line)
            .map_err(|error| failed(format!("the locale's child printed {error}")))
    }

    fn pasteboard(&self) -> Result<Box<dyn Pasteboard>, RpcError> {
        Ok(Box::new(crate::clipboard::macos::appkit::AppKit::load()?))
    }

    fn staging_folder(&self) -> io::Result<PathBuf> {
        crate::clipboard::macos::staging_folder()
    }

    fn require_unlocked(&self) -> Result<(), RpcError> {
        if crate::accessibility::macos::locked()? {
            return Err(RpcError::screen_locked(&self.user));
        }
        Ok(())
    }

    fn surface(&self) -> Result<Arc<dyn Surface>, RpcError> {
        drags::appkit::surface()
    }

    fn capture_program(&self) -> Result<PathBuf, RpcError> {
        own_executable()
            .map(|own| capture::capture_program(&own))
            .ok_or_else(|| failed("cannot find the helper's own executable".into()))
    }

    fn ask_to_record(&self) {
        capture::ask_to_record();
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

// `session locale [--set]`, which the helper starts per call (ADR-0125).
pub fn report_locale(setting: bool) -> u8 {
    crate::locale::macos::child(setting)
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
    // A set after any start of the helper finds AppKit loaded.
    if let Some(reported) = session.start_pasteboard() {
        let _ = reported.recv_timeout(LOAD_WAIT);
    }
    let build = crate::identity::Identity::current().build;
    let socket = Path::new(FOLDER).join(SOCKET);
    let connected = move || {
        keep_connected(
            || file_identity(&executable) != identity,
            || session.connect(&socket, 0, &build),
            thread::sleep,
            |reader| {
                let _ = session.serve(reader);
            },
        )
    };
    // AppKit's run loop takes the main thread, and the connection goes on beside it; without AppKit the helper serves
    // all but drag and drop.
    let application = match drags::appkit::application() {
        Ok(application) => application,
        Err(error) => {
            eprintln!("The session helper runs without AppKit's run loop: {error}");
            return connected();
        }
    };
    let started = thread::Builder::new()
        .name("connection".into())
        .spawn(move || std::process::exit(i32::from(connected())));
    if let Err(error) = started {
        eprintln!("Cannot start the session helper's connection: {error}");
        return 1;
    }
    application.run()
}

mod capture;
mod desktop;
pub mod drags;
#[cfg(test)]
mod tests;

pub use capture::{CaptureStart, NOT_ALLOWED, start_capture};
use desktop::{Child, ChildReap, ChildWait, Children, DesktopStart, spawn_desktop};
pub use desktop::{Desktop, start_desktop};
use drags::{Drags, Surface, Timing};
