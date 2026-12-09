// A Wayland screen for a view (ADR-0246), in `osmates-agent session screencast` as the signed-in user. The desktop's
// ScreenCast portal shares one monitor with the pointer hidden and `persist_mode` 2: the person allows it once in the
// portal's own dialog, and the restore token kept in the user's state folder brings it back without one. The
// portal's PipeWire stream goes to `osmates-agent-pipewire`, which keeps the image and answers for the changed cells
// and their pixels; this side keeps the capture connection's rules: credits, the grid and full frames.

#[cfg(target_os = "linux")]
pub mod portal;

use std::collections::VecDeque;
use std::fs;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use osmates_agent::capture_wire::{
    CELL, Format, Grid, Held, MAX_BAND, Pacer, PixelFormat, Rect, Source, bands, format_message,
    held_message, send_frame,
};

use crate::capture::{Link, poll};

// The portal's interface version that keeps a grant, and the bits of a monitor source and a hidden pointer.
const PERSISTENT_SINCE: u32 = 4;
const MONITOR: u32 = 1;
const HIDDEN: u32 = 1;

// With a token the portal answers at once; past this it shows its dialog, as it does at once without one.
const RESTORE_WAIT: Duration = Duration::from_secs(5);
const ANSWER_POLL: Duration = Duration::from_millis(250);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct PortalInfo {
    pub version: u32,
    pub source_types: u32,
    pub cursor_modes: u32,
}

impl PortalInfo {
    // A portal that keeps the person's grant and shares a monitor without its pointer.
    pub fn usable(&self) -> bool {
        self.version >= PERSISTENT_SINCE
            && self.source_types & MONITOR != 0
            && self.cursor_modes & HIDDEN != 0
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Answer {
    // The person allowed it, or the token restored it: the stream's PipeWire node and the token to keep.
    Shared { node: u32, token: Option<String> },
    // The person refused, or closed the dialog.
    Refused,
    Failed,
}

impl Answer {
    // Start's response code, its streams' nodes and its restore token, as the portal gives them.
    pub fn of(code: u32, nodes: &[u32], token: Option<String>) -> Answer {
        match (code, nodes.first()) {
            (0, Some(&node)) if node != 0 => Answer::Shared {
                node,
                token: token.filter(|token| valid_token(token)),
            },
            (1, _) => Answer::Refused,
            _ => Answer::Failed,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum PortalError {
    // No ScreenCast portal on the session bus.
    Missing,
    Failed(String),
}

pub trait Portal {
    fn info(&mut self) -> Result<PortalInfo, PortalError>;
    // CreateSession, SelectSources for one monitor with the pointer hidden, `persist_mode` 2 and the token if any,
    // then Start.
    fn ask(&mut self, token: Option<&str>) -> Result<(), PortalError>;
    // Start's answer within `wait`, or None while the portal still waits for the person.
    fn answer(&mut self, wait: Duration) -> Result<Option<Answer>, PortalError>;
    // Closes a Start still waiting, which takes its dialog away, and the session.
    fn close(&mut self);
}

// A token as the portals give one, a UUID; at most 256 printable bytes in any case.
fn valid_token(token: &str) -> bool {
    (1..=256).contains(&token.len()) && token.bytes().all(|byte| byte.is_ascii_graphic())
}

// The restore token, in the user's state folder, which only the user reads.
pub struct Tokens {
    path: PathBuf,
}

impl Tokens {
    // $XDG_STATE_HOME/osmates/screencast-token, or ~/.local/state's.
    pub fn of(variable: impl Fn(&str) -> Option<String>) -> Option<Tokens> {
        let absolute = |value: String| Some(PathBuf::from(value)).filter(|path| path.is_absolute());
        let state = variable("XDG_STATE_HOME").and_then(absolute).or_else(|| {
            variable("HOME")
                .and_then(absolute)
                .map(|home| home.join(".local/state"))
        })?;
        Some(Tokens {
            path: state.join("osmates/screencast-token"),
        })
    }

    pub fn load(&self) -> Option<String> {
        let token = fs::read_to_string(&self.path).ok()?;
        let token = token.trim_end_matches('\n');
        valid_token(token).then(|| token.to_string())
    }

    // The token Start gave, or none, so a grant the person didn't let the portal keep is asked for again.
    pub fn keep(&self, token: Option<&str>) -> io::Result<()> {
        let Some(token) = token else {
            return match fs::remove_file(&self.path) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
                _ => Ok(()),
            };
        };
        put(&self.path, format!("{token}\n").as_bytes(), 0o600, 0o700)
    }
}

// A file written whole beside its place and renamed into it, unless it already holds `bytes`.
pub fn put(path: &Path, bytes: &[u8], mode: u32, folder_mode: u32) -> io::Result<()> {
    if fs::read(path).is_ok_and(|kept| kept == bytes) {
        return Ok(());
    }
    let (Some(folder), Some(name)) = (path.parent(), path.file_name()) else {
        return Err(io::Error::other("the path names no file in a folder"));
    };
    fs::DirBuilder::new()
        .recursive(true)
        .mode(folder_mode)
        .create(folder)?;
    let staged = folder.join(format!(
        ".{}.{}",
        name.to_string_lossy(),
        std::process::id()
    ));
    let written = (|| {
        let mut file = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(mode)
            .open(&staged)?;
        file.write_all(bytes)?;
        file.set_permissions(fs::Permissions::from_mode(mode))?;
        file.sync_all()?;
        fs::rename(&staged, path)
    })();
    if written.is_err() {
        let _ = fs::remove_file(&staged);
    }
    written
}

// The portal's grant, with the view held while its dialog waits for the person: the stream's node, or None once the
// view ended or holds for good.
pub fn negotiate(
    link: &mut Link,
    portal: &mut impl Portal,
    tokens: Option<&Tokens>,
    pacer: &mut Pacer,
) -> io::Result<Option<u32>> {
    let failed = |link: &mut Link, step: &str, error: String| {
        eprintln!("The ScreenCast portal failed to {step}: {error}");
        link.send(&held_message(Held::CaptureFailed))
    };
    match portal.info() {
        Ok(info) if info.usable() => {}
        Ok(_) | Err(PortalError::Missing) => {
            link.hold_until_closed(Held::WaylandUnsupported)?;
            return Ok(None);
        }
        Err(PortalError::Failed(error)) => {
            failed(link, "say what it shares", error)?;
            return Ok(None);
        }
    }
    let token = tokens.and_then(Tokens::load);
    if let Err(error) = portal.ask(token.as_deref()) {
        portal.close();
        failed(link, "start", format!("{error:?}"))?;
        return Ok(None);
    }
    let asked = Instant::now();
    let patience = if token.is_some() {
        RESTORE_WAIT
    } else {
        Duration::ZERO
    };
    let mut consent = false;
    // The worker's messages are read meanwhile, and a view that ends closes the dialog with the session.
    let mut wait = || -> io::Result<Option<Result<Answer, PortalError>>> {
        loop {
            match portal.answer(ANSWER_POLL) {
                Ok(Some(answer)) => return Ok(Some(Ok(answer))),
                Ok(None) => {}
                Err(error) => return Ok(Some(Err(error))),
            }
            if !link.drain(pacer)? {
                return Ok(None);
            }
            if !consent && asked.elapsed() >= patience {
                link.send(&held_message(Held::Consent))?;
                consent = true;
            }
        }
    };
    let answer = match wait() {
        Ok(Some(Ok(answer))) => answer,
        Ok(Some(Err(error))) => {
            portal.close();
            failed(link, "answer", format!("{error:?}"))?;
            return Ok(None);
        }
        Ok(None) => {
            portal.close();
            return Ok(None);
        }
        Err(error) => {
            portal.close();
            return Err(error);
        }
    };
    match answer {
        Answer::Shared { node, token } => {
            if let Some(tokens) = tokens
                && let Err(error) = tokens.keep(token.as_deref())
            {
                eprintln!("Cannot keep the ScreenCast portal's restore token: {error}");
            }
            Ok(Some(node))
        }
        Answer::Refused => {
            portal.close();
            link.hold_until_closed(Held::ConsentRefused)?;
            Ok(None)
        }
        Answer::Failed => {
            portal.close();
            failed(link, "share the screen", "Start failed".into())?;
            Ok(None)
        }
    }
}

// What `osmates-agent-pipewire` says, and asks. A message is a type byte, a 4-byte big-endian length and the fields.
const SIZE: u8 = 0x01;
const CHANGED: u8 = 0x02;
const DAMAGE: u8 = 0x03;
const PIXELS: u8 = 0x04;
const DONE: u8 = 0x05;
const STALE: u8 = 0x06;
const FAILED: u8 = 0x07;
const TAKE: u8 = 0x41;
const READ: u8 = 0x42;

// At most 256 x 128 runs, or a band's pixels.
const MAX_MESSAGE: usize = MAX_BAND;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Event {
    // The stream's size, the image's generation counting each.
    Size {
        generation: u32,
        width: u32,
        height: u32,
    },
    Changed,
    Failed(Held),
}

#[derive(Debug)]
enum Reply {
    Damage(u32, Vec<Rect>),
    Pixels(Vec<u8>),
    Done,
    Stale,
}

fn broken(what: &str) -> io::Error {
    io::Error::new(
        io::ErrorKind::InvalidData,
        format!("the PipeWire helper {what}"),
    )
}

fn number(bytes: &[u8], index: usize) -> u32 {
    u32::from_be_bytes([
        bytes[index * 4],
        bytes[index * 4 + 1],
        bytes[index * 4 + 2],
        bytes[index * 4 + 3],
    ])
}

// The helper's end of the socket pair: its events come any time, its replies only after a request, events between.
pub struct Frames<S> {
    stream: S,
    events: VecDeque<Event>,
    size: Option<(u32, u32, u32)>,
}

impl<S: Read + Write + AsRawFd> Frames<S> {
    pub fn new(stream: S) -> Frames<S> {
        Frames {
            stream,
            events: VecDeque::new(),
            size: None,
        }
    }

    pub fn raw_fd(&self) -> RawFd {
        self.stream.as_raw_fd()
    }

    pub fn queued(&mut self) -> Option<Event> {
        self.events.pop_front()
    }

    // One message the helper sent by itself.
    pub fn receive(&mut self) -> io::Result<()> {
        match self.message()? {
            Ok(event) => self.events.push_back(event),
            Err(_) => return Err(broken("answered nothing it was asked")),
        }
        Ok(())
    }

    fn message(&mut self) -> io::Result<Result<Event, Reply>> {
        let mut header = [0u8; 5];
        self.stream.read_exact(&mut header)?;
        let length = number(&header[1..], 0) as usize;
        if length > MAX_MESSAGE {
            return Err(broken("sent a message past its bound"));
        }
        let mut fields = vec![0u8; length];
        self.stream.read_exact(&mut fields)?;
        Ok(match (header[0], length) {
            (SIZE, 12) => {
                let (generation, width, height) =
                    (number(&fields, 0), number(&fields, 1), number(&fields, 2));
                if self.size.is_some_and(|(last, _, _)| generation <= last) {
                    return Err(broken("went back a generation"));
                }
                self.size = Some((generation, width, height));
                Ok(Event::Size {
                    generation,
                    width,
                    height,
                })
            }
            (CHANGED, 0) => Ok(Event::Changed),
            (FAILED, 1) => Ok(Event::Failed(match fields[0] {
                17 => Held::UnsupportedFormat,
                18 => Held::DisplayTooLarge,
                _ => Held::CaptureFailed,
            })),
            (DAMAGE, _) if length >= 8 => {
                let count = number(&fields, 1) as usize;
                if length != 8 + count * 16 {
                    return Err(broken("sent damage of another length"));
                }
                let rects = (0..count)
                    .map(|index| Rect {
                        x: number(&fields, 2 + index * 4),
                        y: number(&fields, 3 + index * 4),
                        width: number(&fields, 4 + index * 4),
                        height: number(&fields, 5 + index * 4),
                    })
                    .collect();
                Err(Reply::Damage(number(&fields, 0), rects))
            }
            (PIXELS, _) => Err(Reply::Pixels(fields)),
            (DONE, 0) => Err(Reply::Done),
            (STALE, 0) => Err(Reply::Stale),
            _ => return Err(broken("sent a message it doesn't send")),
        })
    }

    // The next reply, with the events before it queued.
    fn reply(&mut self) -> io::Result<Reply> {
        loop {
            match self.message()? {
                Ok(event) => self.events.push_back(event),
                Err(reply) => return Ok(reply),
            }
        }
    }

    fn ask(&mut self, kind: u8, fields: &[u8]) -> io::Result<()> {
        let mut message = Vec::with_capacity(5 + fields.len());
        message.push(kind);
        message.extend_from_slice(&(fields.len() as u32).to_be_bytes());
        message.extend_from_slice(fields);
        self.stream.write_all(&message)?;
        self.stream.flush()
    }

    // The cells changed since the last take, by the image's generation; None when its size changed meanwhile.
    pub fn take(&mut self) -> io::Result<Option<(u32, Vec<Rect>)>> {
        self.ask(TAKE, &[])?;
        match self.reply()? {
            Reply::Damage(generation, rects) => {
                let Some((_, width, height)) = self.size else {
                    return Err(broken("sent damage before a size"));
                };
                if rects.iter().any(|rect| !within(rect, width, height)) {
                    return Err(broken("sent damage outside its image"));
                }
                Ok(Some((generation, rects)))
            }
            Reply::Stale => Ok(None),
            _ => Err(broken("answered a take with pixels")),
        }
    }

    // Each rect's pixels, 'BGRA' rows packed; None when the image's size changed since `generation`.
    pub fn pixels(&mut self, generation: u32, rects: &[Rect]) -> io::Result<Option<Vec<Vec<u8>>>> {
        let mut fields = Vec::with_capacity(8 + rects.len() * 16);
        fields.extend_from_slice(&generation.to_be_bytes());
        fields.extend_from_slice(&(rects.len() as u32).to_be_bytes());
        for rect in rects {
            for value in [rect.x, rect.y, rect.width, rect.height] {
                fields.extend_from_slice(&value.to_be_bytes());
            }
        }
        self.ask(READ, &fields)?;
        let mut pixels = Vec::with_capacity(rects.len());
        loop {
            match self.reply()? {
                Reply::Stale if pixels.is_empty() => return Ok(None),
                Reply::Pixels(bytes) => {
                    let Some(rect) = rects.get(pixels.len()) else {
                        return Err(broken("sent more rects than it was asked"));
                    };
                    if bytes.len() != PixelFormat::Bgra.bytes(rect.width, rect.height) {
                        return Err(broken("sent a rect of another size"));
                    }
                    pixels.push(bytes);
                }
                Reply::Done if pixels.len() == rects.len() => return Ok(Some(pixels)),
                _ => return Err(broken("answered a read out of turn")),
            }
        }
    }
}

fn within(rect: &Rect, width: u32, height: u32) -> bool {
    rect.width > 0
        && rect.height > 0
        && rect.x < width
        && rect.y < height
        && rect.width <= width - rect.x
        && rect.height <= height - rect.y
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Stopped {
    // The worker closed the connection.
    Ended,
    // The portal closed the session: the person stopped sharing, or the desktop locked.
    Closed,
    Held(Held),
}

// Frames from the helper against the worker's credits until the worker, the helper or the portal ends it.
pub fn stream<S: Read + Write + AsRawFd>(
    link: &mut Link,
    frames: &mut Frames<S>,
    closed: RawFd,
    pacer: &mut Pacer,
) -> io::Result<Stopped> {
    let mut size: Option<(u32, u32, u32)> = None;
    let mut grid = Grid::new(0, 0);
    let mut damaged = false;
    loop {
        while let Some(event) = frames.queued() {
            match event {
                Event::Size {
                    generation,
                    width,
                    height,
                } => {
                    if let Err(reason) = Format::check(width, height) {
                        return Ok(Stopped::Held(reason));
                    }
                    link.send(&format_message(&Format {
                        width,
                        height,
                        mode_width: width,
                        mode_height: height,
                        pixels: PixelFormat::Bgra,
                        source: Source::Wayland,
                    }))?;
                    size = Some((generation, width, height));
                    grid = Grid::new(width, height);
                    damaged = false;
                    pacer.need_full();
                }
                Event::Changed => damaged = true,
                Event::Failed(reason) => return Ok(Stopped::Held(reason)),
            }
        }
        let now = Instant::now();
        let ready = size.is_some() && (damaged || pacer.wants_full());
        let wait = pacer.wait(now).filter(|_| ready);
        if wait != Some(Duration::ZERO) {
            let readable = poll(&[link.raw_fd(), frames.raw_fd(), closed], wait)?;
            if readable[0] {
                match link.read()? {
                    Some(message) if pacer.take(message) => {}
                    Some(_) => {
                        return Err(io::Error::other("the worker gave more credits than it may"));
                    }
                    None => return Ok(Stopped::Ended),
                }
            }
            if readable[1] {
                frames.receive()?;
            }
            if readable[2] {
                return Ok(Stopped::Closed);
            }
            continue;
        }
        let Some((generation, width, height)) = size else {
            continue;
        };
        let (full, token) = pacer.begin();
        let taken = frames.take()?;
        damaged = false;
        let Some((taken_generation, changed)) = taken else {
            continue;
        };
        if taken_generation != generation {
            continue;
        }
        for rect in changed {
            grid.mark(
                i64::from(rect.x),
                i64::from(rect.y),
                i64::from(rect.width),
                i64::from(rect.height),
            );
        }
        let rects = if full {
            bands(width, height, PixelFormat::Bgra)
        } else if grid.is_empty() {
            continue;
        } else {
            grid.rects()
        };
        let Some(pixels) = frames.pixels(generation, &rects)? else {
            continue;
        };
        let sequence = pacer.sent(full, now);
        let mut parts = pixels.into_iter();
        send_frame(
            link.writer(),
            &rects,
            |_| parts.next().unwrap_or_default(),
            sequence,
            full,
            token,
        )?;
        grid.clear();
    }
}

// A view whose source stopped: a size or format OSMates can't send holds until the view ends, a failure says so and
// lets the worker's next connection start again.
pub fn hold_after(link: &mut Link, reason: Held) -> io::Result<()> {
    match reason {
        Held::UnsupportedFormat | Held::DisplayTooLarge => link.hold_until_closed(reason),
        _ => link.send(&held_message(reason)),
    }
}

// Grid rects never pass a band's bytes, which the helper refuses past.
const _: () = assert!(8192 * CELL as usize * 4 <= MAX_BAND);

#[cfg(target_os = "linux")]
pub use platform::{install, serve_session};

#[cfg(target_os = "linux")]
mod platform {
    use std::fs::File;
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
    use std::os::unix::net::UnixStream;
    use std::os::unix::process::CommandExt;
    use std::path::Path;
    use std::process::{Child, Command, Stdio};
    use std::time::Duration;

    use osmates_agent::capture_wire::{Held, Pacer};

    use super::portal::Bus;
    use super::{Frames, Stopped, Tokens, hold_after, negotiate, put, stream};
    use crate::capture::Link;

    pub const HELPER: &str = "/usr/local/lib/osmates/osmates-agent-pipewire";
    // The portal's registry finds a host program by its desktop entry, which names it in the dialog.
    pub const APP_ID: &str = "com.osmates.agent";
    const ENTRY: &str = "/usr/local/share/applications/com.osmates.agent.desktop";
    const ENTRY_TEXT: &str = "[Desktop Entry]\nType=Application\nName=OSMates Agent\n\
        Comment=Sends this screen to the person's views of the machine\nExec=/usr/local/bin/osmates-agent\n\
        NoDisplay=true\n";
    static HELPER_BYTES: &[u8] = include_bytes!(env!("OSMATES_PIPEWIRE_HELPER_FILE"));
    // How long a closed session waits for the root agent to end this process, as it does when the desktop locks.
    const CLOSED_GRACE: Duration = Duration::from_secs(3);

    // The PipeWire helper and the desktop entry, as root, each kept as this agent carries it.
    pub fn install() -> std::io::Result<()> {
        if HELPER_BYTES.is_empty() {
            return Err(std::io::Error::other(
                "this build of the agent carries no PipeWire helper",
            ));
        }
        put(Path::new(HELPER), HELPER_BYTES, 0o755, 0o755)?;
        put(Path::new(ENTRY), ENTRY_TEXT.as_bytes(), 0o644, 0o755)
    }

    // `session screencast <interval in ms>`: standard input and output are the capture connection.
    pub fn serve_session(interval: &str) -> u8 {
        let Ok(milliseconds) = interval.parse::<u64>() else {
            return 64;
        };
        // SAFETY: the root agent gave this process the capture connection as its standard input, which nothing else
        // owns.
        let file = File::from(unsafe { OwnedFd::from_raw_fd(0) });
        let mut link = Link::new(file);
        let mut pacer = Pacer::new(Duration::from_millis(milliseconds));
        match serve(&mut link, &mut pacer) {
            Ok(()) => 0,
            Err(error) => {
                eprintln!("The screen's capture stopped: {error}");
                let _ = hold_after(&mut link, Held::CaptureFailed);
                1
            }
        }
    }

    fn serve(link: &mut Link, pacer: &mut Pacer) -> std::io::Result<()> {
        let mut portal = match Bus::connect() {
            Ok(portal) => portal,
            Err(error) => {
                eprintln!("Cannot reach the ScreenCast portal: {error}");
                return hold_after(link, Held::CaptureFailed);
            }
        };
        let tokens = Tokens::of(|name| std::env::var(name).ok());
        let Some(node) = negotiate(link, &mut portal, tokens.as_ref(), pacer)? else {
            return Ok(());
        };
        let (remote, closed) = match portal.remote() {
            Ok(opened) => opened,
            Err(error) => {
                eprintln!("Cannot open the portal's PipeWire remote: {error}");
                portal.close_session();
                return hold_after(link, Held::CaptureFailed);
            }
        };
        let (ours, theirs) = UnixStream::pair()?;
        let mut child = spawn(theirs, remote, node)?;
        let mut frames = Frames::new(ours);
        let stopped = stream(link, &mut frames, closed.as_raw_fd(), pacer);
        drop(frames);
        let _ = child.kill();
        let _ = child.wait();
        match stopped? {
            Stopped::Ended => {
                portal.close_session();
                Ok(())
            }
            Stopped::Closed => {
                std::thread::sleep(CLOSED_GRACE);
                link.hold_until_closed(Held::ConsentRefused)
            }
            Stopped::Held(reason) => {
                portal.close_session();
                hold_after(link, reason)
            }
        }
    }

    // The helper with the socket pair's end as its standard input and output and the PipeWire remote as descriptor 3.
    fn spawn(socket: UnixStream, remote: OwnedFd, node: u32) -> std::io::Result<Child> {
        let output = socket.try_clone()?;
        let descriptor = remote.as_raw_fd();
        let mut command = Command::new(HELPER);
        command
            .arg(node.to_string())
            .env_remove("WAYLAND_SOCKET")
            .stdin(Stdio::from(OwnedFd::from(socket)))
            .stdout(Stdio::from(OwnedFd::from(output)))
            .stderr(Stdio::inherit());
        // SAFETY: runs between fork and exec and makes only async-signal-safe system calls on descriptors the child
        // inherited.
        unsafe {
            command.pre_exec(move || {
                if descriptor == 3 {
                    if libc::fcntl(3, libc::F_SETFD, 0) != 0 {
                        return Err(std::io::Error::last_os_error());
                    }
                } else if libc::dup2(descriptor, 3) != 3 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let child = command.spawn();
        drop(remote);
        child
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::fs::File;
    use std::os::fd::OwnedFd;
    use std::os::unix::net::UnixStream;
    use std::rc::Rc;

    use super::*;

    fn connection() -> (Link, UnixStream) {
        let (agent, host) = UnixStream::pair().unwrap();
        (Link::new(File::from(OwnedFd::from(agent))), host)
    }

    fn folder() -> PathBuf {
        let folder = std::env::temp_dir().join(format!(
            "osmates-screencast-{}-{:?}",
            std::process::id(),
            std::thread::current().id()
        ));
        let _ = fs::remove_dir_all(&folder);
        folder
    }

    #[test]
    fn a_portal_that_keeps_a_grant_of_a_monitor_without_its_pointer_is_usable() {
        let info = PortalInfo {
            version: 5,
            source_types: 7,
            cursor_modes: 7,
        };
        assert!(info.usable());
        assert!(
            !PortalInfo { version: 3, ..info }.usable(),
            "no persist_mode"
        );
        assert!(
            !PortalInfo {
                source_types: 2,
                ..info
            }
            .usable(),
            "windows only"
        );
        assert!(
            !PortalInfo {
                cursor_modes: 2,
                ..info
            }
            .usable(),
            "the pointer always drawn"
        );
    }

    #[test]
    fn starts_answer_is_shared_refused_or_failed() {
        assert_eq!(
            Answer::of(0, &[42, 43], Some("0f5e-uuid".into())),
            Answer::Shared {
                node: 42,
                token: Some("0f5e-uuid".into())
            }
        );
        assert_eq!(
            Answer::of(0, &[42], Some("a token".into())),
            Answer::Shared {
                node: 42,
                token: None
            },
            "a token with a space is none the portals give"
        );
        assert_eq!(Answer::of(0, &[], None), Answer::Failed);
        assert_eq!(Answer::of(0, &[0], None), Answer::Failed);
        assert_eq!(Answer::of(1, &[], None), Answer::Refused);
        assert_eq!(Answer::of(2, &[42], None), Answer::Failed);
    }

    #[test]
    fn the_token_lives_in_the_users_state_folder_for_the_user_alone() {
        let home = folder();
        let variable = |home: &Path, state: Option<&str>| {
            let home = home.to_string_lossy().into_owned();
            let state = state.map(str::to_string);
            move |name: &str| match name {
                "HOME" => Some(home.clone()),
                "XDG_STATE_HOME" => state.clone(),
                _ => None,
            }
        };
        let tokens = Tokens::of(variable(&home, None)).unwrap();
        assert_eq!(
            tokens.path,
            home.join(".local/state/osmates/screencast-token")
        );
        assert_eq!(
            Tokens::of(variable(&home, Some("relative"))).unwrap().path,
            tokens.path,
            "a relative XDG_STATE_HOME is ignored"
        );
        assert_eq!(
            Tokens::of(variable(&home, Some("/state"))).unwrap().path,
            Path::new("/state/osmates/screencast-token")
        );
        assert!(Tokens::of(|_| None).is_none());
        assert_eq!(tokens.load(), None);
        tokens.keep(Some("1d3c")).unwrap();
        assert_eq!(tokens.load().as_deref(), Some("1d3c"));
        let mode = |path: &Path| fs::metadata(path).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode(&tokens.path), 0o600);
        assert_eq!(mode(tokens.path.parent().unwrap()), 0o700);
        tokens.keep(Some("77aa")).unwrap();
        assert_eq!(tokens.load().as_deref(), Some("77aa"));
        tokens.keep(None).unwrap();
        assert_eq!(tokens.load(), None);
        tokens.keep(None).unwrap();
        fs::write(&tokens.path, "not\none").unwrap();
        assert_eq!(tokens.load(), None);
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn a_kept_file_is_rewritten_only_when_it_differs() {
        let root = folder();
        let path = root.join("lib/osmates/osmates-agent-pipewire");
        put(&path, b"helper", 0o755, 0o755).unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"helper");
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o755
        );
        let written = fs::metadata(&path).unwrap().modified().unwrap();
        std::thread::sleep(Duration::from_millis(20));
        put(&path, b"helper", 0o755, 0o755).unwrap();
        assert_eq!(fs::metadata(&path).unwrap().modified().unwrap(), written);
        put(&path, b"newer", 0o755, 0o755).unwrap();
        assert_eq!(fs::read(&path).unwrap(), b"newer");
        assert_eq!(
            fs::read_dir(path.parent().unwrap()).unwrap().count(),
            1,
            "nothing staged is left"
        );
        fs::remove_dir_all(&root).unwrap();
    }

    // A portal whose Start answers after `answers_after` polls with `answer`.
    struct FakePortal {
        info: Result<PortalInfo, PortalError>,
        asked: Rc<RefCell<Vec<Option<String>>>>,
        answers_after: usize,
        polls: usize,
        answer: Answer,
        closed: Rc<RefCell<bool>>,
    }

    impl FakePortal {
        fn new(answers_after: usize, answer: Answer) -> FakePortal {
            FakePortal {
                info: Ok(PortalInfo {
                    version: 5,
                    source_types: 7,
                    cursor_modes: 7,
                }),
                asked: Rc::default(),
                answers_after,
                polls: 0,
                answer,
                closed: Rc::default(),
            }
        }
    }

    impl Portal for FakePortal {
        fn info(&mut self) -> Result<PortalInfo, PortalError> {
            self.info.clone()
        }

        fn ask(&mut self, token: Option<&str>) -> Result<(), PortalError> {
            self.asked.borrow_mut().push(token.map(str::to_string));
            Ok(())
        }

        fn answer(&mut self, _: Duration) -> Result<Option<Answer>, PortalError> {
            self.polls += 1;
            Ok((self.polls > self.answers_after).then(|| self.answer.clone()))
        }

        fn close(&mut self) {
            *self.closed.borrow_mut() = true;
        }
    }

    // Everything the agent wrote before it closed its end.
    fn said(host: &mut UnixStream) -> Vec<u8> {
        let mut bytes = Vec::new();
        host.read_to_end(&mut bytes).unwrap();
        bytes
    }

    #[test]
    fn a_restored_grant_shares_without_holding_and_keeps_the_new_token() {
        let home = folder();
        let tokens = Tokens {
            path: home.join("token"),
        };
        tokens.keep(Some("old")).unwrap();
        let mut portal = FakePortal::new(
            1,
            Answer::Shared {
                node: 57,
                token: Some("new".into()),
            },
        );
        let asked = Rc::clone(&portal.asked);
        let (mut link, mut host) = connection();
        let node = negotiate(
            &mut link,
            &mut portal,
            Some(&tokens),
            &mut Pacer::new(Duration::ZERO),
        );
        assert_eq!(node.unwrap(), Some(57));
        assert_eq!(*asked.borrow(), vec![Some("old".to_string())]);
        assert_eq!(tokens.load().as_deref(), Some("new"));
        drop(link);
        assert!(said(&mut host).is_empty(), "no dialog, so no hold");
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn without_a_token_the_view_holds_for_the_persons_answer() {
        let mut portal = FakePortal::new(
            3,
            Answer::Shared {
                node: 9,
                token: None,
            },
        );
        let (mut link, mut host) = connection();
        host.write_all(&[0x41, 0, 0, 0, 1, 2]).unwrap();
        let mut pacer = Pacer::new(Duration::ZERO);
        assert_eq!(
            negotiate(&mut link, &mut portal, None, &mut pacer).unwrap(),
            Some(9)
        );
        assert_eq!(pacer.credits(), 2, "credits read while the dialog waited");
        drop(link);
        assert_eq!(said(&mut host), [4, 0, 0, 0, 1, 13], "held once as consent");
    }

    #[test]
    fn a_refusal_holds_the_view_until_it_ends_and_asks_nothing_again() {
        let mut portal = FakePortal::new(0, Answer::Refused);
        let closed = Rc::clone(&portal.closed);
        let (mut link, mut host) = connection();
        let worker = std::thread::spawn(move || {
            let mut held = [0u8; 6];
            host.read_exact(&mut held).unwrap();
            drop(host);
            held
        });
        assert_eq!(
            negotiate(
                &mut link,
                &mut portal,
                None,
                &mut Pacer::new(Duration::ZERO)
            )
            .unwrap(),
            None
        );
        assert_eq!(worker.join().unwrap(), [4, 0, 0, 0, 1, 14]);
        assert!(*closed.borrow());
    }

    #[test]
    fn a_view_that_ends_while_the_dialog_waits_closes_it() {
        let mut portal = FakePortal::new(usize::MAX, Answer::Failed);
        let closed = Rc::clone(&portal.closed);
        let (mut link, host) = connection();
        drop(host);
        assert_eq!(
            negotiate(
                &mut link,
                &mut portal,
                None,
                &mut Pacer::new(Duration::ZERO)
            )
            .unwrap(),
            None
        );
        assert!(*closed.borrow());
    }

    #[test]
    fn no_usable_portal_holds_the_view_as_a_wayland_desktop_osmates_cant_capture() {
        for info in [
            Err(PortalError::Missing),
            Ok(PortalInfo {
                version: 3,
                source_types: 1,
                cursor_modes: 1,
            }),
        ] {
            let mut portal = FakePortal::new(0, Answer::Failed);
            portal.info = info;
            let asked = Rc::clone(&portal.asked);
            let (mut link, mut host) = connection();
            let worker = std::thread::spawn(move || {
                let mut held = [0u8; 6];
                host.read_exact(&mut held).unwrap();
                held
            });
            assert_eq!(
                negotiate(
                    &mut link,
                    &mut portal,
                    None,
                    &mut Pacer::new(Duration::ZERO)
                )
                .unwrap(),
                None
            );
            assert_eq!(worker.join().unwrap(), [4, 0, 0, 0, 1, 21]);
            assert!(asked.borrow().is_empty());
        }
    }

    #[test]
    fn a_portal_that_fails_says_so_and_lets_the_worker_open_again() {
        let mut portal = FakePortal::new(0, Answer::Failed);
        portal.info = Err(PortalError::Failed("the bus closed".into()));
        let (mut link, mut host) = connection();
        assert_eq!(
            negotiate(
                &mut link,
                &mut portal,
                None,
                &mut Pacer::new(Duration::ZERO)
            )
            .unwrap(),
            None
        );
        drop(link);
        assert_eq!(said(&mut host), [4, 0, 0, 0, 1, 19]);
        let mut portal = FakePortal::new(0, Answer::Failed);
        let closed = Rc::clone(&portal.closed);
        let (mut link, mut host) = connection();
        assert_eq!(
            negotiate(
                &mut link,
                &mut portal,
                None,
                &mut Pacer::new(Duration::ZERO)
            )
            .unwrap(),
            None
        );
        drop(link);
        assert_eq!(said(&mut host), [4, 0, 0, 0, 1, 19]);
        assert!(*closed.borrow());
    }

    // The helper's side of the socket pair, as osmates-agent-pipewire.c lays its messages out.
    struct FakeHelper {
        socket: UnixStream,
    }

    impl FakeHelper {
        fn send(&mut self, kind: u8, fields: &[u32]) {
            let mut message = vec![kind];
            message.extend_from_slice(&(fields.len() as u32 * 4).to_be_bytes());
            for field in fields {
                message.extend_from_slice(&field.to_be_bytes());
            }
            self.socket.write_all(&message).unwrap();
        }

        fn pixels(&mut self, bytes: &[u8]) {
            let mut message = vec![PIXELS];
            message.extend_from_slice(&(bytes.len() as u32).to_be_bytes());
            message.extend_from_slice(bytes);
            self.socket.write_all(&message).unwrap();
        }

        fn request(&mut self) -> (u8, Vec<u32>) {
            let mut header = [0u8; 5];
            self.socket.read_exact(&mut header).unwrap();
            let mut fields = vec![0u8; number(&header[1..], 0) as usize];
            self.socket.read_exact(&mut fields).unwrap();
            (
                header[0],
                (0..fields.len() / 4)
                    .map(|index| number(&fields, index))
                    .collect(),
            )
        }
    }

    fn helper() -> (Frames<UnixStream>, FakeHelper) {
        let (ours, theirs) = UnixStream::pair().unwrap();
        (Frames::new(ours), FakeHelper { socket: theirs })
    }

    #[test]
    fn the_helpers_replies_are_read_with_its_events_queued_between() {
        let (mut frames, mut fake) = helper();
        fake.send(SIZE, &[1, 128, 64]);
        frames.receive().unwrap();
        let replying = std::thread::spawn(move || {
            assert_eq!(fake.request(), (TAKE, vec![]));
            fake.send(CHANGED, &[]);
            fake.send(DAMAGE, &[1, 1, 32, 0, 64, 32]);
            assert_eq!(fake.request(), (READ, vec![1, 1, 32, 0, 2, 1]));
            fake.pixels(&[9; 8]);
            fake.send(DONE, &[]);
            assert_eq!(fake.request(), (READ, vec![1, 1, 0, 0, 1, 1]));
            fake.send(SIZE, &[2, 256, 64]);
            fake.send(STALE, &[]);
            fake
        });
        let (generation, rects) = frames.take().unwrap().unwrap();
        assert_eq!(generation, 1);
        assert_eq!(
            rects,
            vec![Rect {
                x: 32,
                y: 0,
                width: 64,
                height: 32
            }]
        );
        let rect = |x, width| Rect {
            x,
            y: 0,
            width,
            height: 1,
        };
        assert_eq!(
            frames.pixels(1, &[rect(32, 2)]).unwrap(),
            Some(vec![vec![9; 8]])
        );
        assert_eq!(frames.pixels(1, &[rect(0, 1)]).unwrap(), None);
        replying.join().unwrap();
        assert_eq!(
            frames.queued(),
            Some(Event::Size {
                generation: 1,
                width: 128,
                height: 64
            })
        );
        assert_eq!(frames.queued(), Some(Event::Changed));
        assert_eq!(
            frames.queued(),
            Some(Event::Size {
                generation: 2,
                width: 256,
                height: 64
            })
        );
    }

    #[test]
    fn the_helper_is_held_to_its_bounds() {
        let refused = |messages: &dyn Fn(&mut FakeHelper)| {
            let (mut frames, mut fake) = helper();
            fake.send(SIZE, &[1, 128, 64]);
            frames.receive().unwrap();
            messages(&mut fake);
            frames.take().is_err()
        };
        assert!(
            refused(&|fake| fake.send(DAMAGE, &[1, 1, 96, 0, 64, 32])),
            "past the image"
        );
        assert!(
            refused(&|fake| fake.send(DAMAGE, &[1, 2, 0, 0, 32, 32])),
            "a short list"
        );
        assert!(refused(&|fake| fake.send(DONE, &[])), "a reply out of turn");
        assert!(refused(&|fake| fake.send(0x09, &[])), "an unknown message");
        let (mut frames, mut fake) = helper();
        fake.send(SIZE, &[2, 128, 64]);
        fake.send(SIZE, &[2, 128, 64]);
        frames.receive().unwrap();
        assert!(frames.receive().is_err(), "a generation sent again");
        let (mut frames, fake) = helper();
        drop(fake);
        assert!(frames.receive().is_err(), "the helper gone");
    }

    #[test]
    fn frames_go_against_credits_full_first_then_the_changed_cells() {
        let (mut frames, mut fake) = helper();
        let (mut link, mut host) = connection();
        let (closed, _keep) = UnixStream::pair().unwrap();
        let helper_side = std::thread::spawn(move || {
            fake.send(SIZE, &[1, 64, 64]);
            // The full frame: a take, then two bands' worth of rows in one.
            assert_eq!(fake.request(), (TAKE, vec![]));
            fake.send(DAMAGE, &[1, 0]);
            assert_eq!(fake.request(), (READ, vec![1, 1, 0, 0, 64, 64]));
            fake.pixels(&[1; 64 * 64 * 4]);
            fake.send(DONE, &[]);
            fake.send(CHANGED, &[]);
            assert_eq!(fake.request(), (TAKE, vec![]));
            fake.send(DAMAGE, &[1, 1, 32, 32, 32, 32]);
            assert_eq!(fake.request(), (READ, vec![1, 1, 32, 32, 32, 32]));
            fake.pixels(&[2; 32 * 32 * 4]);
            fake.send(DONE, &[]);
            fake
        });
        let worker = std::thread::spawn(move || {
            host.write_all(&[0x41, 0, 0, 0, 1, 2]).unwrap();
            let mut format = [0u8; 18];
            host.read_exact(&mut format).unwrap();
            let mut full = vec![0u8; 13 + 64 * 64 * 4 + 22];
            host.read_exact(&mut full).unwrap();
            let mut changed = vec![0u8; 13 + 32 * 32 * 4 + 22];
            host.read_exact(&mut changed).unwrap();
            host.shutdown(std::net::Shutdown::Write).unwrap();
            (format, full, changed)
        });
        let stopped = stream(
            &mut link,
            &mut frames,
            closed.as_raw_fd(),
            &mut Pacer::new(Duration::ZERO),
        )
        .unwrap();
        assert_eq!(stopped, Stopped::Ended);
        let (format, full, changed) = worker.join().unwrap();
        helper_side.join().unwrap();
        assert_eq!(
            format,
            [
                1, 0, 0, 0, 13, 0, 64, 0, 64, 0, 64, 0, 64, b'B', b'G', b'R', b'A', 2
            ]
        );
        assert_eq!(full[..13], [2, 0, 0, 64, 8, 0, 0, 0, 0, 0, 64, 0, 64]);
        let end = &full[13 + 64 * 64 * 4..];
        assert_eq!(end[..6], [3, 0, 0, 0, 17, 0]);
        assert_eq!(end[13], 1, "full");
        assert_eq!(changed[..13], [2, 0, 0, 16, 8, 0, 32, 0, 32, 0, 32, 0, 32]);
        assert_eq!(changed[13 + 32 * 32 * 4 + 13], 0, "not full");
    }

    #[test]
    fn the_helpers_failure_and_the_portals_close_stop_the_stream() {
        let (mut frames, mut fake) = helper();
        let (mut link, _host) = connection();
        let (closed, _keep) = UnixStream::pair().unwrap();
        fake.socket.write_all(&[FAILED, 0, 0, 0, 1, 18]).unwrap();
        frames.receive().unwrap();
        let stopped = stream(
            &mut link,
            &mut frames,
            closed.as_raw_fd(),
            &mut Pacer::new(Duration::ZERO),
        );
        assert_eq!(stopped.unwrap(), Stopped::Held(Held::DisplayTooLarge));
        let (mut frames, _fake) = helper();
        let (closed, portal) = UnixStream::pair().unwrap();
        drop(portal);
        let stopped = stream(
            &mut link,
            &mut frames,
            closed.as_raw_fd(),
            &mut Pacer::new(Duration::ZERO),
        );
        assert_eq!(stopped.unwrap(), Stopped::Closed);
    }

    #[test]
    fn a_held_source_holds_for_good_only_when_nothing_changes_by_itself() {
        let (mut link, mut host) = connection();
        hold_after(&mut link, Held::CaptureFailed).unwrap();
        drop(link);
        assert_eq!(said(&mut host), [4, 0, 0, 0, 1, 19]);
        let (mut link, mut host) = connection();
        let worker = std::thread::spawn(move || {
            let mut held = [0u8; 6];
            host.read_exact(&mut held).unwrap();
            held
        });
        hold_after(&mut link, Held::UnsupportedFormat).unwrap();
        assert_eq!(worker.join().unwrap(), [4, 0, 0, 0, 1, 17]);
    }
}
