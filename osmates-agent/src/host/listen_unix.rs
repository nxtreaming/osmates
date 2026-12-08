// The local end on Linux and macOS: a Unix socket in a folder of root's (ADR-0131 point 3). Linux's has mode 0600, so
// the kernel lets only root connect; macOS's has mode 0666 and the agent admits root and the admin group at accept.

use std::io::{self, Write};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::thread;
use std::time::Duration;

use super::{HOST, Host, MAX_REQUEST, REFUSED, Reply, USAGE};
use crate::local_folder::{self, Folder};
use crate::protocol;

#[cfg(target_os = "linux")]
pub const FOLDER: &str = "/run/osmates-agent";
#[cfg(target_os = "macos")]
pub const FOLDER: &str = crate::helper::macos::FOLDER;
pub const SOCKET: &str = "host";
#[cfg(target_os = "linux")]
const MODE: libc::mode_t = 0o600;
#[cfg(target_os = "macos")]
const MODE: libc::mode_t = 0o666;

const FIRST_FRAME: Duration = Duration::from_secs(5);
// A caller that reads nothing of a reply larger than the socket's buffers holds no thread past this.
const REPLY_WRITE: Duration = Duration::from_secs(10);
const RETRY: Duration = Duration::from_secs(10);

#[cfg(any(target_os = "linux", test))]
pub const LINUX_REFUSAL: &str = "Only root can ask OSMates about this machine. Run it with sudo.";
#[cfg(any(target_os = "macos", test))]
pub const MACOS_REFUSAL: &str = "Only root and administrators can ask OSMates about this machine.";

// The kernel's credentials of a peer: its effective uid and its process.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Peer {
    pub uid: u32,
    pub pid: u32,
}

#[cfg(target_os = "linux")]
pub fn peer(stream: &UnixStream) -> io::Result<Peer> {
    // SAFETY: zeroed is a valid ucred.
    let mut credentials: libc::ucred = unsafe { std::mem::zeroed() };
    let mut length = size_of::<libc::ucred>() as libc::socklen_t;
    // SAFETY: `credentials` holds `length` bytes.
    if unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_SOCKET,
            libc::SO_PEERCRED,
            (&raw mut credentials).cast(),
            &mut length,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(Peer {
        uid: credentials.uid,
        pid: credentials.pid as u32,
    })
}

#[cfg(target_os = "macos")]
pub fn peer(stream: &UnixStream) -> io::Result<Peer> {
    let uid = crate::helper::macos::peer_uid(stream)?;
    let mut pid: libc::pid_t = 0;
    let mut length = size_of::<libc::pid_t>() as libc::socklen_t;
    // SAFETY: `pid` holds `length` bytes.
    if unsafe {
        libc::getsockopt(
            stream.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            (&raw mut pid).cast(),
            &mut length,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok(Peer {
        uid,
        pid: pid as u32,
    })
}

// Linux: root only, which the socket's mode already holds to.
#[cfg(any(target_os = "linux", test))]
pub fn admits_linux(uid: u32) -> bool {
    uid == 0
}

// macOS: root, or a member of admin, as Directory Services answers for the uid.
#[cfg(any(target_os = "macos", test))]
pub fn admits_macos(uid: u32, is_admin: impl Fn(u32) -> bool) -> bool {
    uid == 0 || is_admin(uid)
}

#[cfg(target_os = "macos")]
mod membership {
    // membership.h; uuid_t is 16 bytes.
    unsafe extern "C" {
        fn mbr_uid_to_uuid(uid: libc::uid_t, uu: *mut u8) -> libc::c_int;
        fn mbr_gid_to_uuid(gid: libc::gid_t, uu: *mut u8) -> libc::c_int;
        fn mbr_check_membership(
            user: *const u8,
            group: *const u8,
            ismember: *mut libc::c_int,
        ) -> libc::c_int;
    }

    // The admin group's gid on every macOS.
    const ADMIN: libc::gid_t = 80;

    pub fn is_admin(uid: u32) -> bool {
        let (mut user, mut group) = ([0u8; 16], [0u8; 16]);
        let mut member: libc::c_int = 0;
        // SAFETY: each buffer holds a uuid_t, and `member` an int.
        unsafe {
            mbr_uid_to_uuid(uid, user.as_mut_ptr()) == 0
                && mbr_gid_to_uuid(ADMIN, group.as_mut_ptr()) == 0
                && mbr_check_membership(user.as_ptr(), group.as_ptr(), &mut member) == 0
                && member != 0
        }
    }
}

// Whether the peer may ask, and the words for one that may not.
pub fn admission(uid: u32) -> Result<bool, &'static str> {
    #[cfg(target_os = "linux")]
    return if admits_linux(uid) {
        Ok(true)
    } else {
        Err(LINUX_REFUSAL)
    };
    #[cfg(target_os = "macos")]
    return if admits_macos(uid, membership::is_admin) {
        Ok(true)
    } else {
        Err(MACOS_REFUSAL)
    };
}

// The program a pid runs, by its file's name.
fn image(pid: u32) -> String {
    #[cfg(target_os = "linux")]
    {
        if let Ok(path) = std::fs::read_link(format!("/proc/{pid}/exe"))
            && let Some(name) = path.file_name()
        {
            return name.to_string_lossy().into_owned();
        }
        std::fs::read_to_string(format!("/proc/{pid}/comm"))
            .map(|name| name.trim_end().to_string())
            .unwrap_or_default()
    }
    #[cfg(target_os = "macos")]
    {
        let mut buffer = vec![0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
        // SAFETY: `buffer` holds the size passed.
        let length = unsafe {
            libc::proc_pidpath(pid as i32, buffer.as_mut_ptr().cast(), buffer.len() as u32)
        };
        if length <= 0 {
            return String::new();
        }
        buffer.truncate(length as usize);
        let path = String::from_utf8_lossy(&buffer).into_owned();
        path.rsplit('/').next().unwrap_or_default().to_string()
    }
}

fn account(uid: u32) -> String {
    crate::users::Account::with_uid(uid)
        .ok()
        .flatten()
        .map_or_else(|| format!("uid {uid}"), |account| account.name)
}

pub fn write_reply(stream: &mut impl Write, reply: &Reply) -> io::Result<()> {
    let json = serde_json::to_vec(reply).expect("a reply always serialises");
    protocol::write_message(stream, &json, b"")
}

// The caller wrote its one frame; anything it sends after, or its end, means it no longer waits.
fn has_gone(stream: &UnixStream) -> bool {
    let mut poll = libc::pollfd {
        fd: stream.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: one pollfd, no wait.
    let ready = unsafe { libc::poll(&mut poll, 1, 0) };
    ready > 0 && poll.revents & (libc::POLLIN | libc::POLLHUP | libc::POLLERR) != 0
}

// One caller: admitted by its uid, one frame within its limits, then the answer.
pub fn serve(
    host: &Host,
    mut stream: UnixStream,
    peer: Peer,
    admitted: Result<bool, &'static str>,
) {
    let administrator = match admitted {
        Ok(administrator) => administrator,
        Err(words) => {
            let _ = write_reply(&mut stream, &Reply::new(REFUSED, words));
            return;
        }
    };
    if stream.set_read_timeout(Some(FIRST_FRAME)).is_err()
        || stream.set_write_timeout(Some(REPLY_WRITE)).is_err()
    {
        return;
    }
    let message = match protocol::read_message_within(&mut stream, MAX_REQUEST, 0) {
        Ok(Some(message)) => message,
        Ok(None) | Err(_) => return,
    };
    let action = match super::parse_request(&message.json) {
        Ok(action) => action,
        Err(reason) => {
            let _ = write_reply(
                &mut stream,
                &Reply::new(
                    USAGE,
                    format!("The agent did not take the request: {reason}."),
                ),
            );
            return;
        }
    };
    let caller = super::Caller::new(
        &account(peer.uid),
        &peer.uid.to_string(),
        peer.pid,
        &image(peer.pid),
        administrator,
    );
    let Ok(mut writer) = stream.try_clone() else {
        return;
    };
    let deliver = Box::new(move |reply: &Reply| write_reply(&mut writer, reply).is_ok());
    if let Some(reply) = host.ask(action, caller, deliver, || has_gone(&stream)) {
        let _ = write_reply(&mut stream, &reply);
    }
}

// The folder of the agent's sockets, made once before any binds in it: in macOS the session helpers' socket shares it.
// One that cannot be made now is tried again.
pub fn folder() -> Folder {
    loop {
        match local_folder::prepare(Path::new(FOLDER), 0) {
            Ok(folder) => return folder,
            Err(error) => {
                eprintln!("Cannot make {FOLDER}: {error}");
                thread::sleep(RETRY);
            }
        }
    }
}

// Serves callers in this thread.
pub fn listen(folder: &Folder) {
    let listener = match folder.bind(SOCKET, MODE) {
        Ok(listener) => listener,
        Err(error) => {
            return eprintln!("Cannot listen for osmates-agent host in {FOLDER}: {error}");
        }
    };
    for stream in listener.incoming() {
        match stream {
            Ok(stream) => {
                thread::spawn(move || {
                    if let Ok(peer) = peer(&stream) {
                        serve(&HOST, stream, peer, admission(peer.uid));
                    }
                });
            }
            Err(error) => eprintln!("Cannot accept an osmates-agent host caller: {error}"),
        }
    }
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::super::{Action, OK, REFUSED, SystemClock, UNAVAILABLE, command};
    use super::*;
    use crate::local_folder::tests::{folder, me};

    fn agent() -> &'static Host {
        Box::leak(Box::new(Host::new(Box::new(SystemClock))))
    }

    #[test]
    fn linux_admits_root_only() {
        assert!(admits_linux(0));
        assert!(!admits_linux(1000));
        assert!(LINUX_REFUSAL.ends_with("Run it with sudo."));
    }

    #[test]
    fn macos_admits_root_and_admin_only() {
        let admins = [501u32];
        assert!(admits_macos(0, |_| false));
        assert!(admits_macos(501, |uid| admins.contains(&uid)));
        assert!(!admits_macos(502, |uid| admins.contains(&uid)));
    }

    #[test]
    fn host_frame_with_data_is_refused() {
        let host = agent();
        let (mut client, server) = UnixStream::pair().unwrap();
        let serving = thread::spawn(move || serve(host, server, Peer { uid: 0, pid: 1 }, Ok(true)));
        protocol::write_message(&mut client, br#"{"action":"status"}"#, b"x").unwrap();
        serving.join().unwrap();
        // Linux resets a socket closed with bytes it did not read; macOS ends it.
        let answer = protocol::read_message(&mut client);
        let reset = matches!(&answer, Err(error) if error.kind() == io::ErrorKind::ConnectionReset);
        assert!(
            matches!(answer, Ok(None)) || (cfg!(target_os = "linux") && reset),
            "closed without an answer: {answer:?}"
        );
        assert!(
            host.next(1, Duration::ZERO).is_none(),
            "nothing reached the queue"
        );
    }

    #[test]
    fn a_refused_peer_gets_the_words_and_nothing_reaches_the_host() {
        let host = agent();
        let (mut client, server) = UnixStream::pair().unwrap();
        let serving = thread::spawn(move || {
            serve(host, server, Peer { uid: 501, pid: 1 }, Err(MACOS_REFUSAL))
        });
        serving.join().unwrap();
        let message = protocol::read_message(&mut client).unwrap().unwrap();
        let reply: Reply = serde_json::from_slice(&message.json).unwrap();
        assert_eq!(reply, Reply::new(REFUSED, MACOS_REFUSAL));
        assert!(host.next(1, Duration::ZERO).is_none());
    }

    #[test]
    fn a_caller_gets_the_hosts_answer() {
        let host = agent();
        let (mut client, server) = UnixStream::pair().unwrap();
        thread::spawn(move || serve(host, server, Peer { uid: 0, pid: 1 }, Ok(true)));
        let answering = thread::spawn(move || {
            let call = host.next(1, Duration::from_secs(5)).unwrap();
            assert_eq!(call.action, Action::List);
            let answer = serde_json::from_value(
                serde_json::json!({ "status": "done", "message": "No snapshots." }),
            )
            .unwrap();
            host.answer(1, &call.id, answer).unwrap()
        });
        let reply = command::exchange(&mut client, &Action::List);
        assert_eq!(reply, Reply::new(OK, "No snapshots."));
        assert!(answering.join().unwrap(), "delivered");
    }

    #[test]
    fn command_exits_69_when_the_agent_closes_unanswered() {
        let folder = folder("command");
        let prepared = local_folder::prepare(&folder, me()).unwrap();
        let listener = prepared.bind(SOCKET, 0o600).unwrap();
        let closing = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            let _ = protocol::read_message(&mut stream);
        });
        let reply = command::ask_at(&folder.join(SOCKET), |uid| uid == me(), &Action::Status);
        closing.join().unwrap();
        assert_eq!(reply, Reply::new(UNAVAILABLE, command::WENT_AWAY));
        let missing = command::ask_at(&folder.join("missing"), |_| true, &Action::Status);
        assert_eq!(missing, Reply::new(UNAVAILABLE, command::NOT_RUNNING));
        fs::remove_dir_all(&folder).unwrap();
    }

    #[test]
    fn command_refuses_a_server_that_is_not_root_or_system() {
        assert!(command::is_agents_uid(0) && !command::is_agents_uid(501));
        assert!(command::is_agents_owner("S-1-5-18") && command::is_agents_owner("S-1-5-32-544"));
        assert!(!command::is_agents_owner("S-1-5-21-1-2-3-1001"));
        let folder = folder("not-root");
        let prepared = local_folder::prepare(&folder, me()).unwrap();
        let listener = prepared.bind(SOCKET, 0o666).unwrap();
        let reading = thread::spawn(move || {
            let (mut stream, _) = listener.accept().unwrap();
            protocol::read_message(&mut stream).unwrap()
        });
        let reply = command::ask_at(
            &folder.join(SOCKET),
            command::is_agents_uid,
            &Action::Status,
        );
        assert_eq!(reply.code, UNAVAILABLE);
        assert!(
            reply
                .message
                .ends_with("is not the guest agent's; nothing was sent.")
        );
        assert!(reading.join().unwrap().is_none(), "nothing was sent");
        fs::remove_dir_all(&folder).unwrap();
    }
}
