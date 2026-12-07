// network/check (ADR-0078): TCP connections to the targets the host names, closed without data, and with `lookup`
// one query for the root zone's name servers (RFC 1035) to each of up to three of the guest's own name servers.
use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, TcpStream, UdpSocket};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

const MAX_TARGETS: usize = 4;
const MAX_SERVERS: usize = 3;
pub const TIMEOUTS_MS: std::ops::RangeInclusive<u64> = 100..=10_000;
const DNS_PORT: u16 = 53;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Params {
    pub targets: Vec<String>,
    pub timeout_ms: u64,
    pub lookup: bool,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Check {
    pub results: Vec<Probe>,
    pub lookups: Vec<Lookup>,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Probe {
    pub target: String,
    pub outcome: Outcome,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Serialize, PartialEq, Clone, Copy)]
#[serde(rename_all = "camelCase")]
pub enum Outcome {
    Connected,
    Refused,
    TimedOut,
    Unreachable,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Lookup {
    pub server: String,
    pub outcome: LookupOutcome,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rcode: Option<u8>,
}

#[derive(Debug, Serialize, PartialEq, Clone, Copy)]
#[serde(rename_all = "camelCase")]
pub enum LookupOutcome {
    Answered,
    Failed,
    TimedOut,
    Unreachable,
}

pub fn check(params: Params) -> Result<Check, RpcError> {
    let targets = validate(&params)?;
    let timeout = Duration::from_millis(params.timeout_ms);
    let servers = if params.lookup {
        name_servers()
            .into_iter()
            .take(MAX_SERVERS)
            .map(|server| SocketAddr::new(server, DNS_PORT))
            .collect()
    } else {
        Vec::new()
    };
    let (results, lookups) = std::thread::scope(|scope| {
        let probes = scope.spawn(|| connect_all(&targets, timeout));
        let lookups = look_up_all(&servers, timeout);
        (probes.join().unwrap_or_default(), lookups)
    });
    Ok(Check {
        results: params
            .targets
            .into_iter()
            .zip(results)
            .map(|(target, (outcome, error))| Probe {
                target,
                outcome,
                error,
            })
            .collect(),
        lookups,
    })
}

fn validate(params: &Params) -> Result<Vec<SocketAddr>, RpcError> {
    if params.targets.len() > MAX_TARGETS {
        return Err(RpcError::invalid_params(format!(
            "at most {MAX_TARGETS} targets"
        )));
    }
    if !TIMEOUTS_MS.contains(&params.timeout_ms) {
        return Err(RpcError::invalid_params(
            "timeoutMs must be from 100 to 10000",
        ));
    }
    params
        .targets
        .iter()
        .map(|target| {
            let address: SocketAddr = target.parse().map_err(|_| {
                RpcError::invalid_params(format!("{target} is not an address and port"))
            })?;
            let ip = address.ip();
            let broadcast = matches!(ip, IpAddr::V4(v4) if v4.is_broadcast());
            if address.port() == 0 || ip.is_unspecified() || ip.is_multicast() || broadcast {
                return Err(RpcError::invalid_params(format!(
                    "{target} is not a host to connect to"
                )));
            }
            Ok(address)
        })
        .collect()
}

// At once, each on a thread of its own, in the order asked.
fn connect_all(targets: &[SocketAddr], timeout: Duration) -> Vec<(Outcome, Option<String>)> {
    std::thread::scope(|scope| {
        let threads: Vec<_> = targets
            .iter()
            .map(|target| scope.spawn(move || connect(*target, timeout)))
            .collect();
        threads
            .into_iter()
            .map(|thread| {
                thread
                    .join()
                    .unwrap_or((Outcome::Unreachable, Some("the probe failed".into())))
            })
            .collect()
    })
}

// A remote target keeps the SYN's retransmissions, which a lossy path needs.
fn connect(target: SocketAddr, timeout: Duration) -> (Outcome, Option<String>) {
    let connected = if target.ip().is_loopback() {
        connect_local(target, timeout)
    } else {
        TcpStream::connect_timeout(&target, timeout)
    };
    match connected {
        Ok(stream) => {
            drop(stream);
            (Outcome::Connected, None)
        }
        Err(error) => outcome(&error),
    }
}

// To the guest itself, where Windows answers a refused SYN with a reset and still sends the SYN again for about 2 s.
// With no SYN sent again a refusal is at once, as libuv and the JDK set for loopback.
#[cfg(unix)]
pub fn connect_local(address: SocketAddr, timeout: Duration) -> io::Result<TcpStream> {
    TcpStream::connect_timeout(&address, timeout)
}

#[cfg(windows)]
pub use local::connect_local;

#[cfg(windows)]
mod local {
    use std::io;
    use std::net::{SocketAddr, TcpStream};
    use std::os::windows::io::{FromRawSocket, RawSocket};
    use std::ptr;
    use std::sync::OnceLock;
    use std::time::Duration;

    use windows_sys::Win32::Networking::WinSock::{
        AF_INET, AF_INET6, FD_SET, IN_ADDR, IN_ADDR_0, IN6_ADDR, IN6_ADDR_0, INVALID_SOCKET,
        IPPROTO_TCP, SIO_TCP_INITIAL_RTO, SOCK_STREAM, SOCKADDR_IN, SOCKADDR_IN6, SOCKADDR_IN6_0,
        SOCKET, SOCKET_ERROR, TCP_INITIAL_RTO_NO_SYN_RETRANSMISSIONS, TCP_INITIAL_RTO_PARAMETERS,
        TIMEVAL, WSA_FLAG_NO_HANDLE_INHERIT, WSA_FLAG_OVERLAPPED, WSADATA, WSAGetLastError,
        WSAIoctl, WSASocketW, WSAStartup, connect, select,
    };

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

    // The rest is std's connect_timeout.
    pub fn connect_local(address: SocketAddr, timeout: Duration) -> io::Result<TcpStream> {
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
}

pub fn outcome(error: &io::Error) -> (Outcome, Option<String>) {
    match error.kind() {
        io::ErrorKind::ConnectionRefused => (Outcome::Refused, None),
        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock => (Outcome::TimedOut, None),
        io::ErrorKind::NetworkUnreachable | io::ErrorKind::HostUnreachable => {
            (Outcome::Unreachable, None)
        }
        _ => (Outcome::Unreachable, Some(error.to_string())),
    }
}

fn look_up_all(servers: &[SocketAddr], timeout: Duration) -> Vec<Lookup> {
    std::thread::scope(|scope| {
        let threads: Vec<_> = servers
            .iter()
            .map(|server| scope.spawn(move || look_up(*server, timeout)))
            .collect();
        threads
            .into_iter()
            .zip(servers)
            .map(|(thread, server)| {
                thread.join().unwrap_or(Lookup {
                    server: server.ip().to_string(),
                    outcome: LookupOutcome::Unreachable,
                    rcode: None,
                })
            })
            .collect()
    })
}

// The root zone's NS records, which any recursive name server answers without a real name; the first reply from the
// server with the query's ID and QR set counts.
fn look_up(server: SocketAddr, timeout: Duration) -> Lookup {
    let lookup = |outcome, rcode| Lookup {
        server: server.ip().to_string(),
        outcome,
        rcode,
    };
    let local: SocketAddr = match server {
        SocketAddr::V4(_) => (Ipv4Addr::UNSPECIFIED, 0).into(),
        SocketAddr::V6(_) => (Ipv6Addr::UNSPECIFIED, 0).into(),
    };
    let deadline = Instant::now() + timeout;
    let id = query_id();
    let sent = UdpSocket::bind(local).and_then(|socket| {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "DNS lookup deadline",
            ));
        }
        socket.set_write_timeout(Some(left))?;
        socket.send_to(&query(id), server)?;
        Ok(socket)
    });
    let socket = match sent {
        Ok(socket) => socket,
        Err(error) => return lookup(unreachable_or_timed_out(&error), None),
    };
    // The largest UDP payload: Windows fails a receive into a buffer shorter than the datagram (WSAEMSGSIZE).
    let mut reply = vec![0u8; 65_535];
    loop {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() || socket.set_read_timeout(Some(left)).is_err() {
            return lookup(LookupOutcome::TimedOut, None);
        }
        match socket.recv_from(&mut reply) {
            Ok((length, from)) if from == server => {
                if let Some(rcode) = response_code(&reply[..length], id) {
                    return if rcode == 0 {
                        lookup(LookupOutcome::Answered, Some(0))
                    } else {
                        lookup(LookupOutcome::Failed, Some(rcode))
                    };
                }
            }
            Ok(_) => {}
            Err(error) => return lookup(unreachable_or_timed_out(&error), None),
        }
    }
}

fn unreachable_or_timed_out(error: &io::Error) -> LookupOutcome {
    match error.kind() {
        io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock => LookupOutcome::TimedOut,
        _ => LookupOutcome::Unreachable,
    }
}

fn query_id() -> u16 {
    RandomState::new().build_hasher().finish() as u16
}

// RFC 1035 4.1: a header with RD set and one question, the root name, type NS (2), class IN (1).
fn query(id: u16) -> [u8; 17] {
    let [high, low] = id.to_be_bytes();
    [high, low, 0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 2, 0, 1]
}

// The reply's response code, if it answers the query with `id`.
fn response_code(reply: &[u8], id: u16) -> Option<u8> {
    if reply.len() < 12 || u16::from_be_bytes([reply[0], reply[1]]) != id || reply[2] & 0x80 == 0 {
        return None;
    }
    Some(reply[3] & 0x0F)
}

#[cfg(unix)]
fn name_servers() -> Vec<IpAddr> {
    std::fs::read_to_string("/etc/resolv.conf")
        .map(|contents| resolv_conf_servers(&contents))
        .unwrap_or_default()
}

// resolv.conf(5): `nameserver` lines, IPv4 or IPv6; comments start with # or ;.
#[cfg_attr(not(unix), allow(dead_code))]
fn resolv_conf_servers(contents: &str) -> Vec<IpAddr> {
    contents
        .lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            (words.next() == Some("nameserver"))
                .then(|| words.next())
                .flatten()
                .and_then(|server| server.parse().ok())
        })
        .take(MAX_SERVERS)
        .collect()
}

// The DNS servers of adapters that are up, IPv4 first, without the fec0:0:0:ffff::/64 placeholders Windows lists for an
// adapter with none.
#[cfg(windows)]
fn name_servers() -> Vec<IpAddr> {
    use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR};
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_MULTICAST, GAA_FLAG_SKIP_UNICAST,
        GetAdaptersAddresses, IP_ADAPTER_ADDRESSES_LH,
    };
    use windows_sys::Win32::NetworkManagement::Ndis::IfOperStatusUp;
    use windows_sys::Win32::Networking::WinSock::{
        AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_IN, SOCKADDR_IN6,
    };

    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_UNICAST;
    let mut size: u32 = 16 * 1024;
    let mut buffer: Vec<u64>;
    loop {
        // u64 elements keep the list aligned for its structures.
        buffer = vec![0u64; (size as usize).div_ceil(8)];
        // SAFETY: `buffer` holds at least `size` bytes.
        let result = unsafe {
            GetAdaptersAddresses(
                u32::from(AF_UNSPEC),
                flags,
                std::ptr::null(),
                buffer.as_mut_ptr().cast(),
                &mut size,
            )
        };
        match result {
            NO_ERROR => break,
            ERROR_BUFFER_OVERFLOW => continue,
            _ => return Vec::new(),
        }
    }
    let mut servers = Vec::new();
    let mut adapter = buffer.as_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
    while !adapter.is_null() {
        // SAFETY: every adapter and address in the list stays valid while `buffer` lives.
        let current = unsafe { &*adapter };
        adapter = current.Next;
        if current.OperStatus != IfOperStatusUp {
            continue;
        }
        let mut entry = current.FirstDnsServerAddress;
        while !entry.is_null() {
            // SAFETY: as above; the socket address's family says which structure it is.
            let (next, server) = unsafe {
                let dns = &*entry;
                let socket = dns.Address.lpSockaddr;
                let server = match (*socket).sa_family {
                    AF_INET => Some(IpAddr::V4(Ipv4Addr::from(u32::from_be(
                        (*socket.cast::<SOCKADDR_IN>()).sin_addr.S_un.S_addr,
                    )))),
                    AF_INET6 => Some(IpAddr::V6(Ipv6Addr::from(
                        (*socket.cast::<SOCKADDR_IN6>()).sin6_addr.u.Byte,
                    ))),
                    _ => None,
                };
                (dns.Next, server)
            };
            entry = next;
            if let Some(server) = server
                && !is_placeholder(server)
                && !servers.contains(&server)
            {
                servers.push(server);
            }
        }
    }
    servers.sort_by_key(|server| server.is_ipv6());
    servers
}

#[cfg_attr(not(windows), allow(dead_code))]
fn is_placeholder(server: IpAddr) -> bool {
    matches!(server, IpAddr::V6(v6) if v6.segments()[..4] == [0xfec0, 0, 0, 0xffff])
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::net::TcpListener;

    fn params(targets: &[&str], timeout_ms: u64) -> Params {
        Params {
            targets: targets.iter().map(|target| target.to_string()).collect(),
            timeout_ms,
            lookup: false,
        }
    }

    // The accepted end keeps the closed listener's port bound, so no other socket is given it while the probe runs.
    fn closed_port(ip: IpAddr) -> io::Result<(SocketAddr, [TcpStream; 2])> {
        let listener = TcpListener::bind((ip, 0))?;
        let closed = listener.local_addr()?;
        let client = TcpStream::connect(closed)?;
        let (server, _) = listener.accept()?;
        drop(listener);
        Ok((closed, [client, server]))
    }

    #[test]
    fn connects_to_a_listener_and_is_refused_by_a_closed_port() {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let open = listener.local_addr().unwrap().to_string();
        let (closed, _held) = closed_port(Ipv4Addr::LOCALHOST.into()).unwrap();
        let closed = closed.to_string();
        let check = check(params(&[&open, &closed], 1000)).unwrap();
        assert_eq!(check.results[0].target, open);
        assert_eq!(check.results[0].outcome, Outcome::Connected);
        assert_eq!(check.results[1].target, closed);
        assert_eq!(check.results[1].outcome, Outcome::Refused);
        assert!(check.lookups.is_empty());
    }

    // The probe's own limit is the bound: a refusal that waited for the SYN to go again would time out.
    #[test]
    fn a_closed_loopback_port_is_refused_at_once() {
        for ip in [
            IpAddr::from(Ipv4Addr::LOCALHOST),
            IpAddr::from(Ipv6Addr::LOCALHOST),
        ] {
            let Ok((closed, _held)) = closed_port(ip) else {
                continue;
            };
            assert_eq!(
                connect(closed, Duration::from_millis(500)),
                (Outcome::Refused, None),
                "{closed}"
            );
        }
    }

    // RFC 5737's documentation range, which nothing answers.
    #[test]
    fn a_silent_target_times_out_within_its_limit() {
        let started = Instant::now();
        let check = check(params(&["192.0.2.1:53"], 200)).unwrap();
        assert!(matches!(
            check.results[0].outcome,
            Outcome::TimedOut | Outcome::Unreachable
        ));
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    #[test]
    fn refuses_what_is_not_a_check() {
        let five = ["127.0.0.1:1"; 5];
        for (targets, timeout) in [
            (&five[..], 1000),
            (&["127.0.0.1:0"][..], 1000),
            (&["0.0.0.0:53"][..], 1000),
            (&["224.0.0.1:53"][..], 1000),
            (&["255.255.255.255:53"][..], 1000),
            (&["example.com:53"][..], 1000),
            (&["127.0.0.1:53"][..], 0),
            (&["127.0.0.1:53"][..], 20_000),
        ] {
            let error = check(params(targets, timeout)).unwrap_err();
            assert_eq!(
                error.code,
                RpcError::INVALID_PARAMS,
                "{targets:?} {timeout}"
            );
        }
        let unknown = serde_json::from_value::<Params>(
            json!({ "targets": [], "timeoutMs": 1000, "lookup": false, "a": 1 }),
        );
        assert!(unknown.is_err());
        assert!(
            serde_json::from_value::<Params>(
                json!({ "targets": ["[::1]:53"], "timeoutMs": 100, "lookup": true })
            )
            .is_ok()
        );
    }

    // A name server on this machine's loopback that answers each query with `rcode`, after a reply with another ID,
    // `padding` bytes longer than the query.
    fn responder(rcode: u8, wrong_id_only: bool, padding: usize) -> SocketAddr {
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        let address = socket.local_addr().unwrap();
        std::thread::spawn(move || {
            let mut query = [0u8; 512];
            let Ok((length, from)) = socket.recv_from(&mut query) else {
                return;
            };
            let mut reply = query[..length].to_vec();
            reply.resize(length + padding, 0);
            reply[2] |= 0x80;
            reply[3] = (reply[3] & 0xF0) | rcode;
            let mut other = reply.clone();
            other[0] ^= 0xFF;
            socket.send_to(&other, from).unwrap();
            if !wrong_id_only {
                socket.send_to(&reply, from).unwrap();
            }
        });
        address
    }

    #[test]
    fn a_name_server_that_answers_is_answered() {
        let lookup = look_up(responder(0, false, 0), Duration::from_secs(2));
        assert_eq!(lookup.outcome, LookupOutcome::Answered);
        assert_eq!(lookup.server, "127.0.0.1");
    }

    // A forwarder can relay a reply longer than RFC 1035's 512 bytes to a query without EDNS.
    #[test]
    fn a_reply_longer_than_512_bytes_is_answered() {
        let lookup = look_up(responder(0, false, 800), Duration::from_secs(2));
        assert_eq!(lookup.outcome, LookupOutcome::Answered);
    }

    #[test]
    fn a_name_server_that_fails_gives_its_response_code() {
        let lookup = look_up(responder(2, false, 0), Duration::from_secs(2));
        assert_eq!(lookup.outcome, LookupOutcome::Failed);
        assert_eq!(lookup.rcode, Some(2));
    }

    #[test]
    fn a_reply_to_another_query_is_ignored() {
        let lookup = look_up(responder(0, true, 0), Duration::from_millis(300));
        assert_eq!(lookup.outcome, LookupOutcome::TimedOut);
    }

    #[test]
    fn a_silent_server_fails_within_the_lookup_budget() {
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        let started = Instant::now();
        let lookup = look_up(socket.local_addr().unwrap(), Duration::from_millis(100));
        assert_eq!(lookup.outcome, LookupOutcome::TimedOut);
        assert!(started.elapsed() < Duration::from_secs(1));
    }

    // The host's slowest fallback answer comes 5.25 s into the 6 s readiness budget; here the same share of a shorter
    // one.
    #[test]
    fn a_delayed_fallback_answer_is_received_within_readiness_budget() {
        let budget = Duration::from_secs(2);
        let socket = UdpSocket::bind("127.0.0.1:0").unwrap();
        socket.set_read_timeout(Some(budget)).unwrap();
        let address = socket.local_addr().unwrap();
        let responder = std::thread::spawn(move || {
            let mut bytes = [0u8; 512];
            let (length, from) = socket.recv_from(&mut bytes).unwrap();
            std::thread::sleep(budget * 7 / 8);
            bytes[2] |= 0x80;
            socket.send_to(&bytes[..length], from).unwrap();
        });
        let started = Instant::now();
        let lookup = look_up(address, budget);
        assert_eq!(lookup.outcome, LookupOutcome::Answered);
        assert!(started.elapsed() < budget);
        responder.join().unwrap();
    }

    #[test]
    fn the_query_asks_for_the_root_zones_name_servers() {
        let query = query(0xABCD);
        assert_eq!(&query[..4], &[0xAB, 0xCD, 0x01, 0x00]);
        assert_eq!(&query[4..6], &[0, 1]);
        assert_eq!(&query[12..], &[0, 0, 2, 0, 1]);
        assert_eq!(
            response_code(&[0xAB, 0xCD, 0x81, 0x83, 0, 0, 0, 0, 0, 0, 0, 0], 0xABCD),
            Some(3)
        );
        assert_eq!(
            response_code(&[0xAB, 0xCD, 0x01, 0x80, 0, 0, 0, 0, 0, 0, 0, 0], 0xABCD),
            None
        );
    }

    #[test]
    fn reads_the_name_servers_of_resolv_conf() {
        let contents = "# generated\n; also a comment\nsearch example.com\noptions ndots:1\nnameserver 192.168.64.1\n  nameserver   2001:db8::1\nnameserver fe80::1%en0\nnameserver 10.0.0.2\nnameserver 10.0.0.3\n";
        assert_eq!(
            resolv_conf_servers(contents),
            vec![
                "192.168.64.1".parse::<IpAddr>().unwrap(),
                "2001:db8::1".parse().unwrap(),
                "10.0.0.2".parse().unwrap(),
            ]
        );
    }

    #[test]
    fn leaves_out_the_placeholders_windows_lists() {
        assert!(is_placeholder("fec0:0:0:ffff::1".parse().unwrap()));
        assert!(!is_placeholder("2001:db8::1".parse().unwrap()));
        assert!(!is_placeholder("192.168.64.1".parse().unwrap()));
    }
}
