// A request never waits for the guest's side: a send takes what fits and a read answers what is held (ADR-0084).
use std::io::{self, Read, Write};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, Shutdown, SocketAddr, TcpStream, UdpSocket};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::network::{self, Outcome};
use crate::protocol::RpcError;
use crate::stream::{Held, Queue};

const MAX_TUNNELS: usize = 64;
const MAX_HELD: usize = 1 << 20;
const MAX_QUEUED: usize = 1 << 20;
const MAX_CHUNK: usize = 512 * 1024;
const MAX_WAIT: Duration = Duration::from_secs(10);
// A read that asks for room answers once the send queue takes this much.
const ROOM_MARK: usize = 256 * 1024;
// Bounds how long a connection rides out a silent agent, and clears tunnels a memory restore brought back.
pub const IDLE: Duration = Duration::from_secs(2 * 60);
// The largest UDP payload to 127.0.0.1 (IPv4's Total Length, RFC 791, less the IPv4 and UDP headers); larger ones are
// dropped.
pub const MAX_DATAGRAM: usize = 65_507;
const FRAME_HEADER: usize = 2;
const MAX_FRAME: usize = FRAME_HEADER + MAX_DATAGRAM;
const UDP_BUFFER: i32 = 256 * 1024;
const CHUNK: usize = 64 * 1024;

pub static TUNNELS: Table = Table::new();

#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Transport {
    Tcp,
    Udp,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OpenParams {
    pub id: String,
    #[serde(default)]
    pub again: bool,
    pub transport: Transport,
    pub address: String,
    pub port: u16,
    pub timeout_ms: u64,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Opened {
    pub tunnel: String,
    pub address: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SendParams {
    pub tunnel: String,
    pub offset: u64,
    #[serde(default)]
    pub close: bool,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Taken {
    pub taken: u64,
    // The send queue's room after this send, which bounds the host's next one.
    pub room: usize,
}

impl Taken {
    fn of(queue: &Queue) -> Taken {
        Taken {
            taken: queue.taken(),
            room: queue.room(),
        }
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReadParams {
    pub tunnel: String,
    pub offset: u64,
    pub max: usize,
    #[serde(default)]
    pub wait_ms: u64,
    #[serde(default)]
    pub room: bool,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct ReadAnswer {
    pub offset: u64,
    pub taken: u64,
    pub room: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub end: Option<End>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    // Datagrams the guest's side sent that did not fit, in all.
    #[serde(skip_serializing_if = "is_zero")]
    pub dropped: u64,
}

fn is_zero(count: &u64) -> bool {
    *count == 0
}

#[derive(Debug, Clone, Copy, Serialize, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum End {
    Eof,
    Reset,
    Refused,
    Failed,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CloseParams {
    pub tunnel: String,
    #[serde(default)]
    pub reset: bool,
}

// The tunnels the agent holds, and the ids of those it is opening. They outlive the connection that opened them.
pub struct Table {
    slots: Mutex<Slots>,
    settled: Condvar,
}

struct Slots {
    tunnels: Vec<Arc<Tunnel>>,
    opening: Vec<String>,
}

struct Tunnel {
    id: String,
    transport: Transport,
    address: IpAddr,
    socket: Socket,
    waker: sys::Waker,
    state: Mutex<State>,
    changed: Condvar,
}

enum Socket {
    Tcp(TcpStream),
    Udp(UdpSocket),
}

struct State {
    // What the guest's side sent, as frames on a UDP tunnel.
    held: Held,
    // What the host sent, as frames on a UDP tunnel.
    queue: Queue,
    // Why `held` ended, with the system's words for a failure.
    end: Option<(End, Option<String>)>,
    write_shut: bool,
    closed: bool,
    touched: Instant,
    dropped: u64,
}

// A slot in the table while a tunnel opens, which it frees unless the tunnel takes it.
struct Reservation<'a> {
    table: &'a Table,
    id: String,
    kept: bool,
}

enum Target {
    Localhost,
    Address(IpAddr),
}

impl Table {
    pub const fn new() -> Table {
        Table {
            slots: Mutex::new(Slots {
                tunnels: Vec::new(),
                opening: Vec::new(),
            }),
            settled: Condvar::new(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Slots> {
        self.slots
            .lock()
            .expect("the tunnel table lock is never poisoned")
    }

    // The connect happens without the table's lock, so that a slow one holds up no one.
    pub fn open(&'static self, params: OpenParams) -> Result<Opened, RpcError> {
        if !is_tunnel_id(&params.id) {
            return Err(RpcError::invalid_params(
                "id must be 16 lowercase hexadecimal digits",
            ));
        }
        // An open the host sends again never opens a second tunnel.
        if params.again {
            return self.opened(&params.id);
        }
        if params.port == 0 {
            return Err(RpcError::invalid_params("port must be from 1 to 65535"));
        }
        if !network::TIMEOUTS_MS.contains(&params.timeout_ms) {
            return Err(RpcError::invalid_params(
                "timeoutMs must be from 100 to 10000",
            ));
        }
        let target = target(&params.address)?;
        let reservation = self.reserve(&params.id)?;
        let timeout = Duration::from_millis(params.timeout_ms);
        let (socket, address) = match params.transport {
            Transport::Tcp => connect_tcp(&target, params.port, timeout)?,
            Transport::Udp => connect_udp(&target, params.port)?,
        };
        let tunnel = Tunnel::new(params.id.clone(), params.transport, address, socket)
            .map_err(|error| RpcError::system("cannot set the tunnel up", &error))?;
        let mut slots = self.lock();
        slots.tunnels.push(Arc::clone(&tunnel));
        reservation.taken(&mut slots);
        drop(slots);
        thread::spawn(move || tunnel.pump(self));
        Ok(Opened {
            tunnel: params.id,
            address: address.to_string(),
        })
    }

    // What the first open of `id` answered, once it has ended; an id the agent does not hold is no tunnel.
    fn opened(&self, id: &str) -> Result<Opened, RpcError> {
        let slots = self.lock();
        let slots = self
            .settled
            .wait_while(slots, |slots| slots.opening.iter().any(|other| other == id))
            .expect("the tunnel table lock is never poisoned");
        let tunnel = slots
            .tunnels
            .iter()
            .find(|tunnel| tunnel.id == id)
            .ok_or_else(|| no_such_tunnel(id))?;
        tunnel.touch();
        Ok(Opened {
            tunnel: tunnel.id.clone(),
            address: tunnel.address.to_string(),
        })
    }

    fn reserve(&self, id: &str) -> Result<Reservation<'_>, RpcError> {
        let mut slots = self.lock();
        if slots.tunnels.iter().any(|tunnel| tunnel.id == id)
            || slots.opening.iter().any(|other| other == id)
        {
            return Err(RpcError::invalid_params(format!(
                "tunnel id {id} is in use"
            )));
        }
        if slots.tunnels.len() + slots.opening.len() >= MAX_TUNNELS {
            return Err(RpcError::new(
                RpcError::BUSY,
                format!("{MAX_TUNNELS} tunnels are already open or opening"),
            ));
        }
        slots.opening.push(id.to_string());
        Ok(Reservation {
            table: self,
            id: id.to_string(),
            kept: false,
        })
    }

    pub fn send(&self, params: SendParams, data: &[u8]) -> Result<Taken, RpcError> {
        if data.len() > MAX_CHUNK {
            return Err(RpcError::invalid_params(format!(
                "data must be at most {MAX_CHUNK} bytes"
            )));
        }
        if params.offset.checked_add(data.len() as u64).is_none() {
            return Err(RpcError::invalid_params(
                "offset and data go past the largest offset",
            ));
        }
        self.find(&params.tunnel)?
            .send(data, params.offset, params.close)
    }

    pub fn read(&self, params: ReadParams) -> Result<(ReadAnswer, Vec<u8>), RpcError> {
        if params.max == 0 || params.max > MAX_CHUNK {
            return Err(RpcError::invalid_params(format!(
                "max must be between 1 and {MAX_CHUNK}"
            )));
        }
        let wait = Duration::from_millis(params.wait_ms);
        if wait > MAX_WAIT {
            return Err(RpcError::invalid_params(format!(
                "waitMs must be at most {}",
                MAX_WAIT.as_millis()
            )));
        }
        self.find(&params.tunnel)?
            .read(params.offset, params.max, wait, params.room)
    }

    // A tunnel the agent no longer holds is closed already.
    pub fn close(&self, params: CloseParams) -> Result<(), RpcError> {
        if !is_tunnel_id(&params.tunnel) {
            return Err(RpcError::invalid_params(
                "tunnel must be 16 lowercase hexadecimal digits",
            ));
        }
        let mut slots = self.lock();
        let Some(index) = slots
            .tunnels
            .iter()
            .position(|tunnel| tunnel.id == params.tunnel)
        else {
            return Ok(());
        };
        slots.tunnels.remove(index).close(params.reset);
        Ok(())
    }

    fn find(&self, id: &str) -> Result<Arc<Tunnel>, RpcError> {
        let slots = self.lock();
        let tunnel = slots
            .tunnels
            .iter()
            .find(|tunnel| tunnel.id == id)
            .ok_or_else(|| no_such_tunnel(id))?;
        tunnel.touch();
        Ok(Arc::clone(tunnel))
    }

    // Closes, with a reset, the tunnels nothing asked about for IDLE before `now`.
    fn expire_idle(&self, now: Instant) {
        let mut slots = self.lock();
        let (idle, kept) = std::mem::take(&mut slots.tunnels)
            .into_iter()
            .partition(|tunnel: &Arc<Tunnel>| tunnel.idle_at(now));
        slots.tunnels = kept;
        drop(slots);
        for tunnel in idle {
            tunnel.close(true);
        }
    }

    #[cfg(all(test, unix))]
    fn count(&self) -> usize {
        self.lock().tunnels.len()
    }
}

impl Reservation<'_> {
    fn taken(mut self, slots: &mut Slots) {
        slots.opening.retain(|other| *other != self.id);
        self.table.settled.notify_all();
        self.kept = true;
    }
}

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        if !self.kept {
            self.table.lock().opening.retain(|other| *other != self.id);
            self.table.settled.notify_all();
        }
    }
}

impl Tunnel {
    fn new(
        id: String,
        transport: Transport,
        address: IpAddr,
        socket: Socket,
    ) -> io::Result<Arc<Tunnel>> {
        match &socket {
            Socket::Tcp(stream) => {
                stream.set_nodelay(true)?;
                stream.set_nonblocking(true)?;
            }
            Socket::Udp(socket) => {
                sys::set_buffers(sys::raw_udp(socket), UDP_BUFFER)?;
                socket.set_nonblocking(true)?;
            }
        }
        Ok(Arc::new(Tunnel {
            id,
            transport,
            address,
            socket,
            waker: sys::Waker::new()?,
            state: Mutex::new(State {
                held: Held::default(),
                queue: Queue::new(MAX_QUEUED),
                end: None,
                write_shut: false,
                closed: false,
                touched: Instant::now(),
                dropped: 0,
            }),
            changed: Condvar::new(),
        }))
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .expect("the tunnel lock is never poisoned")
    }

    fn touch(&self) {
        self.lock().touched = Instant::now();
    }

    fn idle_at(&self, now: Instant) -> bool {
        now.saturating_duration_since(self.lock().touched) >= IDLE
    }

    fn raw(&self) -> sys::Raw {
        match &self.socket {
            Socket::Tcp(stream) => sys::raw_tcp(stream),
            Socket::Udp(socket) => sys::raw_udp(socket),
        }
    }

    fn send(&self, data: &[u8], offset: u64, close: bool) -> Result<Taken, RpcError> {
        let mut state = self.lock();
        if state.closed {
            return Err(no_such_tunnel(&self.id));
        }
        let end = offset + data.len() as u64;
        let frames = match self.transport {
            Transport::Tcp => None,
            Transport::Udp => Some(frame_ends(data)?),
        };
        let fresh = state.queue.fresh(data, offset)?;
        if state.queue.broken {
            return Err(sending_closed());
        }
        if fresh.is_empty() {
            if close && !state.queue.closing {
                state.queue.closing = true;
                self.waker.wake();
            }
            return Ok(Taken::of(&state.queue));
        }
        if state.queue.closing {
            return Err(sending_closed());
        }
        let accepted = match frames {
            None => state.queue.accept(fresh),
            Some(ends) => {
                let skipped = data.len() - fresh.len();
                if skipped != 0 && !ends.contains(&skipped) {
                    return Err(RpcError::invalid_params(
                        "offset falls inside a datagram the tunnel took",
                    ));
                }
                // Whole datagrams only, as many as fit.
                let room = state.queue.room();
                let fitting = ends
                    .iter()
                    .filter(|end| **end > skipped)
                    .map(|end| end - skipped)
                    .take_while(|length| *length <= room)
                    .last()
                    .unwrap_or(0);
                state.queue.accept(&fresh[..fitting])
            }
        };
        if close && state.queue.taken() == end {
            state.queue.closing = true;
        }
        if accepted > 0 || state.queue.closing {
            self.waker.wake();
        }
        Ok(Taken::of(&state.queue))
    }

    fn read(
        &self,
        offset: u64,
        max: usize,
        wait: Duration,
        room: bool,
    ) -> Result<(ReadAnswer, Vec<u8>), RpcError> {
        if self.transport == Transport::Udp && max < MAX_FRAME {
            return Err(RpcError::invalid_params(format!(
                "max must hold a whole datagram: at least {MAX_FRAME}"
            )));
        }
        let deadline = Instant::now() + wait;
        let mut state = self.lock();
        loop {
            if state.closed {
                return Err(no_such_tunnel(&self.id));
            }
            if state.held.seek(offset)? {
                self.waker.wake();
            }
            let now = Instant::now();
            let roomy = room && state.queue.room() >= ROOM_MARK;
            if state.held.has_news() || roomy || now >= deadline {
                break;
            }
            state = self
                .changed
                .wait_timeout(state, deadline - now)
                .expect("the tunnel lock is never poisoned")
                .0;
        }
        let count = match self.transport {
            Transport::Tcp => max,
            Transport::Udp => whole_frames(state.held.front(), max),
        };
        let (data, ended) = state.held.peek(count);
        let (end, error) = match (&state.end, ended) {
            (Some((end, error)), true) => (Some(*end), error.clone()),
            _ => (None, None),
        };
        let answer = ReadAnswer {
            offset,
            taken: state.queue.taken(),
            room: state.queue.room(),
            end,
            error,
            dropped: state.dropped,
        };
        Ok((answer, data))
    }

    // A reset closes with SO_LINGER 0, which sends RST once the pump lets go of the socket.
    fn close(&self, reset: bool) {
        let mut state = self.lock();
        if state.closed {
            return;
        }
        state.closed = true;
        if reset && let Socket::Tcp(stream) = &self.socket {
            let _ = sys::linger_zero(sys::raw_tcp(stream));
        }
        self.changed.notify_all();
        self.waker.wake();
    }

    fn finish(&self, state: &mut State, end: End, error: Option<String>) {
        if state.end.is_none() {
            state.end = Some((end, error));
        }
        state.held.ended = true;
        if end != End::Eof {
            state.queue.broken = true;
            state.queue.clear();
        }
        self.changed.notify_all();
    }

    fn pump(self: Arc<Self>, table: &'static Table) {
        let mut buffer = vec![0u8; CHUNK.max(MAX_DATAGRAM + 1)];
        loop {
            let (read, write, idle) = {
                let state = self.lock();
                if state.closed {
                    break;
                }
                let read = !state.held.ended
                    && (self.transport == Transport::Udp || state.held.len() < MAX_HELD);
                let write = !state.queue.broken
                    && (!state.queue.is_empty() || (state.queue.closing && !state.write_shut));
                (read, write, IDLE.saturating_sub(state.touched.elapsed()))
            };
            if idle.is_zero() {
                table.expire_idle(Instant::now());
                continue;
            }
            let ready = match sys::poll(self.raw(), read, write, &self.waker, idle) {
                Ok(ready) => ready,
                Err(error) => {
                    let mut state = self.lock();
                    self.finish(&mut state, End::Failed, Some(error.to_string()));
                    continue;
                }
            };
            if ready.woken {
                self.waker.drain();
            }
            if ready.writable {
                self.write_out();
            }
            if ready.readable {
                self.read_in(&mut buffer);
            }
        }
    }

    fn write_out(&self) {
        loop {
            let chunk = {
                let mut state = self.lock();
                if state.closed || state.queue.broken {
                    return;
                }
                if state.queue.is_empty() {
                    if state.queue.closing && !state.write_shut {
                        state.write_shut = true;
                        if let Socket::Tcp(stream) = &self.socket {
                            let _ = stream.shutdown(Shutdown::Write);
                        }
                    }
                    return;
                }
                let front = state.queue.front();
                match self.transport {
                    Transport::Tcp => front[..front.len().min(CHUNK)].to_vec(),
                    Transport::Udp => {
                        let length = usize::from(u16::from_be_bytes([front[0], front[1]]));
                        front[FRAME_HEADER..FRAME_HEADER + length].to_vec()
                    }
                }
            };
            let written = match &self.socket {
                Socket::Tcp(stream) => (&*stream).write(&chunk),
                Socket::Udp(socket) => socket.send(&chunk),
            };
            let mut state = self.lock();
            match written {
                Ok(count) => {
                    let consumed = match self.transport {
                        Transport::Tcp => count,
                        Transport::Udp => FRAME_HEADER + chunk.len(),
                    };
                    state.queue.consume(consumed);
                    self.changed.notify_all();
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return,
                Err(error) => {
                    let end = self.ended_by(&error);
                    self.finish(&mut state, end, Some(error.to_string()));
                    return;
                }
            }
        }
    }

    fn read_in(&self, buffer: &mut [u8]) {
        loop {
            let room = {
                let state = self.lock();
                if state.closed || state.held.ended {
                    return;
                }
                match self.transport {
                    Transport::Tcp => MAX_HELD.saturating_sub(state.held.len()).min(CHUNK),
                    Transport::Udp => buffer.len(),
                }
            };
            if room == 0 {
                return;
            }
            let read = match &self.socket {
                Socket::Tcp(stream) => (&*stream).read(&mut buffer[..room]),
                Socket::Udp(socket) => socket.recv(&mut buffer[..room]),
            };
            let mut state = self.lock();
            match read {
                Ok(0) if self.transport == Transport::Tcp => {
                    self.finish(&mut state, End::Eof, None);
                    return;
                }
                Ok(count) if self.transport == Transport::Tcp => {
                    state.held.push(&buffer[..count]);
                    self.changed.notify_all();
                }
                Ok(count) => {
                    if count > MAX_DATAGRAM || state.held.len() + FRAME_HEADER + count > MAX_HELD {
                        state.dropped += 1;
                        continue;
                    }
                    state.held.push(&(count as u16).to_be_bytes());
                    state.held.push(&buffer[..count]);
                    self.changed.notify_all();
                }
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => return,
                Err(error) => {
                    let end = self.ended_by(&error);
                    let detail = (end == End::Failed).then(|| error.to_string());
                    self.finish(&mut state, end, detail);
                    return;
                }
            }
        }
    }

    fn ended_by(&self, error: &io::Error) -> End {
        match self.transport {
            Transport::Udp if udp_refusal(error.kind()) => End::Refused,
            Transport::Tcp
                if matches!(
                    error.kind(),
                    io::ErrorKind::ConnectionReset
                        | io::ErrorKind::ConnectionAborted
                        | io::ErrorKind::BrokenPipe
                ) =>
            {
                End::Reset
            }
            _ => End::Failed,
        }
    }
}

// A UDP socket connected to a closed port: Linux and macOS report ECONNREFUSED on the next receive, Windows
// WSAECONNRESET, which Rust calls ConnectionReset.
pub fn udp_refusal(kind: io::ErrorKind) -> bool {
    matches!(
        kind,
        io::ErrorKind::ConnectionRefused | io::ErrorKind::ConnectionReset
    )
}

// The guest itself: localhost, a loopback address, or an address on one of its own interfaces, read at each open.
fn target(text: &str) -> Result<Target, RpcError> {
    if text == "localhost" {
        return Ok(Target::Localhost);
    }
    let address: IpAddr = text
        .parse()
        .map_err(|_| RpcError::invalid_params(format!("{text} is not an address")))?;
    let broadcast = matches!(address, IpAddr::V4(v4) if v4.is_broadcast());
    let link_local = matches!(address, IpAddr::V6(v6) if v6.is_unicast_link_local());
    if address.is_unspecified() || address.is_multicast() || broadcast || link_local {
        return Err(not_this_guest(&address));
    }
    if address.is_loopback() || own_addresses().contains(&address) {
        return Ok(Target::Address(address));
    }
    Err(not_this_guest(&address))
}

fn own_addresses() -> Vec<IpAddr> {
    crate::info::addresses()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|address| address.address.parse().ok())
        .collect()
}

// localhost is 127.0.0.1, then ::1 when nothing answers there (RFC 6761 section 6.3).
fn connect_tcp(
    target: &Target,
    port: u16,
    timeout: Duration,
) -> Result<(Socket, IpAddr), RpcError> {
    let candidates = match target {
        Target::Localhost => vec![
            IpAddr::V4(Ipv4Addr::LOCALHOST),
            IpAddr::V6(Ipv6Addr::LOCALHOST),
        ],
        Target::Address(address) => vec![*address],
    };
    let deadline = Instant::now() + timeout;
    let mut failures = Vec::new();
    for address in candidates {
        let left = deadline
            .saturating_duration_since(Instant::now())
            .max(Duration::from_millis(1));
        match sys::connect_tcp(SocketAddr::new(address, port), left) {
            Ok(stream) => return Ok((Socket::Tcp(stream), address)),
            Err(error) => {
                let failure = network::outcome(&error);
                let timed_out = failure.0 == Outcome::TimedOut;
                failures.push(failure);
                if timed_out {
                    break;
                }
            }
        }
    }
    let (outcome, detail) = connect_failure(failures);
    Err(connect_failed(target, port, outcome, detail, timeout))
}

// Nothing listens on localhost when either address refused, also when the guest's ::1 is unusable.
fn connect_failure(failures: Vec<(Outcome, Option<String>)>) -> (Outcome, Option<String>) {
    if failures
        .iter()
        .any(|(outcome, _)| *outcome == Outcome::Refused)
    {
        return (Outcome::Refused, None);
    }
    failures
        .into_iter()
        .last()
        .unwrap_or((Outcome::Unreachable, None))
}

// A loopback target's socket stays on the loopback of its family.
fn connect_udp(target: &Target, port: u16) -> Result<(Socket, IpAddr), RpcError> {
    let address = match target {
        Target::Localhost => IpAddr::V4(Ipv4Addr::LOCALHOST),
        Target::Address(address) => *address,
    };
    let local = match (address, address.is_loopback()) {
        (IpAddr::V4(_), true) => IpAddr::V4(Ipv4Addr::LOCALHOST),
        (IpAddr::V6(_), true) => IpAddr::V6(Ipv6Addr::LOCALHOST),
        (IpAddr::V4(_), false) => IpAddr::V4(Ipv4Addr::UNSPECIFIED),
        (IpAddr::V6(_), false) => IpAddr::V6(Ipv6Addr::UNSPECIFIED),
    };
    UdpSocket::bind(SocketAddr::new(local, 0))
        .and_then(|socket| {
            socket.connect(SocketAddr::new(address, port))?;
            Ok(socket)
        })
        .map(|socket| (Socket::Udp(socket), address))
        .map_err(|error| {
            let detail = Some(error.to_string());
            connect_failed(target, port, Outcome::Unreachable, detail, Duration::ZERO)
        })
}

// Each frame is a 2-byte big-endian length, then one datagram.
fn frame_ends(data: &[u8]) -> Result<Vec<usize>, RpcError> {
    let mut ends = Vec::new();
    let mut at = 0;
    while at < data.len() {
        if data.len() - at < FRAME_HEADER {
            return Err(RpcError::invalid_params("the data ends inside a frame"));
        }
        let length = usize::from(u16::from_be_bytes([data[at], data[at + 1]]));
        if length > MAX_DATAGRAM {
            return Err(RpcError::invalid_params(format!(
                "a datagram is at most {MAX_DATAGRAM} bytes"
            )));
        }
        at += FRAME_HEADER + length;
        if at > data.len() {
            return Err(RpcError::invalid_params("the data ends inside a frame"));
        }
        ends.push(at);
    }
    Ok(ends)
}

// The length of the whole frames at the front of `held` that fit in `max`.
fn whole_frames(held: &[u8], max: usize) -> usize {
    let mut at = 0;
    while held.len() - at >= FRAME_HEADER {
        let next = at + FRAME_HEADER + usize::from(u16::from_be_bytes([held[at], held[at + 1]]));
        if next > max || next > held.len() {
            break;
        }
        at = next;
    }
    at
}

fn is_tunnel_id(id: &str) -> bool {
    id.len() == 16
        && id
            .bytes()
            .all(|digit| matches!(digit, b'0'..=b'9' | b'a'..=b'f'))
}

fn no_such_tunnel(id: &str) -> RpcError {
    RpcError::new(
        RpcError::NO_SUCH_TUNNEL,
        format!("there is no tunnel \"{id}\""),
    )
}

fn sending_closed() -> RpcError {
    RpcError::new(
        RpcError::INPUT_CLOSED,
        "the tunnel no longer takes bytes from the host",
    )
}

fn not_this_guest(address: &IpAddr) -> RpcError {
    RpcError {
        code: RpcError::CONNECT_FAILED,
        message: format!("the guest has no address {address}"),
        data: Some(json!({ "reason": "notThisGuest" })),
    }
}

fn connect_failed(
    target: &Target,
    port: u16,
    outcome: Outcome,
    detail: Option<String>,
    timeout: Duration,
) -> RpcError {
    let place = match target {
        Target::Localhost => format!("localhost:{port}"),
        Target::Address(address) => SocketAddr::new(*address, port).to_string(),
    };
    let message = match (outcome, &detail) {
        (Outcome::Refused, _) => format!("nothing listens on {place} in the guest"),
        (Outcome::TimedOut, _) => format!(
            "{place} did not answer in the guest within {} ms",
            timeout.as_millis()
        ),
        (_, Some(detail)) => format!("{place} is unreachable in the guest: {detail}"),
        (_, None) => format!("{place} is unreachable in the guest"),
    };
    let mut data = json!({ "reason": outcome });
    if let Some(detail) = detail {
        data["error"] = json!(detail);
    }
    RpcError {
        code: RpcError::CONNECT_FAILED,
        message,
        data: Some(data),
    }
}

#[derive(Default)]
struct Ready {
    readable: bool,
    writable: bool,
    woken: bool,
}

#[cfg(unix)]
mod sys {
    use std::io;
    use std::net::{SocketAddr, TcpStream, UdpSocket};
    use std::os::fd::{AsRawFd, RawFd};
    use std::os::unix::net::UnixDatagram;
    use std::time::Duration;

    use super::Ready;

    pub type Raw = RawFd;

    pub fn raw_tcp(stream: &TcpStream) -> Raw {
        stream.as_raw_fd()
    }

    pub fn raw_udp(socket: &UdpSocket) -> Raw {
        socket.as_raw_fd()
    }

    fn set<T>(socket: Raw, name: libc::c_int, value: &T) -> io::Result<()> {
        // SAFETY: `value` is the option's own type, `size_of::<T>()` long.
        let result = unsafe {
            libc::setsockopt(
                socket,
                libc::SOL_SOCKET,
                name,
                (value as *const T).cast(),
                std::mem::size_of::<T>() as libc::socklen_t,
            )
        };
        if result == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }

    pub fn linger_zero(socket: Raw) -> io::Result<()> {
        set(
            socket,
            libc::SO_LINGER,
            &libc::linger {
                l_onoff: 1,
                l_linger: 0,
            },
        )
    }

    pub fn set_buffers(socket: Raw, size: i32) -> io::Result<()> {
        set(socket, libc::SO_SNDBUF, &size)?;
        set(socket, libc::SO_RCVBUF, &size)
    }

    pub fn connect_tcp(address: SocketAddr, timeout: Duration) -> io::Result<TcpStream> {
        TcpStream::connect_timeout(&address, timeout)
    }

    // A datagram on the pair wakes the tunnel's thread from its poll.
    pub struct Waker {
        reader: UnixDatagram,
        writer: UnixDatagram,
    }

    impl Waker {
        pub fn new() -> io::Result<Waker> {
            let (reader, writer) = UnixDatagram::pair()?;
            reader.set_nonblocking(true)?;
            writer.set_nonblocking(true)?;
            Ok(Waker { reader, writer })
        }

        // A full pair already wakes the thread.
        pub fn wake(&self) {
            let _ = self.writer.send(&[1]);
        }

        pub fn drain(&self) {
            let mut byte = [0u8; 16];
            while self.reader.recv(&mut byte).is_ok() {}
        }
    }

    pub fn poll(
        socket: Raw,
        read: bool,
        write: bool,
        waker: &Waker,
        wait: Duration,
    ) -> io::Result<Ready> {
        let mut events = 0;
        if read {
            events |= libc::POLLIN;
        }
        if write {
            events |= libc::POLLOUT;
        }
        let mut fds = [
            libc::pollfd {
                fd: waker.reader.as_raw_fd(),
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: socket,
                events,
                revents: 0,
            },
        ];
        // Without a direction to wait for, the socket stays out, so that a hang-up does not spin the thread.
        let count = if events == 0 { 1 } else { 2 };
        let milliseconds = i32::try_from(wait.as_millis().max(1)).unwrap_or(i32::MAX);
        // SAFETY: `fds` holds at least `count` entries.
        let result = unsafe { libc::poll(fds.as_mut_ptr(), count, milliseconds) };
        if result < 0 {
            let error = io::Error::last_os_error();
            return match error.kind() {
                io::ErrorKind::Interrupted => Ok(Ready::default()),
                _ => Err(error),
            };
        }
        let revents = fds[1].revents;
        let failed = revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0;
        Ok(Ready {
            readable: read && (revents & libc::POLLIN != 0 || failed),
            writable: write && (revents & libc::POLLOUT != 0 || failed),
            woken: fds[0].revents & libc::POLLIN != 0,
        })
    }
}

#[cfg(windows)]
mod sys {
    use std::io;
    use std::net::{Ipv4Addr, SocketAddr, TcpStream, UdpSocket};
    use std::os::windows::io::{AsRawSocket, FromRawSocket, RawSocket};
    use std::ptr;
    use std::sync::OnceLock;
    use std::time::Duration;

    use windows_sys::Win32::Networking::WinSock::{
        AF_INET, AF_INET6, FD_SET, IN_ADDR, IN_ADDR_0, IN6_ADDR, IN6_ADDR_0, INVALID_SOCKET,
        IPPROTO_TCP, LINGER, POLLERR, POLLHUP, POLLNVAL, POLLRDNORM, POLLWRNORM,
        SIO_TCP_INITIAL_RTO, SO_LINGER, SO_RCVBUF, SO_SNDBUF, SOCK_STREAM, SOCKADDR_IN,
        SOCKADDR_IN6, SOCKADDR_IN6_0, SOCKET, SOCKET_ERROR, SOL_SOCKET,
        TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS, TCP_INITIAL_RTO_PARAMETERS, TIMEVAL,
        WSA_FLAG_NO_HANDLE_INHERIT, WSA_FLAG_OVERLAPPED, WSADATA, WSAGetLastError, WSAIoctl,
        WSAPOLLFD, WSAPoll, WSASocketW, WSAStartup, connect, select, setsockopt,
    };

    use super::Ready;

    pub type Raw = SOCKET;

    pub fn raw_tcp(stream: &TcpStream) -> Raw {
        stream.as_raw_socket() as SOCKET
    }

    pub fn raw_udp(socket: &UdpSocket) -> Raw {
        socket.as_raw_socket() as SOCKET
    }

    fn set<T>(socket: Raw, name: i32, value: &T) -> io::Result<()> {
        // SAFETY: `value` is the option's own type, `size_of::<T>()` long.
        let result = unsafe {
            setsockopt(
                socket,
                SOL_SOCKET,
                name,
                (value as *const T).cast(),
                std::mem::size_of::<T>() as i32,
            )
        };
        if result == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }

    pub fn linger_zero(socket: Raw) -> io::Result<()> {
        set(
            socket,
            SO_LINGER,
            &LINGER {
                l_onoff: 1,
                l_linger: 0,
            },
        )
    }

    pub fn set_buffers(socket: Raw, size: i32) -> io::Result<()> {
        set(socket, SO_SNDBUF, &size)?;
        set(socket, SO_RCVBUF, &size)
    }

    fn last_error() -> io::Error {
        // SAFETY: no arguments.
        io::Error::from_raw_os_error(unsafe { WSAGetLastError() })
    }

    // std starts Winsock only with a socket of its own.
    fn start_winsock() -> io::Result<()> {
        static STARTED: OnceLock<i32> = OnceLock::new();
        let result = *STARTED.get_or_init(|| {
            // SAFETY: WSADATA is plain data that WSAStartup fills.
            let mut data: WSADATA = unsafe { std::mem::zeroed() };
            // SAFETY: `data` outlives the call.
            unsafe { WSAStartup(0x202, &mut data) }
        });
        match result {
            0 => Ok(()),
            error => Err(io::Error::from_raw_os_error(error)),
        }
    }

    // A tunnel's target is the guest itself, where Windows answers a refused SYN with a reset and still sends the SYN
    // again for about 2 s. With no SYN sent again a refusal is at once, as libuv and the JDK set for loopback. The
    // rest is std's connect_timeout.
    pub fn connect_tcp(address: SocketAddr, timeout: Duration) -> io::Result<TcpStream> {
        start_winsock()?;
        let family = if address.is_ipv4() { AF_INET } else { AF_INET6 };
        // SAFETY: no protocol info, and the flags std's own sockets take.
        let socket = unsafe {
            WSASocketW(
                i32::from(family),
                SOCK_STREAM,
                IPPROTO_TCP,
                ptr::null(),
                0,
                WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT,
            )
        };
        if socket == INVALID_SOCKET {
            return Err(last_error());
        }
        // SAFETY: the socket is new, and the stream owns it from here.
        let stream = unsafe { TcpStream::from_raw_socket(socket as RawSocket) };
        let parameters = TCP_INITIAL_RTO_PARAMETERS {
            // TCP_INITIAL_RTO_UNSPECIFIED_RTT.
            Rtt: u16::MAX,
            // mstcpip.h's (USHORT) -2 in a UCHAR field: 254.
            MaxSynRetransmissions: TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS as u8,
        };
        let mut returned = 0;
        // Windows before 10 1709 lacks the option and connects as before, so its failure is ignored.
        // SAFETY: the input is the option's own type, with no output and no overlapped call.
        let _ = unsafe {
            WSAIoctl(
                socket,
                SIO_TCP_INITIAL_RTO,
                (&raw const parameters).cast(),
                size_of::<TCP_INITIAL_RTO_PARAMETERS>() as u32,
                ptr::null_mut(),
                0,
                &mut returned,
                ptr::null_mut(),
                None,
            )
        };
        stream.set_nonblocking(true)?;
        let started = start_connect(socket, &address);
        stream.set_nonblocking(false)?;
        match started {
            Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                wait_connected(socket, &stream, timeout)?;
            }
            result => result?,
        }
        Ok(stream)
    }

    fn start_connect(socket: SOCKET, address: &SocketAddr) -> io::Result<()> {
        let result = match address {
            SocketAddr::V4(address) => {
                let name = SOCKADDR_IN {
                    sin_family: AF_INET,
                    sin_port: address.port().to_be(),
                    sin_addr: IN_ADDR {
                        S_un: IN_ADDR_0 {
                            S_addr: u32::from_ne_bytes(address.ip().octets()),
                        },
                    },
                    sin_zero: [0; 8],
                };
                // SAFETY: `name` is a SOCKADDR_IN of the length given.
                unsafe {
                    connect(
                        socket,
                        (&raw const name).cast(),
                        size_of::<SOCKADDR_IN>() as i32,
                    )
                }
            }
            SocketAddr::V6(address) => {
                let name = SOCKADDR_IN6 {
                    sin6_family: AF_INET6,
                    sin6_port: address.port().to_be(),
                    sin6_flowinfo: address.flowinfo(),
                    sin6_addr: IN6_ADDR {
                        u: IN6_ADDR_0 {
                            Byte: address.ip().octets(),
                        },
                    },
                    Anonymous: SOCKADDR_IN6_0 {
                        sin6_scope_id: address.scope_id(),
                    },
                };
                // SAFETY: `name` is a SOCKADDR_IN6 of the length given.
                unsafe {
                    connect(
                        socket,
                        (&raw const name).cast(),
                        size_of::<SOCKADDR_IN6>() as i32,
                    )
                }
            }
        };
        if result == SOCKET_ERROR {
            Err(last_error())
        } else {
            Ok(())
        }
    }

    fn wait_connected(socket: SOCKET, stream: &TcpStream, timeout: Duration) -> io::Result<()> {
        let mut one = FD_SET {
            fd_count: 1,
            fd_array: [0; 64],
        };
        one.fd_array[0] = socket;
        let (mut writable, mut failed) = (one, one);
        let wait = TIMEVAL {
            tv_sec: i32::try_from(timeout.as_secs()).unwrap_or(i32::MAX),
            tv_usec: timeout.subsec_micros() as i32,
        };
        // SAFETY: both sets hold the one socket, and Windows ignores the count.
        let count = unsafe { select(1, ptr::null_mut(), &mut writable, &mut failed, &wait) };
        match count {
            SOCKET_ERROR => Err(last_error()),
            0 => Err(io::ErrorKind::TimedOut.into()),
            _ => match stream.take_error()? {
                Some(error) => Err(error),
                None if writable.fd_count == 1 => Ok(()),
                None => Err(io::Error::other("the connect failed with no error")),
            },
        }
    }

    // WSAPoll takes sockets only, so a UDP socket on the loopback that is connected to itself wakes the thread.
    pub struct Waker {
        socket: UdpSocket,
    }

    impl Waker {
        pub fn new() -> io::Result<Waker> {
            let socket = UdpSocket::bind((Ipv4Addr::LOCALHOST, 0))?;
            socket.connect(socket.local_addr()?)?;
            socket.set_nonblocking(true)?;
            Ok(Waker { socket })
        }

        pub fn wake(&self) {
            let _ = self.socket.send(&[1]);
        }

        pub fn drain(&self) {
            let mut byte = [0u8; 16];
            while self.socket.recv(&mut byte).is_ok() {}
        }
    }

    pub fn poll(
        socket: Raw,
        read: bool,
        write: bool,
        waker: &Waker,
        wait: Duration,
    ) -> io::Result<Ready> {
        let mut events = 0;
        if read {
            events |= POLLRDNORM;
        }
        if write {
            events |= POLLWRNORM;
        }
        let mut fds = [
            WSAPOLLFD {
                fd: waker.socket.as_raw_socket() as SOCKET,
                events: POLLRDNORM,
                revents: 0,
            },
            WSAPOLLFD {
                fd: socket,
                events,
                revents: 0,
            },
        ];
        let count = if events == 0 { 1 } else { 2 };
        let milliseconds = i32::try_from(wait.as_millis().max(1)).unwrap_or(i32::MAX);
        // SAFETY: `fds` holds at least `count` entries.
        let result = unsafe { WSAPoll(fds.as_mut_ptr(), count, milliseconds) };
        if result < 0 {
            return Err(io::Error::last_os_error());
        }
        let revents = fds[1].revents;
        let failed = revents & (POLLERR | POLLHUP | POLLNVAL) != 0;
        Ok(Ready {
            readable: read && (revents & POLLRDNORM != 0 || failed),
            writable: write && (revents & POLLWRNORM != 0 || failed),
            woken: fds[0].revents & POLLRDNORM != 0,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // The refusals each system reports run on both builds.
    #[test]
    fn udp_refusal_maps_refused_and_reset() {
        assert!(udp_refusal(io::ErrorKind::ConnectionRefused));
        assert!(udp_refusal(io::ErrorKind::ConnectionReset));
        assert!(!udp_refusal(io::ErrorKind::TimedOut));
        assert!(!udp_refusal(io::ErrorKind::WouldBlock));
    }

    #[test]
    fn frames_split_whole_and_refuse_a_partial_one() {
        let mut data = vec![0, 3, b'a', b'b', b'c', 0, 0];
        assert_eq!(frame_ends(&data).unwrap(), vec![5, 7]);
        assert_eq!(whole_frames(&data, 6), 5);
        assert_eq!(whole_frames(&data, 7), 7);
        data.push(0);
        assert!(frame_ends(&data).is_err());
        assert!(frame_ends(&[0, 5, 1, 2]).is_err());
        assert!(frame_ends(&[0xff, 0xff]).is_err());
    }

    #[test]
    fn refuses_unspecified_link_local_and_others() {
        for text in [
            "0.0.0.0",
            "::",
            "224.0.0.1",
            "255.255.255.255",
            "fe80::1",
            "ff02::1",
            "192.0.2.1",
        ] {
            let Err(error) = target(text) else {
                panic!("{text} was taken")
            };
            assert_eq!(error.code, RpcError::CONNECT_FAILED, "{text}");
            assert_eq!(error.data.unwrap()["reason"], "notThisGuest", "{text}");
        }
        assert!(matches!(target("localhost"), Ok(Target::Localhost)));
        assert!(matches!(target("127.0.0.53"), Ok(Target::Address(_))));
        assert!(matches!(target("::1"), Ok(Target::Address(_))));
        assert_eq!(
            target("localhost:80").err().unwrap().code,
            RpcError::INVALID_PARAMS
        );
    }
}

#[cfg(all(test, unix))]
mod socket_tests {
    use super::*;
    use std::net::TcpListener;
    use std::sync::atomic::{AtomicU64, Ordering};

    fn table() -> &'static Table {
        Box::leak(Box::new(Table::new()))
    }

    fn id() -> String {
        static NEXT: AtomicU64 = AtomicU64::new(0xb000_0000_0000_0000);
        format!("{:016x}", NEXT.fetch_add(1, Ordering::Relaxed))
    }

    fn open(table: &'static Table, transport: Transport, address: &str, port: u16) -> String {
        let id = id();
        table
            .open(OpenParams {
                id: id.clone(),
                again: false,
                transport,
                address: address.to_string(),
                port,
                timeout_ms: 3000,
            })
            .unwrap();
        id
    }

    fn send(table: &Table, tunnel: &str, data: &[u8], offset: u64, close: bool) -> u64 {
        send_answer(table, tunnel, data, offset, close).taken
    }

    fn send_answer(table: &Table, tunnel: &str, data: &[u8], offset: u64, close: bool) -> Taken {
        table
            .send(
                SendParams {
                    tunnel: tunnel.to_string(),
                    offset,
                    close,
                },
                data,
            )
            .unwrap()
    }

    fn read(table: &Table, tunnel: &str, offset: u64, room: bool) -> (ReadAnswer, Vec<u8>) {
        table
            .read(ReadParams {
                tunnel: tunnel.to_string(),
                offset,
                max: MAX_CHUNK,
                wait_ms: 5000,
                room,
            })
            .unwrap()
    }

    fn read_all(table: &Table, tunnel: &str) -> (Vec<u8>, Option<End>) {
        let mut data = Vec::new();
        loop {
            let (answer, bytes) = read(table, tunnel, data.len() as u64, false);
            data.extend(bytes);
            if answer.end.is_some() {
                return (data, answer.end);
            }
        }
    }

    // Echoes one connection, closing its write side after the client's end.
    fn echo(listener: TcpListener) -> thread::JoinHandle<()> {
        thread::spawn(move || {
            let (mut connection, _) = listener.accept().unwrap();
            let mut copy = connection.try_clone().unwrap();
            io::copy(&mut connection, &mut copy).unwrap();
            copy.shutdown(Shutdown::Write).unwrap();
        })
    }

    #[test]
    fn opens_tcp_to_a_loopback_listener_and_echoes() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = echo(listener);
        let tunnel = open(table, Transport::Tcp, "localhost", port);
        assert_eq!(send(table, &tunnel, b"hello", 0, true), 5);
        assert_eq!(
            read_all(table, &tunnel),
            (b"hello".to_vec(), Some(End::Eof))
        );
        server.join().unwrap();
        table
            .close(CloseParams {
                tunnel: tunnel.clone(),
                reset: false,
            })
            .unwrap();
        assert_eq!(table.count(), 0);
    }

    #[test]
    fn localhost_falls_back_to_ipv6_loopback() {
        let table = table();
        let listener = TcpListener::bind("[::1]:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = echo(listener);
        let id = id();
        let opened = table
            .open(OpenParams {
                id: id.clone(),
                again: false,
                transport: Transport::Tcp,
                address: "localhost".into(),
                port,
                timeout_ms: 3000,
            })
            .unwrap();
        assert_eq!(opened.address, "::1");
        send(table, &id, b"six", 0, true);
        assert_eq!(read_all(table, &id).0, b"six");
        server.join().unwrap();
    }

    #[test]
    fn opens_to_an_address_of_this_guest() {
        let Some(address) = own_addresses().into_iter().find(IpAddr::is_ipv4) else {
            return;
        };
        let table = table();
        let listener = TcpListener::bind(SocketAddr::new(address, 0)).unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = echo(listener);
        let tunnel = open(table, Transport::Tcp, &address.to_string(), port);
        send(table, &tunnel, b"own", 0, true);
        assert_eq!(read_all(table, &tunnel).0, b"own");
        server.join().unwrap();
    }

    #[test]
    fn a_refused_connect_is_32012_refused() {
        let table = table();
        let port = {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            listener.local_addr().unwrap().port()
        };
        let error = table
            .open(OpenParams {
                id: id(),
                again: false,
                transport: Transport::Tcp,
                address: "127.0.0.1".into(),
                port,
                timeout_ms: 1000,
            })
            .unwrap_err();
        assert_eq!(error.code, RpcError::CONNECT_FAILED);
        assert_eq!(error.data.unwrap()["reason"], "refused");
        assert_eq!(
            error.message,
            format!("nothing listens on 127.0.0.1:{port} in the guest")
        );
    }

    // Both addresses refuse at once, Windows included, where a SYN is otherwise sent again for 2 s.
    #[test]
    fn a_refused_localhost_connect_is_refused_at_once() {
        let table = table();
        let port = {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            listener.local_addr().unwrap().port()
        };
        let started = Instant::now();
        let error = table
            .open(OpenParams {
                id: id(),
                again: false,
                transport: Transport::Tcp,
                address: "localhost".into(),
                port,
                timeout_ms: 3000,
            })
            .unwrap_err();
        assert_eq!(error.data.unwrap()["reason"], "refused");
        assert!(started.elapsed() < Duration::from_millis(500));
    }

    #[test]
    fn a_refusal_on_either_address_is_the_answer() {
        let unusable = (
            Outcome::Unreachable,
            Some("Address family not supported".to_string()),
        );
        assert_eq!(
            connect_failure(vec![(Outcome::Refused, None), unusable.clone()]),
            (Outcome::Refused, None)
        );
        assert_eq!(connect_failure(vec![unusable.clone()]), unusable);
        assert_eq!(
            connect_failure(vec![(Outcome::TimedOut, None)]),
            (Outcome::TimedOut, None)
        );
    }

    #[test]
    fn again_answers_without_opening_and_an_unknown_id_is_32013() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let again = table
            .open(OpenParams {
                id: tunnel.clone(),
                again: true,
                transport: Transport::Tcp,
                address: "127.0.0.1".into(),
                port,
                timeout_ms: 1000,
            })
            .unwrap();
        assert_eq!(again.tunnel, tunnel);
        assert!(listener.accept().is_ok());
        listener.set_nonblocking(true).unwrap();
        thread::sleep(Duration::from_millis(200));
        assert!(listener.accept().is_err(), "a second connection came");
        let unknown = id();
        let error = table
            .open(OpenParams {
                id: unknown.clone(),
                again: true,
                transport: Transport::Tcp,
                address: "127.0.0.1".into(),
                port,
                timeout_ms: 1000,
            })
            .unwrap_err();
        assert_eq!(error.code, RpcError::NO_SUCH_TUNNEL);
        let error = table
            .read(ReadParams {
                tunnel: unknown.clone(),
                offset: 0,
                max: 10,
                wait_ms: 0,
                room: false,
            })
            .unwrap_err();
        assert_eq!(error.code, RpcError::NO_SUCH_TUNNEL);
        table
            .close(CloseParams {
                tunnel: unknown,
                reset: true,
            })
            .unwrap();
    }

    #[test]
    fn reads_at_offsets_and_an_offset_let_go_is_32005() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let (mut peer, _) = listener.accept().unwrap();
        peer.write_all(b"abcdef").unwrap();
        let mut data = Vec::new();
        while data.len() < 6 {
            data.extend(read(table, &tunnel, data.len() as u64, false).1);
        }
        assert_eq!(read(table, &tunnel, 2, false).1, b"cdef");
        let at = |offset| {
            table.read(ReadParams {
                tunnel: tunnel.clone(),
                offset,
                max: 10,
                wait_ms: 0,
                room: false,
            })
        };
        assert_eq!(at(6).unwrap().1, b"");
        assert_eq!(at(1).unwrap_err().code, RpcError::DISCARDED);
        assert_eq!(at(7).unwrap_err().code, RpcError::INVALID_PARAMS);
    }

    #[test]
    fn send_never_waits_and_takes_each_byte_once() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let (peer, _) = listener.accept().unwrap();
        let chunk = vec![7u8; MAX_CHUNK];
        let mut taken = 0;
        let started = Instant::now();
        // The peer reads nothing, so the socket's buffers and then the queue fill.
        for _ in 0..64 {
            let answer = send_answer(table, &tunnel, &chunk, taken, false);
            let now = answer.taken;
            assert!(now >= taken && now <= taken + MAX_CHUNK as u64);
            if now == taken {
                assert_eq!(
                    answer.room, 0,
                    "a send that took nothing found the queue full"
                );
                break;
            }
            taken = now;
        }
        assert!(started.elapsed() < Duration::from_secs(5), "a send waited");
        let (answer, _) = table
            .read(ReadParams {
                tunnel: tunnel.clone(),
                offset: 0,
                max: 16,
                wait_ms: 0,
                room: false,
            })
            .unwrap();
        assert_eq!(answer.taken, taken);
        // Sent again from an earlier offset, nothing is taken twice.
        assert_eq!(send(table, &tunnel, &chunk, taken - 10, false), taken);
        drop(peer);
    }

    #[test]
    fn read_with_room_wakes_when_the_queue_drains() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let (mut peer, _) = listener.accept().unwrap();
        let chunk = vec![1u8; MAX_CHUNK];
        let mut taken = 0;
        loop {
            let now = send(table, &tunnel, &chunk, taken, false);
            if now == taken {
                break;
            }
            taken = now;
        }
        let reader = thread::spawn(move || {
            let mut sink = vec![0u8; 1 << 20];
            let mut total = 0;
            while total < taken as usize {
                total += peer.read(&mut sink).unwrap();
            }
        });
        let started = Instant::now();
        let (answer, data) = read(table, &tunnel, 0, true);
        assert!(data.is_empty() && answer.room >= ROOM_MARK, "{answer:?}");
        assert!(started.elapsed() < Duration::from_secs(5));
        reader.join().unwrap();
    }

    #[test]
    fn reset_close_sends_rst() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let (mut peer, _) = listener.accept().unwrap();
        table
            .close(CloseParams {
                tunnel,
                reset: true,
            })
            .unwrap();
        peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        let error = peer.read(&mut [0u8; 8]).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::ConnectionReset);
    }

    #[test]
    fn a_guest_reset_ends_the_tunnel_as_reset() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let (peer, _) = listener.accept().unwrap();
        sys::linger_zero(sys::raw_tcp(&peer)).unwrap();
        drop(peer);
        assert_eq!(read_all(table, &tunnel), (Vec::new(), Some(End::Reset)));
        let error = table
            .send(
                SendParams {
                    tunnel,
                    offset: 0,
                    close: false,
                },
                b"late",
            )
            .unwrap_err();
        assert_eq!(error.code, RpcError::INPUT_CLOSED);
    }

    #[test]
    fn held_megabyte_stops_reading() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let (mut peer, _) = listener.accept().unwrap();
        peer.set_nonblocking(true).unwrap();
        let found = table.find(&tunnel).unwrap();
        let chunk = vec![3u8; 64 * 1024];
        let mut written = 0usize;
        let mut blocked_since = None;
        let deadline = Instant::now() + Duration::from_secs(20);
        // Full once the tunnel holds its megabyte and the peer's writes have blocked for a second.
        while Instant::now() < deadline {
            match peer.write(&chunk) {
                Ok(count) => {
                    written += count;
                    blocked_since = None;
                }
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    let since = *blocked_since.get_or_insert_with(Instant::now);
                    if found.lock().held.len() == MAX_HELD
                        && since.elapsed() > Duration::from_secs(1)
                    {
                        break;
                    }
                    thread::sleep(Duration::from_millis(20));
                }
                Err(error) => panic!("{error}"),
            }
        }
        assert_eq!(found.lock().held.len(), MAX_HELD);
        assert!(written < 64 << 20, "the peer wrote {written} bytes");
    }

    #[test]
    fn udp_frames_echo_and_carry_65507_bytes() {
        let table = table();
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let port = server.local_addr().unwrap().port();
        sys::set_buffers(sys::raw_udp(&server), UDP_BUFFER).unwrap();
        let echo = thread::spawn(move || {
            let mut buffer = vec![0u8; 70_000];
            for _ in 0..2 {
                let (count, peer) = server.recv_from(&mut buffer).unwrap();
                server.send_to(&buffer[..count], peer).unwrap();
            }
        });
        let tunnel = open(table, Transport::Udp, "localhost", port);
        let big = vec![9u8; MAX_DATAGRAM];
        let mut frames = vec![0, 2, b'h', b'i'];
        frames.extend((MAX_DATAGRAM as u16).to_be_bytes());
        frames.extend(&big);
        assert_eq!(send(table, &tunnel, &frames, 0, false), frames.len() as u64);
        let mut data = Vec::new();
        while data.len() < frames.len() {
            data.extend(read(table, &tunnel, data.len() as u64, false).1);
        }
        assert_eq!(data, frames);
        echo.join().unwrap();
        let error = table
            .send(
                SendParams {
                    tunnel,
                    offset: frames.len() as u64,
                    close: false,
                },
                &[0, 5, 1],
            )
            .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
    }

    #[test]
    fn udp_refused_after_port_unreachable() {
        let table = table();
        let port = {
            let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
            socket.local_addr().unwrap().port()
        };
        let tunnel = open(table, Transport::Udp, "127.0.0.1", port);
        send(table, &tunnel, &[0, 1, 0], 0, false);
        let mut end = None;
        for _ in 0..5 {
            let (answer, _) = read(table, &tunnel, 0, false);
            end = answer.end;
            if end.is_some() {
                break;
            }
            send(table, &tunnel, &[0, 1, 0], 3, false);
        }
        assert_eq!(end, Some(End::Refused));
    }

    #[test]
    fn the_65th_tunnel_is_busy() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        for _ in 0..MAX_TUNNELS {
            open(table, Transport::Tcp, "127.0.0.1", port);
        }
        let error = table
            .open(OpenParams {
                id: id(),
                again: false,
                transport: Transport::Tcp,
                address: "127.0.0.1".into(),
                port,
                timeout_ms: 1000,
            })
            .unwrap_err();
        assert_eq!(error.code, RpcError::BUSY);
    }

    #[test]
    fn an_idle_tunnel_is_closed_after_two_minutes() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let (mut peer, _) = listener.accept().unwrap();
        table.expire_idle(Instant::now() + IDLE - Duration::from_secs(5));
        assert_eq!(table.count(), 1);
        table.expire_idle(Instant::now() + IDLE);
        assert_eq!(table.count(), 0);
        assert_eq!(
            table.find(&tunnel).err().unwrap().code,
            RpcError::NO_SUCH_TUNNEL
        );
        peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
        assert_eq!(
            peer.read(&mut [0u8; 8]).unwrap_err().kind(),
            io::ErrorKind::ConnectionReset
        );
    }

    // Each request about a tunnel puts its two minutes off.
    #[test]
    fn a_tunnel_in_use_outlives_two_minutes_from_its_open() {
        let table = table();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Tcp, "127.0.0.1", port);
        let opened = Instant::now();
        let (_peer, _) = listener.accept().unwrap();
        thread::sleep(Duration::from_millis(50));
        send(table, &tunnel, b"", 0, false);
        let asked = Instant::now();
        table.expire_idle(opened + IDLE);
        assert_eq!(table.count(), 1);
        table.expire_idle(asked + IDLE);
        assert_eq!(table.count(), 0);
    }

    // A send again from the first of the frames, of which the tunnel took the first two, takes the third only.
    #[test]
    fn udp_send_again_skips_whole_frames_taken() {
        let table = table();
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let port = server.local_addr().unwrap().port();
        let tunnel = open(table, Transport::Udp, "127.0.0.1", port);
        let frames: Vec<u8> = [b"one".as_slice(), b"two", b"six"]
            .iter()
            .flat_map(|datagram| [&[0, 3][..], datagram].concat())
            .collect();
        let two = 2 * (FRAME_HEADER + 3);
        assert_eq!(send(table, &tunnel, &frames[..two], 0, false), two as u64);
        assert_eq!(send(table, &tunnel, &frames, 0, false), frames.len() as u64);
        server
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let mut buffer = [0u8; 16];
        let received: Vec<Vec<u8>> = (0..3)
            .map(|_| {
                let count = server.recv(&mut buffer).unwrap();
                buffer[..count].to_vec()
            })
            .collect();
        assert_eq!(
            received,
            [b"one".to_vec(), b"two".to_vec(), b"six".to_vec()]
        );
    }

    #[test]
    fn counts_datagrams_a_full_tunnel_drops() {
        let table = table();
        let server = UdpSocket::bind("127.0.0.1:0").unwrap();
        let port = server.local_addr().unwrap().port();
        sys::set_buffers(sys::raw_udp(&server), UDP_BUFFER).unwrap();
        let tunnel = open(table, Transport::Udp, "127.0.0.1", port);
        send(table, &tunnel, &[0, 1, 0], 0, false);
        let (_, peer) = server.recv_from(&mut [0u8; 8]).unwrap();
        let datagram = vec![0u8; 60_000];
        for _ in 0..40 {
            server.send_to(&datagram, peer).unwrap();
            thread::sleep(Duration::from_millis(2));
        }
        let found = table.find(&tunnel).unwrap();
        let deadline = Instant::now() + Duration::from_secs(5);
        while found.lock().dropped == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        assert!(found.lock().held.len() <= MAX_HELD);
        assert!(read(table, &tunnel, 0, false).0.dropped > 0);
    }
}
