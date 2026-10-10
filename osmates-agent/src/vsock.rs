use std::fs::File;
use std::io;
use std::mem;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};

pub struct Listener(OwnedFd);

impl Listener {
    pub fn bind(port: u32) -> io::Result<Listener> {
        // SAFETY: no memory requirements.
        let socket = owned(unsafe { libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM, 0) })?;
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
        // SAFETY: no memory requirements.
        if bound != 0 || unsafe { libc::listen(socket.as_raw_fd(), 16) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Listener(socket))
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
