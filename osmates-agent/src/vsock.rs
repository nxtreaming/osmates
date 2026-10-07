use std::fs::File;
use std::io;
use std::mem;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

pub struct Listener(OwnedFd);

impl Listener {
    pub fn bind(port: u32) -> io::Result<Listener> {
        // SAFETY: no memory requirements; the descriptor is owned from here on.
        let descriptor =
            unsafe { libc::socket(libc::AF_VSOCK, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) };
        if descriptor < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `descriptor` is a new, open descriptor that nothing else owns.
        let socket = unsafe { OwnedFd::from_raw_fd(descriptor) };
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
            let descriptor = unsafe {
                libc::accept4(
                    self.0.as_raw_fd(),
                    (&raw mut peer).cast(),
                    &mut length,
                    libc::SOCK_CLOEXEC,
                )
            };
            if descriptor < 0 {
                let error = io::Error::last_os_error();
                if error.kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                return Err(error);
            }
            // SAFETY: `descriptor` is a new, open descriptor that nothing else owns.
            let connection = unsafe { OwnedFd::from_raw_fd(descriptor) };
            if peer.svm_family != libc::AF_VSOCK as libc::sa_family_t
                || peer.svm_cid != libc::VMADDR_CID_HOST
            {
                eprintln!("Refused a connection from context {}", peer.svm_cid);
                continue;
            }
            return Ok(File::from(connection));
        }
    }
}

fn address() -> libc::sockaddr_vm {
    // SAFETY: `sockaddr_vm` is plain data, and all zeros is a valid value.
    let mut address: libc::sockaddr_vm = unsafe { mem::zeroed() };
    address.svm_family = libc::AF_VSOCK as libc::sa_family_t;
    address
}
