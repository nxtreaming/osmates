use std::collections::BTreeMap;
use std::hash::{BuildHasher, Hasher, RandomState};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use super::{MAX_TEXT, Origin, Part, ReadParams, SetParams, WatchParams};
use crate::desktop::{self, Screen, SessionType};
use crate::protocol::RpcError;
use crate::users::Account;

const TOOL_WAIT: Duration = Duration::from_secs(2);
const POLL: Duration = Duration::from_millis(200);
const MAX_TYPES: usize = 64 * 1024;
// KDE's mark, which password managers such as KeePassXC offer beside a password; wl-paste --watch calls it sensitive.
const PASSWORD_HINT: &[u8] = b"x-kde-passwordManagerHint";

#[derive(Clone)]
struct Session {
    screen: Screen,
    account: Account,
    environment: BTreeMap<String, String>,
}

impl Session {
    fn current(deadline: Instant) -> Result<Self, RpcError> {
        #[cfg(test)]
        if let Some(session) = tests::SESSION.with(|session| session.borrow().clone()) {
            return Ok(session);
        }
        let at_screen = desktop::screen(deadline)?;
        let screen = desktop::expect(&at_screen, None)?.clone();
        if screen.locked {
            return Err(RpcError::screen_locked(&screen.user));
        }
        let (account, environment) = desktop::session(&screen, &BTreeMap::new(), deadline)?;
        if screen.session_type == SessionType::Wayland {
            desktop::require_wayland(&environment)?;
        }
        Ok(Self {
            screen,
            account,
            environment,
        })
    }

    fn key(&self) -> Vec<String> {
        let mut key = vec![
            self.screen.user.clone(),
            self.screen.session.clone(),
            format!("{:?}", self.screen.session_type),
        ];
        for name in [
            "DISPLAY",
            "XAUTHORITY",
            "WAYLAND_DISPLAY",
            "XDG_RUNTIME_DIR",
            "HYPRLAND_INSTANCE_SIGNATURE",
        ] {
            key.push(self.environment.get(name).cloned().unwrap_or_default());
        }
        key
    }

    fn read(&self, deadline: Instant) -> Result<Option<Vec<u8>>, RpcError> {
        let argv: &[&str] = match self.screen.session_type {
            SessionType::Wayland => &["wl-paste", "--no-newline", "--type", "text/plain"],
            SessionType::X11 => &[
                "xclip",
                "-selection",
                "clipboard",
                "-out",
                "-target",
                "UTF8_STRING",
            ],
        };
        let mut environment = self.environment.clone();
        environment.insert("LC_ALL".into(), "C".into());
        let output = desktop::command::read_with_diagnostics(
            &self.account,
            &environment,
            argv,
            MAX_TEXT as usize,
            deadline,
        )?;
        if output.oversized {
            return Ok(Some(output.bytes));
        }
        let diagnostic = std::str::from_utf8(&output.diagnostic)
            .unwrap_or_default()
            .trim();
        let absent = match self.screen.session_type {
            SessionType::Wayland => matches!(
                diagnostic,
                "Nothing is copied"
                    | "Clipboard content is not available as requested type \"text/plain\"\nUse \"wl-paste --list-types\" to view available types."
            ),
            SessionType::X11 => matches!(
                diagnostic,
                "Error: target UTF8_STRING not available" | "Error: target STRING not available"
            ),
        };
        if output.status.code() == Some(1) && output.bytes.is_empty() && absent {
            return Ok(None);
        }
        if !output.status.success() {
            return Err(RpcError::failed(format!(
                "{} failed: {}",
                argv[0], output.status
            )));
        }
        if std::str::from_utf8(&output.bytes).is_err() {
            return Err(RpcError::failed("the clipboard text is not UTF-8"));
        }
        Ok(Some(output.bytes))
    }

    // A copy whose offered types cannot be listed is taken as concealed.
    fn concealed(&self, deadline: Instant) -> bool {
        let argv: &[&str] = match self.screen.session_type {
            SessionType::Wayland => &["wl-paste", "--list-types"],
            SessionType::X11 => &[
                "xclip",
                "-selection",
                "clipboard",
                "-out",
                "-target",
                "TARGETS",
            ],
        };
        match desktop::command::run(
            &self.account,
            &self.environment,
            argv,
            None,
            MAX_TYPES,
            deadline,
        ) {
            Ok(output) if output.status.success() && !output.oversized => output
                .bytes
                .split(|byte| *byte == b'\n')
                .any(|line| line.trim_ascii() == PASSWORD_HINT),
            _ => true,
        }
    }

    fn write(&self, text: Option<&[u8]>, deadline: Instant) -> Result<Option<Vec<u8>>, RpcError> {
        let argv: &[&str] = match (self.screen.session_type, text.is_some()) {
            (SessionType::Wayland, true) => &["wl-copy", "--type", "text/plain"],
            (SessionType::Wayland, false) => &["wl-copy", "--clear"],
            (SessionType::X11, _) => &[
                "xclip",
                "-selection",
                "clipboard",
                "-in",
                "-target",
                "UTF8_STRING",
            ],
        };
        let output = desktop::command::run(
            &self.account,
            &self.environment,
            argv,
            Some(text.unwrap_or_default()),
            0,
            deadline,
        )?;
        if !output.status.success() {
            return Err(RpcError::failed(format!(
                "{} failed: {}",
                argv[0], output.status
            )));
        }
        Ok(match self.screen.session_type {
            SessionType::Wayland => text.map(<[u8]>::to_vec),
            SessionType::X11 => Some(text.unwrap_or_default().to_vec()),
        })
    }
}

struct State {
    sequence: u64,
    session: Vec<String>,
    text: Option<Vec<u8>>,
    digest: Option<String>,
    origin: Origin,
    concealed: bool,
}

impl State {
    fn new() -> Self {
        Self {
            sequence: 1 + (RandomState::new().build_hasher().finish() >> 12),
            session: Vec::new(),
            text: None,
            digest: None,
            origin: Origin::Guest,
            concealed: false,
        }
    }

    fn record(
        &mut self,
        session: &Session,
        text: Option<Vec<u8>>,
        origin: Origin,
        concealed: bool,
    ) {
        self.sequence = (self.sequence + 1) % (1 << 53);
        self.session = session.key();
        self.digest = text
            .as_ref()
            .filter(|bytes| bytes.len() as u64 <= MAX_TEXT)
            .map(|bytes| crate::identity::hex(&Sha256::digest(bytes)));
        self.text = text;
        self.origin = origin;
        self.concealed = concealed;
    }

    fn refresh(&mut self, session: &Session, deadline: Instant) -> Result<(), RpcError> {
        let text = session.read(deadline)?;
        if self.session == session.key() && self.text == text {
            return Ok(());
        }
        // The types are listed apart from the text, so a copy that changed between the two reads is concealed.
        let concealed =
            text.is_some() && (session.concealed(deadline) || session.read(deadline)? != text);
        self.record(session, text, Origin::Guest, concealed);
        Ok(())
    }

    fn describe(&self, session: &Session) -> Value {
        let mut state = json!({
            "sequence": self.sequence, "origin": self.origin, "concealed": self.concealed,
            "user": session.screen.user, "folder": session.account.home,
        });
        if let Some(text) = &self.text {
            state["text"] = json!({ "bytes": text.len(), "sha256": self.digest });
        }
        state
    }

    fn chunk(&self, params: &ReadParams) -> Result<(Value, Vec<u8>), RpcError> {
        if params.sequence != self.sequence {
            return Err(RpcError::clipboard_changed(params.sequence));
        }
        let text = self
            .text
            .as_ref()
            .filter(|bytes| params.part == Part::Text && bytes.len() as u64 <= MAX_TEXT)
            .ok_or_else(|| {
                RpcError::invalid_params("the clipboard holds no requested text part")
            })?;
        if params.offset > text.len() as u64 {
            return Err(RpcError::invalid_params(
                "the clipboard offset is past the text",
            ));
        }
        let start = params.offset as usize;
        let end = start.saturating_add(params.length).min(text.len());
        Ok((
            json!({ "total": text.len(), "sha256": self.digest }),
            text[start..end].to_vec(),
        ))
    }
}

fn state() -> &'static Mutex<State> {
    static STATE: OnceLock<Mutex<State>> = OnceLock::new();
    STATE.get_or_init(|| Mutex::new(State::new()))
}

pub(super) fn watch(params: WatchParams) -> Result<Value, RpcError> {
    watch_with(state(), params, Session::current)
}

fn watch_with(
    state: &Mutex<State>,
    params: WatchParams,
    mut current: impl FnMut(Instant) -> Result<Session, RpcError>,
) -> Result<Value, RpcError> {
    let until = Instant::now() + Duration::from_millis(params.wait_ms);
    let mut first = true;
    loop {
        let deadline = if first {
            Instant::now() + TOOL_WAIT
        } else {
            until
        };
        first = false;
        let result = {
            let mut state = state.lock().unwrap_or_else(|error| error.into_inner());
            let session = current(deadline)?;
            state.refresh(&session, deadline.min(Instant::now() + TOOL_WAIT))?;
            state.describe(&session)
        };
        if result["sequence"].as_u64() != params.after || Instant::now() + POLL >= until {
            return Ok(result);
        }
        std::thread::sleep(POLL);
    }
}

pub(super) fn read(params: ReadParams) -> Result<(Value, Vec<u8>), RpcError> {
    let mut state = state().lock().unwrap_or_else(|error| error.into_inner());
    let deadline = Instant::now() + TOOL_WAIT;
    let session = Session::current(deadline)?;
    state.refresh(&session, deadline)?;
    state.chunk(&params)
}

pub(super) fn set(params: &SetParams, text: Option<&[u8]>) -> Result<Value, RpcError> {
    let mut state = state().lock().unwrap_or_else(|error| error.into_inner());
    let deadline = Instant::now() + TOOL_WAIT;
    let session = Session::current(deadline)?;
    let text = session.write(text, deadline)?;
    state.record(&session, text, params.origin, params.concealed);
    Ok(json!({ "sequence": state.sequence }))
}

// X11 and Wayland keep a copy only while the program that made it runs, and a desktop program's group ends with its
// request (ADR-0032 point 3): an xclip or wl-copy it left behind would take the copy with it. The text is taken before
// the agent ends a group that still runs and put back once the group is gone, if the clipboard lost it, as a clipboard
// manager keeps a copy. A concealed copy goes with its owner.
pub struct Kept {
    session: Session,
    text: Vec<u8>,
}

impl Kept {
    pub fn take() -> Option<Kept> {
        let deadline = Instant::now() + TOOL_WAIT;
        let session = Session::current(deadline).ok()?;
        let text = session.read(deadline).ok().flatten()?;
        if text.is_empty() || text.len() as u64 > MAX_TEXT || session.concealed(deadline) {
            return None;
        }
        Some(Kept { session, text })
    }

    // Once the group has ended. A read that an owner which has just gone left unanswered is tried again.
    pub fn restore(self) {
        let deadline = Instant::now() + TOOL_WAIT;
        while Instant::now() < deadline {
            match self.session.read(deadline.min(Instant::now() + READ_AGAIN)) {
                Ok(None) => {
                    let _ = self
                        .session
                        .write(Some(&self.text), Instant::now() + TOOL_WAIT);
                    return;
                }
                Ok(Some(_)) => return,
                Err(_) => std::thread::sleep(RETRY),
            }
        }
    }
}

const RETRY: Duration = Duration::from_millis(10);
const READ_AGAIN: Duration = Duration::from_millis(500);

#[cfg(test)]
mod tests;
