use std::fs::File;
use std::io;
use std::mem;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

// A connection's timing loses the port now and then; this many losses in a row means the check does not hold here.
const LISTEN_ATTEMPTS: u32 = 10;

pub struct Listener(OwnedFd);

impl Listener {
    // macOS takes the port from a socket that a connection reaches between its bind and its listen, and the socket
    // then listens where nothing arrives, so a listener that lost its port is made again (ADR-0250).
    pub fn bind(port: u32) -> io::Result<Listener> {
        listen_holding_port(
            LISTEN_ATTEMPTS,
            || Listener::open(port),
            |listener| listener.holds(port),
        )
    }

    fn open(port: u32) -> io::Result<Listener> {
        let socket = new_socket()?;
        bind(&socket, port)?;
        // SAFETY: no memory requirements.
        if unsafe { libc::listen(socket.as_raw_fd(), 16) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Listener(socket))
    }

    // Another socket can bind the port only once the kernel no longer has it as this listener's.
    fn holds(&self, port: u32) -> io::Result<bool> {
        match bind(&new_socket()?, port) {
            Ok(()) => Ok(false),
            Err(error) if error.raw_os_error() == Some(libc::EADDRINUSE) => Ok(true),
            Err(error) => Err(error),
        }
    }

    // Only the host may connect: a guest process reaching the port over loopback would get root.
    pub fn accept(&self) -> io::Result<File> {
        loop {
            let mut peer = address();
            let mut length = mem::size_of::<libc::sockaddr_vm>() as libc::socklen_t;
            // SAFETY: `peer` and `length` describe a buffer the size of a `sockaddr_vm`.
            let descriptor =
                unsafe { libc::accept(self.0.as_raw_fd(), (&raw mut peer).cast(), &mut length) };
            let connection = match owned(descriptor) {
                Ok(connection) => connection,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(error) => return Err(error),
            };
            let (family, context) = (peer.svm_family, peer.svm_cid);
            if family != libc::AF_VSOCK as libc::sa_family_t || context != libc::VMADDR_CID_HOST {
                eprintln!("Refused a connection from context {context}");
                continue;
            }
            return Ok(File::from(connection));
        }
    }
}

// The last listener serves when none kept its port, or when `holds` cannot tell, as every listener did before the
// check.
fn listen_holding_port<L>(
    attempts: u32,
    mut open: impl FnMut() -> io::Result<L>,
    mut holds: impl FnMut(&L) -> io::Result<bool>,
) -> io::Result<L> {
    let mut attempt = 1;
    loop {
        let listener = open()?;
        match holds(&listener) {
            Ok(true) => return Ok(listener),
            Ok(false) if attempt < attempts => {
                eprintln!(
                    "A connection came before the listener listened and took its port; listening again"
                );
                attempt += 1;
            }
            Ok(false) => {
                eprintln!(
                    "The listener lost its port {attempts} times in a row; serving on the last one"
                );
                return Ok(listener);
            }
            Err(error) => {
                eprintln!("Cannot check that the listener kept its port: {error}");
                return Ok(listener);
            }
        }
    }
}

fn new_socket() -> io::Result<OwnedFd> {
    // SAFETY: no memory requirements.
    owned(unsafe { libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM, 0) })
}

fn bind(socket: &OwnedFd, port: u32) -> io::Result<()> {
    let mut address = address();
    address.svm_port = port;
    address.svm_cid = libc::VMADDR_CID_ANY;
    // SAFETY: `address` is a valid `sockaddr_vm` of the length passed.
    let bound = unsafe {
        libc::bind(
            socket.as_raw_fd(),
            (&raw const address).cast(),
            mem::size_of::<libc::sockaddr_vm>() as libc::socklen_t,
        )
    };
    if bound != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

// Ends a connection from another thread: its reads return the end, and its writes fail.
pub fn hang_up(connection: &File) -> io::Result<impl Fn() + Send + 'static> {
    let socket = connection.try_clone()?;
    Ok(move || {
        // SAFETY: no memory requirements; the descriptor stays open while the closure lives.
        unsafe { libc::shutdown(socket.as_raw_fd(), libc::SHUT_RDWR) };
    })
}

// Owns a new descriptor and keeps it from programs the agent runs.
fn owned(descriptor: RawFd) -> io::Result<OwnedFd> {
    if descriptor < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `descriptor` is a new, open descriptor that nothing else owns.
    let owned = unsafe { OwnedFd::from_raw_fd(descriptor) };
    // SAFETY: no memory requirements.
    if unsafe { libc::fcntl(descriptor, libc::F_SETFD, libc::FD_CLOEXEC) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(owned)
}

fn address() -> libc::sockaddr_vm {
    // SAFETY: `sockaddr_vm` is plain data, and all zeros is a valid value.
    let mut address: libc::sockaddr_vm = unsafe { mem::zeroed() };
    address.svm_family = libc::AF_VSOCK as libc::sa_family_t;
    #[cfg(target_os = "macos")]
    {
        address.svm_len = mem::size_of::<libc::sockaddr_vm>() as u8;
    }
    address
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::rc::Rc;

    // A listener that notes its close in the log it shares with the opens.
    struct Fake {
        number: u32,
        log: Rc<RefCell<Vec<String>>>,
    }

    impl Drop for Fake {
        fn drop(&mut self) {
            self.log.borrow_mut().push(format!("close {}", self.number));
        }
    }

    // Opens listeners 1, 2, … and asks `holds` about each by its number.
    fn run(
        attempts: u32,
        holds: impl Fn(u32) -> io::Result<bool>,
    ) -> (io::Result<u32>, Vec<String>) {
        let log = Rc::new(RefCell::new(Vec::new()));
        let mut opened = 0;
        let served = listen_holding_port(
            attempts,
            || {
                opened += 1;
                log.borrow_mut().push(format!("open {opened}"));
                Ok(Fake {
                    number: opened,
                    log: Rc::clone(&log),
                })
            },
            |listener| holds(listener.number),
        );
        let before_the_end = log.borrow().clone();
        (served.map(|listener| listener.number), before_the_end)
    }

    #[test]
    fn a_listener_that_kept_its_port_serves() {
        let (served, log) = run(10, |_| Ok(true));
        assert_eq!(served.unwrap(), 1);
        assert_eq!(log, ["open 1"]);
    }

    #[test]
    fn a_listener_that_lost_its_port_closes_before_the_next_opens() {
        let (served, log) = run(10, |number| Ok(number == 3));
        assert_eq!(served.unwrap(), 3);
        assert_eq!(log, ["open 1", "close 1", "open 2", "close 2", "open 3"]);
    }

    #[test]
    fn the_last_listener_serves_when_every_one_lost_its_port() {
        let (served, log) = run(3, |_| Ok(false));
        assert_eq!(served.unwrap(), 3);
        assert_eq!(log, ["open 1", "close 1", "open 2", "close 2", "open 3"]);
    }

    #[test]
    fn a_listener_whose_port_cannot_be_checked_serves() {
        let (served, log) = run(10, |_| Err(io::Error::from_raw_os_error(libc::EACCES)));
        assert_eq!(served.unwrap(), 1);
        assert_eq!(log, ["open 1"]);
    }

    #[test]
    fn a_failed_open_is_the_error() {
        let mut opens = 0;
        let served = listen_holding_port(
            10,
            || -> io::Result<u32> {
                opens += 1;
                if opens == 1 {
                    Ok(1)
                } else {
                    Err(io::Error::from_raw_os_error(libc::ENODEV))
                }
            },
            |_| Ok(false),
        );
        assert_eq!(served.unwrap_err().raw_os_error(), Some(libc::ENODEV));
        assert_eq!(opens, 2);
    }
}
