// Programs in the guest ask OSMates for their machine's snapshots, reverts and restarts through `osmates-agent host`
// (ADR-0131). The agent queues each request; the host takes one at a time with `host/next`, answers it with
// `host/answer` and tells the agent the machine's latest revert and restart with `host/notice`. The host still sends
// every request on the channel.

pub mod command;
#[cfg(unix)]
pub mod listen_unix;
#[cfg(any(windows, test))]
pub mod listen_windows;

use std::collections::HashSet;
use std::hash::{BuildHasher, Hasher, RandomState};
use std::sync::{Condvar, LazyLock, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::protocol::RpcError;

// One request a connection, at most this long, with no bytes beside it.
pub const MAX_REQUEST: usize = 16 * 1024;
// What an answer to the command may take.
pub const MAX_REPLY: usize = 1 << 20;
pub const MAX_WAITING: usize = 8;
pub const MAX_WAIT: Duration = Duration::from_secs(10);
pub const MAX_NAME: usize = 100;
pub const MAX_ACCOUNT: usize = 256;
// Without a host/next held or a call taken this long, a waiting request ends.
const UNTAKEN: Duration = Duration::from_secs(30);
// A request whose host connection closed waits this long for a newer connection's notice.
const ORPHANED: Duration = Duration::from_secs(30);
// Waits look again at least this often, for the timers and a caller that went away.
const RECHECK: Duration = Duration::from_millis(500);

pub const OK: u8 = 0;
pub const REFUSED: u8 = 1;
pub const REVERTED: u8 = 3;
pub const USAGE: u8 = 64;
pub const UNAVAILABLE: u8 = 69;

pub const QUEUE_FULL: &str =
    "8 requests from this machine wait already; ask again once one has its answer.";
pub const NOT_TAKEN: &str =
    "OSMates did not take the request; the machine's worker is not connected.";
pub const CONNECTION_CLOSED: &str = "The connection to OSMates closed before it answered. osmates-agent host status \
     and osmates-agent host list say where things are.";
pub const REVERTED_WHILE_WAITING: &str = "OSMates reverted this machine while the call waited.";

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(
    tag = "action",
    content = "params",
    rename_all = "camelCase",
    deny_unknown_fields
)]
pub enum Action {
    Status,
    List,
    Snapshot(SnapshotParams),
    Revert(RevertParams),
    Restart,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SnapshotParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default)]
    pub memory: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RevertParams {
    pub snapshot: String,
}

// Who asked, as the agent read it from the kernel; the host bounds and escapes it again.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Caller {
    pub account: String,
    pub account_id: String,
    pub process: CallerProcess,
    pub administrator: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CallerProcess {
    pub pid: u32,
    pub image: String,
}

impl Caller {
    pub fn new(
        account: &str,
        account_id: &str,
        pid: u32,
        image: &str,
        administrator: bool,
    ) -> Self {
        Caller {
            account: cut(account),
            account_id: cut(account_id),
            process: CallerProcess {
                pid,
                image: cut(image),
            },
            administrator,
        }
    }
}

fn cut(text: &str) -> String {
    let mut end = text.len().min(MAX_ACCOUNT);
    while !text.is_char_boundary(end) {
        end -= 1;
    }
    text[..end].to_string()
}

// What the command prints, and its exit status.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Reply {
    pub code: u8,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notice: Option<Value>,
}

impl Reply {
    pub fn new(code: u8, message: impl Into<String>) -> Self {
        Reply {
            code,
            message: message.into(),
            result: None,
            notice: None,
        }
    }
}

// OSMates' answer, in its words, through host/answer.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct HostAnswer {
    pub status: AnswerStatus,
    pub message: String,
    #[serde(default)]
    pub result: Option<Value>,
}

#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AnswerStatus {
    Done,
    Refused,
}

impl HostAnswer {
    fn reply(self) -> Reply {
        Reply {
            code: match self.status {
                AnswerStatus::Done => OK,
                AnswerStatus::Refused => REFUSED,
            },
            message: self.message,
            result: self.result,
            notice: None,
        }
    }
}

// The machine's latest revert, by anyone, and latest restart the guest asked for, as the host words them.
#[derive(Debug, Clone, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Notice {
    pub sequence: u64,
    #[serde(default)]
    pub revert: Option<Value>,
    #[serde(default)]
    pub message: Option<String>,
    #[serde(skip)]
    raw: Value,
}

impl Notice {
    pub fn parse(value: Value) -> Result<Notice, RpcError> {
        let mut notice: Notice = serde_json::from_value(value.clone())?;
        if let Some(revert) = &notice.revert
            && !revert.is_object()
        {
            return Err(RpcError::invalid_params("a notice's revert is an object"));
        }
        notice.raw = value;
        Ok(notice)
    }

    // A revert that brought the guest's memory back.
    fn restored_memory(&self) -> bool {
        self.revert
            .as_ref()
            .and_then(|revert| revert.get("booted"))
            .and_then(Value::as_bool)
            == Some(false)
    }

    fn ending(&self) -> Reply {
        Reply {
            code: REVERTED,
            message: self
                .message
                .clone()
                .unwrap_or_else(|| REVERTED_WHILE_WAITING.to_string()),
            result: None,
            notice: Some(self.raw.clone()),
        }
    }
}

// The bidirectional controls and the tag block, which can make a name read as another.
fn is_hidden(character: char) -> bool {
    character.is_control()
        || matches!(
            character,
            '\u{061C}' | '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}'
        )
        || ('\u{E0000}'..='\u{E007F}').contains(&character)
}

pub fn check_name(name: &str, what: &str) -> Result<(), String> {
    let count = name.chars().count();
    if name.trim().is_empty() || count > MAX_NAME {
        return Err(format!("{what} has 1 to {MAX_NAME} characters"));
    }
    if name.chars().any(is_hidden) {
        return Err(format!(
            "{what} has no control, bidirectional or tag characters"
        ));
    }
    Ok(())
}

// A local caller's request, from its frame's JSON.
pub fn parse_request(json: &[u8]) -> Result<Action, String> {
    let action: Action = serde_json::from_slice(json).map_err(|error| error.to_string())?;
    match &action {
        Action::Snapshot(params) => {
            if let Some(name) = &params.name {
                check_name(name, "a snapshot's name")?;
            }
        }
        Action::Revert(params) => check_name(&params.snapshot, "a snapshot")?,
        Action::Status | Action::List | Action::Restart => {}
    }
    Ok(action)
}

pub trait Clock: Send + Sync {
    fn now(&self) -> Instant;
}

pub struct SystemClock;

impl Clock for SystemClock {
    fn now(&self) -> Instant {
        Instant::now()
    }
}

// Writes the reply to the caller; false once the caller has gone.
pub type Deliver = Box<dyn FnOnce(&Reply) -> bool + Send>;

enum Stage {
    Waiting,
    Taken(u64),
    Orphaned(Instant),
    Delivering,
    Done(Option<Reply>),
}

struct Entry {
    number: u64,
    id: String,
    action: Action,
    caller: Caller,
    arrived: Instant,
    stage: Stage,
    deliver: Option<Deliver>,
}

#[derive(Default)]
struct State {
    next: u64,
    entries: Vec<Entry>,
    polls: usize,
    // Since when no host/next is held and no call is taken.
    idle_since: Option<Instant>,
    notice: Option<Notice>,
    // A host/next of a connection that closed may still wait in its own thread; it takes nothing.
    closed: HashSet<u64>,
}

impl State {
    fn waiting(&self) -> usize {
        self.entries
            .iter()
            .filter(|entry| matches!(entry.stage, Stage::Waiting))
            .count()
    }

    fn has_taken(&self) -> bool {
        self.entries
            .iter()
            .any(|entry| matches!(entry.stage, Stage::Taken(_)))
    }

    fn note_idle(&mut self, now: Instant) {
        if self.polls == 0 && !self.has_taken() {
            self.idle_since.get_or_insert(now);
        } else {
            self.idle_since = None;
        }
    }

    fn entry(&mut self, number: u64) -> Option<&mut Entry> {
        self.entries.iter_mut().find(|entry| entry.number == number)
    }
}

// What the host's next call is: the request, its id and who asked.
#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Call {
    pub id: String,
    #[serde(flatten)]
    pub action: Action,
    pub caller: Caller,
}

pub struct Host {
    state: Mutex<State>,
    changed: Condvar,
    clock: Box<dyn Clock>,
}

pub static HOST: LazyLock<Host> = LazyLock::new(|| Host::new(Box::new(SystemClock)));

fn call_id() -> String {
    let bits = || RandomState::new().build_hasher().finish();
    format!("{:016x}{:016x}", bits(), bits())
}

impl Host {
    pub fn new(clock: Box<dyn Clock>) -> Host {
        let now = clock.now();
        Host {
            state: Mutex::new(State {
                idle_since: Some(now),
                ..State::default()
            }),
            changed: Condvar::new(),
            clock,
        }
    }

    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().expect("the host lock is never poisoned")
    }

    fn wait<'a>(&self, state: MutexGuard<'a, State>, limit: Duration) -> MutexGuard<'a, State> {
        self.changed
            .wait_timeout(state, limit.min(RECHECK))
            .expect("the host lock is never poisoned")
            .0
    }

    // Wakes the waits to look at a test's clock again.
    #[cfg(test)]
    pub fn poke(&self) {
        self.changed.notify_all();
    }

    // A local caller's request: returns once it has its answer, or None once the answer was delivered already or the
    // caller went away first.
    pub fn ask(
        &self,
        action: Action,
        caller: Caller,
        deliver: Deliver,
        gone: impl Fn() -> bool,
    ) -> Option<Reply> {
        let mut state = self.state();
        if state.waiting() >= MAX_WAITING {
            return Some(Reply::new(REFUSED, QUEUE_FULL));
        }
        state.next += 1;
        let number = state.next;
        state.entries.push(Entry {
            number,
            id: call_id(),
            action,
            caller,
            arrived: self.clock.now(),
            stage: Stage::Waiting,
            deliver: Some(deliver),
        });
        self.changed.notify_all();
        loop {
            let now = self.clock.now();
            let (idle_since, polls) = (state.idle_since, state.polls);
            let taken = state.has_taken();
            let entry = state
                .entry(number)
                .expect("an entry stays until its caller takes it");
            let ended = match &mut entry.stage {
                Stage::Done(reply) => Some(reply.take()),
                Stage::Waiting if gone() => Some(None),
                Stage::Waiting
                    if polls == 0
                        && !taken
                        && idle_since
                            .is_some_and(|since| now >= since.max(entry.arrived) + UNTAKEN) =>
                {
                    Some(Some(Reply::new(UNAVAILABLE, NOT_TAKEN)))
                }
                Stage::Orphaned(since) if now >= *since + ORPHANED => {
                    Some(Some(Reply::new(REFUSED, CONNECTION_CLOSED)))
                }
                _ => None,
            };
            if let Some(reply) = ended {
                state.entries.retain(|entry| entry.number != number);
                self.changed.notify_all();
                return reply;
            }
            state = self.wait(state, RECHECK);
        }
    }

    // host/next: the oldest waiting request, once none is taken, waiting up to `wait`.
    pub fn next(&self, connection: u64, wait: Duration) -> Option<Call> {
        let deadline = self.clock.now() + wait.min(MAX_WAIT);
        let mut state = self.state();
        state.polls += 1;
        state.idle_since = None;
        let call = loop {
            if state.closed.contains(&connection) {
                break None;
            }
            if !state.has_taken()
                && let Some(entry) = state
                    .entries
                    .iter_mut()
                    .find(|entry| matches!(entry.stage, Stage::Waiting))
            {
                entry.stage = Stage::Taken(connection);
                break Some(Call {
                    id: entry.id.clone(),
                    action: entry.action.clone(),
                    caller: entry.caller.clone(),
                });
            }
            let now = self.clock.now();
            if now >= deadline {
                break None;
            }
            state = self.wait(state, deadline - now);
        };
        state.polls -= 1;
        let now = self.clock.now();
        state.note_idle(now);
        self.changed.notify_all();
        call
    }

    // host/answer: whether the caller had the answer.
    pub fn answer(&self, connection: u64, id: &str, answer: HostAnswer) -> Result<bool, RpcError> {
        let deliver = {
            let mut state = self.state();
            let Some(entry) = state.entries.iter_mut().find(|entry| {
                entry.id == id && matches!(entry.stage, Stage::Taken(by) if by == connection)
            }) else {
                return Err(RpcError::invalid_params(format!(
                    "no request {id} waits for this connection's answer"
                )));
            };
            entry.stage = Stage::Delivering;
            let deliver = entry.deliver.take();
            let now = self.clock.now();
            state.note_idle(now);
            self.changed.notify_all();
            deliver
        };
        let delivered = deliver.is_some_and(|deliver| deliver(&answer.reply()));
        let mut state = self.state();
        if let Some(entry) = state.entries.iter_mut().find(|entry| entry.id == id) {
            entry.stage = Stage::Done(None);
        }
        self.changed.notify_all();
        Ok(delivered)
    }

    // host/notice: the newest is kept; a newer revert that brought memory back ends every request in the agent.
    pub fn notice(&self, notice: Notice) {
        let mut state = self.state();
        let newer = match &state.notice {
            Some(kept) if notice.sequence <= kept.sequence => return,
            Some(kept) => kept.revert != notice.revert && notice.restored_memory(),
            None => false,
        };
        if newer {
            let ending = notice.ending();
            for entry in &mut state.entries {
                if matches!(
                    entry.stage,
                    Stage::Waiting | Stage::Taken(_) | Stage::Orphaned(_)
                ) {
                    entry.stage = Stage::Done(Some(ending.clone()));
                }
            }
        }
        state.notice = Some(notice);
        let now = self.clock.now();
        state.note_idle(now);
        self.changed.notify_all();
    }

    // The connection closed, maybe before it answered a request it took.
    pub fn closed(&self, connection: u64) {
        let mut state = self.state();
        state.closed.insert(connection);
        let now = self.clock.now();
        for entry in &mut state.entries {
            if matches!(entry.stage, Stage::Taken(by) if by == connection) {
                entry.stage = Stage::Orphaned(now);
            }
        }
        state.note_idle(now);
        self.changed.notify_all();
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NextParams {
    wait_ms: u64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct AnswerParams {
    id: String,
    answer: HostAnswer,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct NoticeParams {
    notice: Value,
}

#[derive(Debug, Serialize)]
pub struct Next {
    #[serde(skip_serializing_if = "Option::is_none")]
    call: Option<Call>,
}

#[derive(Debug, Serialize)]
pub struct Answered {
    delivered: bool,
}

pub fn next(host: &Host, connection: u64, params: NextParams) -> Result<Next, RpcError> {
    if params.wait_ms > MAX_WAIT.as_millis() as u64 {
        return Err(RpcError::invalid_params(format!(
            "waitMs is at most {}",
            MAX_WAIT.as_millis()
        )));
    }
    Ok(Next {
        call: host.next(connection, Duration::from_millis(params.wait_ms)),
    })
}

pub fn answer(host: &Host, connection: u64, params: AnswerParams) -> Result<Answered, RpcError> {
    if params.id.len() != 32 || !params.id.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(RpcError::invalid_params("an id is 32 hexadecimal digits"));
    }
    Ok(Answered {
        delivered: host.answer(connection, &params.id, params.answer)?,
    })
}

pub fn notice(host: &Host, params: NoticeParams) -> Result<(), RpcError> {
    host.notice(Notice::parse(params.notice)?);
    Ok(())
}

#[cfg(test)]
pub mod tests;
