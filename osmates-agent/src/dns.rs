// `dns/open` (ADR-0015, amended): while a connection carries it, the agent answers DNS on 127.79.83.53:53 over UDP
// and TCP, systemd-resolved prefers it for every name through a drop-in under /run, and each query goes to the Mac.
// Another connection may carry it after this one ends; until then resolved keeps the drop-in for a moment, and after
// it goes back to the servers its links have.

use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, SocketAddr, SocketAddrV4, TcpListener, TcpStream, UdpSocket};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::{Arc, LazyLock, Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::{Duration, Instant};

use osmates_agent::dns_wire::{
    self, ANSWER, DOMAINS, Inbox, LISTEN, MAX_QUERY, PORT, Pending, Refusal, SERVER_FAILURE, Taken,
    Transport, check_answer, check_query, failure,
};
use serde::Deserialize;

use crate::protocol::RpcError;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenParams {}

// Runtime drop-ins go here and leave with the boot (resolved.conf(5)).
const DROP_IN_FOLDER: &str = "/run/systemd/resolved.conf.d";
const DROP_IN: &str = "/run/systemd/resolved.conf.d/osmates-agent.conf";
const RESOLVED: &str = "systemd-resolved.service";
const ANSWER_WAIT_MS: u64 = 5000;
// A connection that ends for a restore or an update comes back well within it.
const GRACE: Duration = Duration::from_secs(5);
const TCP_CLIENTS: usize = 16;
const TCP_IDLE: Duration = Duration::from_secs(10);

#[derive(Clone)]
enum Client {
    Udp(SocketAddr),
    Tcp(Arc<Mutex<TcpStream>>),
}

struct Shared {
    claimed: bool,
    // The connection's end the queries go out on.
    carrier: Option<Arc<Mutex<File>>>,
    pending: Pending<Client>,
    tcp_clients: usize,
    // When the drop-in goes, once no connection carries the DNS.
    remove_at: Option<Instant>,
    sweeping: bool,
}

static SHARED: LazyLock<Mutex<Shared>> = LazyLock::new(|| {
    Mutex::new(Shared {
        claimed: false,
        carrier: None,
        pending: Pending::default(),
        tcp_clients: 0,
        remove_at: None,
        sweeping: false,
    })
});
static UDP: OnceLock<UdpSocket> = OnceLock::new();
// The drop-in as this agent wrote it, which a change of the domains alone rewrites.
static WRITTEN: Mutex<Option<String>> = Mutex::new(None);
static START: LazyLock<Instant> = LazyLock::new(Instant::now);

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn now() -> u64 {
    START.elapsed().as_millis() as u64
}

// At the agent's start: a drop-in an earlier agent left goes unless a connection comes for it.
pub fn init() {
    if Path::new(DROP_IN).exists() {
        lock(&SHARED).remove_at = Some(Instant::now() + GRACE);
    }
    start_sweeping();
}

// One connection's hold of the DNS, given back when it drops.
pub struct Claim;

impl Drop for Claim {
    fn drop(&mut self) {
        lock(&SHARED).claimed = false;
    }
}

// The listeners are made the first time and kept; refused while another connection carries the DNS, and in a guest
// whose names resolved does not resolve.
pub fn claim() -> Result<Claim, RpcError> {
    if !resolved_runs() {
        return Err(RpcError::new(
            RpcError::UNAVAILABLE,
            "the guest does not resolve names through systemd-resolved",
        ));
    }
    let mut shared = lock(&SHARED);
    if shared.claimed {
        return Err(RpcError::new(
            RpcError::BUSY,
            "another connection carries the guest's DNS",
        ));
    }
    if UDP.get().is_none() {
        let address = SocketAddrV4::new(Ipv4Addr::from(LISTEN), PORT);
        let listen = || -> io::Result<(UdpSocket, TcpListener)> {
            Ok((UdpSocket::bind(address)?, TcpListener::bind(address)?))
        };
        let (udp, tcp) = listen().map_err(|error| {
            RpcError::system(&format!("cannot listen for DNS on {address}"), &error)
        })?;
        let _ = UDP.set(udp);
        spawn("dns udp", serve_udp);
        spawn("dns tcp", move || serve_tcp(tcp));
    }
    shared.claimed = true;
    drop(shared);
    start_sweeping();
    Ok(Claim)
}

// After the open's answer: the host's answers and the Mac's search domains until the connection ends or breaks its
// protocol. The queries it leaves get SERVFAIL.
pub fn run(claim: Claim, mut file: File) {
    let Ok(writer) = file.try_clone() else {
        return;
    };
    let carrier = Arc::new(Mutex::new(writer));
    {
        let mut shared = lock(&SHARED);
        shared.carrier = Some(Arc::clone(&carrier));
        shared.pending = Pending::default();
        shared.remove_at = None;
    }
    let mut inbox = Inbox::default();
    let mut buffer = vec![0u8; 16 * 1024];
    let reason: String = 'reading: loop {
        let count = match file.read(&mut buffer) {
            Ok(0) => break "the host closed it".into(),
            Ok(count) => count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => break error.to_string(),
        };
        let frames = match inbox.push(&buffer[..count]) {
            Ok(frames) => frames,
            Err(reason) => break reason,
        };
        for frame in frames {
            match frame.kind {
                ANSWER => {
                    if let Err(reason) = answered(frame.tag, &frame.body) {
                        break 'reading reason;
                    }
                }
                DOMAINS => match dns_wire::domains(&frame.body) {
                    Ok(domains) => {
                        if let Err(error) = configure(&domains) {
                            eprintln!("Cannot write systemd-resolved's drop-in: {error}");
                        }
                    }
                    Err(reason) => break 'reading reason,
                },
                _ => break 'reading format!("a frame of kind {}", frame.kind),
            }
        }
    };
    eprintln!("The DNS connection ended: {reason}");
    let left = {
        let mut shared = lock(&SHARED);
        shared.carrier = None;
        shared.remove_at = Some(Instant::now() + GRACE);
        shared.pending.drain()
    };
    for (query, client) in left {
        reply(&client, &failure(&query, SERVER_FAILURE));
    }
    drop(claim);
}

fn answered(tag: u32, body: &[u8]) -> Result<(), String> {
    let taken = lock(&SHARED).pending.take(tag);
    match taken {
        Taken::Waiting(query, client) => match check_answer(&query, body) {
            Ok(()) => {
                reply(&client, body);
                Ok(())
            }
            Err(reason) => {
                reply(&client, &failure(&query, SERVER_FAILURE));
                Err(reason)
            }
        },
        Taken::Late => Ok(()),
        Taken::NeverSent => Err(format!("an answer under tag {tag}, which no query had")),
    }
}

// A program's message, sent on to the host under a tag of the connection's, or answered here.
fn handle(bytes: &[u8], transport: Transport, client: Client) {
    let query = match check_query(bytes, transport) {
        Ok(query) => query,
        Err(Refusal::Dropped) => return,
        Err(Refusal::Answer(answer)) => return reply(&client, &answer),
    };
    let sent = {
        let mut shared = lock(&SHARED);
        match shared.carrier.clone() {
            Some(carrier) => shared
                .pending
                .send(query.clone(), client.clone(), now())
                .map(|tag| (tag, carrier)),
            None => None,
        }
    };
    let Some((tag, carrier)) = sent else {
        return reply(&client, &failure(&query, SERVER_FAILURE));
    };
    if lock(&carrier)
        .write_all(&dns_wire::frame(transport.kind(), tag, bytes))
        .is_ok()
    {
        return;
    }
    let taken = {
        let mut shared = lock(&SHARED);
        let same = shared
            .carrier
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, &carrier));
        if same {
            shared.pending.take(tag)
        } else {
            Taken::Late
        }
    };
    if let Taken::Waiting(query, client) = taken {
        reply(&client, &failure(&query, SERVER_FAILURE));
    }
}

fn reply(client: &Client, bytes: &[u8]) {
    match client {
        Client::Udp(address) => {
            if let Some(socket) = UDP.get() {
                let _ = socket.send_to(bytes, address);
            }
        }
        Client::Tcp(stream) => {
            let mut framed = Vec::with_capacity(2 + bytes.len());
            framed.extend_from_slice(&(bytes.len() as u16).to_be_bytes());
            framed.extend_from_slice(bytes);
            let _ = lock(stream).write_all(&framed);
        }
    }
}

// A datagram past the largest query is cut to one byte more, which the check refuses.
fn serve_udp() {
    let Some(socket) = UDP.get() else {
        return;
    };
    let mut buffer = vec![0u8; MAX_QUERY + 1];
    loop {
        match socket.recv_from(&mut buffer) {
            Ok((count, from)) => handle(&buffer[..count], Transport::Udp, Client::Udp(from)),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
            Err(error) => {
                eprintln!("Cannot read a DNS query: {error}");
                thread::sleep(Duration::from_millis(100));
            }
        }
    }
}

fn serve_tcp(listener: TcpListener) {
    for stream in listener.incoming() {
        let Ok(stream) = stream else {
            continue;
        };
        {
            let mut shared = lock(&SHARED);
            if shared.tcp_clients >= TCP_CLIENTS {
                continue;
            }
            shared.tcp_clients += 1;
        }
        let started = thread::Builder::new()
            .name("dns tcp client".into())
            .spawn(move || {
                serve_tcp_client(stream);
                lock(&SHARED).tcp_clients -= 1;
            });
        if started.is_err() {
            lock(&SHARED).tcp_clients -= 1;
        }
    }
}

// Messages with their two-byte lengths (RFC 7766 8); one past the largest query, or 10 seconds without one, ends the
// connection.
fn serve_tcp_client(stream: TcpStream) {
    let _ = stream.set_read_timeout(Some(TCP_IDLE));
    let _ = stream.set_write_timeout(Some(TCP_IDLE));
    let Ok(mut reader) = stream.try_clone() else {
        return;
    };
    let client = Client::Tcp(Arc::new(Mutex::new(stream)));
    let mut length = [0u8; 2];
    loop {
        if reader.read_exact(&mut length).is_err() {
            return;
        }
        let size = usize::from(u16::from_be_bytes(length));
        if size == 0 || size > MAX_QUERY {
            return;
        }
        let mut message = vec![0u8; size];
        if reader.read_exact(&mut message).is_err() {
            return;
        }
        handle(&message, Transport::Tcp, client.clone());
    }
}

fn spawn(name: &str, body: impl FnOnce() + Send + 'static) {
    if let Err(error) = thread::Builder::new().name(name.into()).spawn(body) {
        eprintln!("Cannot start the {name} thread: {error}");
    }
}

fn start_sweeping() {
    {
        let mut shared = lock(&SHARED);
        if shared.sweeping {
            return;
        }
        shared.sweeping = true;
    }
    spawn("dns sweep", sweep);
}

// Queries the host left unanswered for 5 seconds get SERVFAIL, and the drop-in goes once its moment is over.
fn sweep() {
    loop {
        thread::sleep(Duration::from_millis(250));
        let late = lock(&SHARED).pending.expired(now(), ANSWER_WAIT_MS);
        for (query, client) in late {
            reply(&client, &failure(&query, SERVER_FAILURE));
        }
        let due = {
            let shared = lock(&SHARED);
            !shared.claimed && shared.remove_at.is_some_and(|at| Instant::now() >= at)
        };
        if due {
            unconfigure();
        }
    }
}

fn configure(domains: &[String]) -> io::Result<()> {
    let text = dns_wire::drop_in(domains);
    let mut written = lock(&WRITTEN);
    if written.as_deref() == Some(text.as_str()) {
        return Ok(());
    }
    fs::create_dir_all(DROP_IN_FOLDER)?;
    let fresh = format!("{DROP_IN}.new");
    fs::write(&fresh, &text)?;
    fs::rename(&fresh, DROP_IN)?;
    *written = Some(text);
    reload();
    Ok(())
}

// Under the drop-in's lock, so that a connection that came meanwhile keeps the one it wrote.
fn unconfigure() {
    let mut written = lock(&WRITTEN);
    {
        let mut shared = lock(&SHARED);
        if shared.claimed {
            return;
        }
        shared.remove_at = None;
    }
    if fs::remove_file(DROP_IN).is_ok() {
        reload();
    }
    *written = None;
}

// The unit's state: its runtime folder may outlive a stop.
fn resolved_runs() -> bool {
    systemctl(&["is-active", "--quiet", RESOLVED]).is_ok_and(|status| status.success())
}

fn systemctl(arguments: &[&str]) -> io::Result<std::process::ExitStatus> {
    Command::new("systemctl")
        .args(arguments)
        .env_clear()
        .env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin")
        .env("LC_ALL", "C")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
}

// resolved reads its configuration again on a reload from version 256, and on a restart before it; systemd queues
// the job, so the agent does not wait for it.
fn reload() {
    match systemctl(&["--no-block", "try-reload-or-restart", RESOLVED]) {
        Ok(status) if status.success() => {}
        Ok(status) => eprintln!("systemctl did not reload systemd-resolved: {status}"),
        Err(error) => eprintln!("Cannot run systemctl to reload systemd-resolved: {error}"),
    }
}
