// `capture/open` (ADR-0174): the worker's second connection to port 1023 becomes a capture connection for the rest of
// its life. The root agent picks the source from who is at seat0's screen: the X server through a helper that runs as
// the signed-in user with the connection as its standard input and output, the text console's framebuffer itself, or
// `held` with the reason while nothing may be captured. A change of seat0's session or user, or the source's end,
// closes the connection, and the worker opens a new one.

#[cfg(target_os = "linux")]
pub mod console;
#[cfg(all(test, not(target_os = "linux")))]
mod console;
#[cfg(target_os = "linux")]
pub mod x11;

use std::fs::File;
use std::io::{self, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::time::Duration;

use osmates_agent::capture_wire::{
    FromWorker, Held, Pacer, PixelFormat, held_message, read_from_worker,
};
use serde::Deserialize;

use crate::protocol::RpcError;

// What the worker asks for.
#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenParams {
    pub interval_ms: u64,
    pub formats: Vec<String>,
    pub max_pixels: u64,
}

#[derive(Debug, Clone, PartialEq)]
pub struct Open {
    pub interval: Duration,
    pub formats: Vec<PixelFormat>,
    pub max_pixels: u64,
}

impl Open {
    pub fn checked(params: OpenParams) -> Result<Open, RpcError> {
        if !(16..=1000).contains(&params.interval_ms) {
            return Err(RpcError::invalid_params("interval_ms is outside 16...1000"));
        }
        let formats = params
            .formats
            .iter()
            .map(|name| PixelFormat::named(name))
            .collect::<Option<Vec<_>>>()
            .ok_or_else(|| {
                RpcError::invalid_params("formats names a format other than BGRA and 420v")
            })?;
        if !formats.contains(&PixelFormat::Bgra) {
            return Err(RpcError::invalid_params("formats has to take BGRA"));
        }
        if !(4096..=osmates_agent::capture_wire::MAX_PIXELS).contains(&params.max_pixels) {
            return Err(RpcError::invalid_params(
                "max_pixels is outside the canvas cap",
            ));
        }
        Ok(Open {
            interval: Duration::from_millis(params.interval_ms),
            formats,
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

    #[cfg(target_os = "linux")]
    pub fn writer(&mut self) -> &mut File {
        &mut self.file
    }

    // `held`, then the worker's credits and full requests kept to their bounds, until the connection ends or
    // `still` says the screen changed, which closes it so the worker opens the next source.
    pub fn hold(&mut self, reason: Held, still: impl Fn() -> bool) -> io::Result<()> {
        self.send(&held_message(reason))?;
        // A held source spends no credit, so the worker never has more than 2 out.
        let mut pacer = Pacer::new(Duration::ZERO);
        loop {
            if self.readable(Some(HOLD_CHECK))? {
                match self.read()? {
                    Some(message) if pacer.take(message) => {}
                    Some(_) => {
                        return Err(io::Error::other("the worker gave more credits than it may"));
                    }
                    None => return Ok(()),
                }
            }
            if !still() {
                return Ok(());
            }
        }
    }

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
                x11_helper(link, screen, open, same(&first));
                Ok(())
            }
            // Wayland's portal and PipeWire come with their own helper, which this build doesn't carry.
            Some(AtScreen::User(_)) => link.hold(Held::WaylandUnsupported, same(&first)),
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

    // `osmates-agent session capture <interval>` as the screen's user, the connection as its standard input and
    // output; the root agent keeps nothing of it but the process, which it ends once seat0 changes.
    fn x11_helper(link: Link, screen: &Screen, open: &Open, still: impl Fn() -> bool) {
        let mut child = match spawn(link.into_file(), screen, open) {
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

    fn spawn(file: File, screen: &Screen, open: &Open) -> Result<Child, RpcError> {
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
            .args(["session", "capture", &open.interval.as_millis().to_string()])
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

#[cfg(test)]
mod tests {
    use super::*;

    fn params(interval_ms: u64, formats: &[&str], max_pixels: u64) -> OpenParams {
        OpenParams {
            interval_ms,
            formats: formats.iter().map(|name| name.to_string()).collect(),
            max_pixels,
        }
    }

    #[test]
    fn an_open_takes_its_interval_formats_and_cap_within_bounds() {
        let open = Open::checked(params(33, &["BGRA", "420v"], 5_184_000)).unwrap();
        assert_eq!(open.interval, Duration::from_millis(33));
        assert_eq!(open.formats, [PixelFormat::Bgra, PixelFormat::Yuv420v]);
        assert!(Open::checked(params(5, &["BGRA"], 5_184_000)).is_err());
        assert!(Open::checked(params(33, &["RGBA"], 5_184_000)).is_err());
        assert!(Open::checked(params(33, &["420v"], 5_184_000)).is_err());
        assert!(Open::checked(params(33, &["BGRA"], 1 << 30)).is_err());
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
}
