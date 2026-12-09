// `capture/open` (ADR-0174): the worker's second connection to port 1023 becomes a capture connection for the rest of
// its life. On Linux the root agent picks the source from who is at seat0's screen: the X server, or a Wayland
// desktop's ScreenCast portal (ADR-0246), through a helper that runs as the signed-in user with the connection as its
// standard input and output, the text console's framebuffer itself, or `held` with the reason while nothing may be
// captured. On macOS the console user's session helper runs OSMates Agent's `osmates-capture` on the connection. A
// change of the screen's session or user, or the source's end, closes the connection, and the worker opens a new one.

#[cfg(target_os = "linux")]
pub mod console;
#[cfg(all(test, not(target_os = "linux")))]
mod console;
#[cfg(any(target_os = "linux", test))]
pub mod screencast;
#[cfg(target_os = "linux")]
pub mod x11;

use std::fs::File;
use std::io::{self, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::time::Duration;

use osmates_agent::capture_wire::{FromWorker, Held, Pacer, held_message, read_from_worker};
use serde::Deserialize;
use serde::de::IgnoredAny;

use crate::protocol::RpcError;

// What the worker asks for.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenParams {
    pub interval_ms: u64,
    // The host still sends it, as a 0.1.0 agent requires it; each source picks its own format.
    #[serde(rename = "formats")]
    _formats: IgnoredAny,
    pub max_pixels: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Open {
    pub interval: Duration,
    pub max_pixels: u64,
}

impl Open {
    pub fn checked(params: OpenParams) -> Result<Open, RpcError> {
        if !(16..=1000).contains(&params.interval_ms) {
            return Err(RpcError::invalid_params("interval_ms is outside 16...1000"));
        }
        if !(4096..=osmates_agent::capture_wire::MAX_PIXELS).contains(&params.max_pixels) {
            return Err(RpcError::invalid_params(
                "max_pixels is outside the canvas cap",
            ));
        }
        Ok(Open {
            interval: Duration::from_millis(params.interval_ms),
            max_pixels: params.max_pixels,
        })
    }
}

// The connection once it carries capture messages.
pub struct Link {
    file: File,
}

// A source stops waiting on a host that takes nothing for this long; the connection then closes.
const WRITE_WAIT: Duration = Duration::from_secs(10);
// How often a held view looks at the screen again.
pub const HOLD_CHECK: Duration = Duration::from_secs(1);

impl Link {
    pub fn new(file: File) -> Link {
        let timeout = libc::timeval {
            tv_sec: WRITE_WAIT.as_secs() as _,
            tv_usec: 0,
        };
        // SAFETY: the option's value is a timeval of the size passed; a failure leaves writes without a limit.
        unsafe {
            libc::setsockopt(
                file.as_raw_fd(),
                libc::SOL_SOCKET,
                libc::SO_SNDTIMEO,
                (&raw const timeout).cast(),
                std::mem::size_of::<libc::timeval>() as libc::socklen_t,
            )
        };
        Link { file }
    }

    #[cfg(target_os = "linux")]
    pub fn into_file(self) -> File {
        self.file
    }

    pub fn raw_fd(&self) -> RawFd {
        self.file.as_raw_fd()
    }

    // Whether a message of the worker's waits, within `timeout`; None waits as long as it takes.
    pub fn readable(&self, timeout: Option<Duration>) -> io::Result<bool> {
        Ok(poll(&[self.raw_fd()], timeout)?[0])
    }

    pub fn read(&mut self) -> io::Result<Option<FromWorker>> {
        read_from_worker(&mut self.file)
    }

    pub fn send(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.file.write_all(bytes)?;
        self.file.flush()
    }

    #[cfg(any(target_os = "linux", test))]
    pub fn writer(&mut self) -> &mut File {
        &mut self.file
    }

    // The worker's messages already waiting, into `pacer`; false once the connection ended.
    #[cfg(any(target_os = "linux", test))]
    pub fn drain(&mut self, pacer: &mut Pacer) -> io::Result<bool> {
        while self.readable(Some(Duration::ZERO))? {
            match self.read()? {
                Some(message) if pacer.take(message) => {}
                Some(_) => {
                    return Err(io::Error::other("the worker gave more credits than it may"));
                }
                None => return Ok(false),
            }
        }
        Ok(true)
    }

    // `held`, then the worker's credits and full requests kept to their bounds, until the connection ends or
    // `still` says the screen changed, which closes it so the worker opens the next source.
    pub fn hold(&mut self, reason: Held, still: impl Fn() -> bool) -> io::Result<()> {
        self.send(&held_message(reason))?;
        // A held source spends no credit, so the worker never has more than 2 out.
        self.read_held(&mut Pacer::new(Duration::ZERO), None, still)
            .map(|_| ())
    }

    // The worker's messages into `pacer` until `until`, which answers true, or until the connection ends or `still`
    // says the screen changed, which answer false.
    pub fn read_held(
        &mut self,
        pacer: &mut Pacer,
        until: Option<std::time::Instant>,
        still: impl Fn() -> bool,
    ) -> io::Result<bool> {
        loop {
            let left =
                until.map(|until| until.saturating_duration_since(std::time::Instant::now()));
            if left.is_some_and(|left| left.is_zero()) {
                return Ok(true);
            }
            if self.readable(Some(left.map_or(HOLD_CHECK, |left| left.min(HOLD_CHECK))))? {
                match self.read()? {
                    Some(message) if pacer.take(message) => {}
                    Some(_) => {
                        return Err(io::Error::other("the worker gave more credits than it may"));
                    }
                    None => return Ok(false),
                }
            }
            if !still() {
                return Ok(false);
            }
        }
    }

    // Ends the connection for every process that holds it, as a capture whose session went away must.
    #[cfg(target_os = "macos")]
    pub fn shut(&self) {
        // SAFETY: the descriptor is the connection's, open while the link lives.
        unsafe { libc::shutdown(self.raw_fd(), libc::SHUT_RDWR) };
    }

    #[cfg(any(target_os = "linux", test))]
    pub fn hold_until_closed(&mut self, reason: Held) -> io::Result<()> {
        self.hold(reason, || true)
    }
}

// Which of `descriptors` are readable, or hung up, within `timeout`.
pub fn poll(descriptors: &[RawFd], timeout: Option<Duration>) -> io::Result<Vec<bool>> {
    let mut polled: Vec<libc::pollfd> = descriptors
        .iter()
        .map(|&fd| libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        })
        .collect();
    let milliseconds = timeout.map_or(-1, |timeout| {
        timeout.as_millis().min(i32::MAX as u128) as i32
    });
    loop {
        // SAFETY: `polled` is a buffer of `polled.len()` pollfd structures.
        let ready = unsafe { libc::poll(polled.as_mut_ptr(), polled.len() as _, milliseconds) };
        if ready >= 0 {
            break;
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
    Ok(polled
        .iter()
        .map(|entry| entry.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0)
        .collect())
}

#[cfg(target_os = "macos")]
pub use macos::run;
#[cfg(target_os = "linux")]
pub use platform::run;

#[cfg(target_os = "linux")]
mod platform {
    use std::collections::BTreeMap;
    use std::fs::File;
    use std::os::fd::OwnedFd;
    use std::os::unix::process::CommandExt;
    use std::path::Path;
    use std::process::{Child, Command, Stdio};
    use std::time::Instant;

    use osmates_agent::capture_wire::Held;

    use super::{HOLD_CHECK, Link, Open};
    use crate::desktop::{AtScreen, Screen, SessionType};
    use crate::protocol::RpcError;

    const SCREEN_WAIT: std::time::Duration = std::time::Duration::from_secs(5);

    fn at_screen() -> Option<AtScreen> {
        crate::desktop::screen(Instant::now() + SCREEN_WAIT).ok()
    }

    // Serves the capture connection until its source ends or seat0 changes; never returns an error the worker reads.
    pub fn run(file: File, open: &Open) {
        let mut link = Link::new(file);
        let first = at_screen();
        let same = |first: &Option<AtScreen>| {
            let first = first.clone();
            move || at_screen() == first
        };
        let served = match &first {
            Some(AtScreen::User(screen)) if screen.locked => link.hold(Held::Locked, same(&first)),
            Some(AtScreen::User(screen)) if screen.session_type == SessionType::X11 => {
                session_helper(link, screen, "capture", open, same(&first));
                Ok(())
            }
            Some(AtScreen::User(screen)) => match super::screencast::install() {
                Ok(()) => {
                    session_helper(link, screen, "screencast", open, same(&first));
                    Ok(())
                }
                Err(error) => {
                    eprintln!("Cannot put the PipeWire helper in place: {error}");
                    link.hold(Held::CaptureFailed, same(&first))
                }
            },
            Some(AtScreen::Greeter) => link.hold(Held::LoginScreen, same(&first)),
            Some(AtScreen::Nobody)
                if crate::desktop::display_manager_enabled(Instant::now() + SCREEN_WAIT) =>
            {
                link.hold(Held::NobodySignedIn, same(&first))
            }
            // No graphical session and no display manager, or no logind at all: the text console.
            Some(AtScreen::Nobody) | None => super::console::serve(&mut link, open.interval),
        };
        if let Err(error) = served {
            eprintln!("A capture connection ended: {error}");
        }
    }

    // `osmates-agent session <mode> <interval>` as the screen's user, the connection as its standard input and output:
    // `capture` for X11, `screencast` for Wayland. The root agent keeps nothing of it but the process group, which it
    // ends once seat0 changes.
    fn session_helper(
        link: Link,
        screen: &Screen,
        mode: &str,
        open: &Open,
        still: impl Fn() -> bool,
    ) {
        let mut child = match spawn(link.into_file(), screen, mode, open) {
            Ok(child) => child,
            Err(error) => {
                eprintln!("Cannot start the capture helper: {}", error.message);
                return;
            }
        };
        loop {
            match child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => {}
                Err(_) => break,
            }
            if !still() {
                break;
            }
            std::thread::sleep(HOLD_CHECK);
        }
        // SAFETY: the helper leads a process group of its own.
        unsafe { libc::kill(-(child.id() as libc::pid_t), libc::SIGTERM) };
        let _ = child.wait();
    }

    fn spawn(file: File, screen: &Screen, mode: &str, open: &Open) -> Result<Child, RpcError> {
        let (account, environment) =
            crate::desktop::session(screen, &BTreeMap::new(), Instant::now() + SCREEN_WAIT)?;
        let program = std::env::current_exe()
            .map_err(|error| RpcError::system("cannot find the agent's executable", &error))?;
        let output = file
            .try_clone()
            .map_err(|error| RpcError::system("cannot use the capture connection", &error))?;
        let directory = if Path::new(&account.home).is_dir() {
            account.home.clone()
        } else {
            "/".to_string()
        };
        let mut command = Command::new(program);
        command
            .args(["session", mode, &open.interval.as_millis().to_string()])
            .env_clear()
            .envs(&environment)
            .current_dir(directory)
            .process_group(0)
            .stdin(Stdio::from(OwnedFd::from(file)))
            .stdout(Stdio::from(OwnedFd::from(output)))
            .stderr(Stdio::inherit());
        crate::process::unix::drop_to(&mut command, &account)?;
        command
            .spawn()
            .map_err(|error| RpcError::system("cannot start the capture helper", &error))
    }
}

#[cfg(target_os = "macos")]
mod macos {
    use std::fs::File;
    use std::io;
    use std::os::fd::RawFd;
    use std::sync::Arc;
    use std::sync::mpsc::{self, RecvTimeoutError};
    use std::thread;
    use std::time::{Duration, Instant};

    use osmates_agent::capture_wire::{Held, Pacer, held_message};

    use super::{HOLD_CHECK, Link, Open};
    use crate::helper::macos::{CaptureStart, Desktop, NOT_ALLOWED, start_capture};
    use crate::protocol::RpcError;

    // A capture without the permission starts again this often, since only a new process reads a new grant.
    const RECHECK: Duration = Duration::from_secs(2);
    // How long a capture whose session went away has to end once its connection is shut.
    const END_WAIT: Duration = Duration::from_secs(5);

    pub(super) type Console = (String, u32);

    // The user at the screen and that user's captures, which the tests fake.
    pub(super) trait Screen {
        fn console(&self) -> Option<Console>;
        fn start(
            &self,
            console: &Console,
            connection: RawFd,
            start: &CaptureStart,
        ) -> Result<Arc<dyn Started>, RpcError>;
    }

    pub(super) trait Started: Send + Sync {
        // Its exit code once it ends; None after a signal, or an end its helper didn't see.
        fn wait(&self) -> Option<i32>;
        fn reap(&self);
    }

    struct System;

    impl Screen for System {
        fn console(&self) -> Option<Console> {
            crate::session::console_user()
        }

        fn start(
            &self,
            console: &Console,
            connection: RawFd,
            start: &CaptureStart,
        ) -> Result<Arc<dyn Started>, RpcError> {
            Ok(Arc::new(start_capture(console, connection, start)?))
        }
    }

    impl Started for Desktop {
        fn wait(&self) -> Option<i32> {
            Desktop::wait(self).code
        }

        fn reap(&self) {
            Desktop::reap(self);
        }
    }

    pub fn run(file: File, open: &Open) {
        let mut link = Link::new(file);
        if let Err(error) = serve(&mut link, open, &System, RECHECK) {
            eprintln!("A capture connection ended: {error}");
        }
    }

    // With nobody at the screen the view holds as the login window's, never a capture of it. Else the console
    // user's helper runs a capture on the connection; while that finds Screen & System Audio Recording not allowed,
    // the agent holds the view and starts one again every `recheck`, with the credits and the newest full request it
    // read meanwhile.
    pub(super) fn serve(
        link: &mut Link,
        open: &Open,
        screen: &impl Screen,
        recheck: Duration,
    ) -> io::Result<()> {
        let Some(console) = screen.console() else {
            return link.hold(Held::LoginWindow, || screen.console().is_none());
        };
        let same = || screen.console().as_ref() == Some(&console);
        let mut pacer = Pacer::new(Duration::ZERO);
        let mut held = false;
        loop {
            let start = CaptureStart {
                interval_ms: open.interval.as_millis() as u64,
                max_pixels: open.max_pixels,
                credits: pacer.credits(),
                newest_full: pacer.newest_full(),
            };
            let capture = match screen.start(&console, link.raw_fd(), &start) {
                Ok(capture) => capture,
                Err(error) => {
                    eprintln!("Cannot start the screen's capture: {}", error.message);
                    return Ok(());
                }
            };
            if follow(link, capture, &same) != Some(NOT_ALLOWED) {
                return Ok(());
            }
            if !held {
                link.send(&held_message(Held::ScreenRecordingNotAllowed))?;
                held = true;
            }
            if !link.read_held(&mut pacer, Some(Instant::now() + recheck), same)? {
                return Ok(());
            }
        }
    }

    // The capture's exit code once it ends; a change of the screen's user shuts the connection first, which ends it.
    fn follow(link: &Link, capture: Arc<dyn Started>, same: &impl Fn() -> bool) -> Option<i32> {
        let (ended, end) = mpsc::channel();
        let waiting = Arc::clone(&capture);
        thread::spawn(move || {
            let _ = ended.send(waiting.wait());
        });
        let code = loop {
            match end.recv_timeout(HOLD_CHECK) {
                Ok(code) => break code,
                Err(RecvTimeoutError::Disconnected) => break None,
                Err(RecvTimeoutError::Timeout) if same() => {}
                Err(RecvTimeoutError::Timeout) => {
                    link.shut();
                    let _ = end.recv_timeout(END_WAIT);
                    break None;
                }
            }
        };
        capture.reap();
        code
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params(interval_ms: u64, max_pixels: u64) -> OpenParams {
        OpenParams {
            interval_ms,
            _formats: IgnoredAny,
            max_pixels,
        }
    }

    #[test]
    fn an_open_takes_its_interval_and_cap_within_bounds() {
        let open = Open::checked(params(33, 5_184_000)).unwrap();
        assert_eq!(open.interval, Duration::from_millis(33));
        assert_eq!(open.max_pixels, 5_184_000);
        assert!(Open::checked(params(5, 5_184_000)).is_err());
        assert!(Open::checked(params(33, 1 << 30)).is_err());
        assert!(
            serde_json::from_str::<OpenParams>(
                r#"{"interval_ms":33,"formats":["BGRA","420v"],"max_pixels":5184000}"#
            )
            .is_ok()
        );
        assert!(
            serde_json::from_str::<OpenParams>(
                r#"{"interval_ms":33,"formats":[],"max_pixels":1,"x":1}"#
            )
            .is_err()
        );
    }

    #[test]
    fn a_held_link_says_why_and_ends_with_the_connection() {
        use std::os::unix::net::UnixStream;
        let (agent, mut host) = UnixStream::pair().unwrap();
        let file = File::from(std::os::fd::OwnedFd::from(agent));
        let holding = std::thread::spawn(move || Link::new(file).hold_until_closed(Held::Locked));
        let mut said = [0u8; 6];
        std::io::Read::read_exact(&mut host, &mut said).unwrap();
        assert_eq!(said, [4, 0, 0, 0, 1, 6]);
        host.write_all(&[0x41, 0, 0, 0, 1, 2]).unwrap();
        drop(host);
        assert!(holding.join().unwrap().is_ok());
    }

    #[test]
    fn a_held_link_ends_when_the_screen_changes() {
        use std::os::unix::net::UnixStream;
        let (agent, _host) = UnixStream::pair().unwrap();
        let file = File::from(std::os::fd::OwnedFd::from(agent));
        let looks = std::sync::atomic::AtomicUsize::new(0);
        let still = || looks.fetch_add(1, std::sync::atomic::Ordering::SeqCst) < 1;
        assert!(Link::new(file).hold(Held::LoginScreen, still).is_ok());
    }

    #[cfg(target_os = "macos")]
    mod macos {
        use std::io::Read;
        use std::os::fd::{FromRawFd, OwnedFd};
        use std::os::unix::net::UnixStream;
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::{Arc, Mutex};
        use std::time::Instant;

        use super::super::macos::{Console, Screen, Started, serve};
        use super::*;
        use crate::helper::macos::{CaptureStart, NOT_ALLOWED};

        // A capture that ends at once with `code`, or for None one that reads the connection until it closes.
        struct FakeCapture {
            code: Option<i32>,
            connection: File,
            reaped: Arc<AtomicBool>,
        }

        impl Started for FakeCapture {
            fn wait(&self) -> Option<i32> {
                if self.code.is_some() {
                    return self.code;
                }
                let mut byte = [0u8; 1];
                while matches!((&self.connection).read(&mut byte), Ok(1)) {}
                Some(0)
            }

            fn reap(&self) {
                self.reaped.store(true, Ordering::SeqCst);
            }
        }

        // Ends at once without the permission until a start carries `granted_at`, then reads until the end.
        struct FakeScreen {
            console: Mutex<Option<Console>>,
            starts: Mutex<Vec<CaptureStart>>,
            granted_at: (u8, u64),
            reaped: Arc<AtomicBool>,
        }

        impl FakeScreen {
            fn new(console: Option<Console>, granted_at: (u8, u64)) -> FakeScreen {
                FakeScreen {
                    console: Mutex::new(console),
                    starts: Mutex::default(),
                    granted_at,
                    reaped: Arc::default(),
                }
            }
        }

        impl Screen for FakeScreen {
            fn console(&self) -> Option<Console> {
                self.console.lock().unwrap().clone()
            }

            fn start(
                &self,
                _: &Console,
                connection: RawFd,
                start: &CaptureStart,
            ) -> Result<Arc<dyn Started>, RpcError> {
                self.starts.lock().unwrap().push(start.clone());
                let granted = (start.credits, start.newest_full) == self.granted_at;
                // SAFETY: a copy of the open connection, which the fake owns.
                let connection = File::from(unsafe { OwnedFd::from_raw_fd(libc::dup(connection)) });
                Ok(Arc::new(FakeCapture {
                    code: (!granted).then_some(NOT_ALLOWED),
                    connection,
                    reaped: Arc::clone(&self.reaped),
                }))
            }
        }

        fn open() -> Open {
            Open::checked(params(33, 5_184_000)).unwrap()
        }

        fn link() -> (Link, UnixStream) {
            let (agent, host) = UnixStream::pair().unwrap();
            (Link::new(File::from(OwnedFd::from(agent))), host)
        }

        fn messages(host: &mut UnixStream) -> Vec<u8> {
            let mut said = Vec::new();
            host.read_to_end(&mut said).unwrap();
            said
        }

        #[test]
        fn a_capture_not_allowed_holds_the_view_and_starts_again_with_what_the_agent_read() {
            let screen = Arc::new(FakeScreen::new(Some(("me".into(), 501)), (2, 5)));
            let (mut link, mut host) = link();
            let started = Arc::clone(&screen);
            let worker = std::thread::spawn(move || {
                let mut said = [0u8; 6];
                host.read_exact(&mut said).unwrap();
                host.write_all(&[0x41, 0, 0, 0, 1, 2]).unwrap();
                host.write_all(&[0x42, 0, 0, 0, 8, 0, 0, 0, 0, 0, 0, 0, 5])
                    .unwrap();
                let deadline = Instant::now() + Duration::from_secs(5);
                while Instant::now() < deadline
                    && started
                        .starts
                        .lock()
                        .unwrap()
                        .last()
                        .map(|start| (start.credits, start.newest_full))
                        != Some((2, 5))
                {
                    std::thread::sleep(Duration::from_millis(5));
                }
                host.shutdown(std::net::Shutdown::Write).unwrap();
                (said, messages(&mut host))
            });
            serve(&mut link, &open(), &*screen, Duration::from_millis(50)).unwrap();
            drop(link);
            let (said, rest) = worker.join().unwrap();
            assert_eq!(
                said,
                [4, 0, 0, 0, 1, 3],
                "held as screenRecordingNotAllowed"
            );
            assert!(rest.is_empty(), "held once");
            let starts = screen.starts.lock().unwrap();
            let first = &starts[0];
            assert_eq!(
                (
                    first.interval_ms,
                    first.max_pixels,
                    first.credits,
                    first.newest_full
                ),
                (33, 5_184_000, 0, 0)
            );
            let last = starts.last().unwrap();
            assert_eq!((last.credits, last.newest_full), (2, 5));
            assert!(screen.reaped.load(Ordering::SeqCst));
        }

        #[test]
        fn nobody_at_the_screen_holds_the_view_as_the_login_windows() {
            let screen = Arc::new(FakeScreen::new(None, (0, 0)));
            let (mut link, mut host) = link();
            let signing_in = Arc::clone(&screen);
            let worker = std::thread::spawn(move || {
                let mut said = [0u8; 6];
                host.read_exact(&mut said).unwrap();
                *signing_in.console.lock().unwrap() = Some(("me".into(), 501));
                said
            });
            serve(&mut link, &open(), &*screen, Duration::from_millis(50)).unwrap();
            assert_eq!(worker.join().unwrap(), [4, 0, 0, 0, 1, 5]);
            assert!(screen.starts.lock().unwrap().is_empty());
        }

        #[test]
        fn another_user_at_the_screen_shuts_the_connection() {
            let screen = Arc::new(FakeScreen::new(Some(("me".into(), 501)), (0, 0)));
            let (mut link, mut host) = link();
            let switching = Arc::clone(&screen);
            std::thread::spawn(move || {
                while switching.starts.lock().unwrap().is_empty() {
                    std::thread::sleep(Duration::from_millis(5));
                }
                *switching.console.lock().unwrap() = Some(("other".into(), 502));
            });
            let started = Instant::now();
            serve(&mut link, &open(), &*screen, Duration::from_millis(50)).unwrap();
            assert!(started.elapsed() < Duration::from_secs(5));
            assert!(screen.reaped.load(Ordering::SeqCst));
            assert!(
                messages(&mut host).is_empty(),
                "the shut connection ends for the worker"
            );
        }
    }
}
