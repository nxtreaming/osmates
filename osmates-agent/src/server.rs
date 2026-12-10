use std::io::{Read, Write};
use std::panic::{self, AssertUnwindSafe};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::process::PROCESSES;
use crate::protocol::{self, NoParams, Request, RpcError};
use crate::tunnel::TUNNELS;
use crate::update::{HangUp, Updates};
use crate::{
    accessibility, app_windows, apps, bitlocker, clipboard, clock, device, disks, display,
    dragdrop, files, grow, host, info, keyboard, locale, logon, network, power, rosetta, session,
    share, trust, usb,
};

pub const MAX_IN_FLIGHT: usize = 64;

#[cfg(all(test, unix))]
const METHODS: &[&str] = &[
    "process/start",
    "process/input",
    "process/output",
    "process/wait",
    "process/signal",
    "process/release",
    "file/read",
    "file/write",
    "file/stat",
    "file/digest",
    "disk/flush",
    "clock/set",
    "power/off",
    "guest/info",
    "network/check",
    "session/state",
    "login/focus",
    "clipboard/watch",
    "clipboard/read",
    "clipboard/write",
    "clipboard/set",
    "display/set",
    "display/layout",
    "display/watch",
    "display/arrange",
    "drop/files",
    "drag/files",
    "drag/ready",
    "accessibility/tree",
    "accessibility/act",
    "windows/watch",
    "windows/arrange",
    "windows/act",
    "apps/list",
    "apps/icon",
    "apps/open",
    "tunnel/open",
    "tunnel/send",
    "tunnel/read",
    "tunnel/close",
    "share/mount",
    "share/replay",
    "disk/grow",
    "usb/controllers",
    "keyboard/layout",
    "rosetta/register",
    "host/next",
    "host/answer",
    "host/notice",
    "locale/get",
    "locale/set",
    "trust/set",
    "bitlocker/status",
    "bitlocker/suspend",
    "bitlocker/resume",
    "device/drivers",
    "device/install",
    "device/stop",
    "device/start",
    "update/write",
    "update/apply",
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    "capture/open",
    #[cfg(target_os = "linux")]
    "input/open",
    #[cfg(target_os = "linux")]
    "dns/open",
];

// Part of the bootstrap, so it ignores fields it does not know, as update/write and update/apply do (ADR-0040).
#[derive(Debug, Deserialize)]
struct HelloParams {
    version: u32,
}

// A hello of any version opens the update methods, which every build of the agent takes (ADR-0040); the others need
// a version the agent serves.
#[derive(Debug, Clone, Copy, PartialEq, PartialOrd)]
enum Greeting {
    None,
    Bootstrap,
    Full,
}

// The Windows serial port's and the macOS set-up's, which carry no capture.
#[cfg(any(windows, target_os = "macos", test))]
pub fn serve(
    updates: &'static Updates,
    reader: impl Read,
    writer: impl Write + Send + 'static,
    hang_up: HangUp,
) {
    serve_with(updates, reader, writer, hang_up, None);
}

// A vsock connection, which `capture/open` may turn into a capture connection (ADR-0174), `input/open` into the
// machine's keyboard and tablet (ADR-0175), and `dns/open` into the guest's DNS (ADR-0015).
#[cfg(unix)]
pub fn serve_vsock(
    updates: &'static Updates,
    connection: std::fs::File,
    writer: std::fs::File,
    hang_up: HangUp,
) {
    let capture = connection.try_clone().ok();
    serve_with(updates, connection, writer, hang_up, capture);
}

#[cfg(unix)]
type CaptureEnd = std::fs::File;
#[cfg(not(unix))]
type CaptureEnd = ();

fn serve_with(
    updates: &'static Updates,
    reader: impl Read,
    writer: impl Write + Send + 'static,
    hang_up: HangUp,
    capture: Option<CaptureEnd>,
) {
    let Some(connection) = updates.open(hang_up) else {
        return;
    };
    clipboard::STAGES.open(connection);
    serve_connection(updates, connection, reader, writer, capture);
    clipboard::STAGES.close(connection);
    // A request this connection took and did not answer waits for a newer connection's notice (ADR-0131).
    host::HOST.closed(connection);
    updates.close(connection);
}

fn serve_connection(
    updates: &'static Updates,
    connection: u64,
    mut reader: impl Read,
    writer: impl Write + Send + 'static,
    #[cfg_attr(
        not(any(target_os = "linux", target_os = "macos")),
        allow(unused_mut, unused_variables)
    )]
    mut capture: Option<CaptureEnd>,
) {
    let writer = Arc::new(Mutex::new(writer));
    let in_flight = Arc::new(AtomicUsize::new(0));
    let mut greeting = Greeting::None;
    loop {
        let message = match protocol::read_message(&mut reader) {
            Ok(Some(message)) => message,
            Ok(None) => return,
            Err(error) => {
                eprintln!("Closing a connection: {error}");
                return;
            }
        };
        let request: Request = match serde_json::from_slice(&message.json) {
            Ok(request) => request,
            Err(error) => {
                let code = if serde_json::from_slice::<Value>(&message.json).is_ok() {
                    RpcError::INVALID_REQUEST
                } else {
                    RpcError::PARSE_ERROR
                };
                send(
                    &writer,
                    &Value::Null,
                    &Err(RpcError::new(code, error.to_string())),
                );
                continue;
            }
        };
        // Notifications get no response, and the agent defines none.
        let Some(id) = request.id else { continue };
        if request.jsonrpc != "2.0" {
            send(
                &writer,
                &id,
                &Err(RpcError::new(
                    RpcError::INVALID_REQUEST,
                    "jsonrpc must be \"2.0\"",
                )),
            );
            continue;
        }
        if request.method == "hello" {
            let outcome = hello(updates, request.params);
            let answered = match &outcome {
                Ok(_) => Greeting::Full,
                Err(error) if error.code == RpcError::UNSUPPORTED_VERSION => Greeting::Bootstrap,
                Err(_) => Greeting::None,
            };
            if answered > greeting {
                greeting = answered;
            }
            if greeting > Greeting::None {
                updates.greeted();
            }
            send(&writer, &id, &outcome.map(|result| (result, Vec::new())));
            continue;
        }
        if greeting == Greeting::None {
            send(
                &writer,
                &id,
                &Err(RpcError::new(RpcError::HELLO_REQUIRED, "send hello first")),
            );
            continue;
        }
        // Inline, so that the chunks of an update arrive in order.
        match request.method.as_str() {
            "update/write" => {
                let outcome = serde_json::from_value(request.params)
                    .map_err(RpcError::from)
                    .and_then(|params| updates.write(connection, params, &message.data));
                send(&writer, &id, &done(outcome));
                continue;
            }
            "update/apply" => {
                let outcome = if message.data.is_empty() {
                    serde_json::from_value(request.params)
                        .map_err(RpcError::from)
                        .and_then(|params| updates.apply(connection, params))
                } else {
                    Err(RpcError::invalid_params("\"update/apply\" takes no bytes"))
                };
                match outcome {
                    Ok(handover) => {
                        send(&writer, &id, &Ok((json!({}), Vec::new())));
                        handover.start();
                        return;
                    }
                    Err(error) => send(&writer, &id, &Err(error)),
                }
                continue;
            }
            _ => {}
        }
        if greeting != Greeting::Full {
            send(
                &writer,
                &id,
                &Err(RpcError::new(
                    RpcError::HELLO_REQUIRED,
                    "send hello with a version the agent serves",
                )),
            );
            continue;
        }
        // Inline: once it answers, the connection carries capture messages for the rest of its life.
        #[cfg(any(target_os = "linux", target_os = "macos"))]
        if request.method == "capture/open" {
            let outcome = serde_json::from_value(request.params)
                .map_err(RpcError::from)
                .and_then(crate::capture::Open::checked)
                .and_then(|open| {
                    if !message.data.is_empty() {
                        Err(RpcError::invalid_params("\"capture/open\" takes no bytes"))
                    } else if in_flight.load(Ordering::SeqCst) > 0 {
                        Err(RpcError::new(
                            RpcError::BUSY,
                            "a capture connection opens with no other request in progress",
                        ))
                    } else {
                        capture.take().map(|end| (open, end)).ok_or_else(|| {
                            RpcError::new(
                                RpcError::UNAVAILABLE,
                                "only a vsock connection carries a capture",
                            )
                        })
                    }
                });
            match outcome {
                Ok((open, end)) => {
                    send(&writer, &id, &Ok((json!({}), Vec::new())));
                    crate::capture::run(end, &open);
                    return;
                }
                Err(error) => send(&writer, &id, &Err(error)),
            }
            continue;
        }
        // Inline as well: once it answers, the connection carries input events for the rest of its life.
        #[cfg(target_os = "linux")]
        if request.method == "input/open" {
            let outcome = serde_json::from_value::<crate::input::OpenParams>(request.params)
                .map_err(RpcError::from)
                .and_then(|_| {
                    if !message.data.is_empty() {
                        Err(RpcError::invalid_params("\"input/open\" takes no bytes"))
                    } else if in_flight.load(Ordering::SeqCst) > 0 {
                        Err(RpcError::new(
                            RpcError::BUSY,
                            "an input connection opens with no other request in progress",
                        ))
                    } else if capture.is_none() {
                        Err(RpcError::new(
                            RpcError::UNAVAILABLE,
                            "only a vsock connection carries input",
                        ))
                    } else {
                        crate::input::claim()
                    }
                });
            match outcome {
                Ok(claim) => {
                    if let Some(end) = capture.take() {
                        send(&writer, &id, &Ok((json!({}), Vec::new())));
                        crate::input::run(claim, end);
                        return;
                    }
                }
                Err(error) => send(&writer, &id, &Err(error)),
            }
            continue;
        }
        // Inline too: once it answers, the connection carries DNS messages for the rest of its life.
        #[cfg(target_os = "linux")]
        if request.method == "dns/open" {
            let outcome = serde_json::from_value::<crate::dns::OpenParams>(request.params)
                .map_err(RpcError::from)
                .and_then(|_| {
                    if !message.data.is_empty() {
                        Err(RpcError::invalid_params("\"dns/open\" takes no bytes"))
                    } else if in_flight.load(Ordering::SeqCst) > 0 {
                        Err(RpcError::new(
                            RpcError::BUSY,
                            "a DNS connection opens with no other request in progress",
                        ))
                    } else if capture.is_none() {
                        Err(RpcError::new(
                            RpcError::UNAVAILABLE,
                            "only a vsock connection carries DNS",
                        ))
                    } else {
                        crate::dns::claim()
                    }
                });
            match outcome {
                Ok(claim) => {
                    if let Some(end) = capture.take() {
                        send(&writer, &id, &Ok((json!({}), Vec::new())));
                        crate::dns::run(claim, end);
                        return;
                    }
                }
                Err(error) => send(&writer, &id, &Err(error)),
            }
            continue;
        }
        if in_flight.fetch_add(1, Ordering::SeqCst) >= MAX_IN_FLIGHT {
            in_flight.fetch_sub(1, Ordering::SeqCst);
            let message = format!("{MAX_IN_FLIGHT} requests are already in progress");
            send(&writer, &id, &Err(RpcError::new(RpcError::BUSY, message)));
            continue;
        }
        let writer = Arc::clone(&writer);
        let in_flight = Arc::clone(&in_flight);
        thread::spawn(move || {
            let outcome = panic::catch_unwind(AssertUnwindSafe(|| {
                dispatch(&request.method, request.params, &message.data, connection)
            }))
            .unwrap_or_else(|_| Err(RpcError::new(RpcError::INTERNAL_ERROR, "the agent failed")));
            send(&writer, &id, &outcome);
            in_flight.fetch_sub(1, Ordering::SeqCst);
            // launchd or systemd ends the agent as the guest shuts down, so the answer goes out first (ADR-0073).
            #[cfg(unix)]
            if request.method == "power/off" && outcome.is_ok() {
                power::shut_down();
            }
        });
    }
}

// The identity comes with every answer, so that a host of another build can tell this one apart (ADR-0040).
fn hello(updates: &Updates, params: Value) -> Result<Value, RpcError> {
    let params: HelloParams = serde_json::from_value(params)?;
    let identity = updates.identity();
    if !protocol::VERSIONS.contains(&params.version) {
        return Err(RpcError {
            code: RpcError::UNSUPPORTED_VERSION,
            message: format!("protocol version {} is not supported", params.version),
            data: Some(json!({ "identity": identity })),
        });
    }
    Ok(json!({
        "version": params.version,
        "identity": identity,
    }))
}

// A method's result, and the bytes that go with it.
type Answer = Result<(Value, Vec<u8>), RpcError>;

// The connection's own stage holds what clipboard/write stages for its clipboard/set, and its number names the host
// connection that took a program's request (ADR-0131).
fn dispatch(method: &str, params: Value, data: &[u8], connection: u64) -> Answer {
    if !data.is_empty()
        && !matches!(
            method,
            "process/input" | "file/write" | "clipboard/write" | "tunnel/send" | "trust/set"
        )
    {
        return Err(RpcError::invalid_params(format!(
            "\"{method}\" takes no bytes"
        )));
    }
    match method {
        "process/start" => answer(PROCESSES.start(serde_json::from_value(params)?)),
        "process/input" => answer(PROCESSES.input(serde_json::from_value(params)?, data)),
        "process/output" => answer_with(PROCESSES.output(serde_json::from_value(params)?)),
        "process/wait" => answer(PROCESSES.wait(serde_json::from_value(params)?)),
        "process/signal" => done(PROCESSES.signal(serde_json::from_value(params)?)),
        "process/release" => done(PROCESSES.release(serde_json::from_value(params)?)),
        "file/read" => answer_with(files::read(serde_json::from_value(params)?)),
        "file/write" => done(files::write(serde_json::from_value(params)?, data)),
        "file/stat" => answer(files::stat(serde_json::from_value(params)?)),
        "file/digest" => answer(files::digest(serde_json::from_value(params)?)),
        "disk/flush" => no_params(params).and_then(|()| done(disks::flush())),
        "clock/set" => done(clock::set(serde_json::from_value(params)?)),
        "power/off" => no_params(params).and_then(|()| done(power::off())),
        "guest/info" => no_params(params).and_then(|()| answer(info::read())),
        "network/check" => answer(network::check(serde_json::from_value(params)?)),
        "session/state" => no_params(params).and_then(|()| answer(session::read())),
        "login/focus" => answer(logon::focus(serde_json::from_value(params)?)),
        "clipboard/watch" => answer(clipboard::watch(serde_json::from_value(params)?)),
        "clipboard/read" => answer_with(clipboard::read(serde_json::from_value(params)?)),
        "clipboard/write" => done(clipboard::write(
            connection,
            serde_json::from_value(params)?,
            data,
        )),
        "clipboard/set" => answer(clipboard::set(connection, serde_json::from_value(params)?)),
        "display/set" => answer(display::set(serde_json::from_value(params)?)),
        "display/layout" => no_params(params).and_then(|()| answer(display::layout())),
        "display/watch" => answer(display::watch(serde_json::from_value(params)?)),
        "display/arrange" => answer(display::arrange(serde_json::from_value(params)?)),
        "drop/files" => answer(dragdrop::files(serde_json::from_value(params)?)),
        "drag/files" => answer(dragdrop::take(serde_json::from_value(params)?)),
        "drag/ready" => answer(dragdrop::ready(serde_json::from_value(params)?)),
        "accessibility/tree" => answer(accessibility::tree(serde_json::from_value(params)?)),
        "accessibility/act" => answer(accessibility::act(serde_json::from_value(params)?)),
        "windows/watch" => answer(app_windows::watch(serde_json::from_value(params)?)),
        "windows/arrange" => answer(app_windows::arrange(serde_json::from_value(params)?)),
        "windows/act" => answer(app_windows::act(serde_json::from_value(params)?)),
        "apps/list" => answer(apps::list(serde_json::from_value(params)?)),
        "apps/icon" => answer_with(apps::icon(serde_json::from_value(params)?)),
        "apps/open" => done(apps::open(serde_json::from_value(params)?)),
        "tunnel/open" => answer(TUNNELS.open(serde_json::from_value(params)?)),
        "tunnel/send" => answer(TUNNELS.send(serde_json::from_value(params)?, data)),
        "tunnel/read" => answer_with(TUNNELS.read(serde_json::from_value(params)?)),
        "tunnel/close" => done(TUNNELS.close(serde_json::from_value(params)?)),
        "share/mount" => answer(share::mount(serde_json::from_value(params)?)),
        "share/replay" => answer(share::replay(serde_json::from_value(params)?)),
        "disk/grow" => answer(grow::grow(serde_json::from_value(params)?)),
        "usb/controllers" => no_params(params).and_then(|()| answer(usb::controllers())),
        "keyboard/layout" => no_params(params).and_then(|()| answer(keyboard::layout())),
        "rosetta/register" => answer(rosetta::register(serde_json::from_value(params)?)),
        "host/next" => answer(host::next(
            &host::HOST,
            connection,
            serde_json::from_value(params)?,
        )),
        "host/answer" => answer(host::answer(
            &host::HOST,
            connection,
            serde_json::from_value(params)?,
        )),
        "host/notice" => done(host::notice(&host::HOST, serde_json::from_value(params)?)),
        "locale/get" => no_params(params).and_then(|()| answer(locale::read())),
        "locale/set" => answer(locale::write(serde_json::from_value(params)?)),
        "trust/set" => answer(trust::set(serde_json::from_value(params)?, data)),
        "bitlocker/status" => no_params(params).and_then(|()| answer(bitlocker::status())),
        "bitlocker/suspend" => answer(bitlocker::suspend(serde_json::from_value(params)?)),
        "bitlocker/resume" => no_params(params).and_then(|()| answer(bitlocker::resume())),
        "device/drivers" => answer(device::drivers(serde_json::from_value(params)?)),
        "device/install" => answer(device::install(serde_json::from_value(params)?)),
        "device/stop" => answer(device::stop(serde_json::from_value(params)?)),
        "device/start" => answer(device::start(serde_json::from_value(params)?)),
        _ => Err(RpcError::new(
            RpcError::METHOD_NOT_FOUND,
            format!("there is no method \"{method}\""),
        )),
    }
}

// Absent, null or empty: a field the method does not define is refused, as for every other method (ADR-0041).
fn no_params(params: Value) -> Result<(), RpcError> {
    if !params.is_null() {
        let NoParams {} = serde_json::from_value(params)?;
    }
    Ok(())
}

fn answer(outcome: Result<impl Serialize, RpcError>) -> Answer {
    Ok((serde_json::to_value(outcome?)?, Vec::new()))
}

fn answer_with(outcome: Result<(impl Serialize, Vec<u8>), RpcError>) -> Answer {
    let (result, data) = outcome?;
    Ok((serde_json::to_value(result)?, data))
}

fn done(outcome: Result<(), RpcError>) -> Answer {
    outcome.map(|()| (json!({}), Vec::new()))
}

fn send(writer: &Mutex<impl Write>, id: &Value, outcome: &Answer) {
    let (response, data) = match outcome {
        Ok((result, data)) => (protocol::response(id, &Ok(result.clone())), data.as_slice()),
        Err(error) => (protocol::response(id, &Err(error.clone())), &[][..]),
    };
    let mut writer = writer.lock().expect("the writer lock is never poisoned");
    if let Err(error) = protocol::write_message(&mut *writer, &response, data) {
        eprintln!("Cannot send a response: {error}");
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::identity::Identity;
    use crate::update::tests::{FakeReplace, directory, updates};
    use std::net::Shutdown;
    use std::os::unix::net::UnixStream;

    struct Host {
        stream: UnixStream,
        next_id: u64,
    }

    fn agent() -> &'static Updates {
        static NEXT: AtomicUsize = AtomicUsize::new(0);
        let name = format!("server-{}", NEXT.fetch_add(1, Ordering::SeqCst));
        updates(&name, Arc::default())
    }

    impl Host {
        fn connect() -> Host {
            Host::connect_to(agent())
        }

        fn connect_to(updates: &'static Updates) -> Host {
            let (host, agent) = UnixStream::pair().unwrap();
            let writer = agent.try_clone().unwrap();
            let hang_up = agent.try_clone().unwrap();
            thread::spawn(move || {
                serve(
                    updates,
                    agent,
                    writer,
                    Box::new(move || {
                        let _ = hang_up.shutdown(Shutdown::Both);
                    }),
                )
            });
            Host {
                stream: host,
                next_id: 1,
            }
        }

        fn send(&mut self, method: &str, params: Value) -> u64 {
            self.send_with(method, params, b"")
        }

        fn send_with(&mut self, method: &str, params: Value, data: &[u8]) -> u64 {
            let id = self.next_id;
            self.next_id += 1;
            let request = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
            let request = serde_json::to_vec(&request).unwrap();
            protocol::write_message(&mut self.stream, &request, data).unwrap();
            id
        }

        // The response and the bytes that came with it.
        fn receive(&mut self) -> (Value, Vec<u8>) {
            let message = protocol::read_message(&mut self.stream).unwrap().unwrap();
            (serde_json::from_slice(&message.json).unwrap(), message.data)
        }

        fn call(&mut self, method: &str, params: Value) -> Value {
            self.call_with(method, params, b"").0
        }

        fn call_with(&mut self, method: &str, params: Value, data: &[u8]) -> (Value, Vec<u8>) {
            let id = self.send_with(method, params, data);
            let (response, data) = self.receive();
            assert_eq!(response["id"], id);
            (response, data)
        }
    }

    fn sleeping(host: &mut Host) -> String {
        let response = host.call(
            "process/start",
            json!({ "id": crate::process::test_id(), "argv": ["sleep", "30"] }),
        );
        response["result"]["process"].as_str().unwrap().to_string()
    }

    #[test]
    fn hello_comes_first_and_opens_every_method() {
        let mut host = Host::connect();
        let response = host.call("guest/info", json!({}));
        assert_eq!(response["error"]["code"], RpcError::HELLO_REQUIRED);
        let response = host.call("update/write", json!({ "offset": 0 }));
        assert_eq!(response["error"]["code"], RpcError::HELLO_REQUIRED);

        let response = host.call("hello", json!({ "version": 2 }));
        assert_eq!(response["result"]["version"], 2);
        for method in [
            "tunnel/open",
            "tunnel/send",
            "tunnel/read",
            "tunnel/close",
            "share/mount",
            "share/replay",
            "disk/grow",
            "usb/controllers",
            "keyboard/layout",
            "rosetta/register",
            "locale/get",
            "locale/set",
            "login/focus",
            "trust/set",
            "drag/ready",
            "bitlocker/status",
            "bitlocker/suspend",
            "bitlocker/resume",
            "device/drivers",
            "device/install",
            "device/stop",
            "device/start",
            "windows/watch",
            "windows/arrange",
            "windows/act",
            "apps/list",
            "apps/icon",
            "apps/open",
            "display/layout",
            "display/watch",
            "display/arrange",
        ] {
            assert!(METHODS.contains(&method), "{method}");
        }
        let captures = cfg!(any(target_os = "linux", target_os = "macos"));
        let linux = cfg!(target_os = "linux");
        assert_eq!(METHODS.contains(&"capture/open"), captures);
        assert_eq!(METHODS.contains(&"input/open"), linux);
        assert_eq!(METHODS.contains(&"dns/open"), linux);
        assert_eq!(
            METHODS.len(),
            61 + usize::from(captures) + 2 * usize::from(linux)
        );
        for method in METHODS {
            let response = host.call(method, json!({ "process": "0123456789abcdef" }));
            assert_ne!(
                response["error"]["code"],
                RpcError::METHOD_NOT_FOUND,
                "{method}"
            );
        }
    }

    // The extra field sorts first, and each call is otherwise refused for another reason, so that nothing runs if
    // the field were taken.
    #[test]
    fn every_method_refuses_unknown_fields() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2, "a": 1 }));
        let process = "0123456789abcdef";
        let calls = [
            ("process/start", json!({ "argv": "true" })),
            ("process/input", json!({ "process": 1 })),
            ("process/output", json!({ "process": 1 })),
            ("process/wait", json!({ "process": 1 })),
            (
                "process/signal",
                json!({ "process": process, "signal": "none" }),
            ),
            ("process/release", json!({ "process": 1 })),
            ("file/read", json!({ "path": 1 })),
            ("file/write", json!({ "path": 1 })),
            ("file/stat", json!({ "path": 1 })),
            ("file/digest", json!({ "path": 1 })),
            ("disk/flush", json!({})),
            ("clock/set", json!({ "seconds": "now" })),
            ("power/off", json!({})),
            ("guest/info", json!({})),
            ("network/check", json!({ "targets": "all" })),
            ("session/state", json!({})),
            ("login/focus", json!({ "waitMs": "soon" })),
            ("clipboard/watch", json!({ "after": "now" })),
            ("clipboard/read", json!({ "part": 1 })),
            ("clipboard/write", json!({ "stage": "next" })),
            ("clipboard/set", json!({ "origin": 1 })),
            ("display/set", json!({ "width": "wide" })),
            ("display/layout", json!({})),
            ("display/watch", json!({ "after": "now" })),
            ("display/arrange", json!({ "units": "inches" })),
            (
                "drop/files",
                json!({ "paths": [r"C:\a"], "x": 1, "y": 1, "button": 1 }),
            ),
            ("drag/files", json!({ "x": 1, "y": 1, "button": 1 })),
            ("drag/ready", json!({})),
            ("accessibility/tree", json!({ "scope": "window" })),
            ("accessibility/act", json!({ "ref": 1 })),
            ("windows/watch", json!({ "after": "now" })),
            ("windows/arrange", json!({ "order": "front" })),
            ("windows/act", json!({ "handle": "one" })),
            ("apps/list", json!({ "after": 1 })),
            ("apps/icon", json!({ "id": 1 })),
            ("apps/open", json!({ "id": 1 })),
            ("tunnel/open", json!({ "id": 1 })),
            ("tunnel/send", json!({ "tunnel": 1 })),
            ("tunnel/read", json!({ "tunnel": 1 })),
            ("tunnel/close", json!({ "tunnel": 1 })),
            ("share/mount", json!({ "generation": 1 })),
            ("share/replay", json!({ "items": 1 })),
            ("disk/grow", json!({ "diskSize": "large" })),
            ("usb/controllers", json!({})),
            ("keyboard/layout", json!({})),
            ("rosetta/register", json!({ "again": "yes" })),
            ("host/next", json!({ "waitMs": "soon" })),
            ("host/answer", json!({ "id": 1 })),
            ("host/notice", json!({ "notice": 1 })),
            ("locale/get", json!({})),
            ("locale/set", json!({ "timeZone": 1 })),
            ("trust/set", json!({ "approve": "yes" })),
            ("bitlocker/status", json!({})),
            ("bitlocker/suspend", json!({ "reboots": "one" })),
            ("bitlocker/resume", json!({})),
            ("device/drivers", json!({ "id": 1 })),
            ("device/install", json!({ "id": 1 })),
            ("device/stop", json!({ "id": 1 })),
            ("device/start", json!({ "id": 1 })),
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            ("capture/open", json!({ "interval_ms": "fast" })),
            #[cfg(target_os = "linux")]
            ("input/open", json!({})),
            #[cfg(target_os = "linux")]
            ("dns/open", json!({})),
        ];
        assert_eq!(calls.len(), METHODS.len() - 2);
        for (method, mut params) in calls {
            params["a"] = json!(1);
            let response = host.call(method, params);
            assert_eq!(
                response["error"]["code"],
                RpcError::INVALID_PARAMS,
                "{method}"
            );
            let message = response["error"]["message"].as_str().unwrap();
            assert!(
                message.starts_with("unknown field `a`"),
                "{method}: {message}"
            );
        }
        for method in ["disk/flush", "guest/info", "session/state"] {
            assert!(
                host.call(method, Value::Null)["result"].is_object(),
                "{method}"
            );
            assert!(
                host.call(method, json!({}))["result"].is_object(),
                "{method}"
            );
            let response = host.call(method, json!(1));
            assert_eq!(
                response["error"]["code"],
                RpcError::INVALID_PARAMS,
                "{method}"
            );
        }
    }

    // tunnel/send carries the bytes, and tunnel/read answers with them (ADR-0084).
    #[test]
    fn a_tunnel_carries_bytes_both_ways() {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let tunnel = "c000000000000001";
        let opened = host.call(
            "tunnel/open",
            json!({ "id": tunnel, "transport": "tcp", "address": "localhost", "port": port, "timeoutMs": 1000 }),
        );
        assert_eq!(opened["result"]["address"], "127.0.0.1");
        let (mut peer, _) = listener.accept().unwrap();
        let (sent, _) = host.call_with(
            "tunnel/send",
            json!({ "tunnel": tunnel, "offset": 0, "close": true }),
            b"ping",
        );
        assert_eq!(sent["result"]["taken"], 4);
        assert!(sent["result"]["room"].as_u64().is_some());
        let mut received = Vec::new();
        std::io::Read::read_to_end(&mut peer, &mut received).unwrap();
        assert_eq!(received, b"ping");
        std::io::Write::write_all(&mut peer, b"pong").unwrap();
        drop(peer);
        let mut data = Vec::new();
        loop {
            let (answer, bytes) = host.call_with(
                "tunnel/read",
                json!({ "tunnel": tunnel, "offset": data.len(), "max": 1024, "waitMs": 5000 }),
                b"",
            );
            data.extend(bytes);
            if answer["result"]["end"] == "eof" {
                break;
            }
        }
        assert_eq!(data, b"pong");
        let closed = host.call("tunnel/close", json!({ "tunnel": tunnel }));
        assert_eq!(closed["result"], json!({}));
        let read = host.call(
            "tunnel/read",
            json!({ "tunnel": tunnel, "offset": 4, "max": 1024 }),
        );
        assert_eq!(read["error"]["code"], RpcError::NO_SUCH_TUNNEL);
    }

    #[test]
    fn power_off_takes_no_parameters() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let response = host.call("power/off", json!(1));
        assert_eq!(response["error"]["code"], RpcError::INVALID_PARAMS);
    }

    // A message of the bootstrap may gain optional fields, which an agent ignores (ADR-0040).
    #[test]
    fn the_bootstrap_ignores_unknown_fields() {
        let mut host = Host::connect();
        let response = host.call("hello", json!({ "version": 2, "later": true }));
        assert_eq!(response["result"]["version"], 2);
        let (response, _) =
            host.call_with("update/write", json!({ "offset": 0, "later": true }), b"x");
        assert_eq!(response["result"], json!({}));
    }

    #[test]
    fn hello_identifies_the_agent() {
        let updates = Box::leak(Box::new(Updates::new(
            Identity::current(),
            directory("identity"),
            Box::new(Arc::new(FakeReplace::default())),
        )));
        let mut host = Host::connect_to(updates);

        let identity = &host.call("hello", json!({ "version": 2 }))["result"]["identity"];

        let executable = std::fs::read(std::env::current_exe().unwrap()).unwrap();
        let build = crate::identity::hex(&<sha2::Sha256 as sha2::Digest>::digest(&executable));
        assert_eq!(
            *identity,
            json!({
                "version": env!("CARGO_PKG_VERSION"),
                "build": build,
                "os": std::env::consts::OS,
                "arch": std::env::consts::ARCH,
            })
        );
    }

    #[test]
    fn an_unsupported_hello_still_identifies_and_opens_update() {
        let mut host = Host::connect();

        let response = host.call("hello", json!({ "version": 99 }));
        assert_eq!(response["error"]["code"], RpcError::UNSUPPORTED_VERSION);
        assert_eq!(response["error"]["data"]["identity"]["version"], "0.2.0");

        let response = host.call("process/start", json!({ "argv": ["true"] }));
        assert_eq!(response["error"]["code"], RpcError::HELLO_REQUIRED);
        let (response, _) = host.call_with("update/write", json!({ "offset": 0 }), b"x");
        assert_eq!(response["result"], json!({}));
    }

    // The host's hello answered, even with -32002, is what keeps a new Windows agent in place.
    #[test]
    fn an_answered_hello_commits_the_update() {
        let replace = Arc::new(FakeReplace::default());
        let agent = updates("server-commit", Arc::clone(&replace));

        Host::connect_to(agent).call("hello", json!({ "version": 99 }));
        assert_eq!(replace.committed.load(Ordering::SeqCst), 1);
        Host::connect_to(agent).call("hello", json!({ "version": 2 }));
        assert_eq!(replace.committed.load(Ordering::SeqCst), 1);

        let unanswered = Arc::new(FakeReplace::default());
        let mut host = Host::connect_to(updates("server-no-commit", Arc::clone(&unanswered)));
        let response = host.call("hello", json!({ "version": "two" }));
        assert_eq!(response["error"]["code"], RpcError::INVALID_PARAMS);
        assert_eq!(unanswered.committed.load(Ordering::SeqCst), 0);
    }

    #[test]
    fn applying_an_update_ends_the_connection() {
        let replace = Arc::new(FakeReplace::default());
        let updates = updates("server-apply", Arc::clone(&replace));
        let mut host = Host::connect_to(updates);
        let mut other = Host::connect_to(updates);
        host.call("hello", json!({ "version": 2 }));
        other.call("hello", json!({ "version": 2 }));

        host.call_with("update/write", json!({ "offset": 0 }), b"agent");
        let response = host.call(
            "update/apply",
            json!({
                "size": 5,
                "sha256": "d4f0bc5a29de06b510f9aa428f1eedba926012b591fef7a518e776a7c9bd1824",
                "build": "b".repeat(64),
            }),
        );

        assert_eq!(response["result"], json!({}));
        assert!(protocol::read_message(&mut host.stream).unwrap().is_none());
        assert!(protocol::read_message(&mut other.stream).unwrap().is_none());
        updates.wait_until_serving();
        assert_eq!(replace.replaced.load(Ordering::SeqCst), 1);
    }

    // The messages of osmates-agent/tests/fixtures/bootstrap.json stay as they are from the first release on, and the
    // host's GuestAgentChannelTests read the same file (ADR-0040).
    #[test]
    fn keeps_the_bootstrap() {
        let fixture: Value =
            serde_json::from_str(include_str!("../tests/fixtures/bootstrap.json")).unwrap();
        let identity = Identity {
            failed_update: None,
            ..serde_json::from_value(fixture["identity"].clone()).unwrap()
        };
        for conversation in fixture["conversations"].as_array().unwrap() {
            let directory = directory(&format!("bootstrap-{}", conversation["name"]));
            std::fs::write(
                directory.join(crate::update::FAILURE_RECORD),
                serde_json::to_vec(&fixture["failureRecord"]).unwrap(),
            )
            .unwrap();
            let updates: &'static Updates = Box::leak(Box::new(Updates::new(
                identity.clone(),
                directory,
                Box::new(Arc::new(FakeReplace::default())),
            )));
            let mut hosts = std::collections::BTreeMap::new();
            for frame in conversation["frames"].as_array().unwrap() {
                let json = frame["json"].as_str().unwrap().as_bytes();
                let data = from_hex(frame["data"].as_str().unwrap());
                let mut header = Vec::new();
                protocol::write_message(&mut header, json, &data).unwrap();
                assert_eq!(
                    crate::identity::hex(&header[..8]),
                    frame["header"],
                    "{frame}"
                );

                let connection = frame["connection"].as_u64().unwrap_or(1);
                let host = hosts
                    .entry(connection)
                    .or_insert_with(|| Host::connect_to(updates));
                if frame["from"] == "host" {
                    protocol::write_message(&mut host.stream, json, &data).unwrap();
                } else {
                    let (actual, actual_data) = host.receive();
                    let expected: Value = serde_json::from_slice(json).unwrap();
                    assert_contains(&actual, &expected);
                    assert_eq!(actual_data, data);
                }
            }
        }
    }

    // The channels of the bootstrap: the vsock port, and the serial port's product string, by which the Windows agent
    // finds the port whatever its IDs (ADR-0057). GuestAgentChannelTests and the engine's tests read them too.
    #[test]
    fn keeps_the_channels() {
        let fixture: Value =
            serde_json::from_str(include_str!("../tests/fixtures/bootstrap.json")).unwrap();
        let channels = &fixture["channels"];
        assert_eq!(
            channels["serialPort"]["product"],
            protocol::SERIAL_PORT_PRODUCT
        );
        #[cfg(unix)]
        assert_eq!(channels["vsockPort"], protocol::PORT);
        #[cfg(target_os = "macos")]
        assert_eq!(channels["setUpPort"], protocol::SETUP_PORT);
    }

    // A message may gain fields, which the other side ignores.
    fn assert_contains(actual: &Value, expected: &Value) {
        match (actual, expected) {
            (Value::Object(actual), Value::Object(expected)) => {
                for (key, value) in expected {
                    let found = actual
                        .get(key)
                        .unwrap_or_else(|| panic!("{key} is missing"));
                    assert_contains(found, value);
                }
            }
            _ => assert_eq!(actual, expected),
        }
    }

    fn from_hex(text: &str) -> Vec<u8> {
        (0..text.len())
            .step_by(2)
            .map(|index| u8::from_str_radix(&text[index..index + 2], 16).unwrap())
            .collect()
    }

    #[test]
    fn runs_a_process_through_its_methods() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let id = crate::process::test_id();
        let response = host.call(
            "process/start",
            json!({ "id": id, "argv": ["sh", "-c", "cat; exit 4"], "stdin": true }),
        );
        let process = response["result"]["process"].clone();
        assert_eq!(process, json!(id));
        assert!(response["result"]["pid"].as_u64().unwrap() > 0);
        let again = host.call(
            "process/start",
            json!({ "id": id, "again": true, "argv": ["sh", "-c", "cat; exit 4"], "stdin": true }),
        );
        assert_eq!(again["result"], response["result"]);
        let (response, _) = host.call_with(
            "process/input",
            json!({ "process": process, "offset": 0, "close": true, "waitMs": 1000 }),
            b"hi",
        );
        assert_eq!(response["result"], json!({ "taken": 2 }));
        let response = host.call(
            "process/wait",
            json!({ "process": process, "waitMs": 10000 }),
        );
        assert_eq!(
            response["result"],
            json!({ "running": false, "exitCode": 4, "signal": null, "timedOut": false })
        );
        let (response, data) = host.call_with(
            "process/output",
            json!({ "process": process, "stream": "stdout", "offset": 0, "max": 16, "waitMs": 10000 }),
            b"",
        );
        assert_eq!(data, b"hi");
        assert_eq!(response["result"], json!({ "offset": 0, "end": true }));
        let (response, _) = host.call_with("process/wait", json!({ "process": process }), b"x");
        assert_eq!(response["error"]["code"], RpcError::INVALID_PARAMS);
        let response = host.call(
            "process/signal",
            json!({ "process": process, "signal": "kill" }),
        );
        assert_eq!(response["result"], json!({}));
        let response = host.call("process/release", json!({ "process": process }));
        assert_eq!(response["result"], json!({}));
        let response = host.call("process/release", json!({ "process": process }));
        assert_eq!(response["error"]["code"], RpcError::NO_SUCH_PROCESS);
    }

    #[test]
    fn answers_requests_as_they_finish() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let process = sleeping(&mut host);
        let slow = host.send(
            "process/wait",
            json!({ "process": process, "waitMs": 1000 }),
        );
        let fast = host.send("process/wait", json!({ "process": process }));
        assert_eq!(host.receive().0["id"], fast);
        assert_eq!(host.receive().0["id"], slow);
        host.call("process/release", json!({ "process": process }));
    }

    // Linux answers before its helper without a desktop (ADR-0146); macOS answers through its session helper, which
    // helper::macos's tests serve.
    #[test]
    fn accessibility_checks_its_params_and_needs_a_desktop_in_linux() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let epoch = "0123456789abcdef";
        #[cfg(target_os = "linux")]
        for (method, params) in [
            ("accessibility/tree", json!({ "epoch": epoch })),
            (
                "accessibility/act",
                json!({ "ref": "kqzxw41", "action": "invoke", "epoch": epoch }),
            ),
        ] {
            let response = host.call(method, params);
            let code = response["error"]["code"].as_i64();
            assert!(
                code == Some(RpcError::UNAVAILABLE) || code == Some(RpcError::NOT_SIGNED_IN),
                "{method}: {response}"
            );
        }
        for (method, params) in [
            (
                "accessibility/tree",
                json!({ "epoch": epoch, "maxDepth": 0 }),
            ),
            ("accessibility/tree", json!({ "epoch": "now" })),
            (
                "accessibility/act",
                json!({ "ref": "kqzxw41", "action": "invoke", "value": "x", "epoch": epoch }),
            ),
        ] {
            let response = host.call(method, params);
            assert_eq!(
                response["error"]["code"],
                RpcError::INVALID_PARAMS,
                "{method}"
            );
        }
    }

    // The macOS agent captures as the Linux one does (ADR-0174); only a vsock connection may carry it.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn a_capture_opens_only_on_a_vsock_connection() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let open =
            json!({ "interval_ms": 33, "formats": ["BGRA", "420v"], "max_pixels": 5_184_000 });
        let response = host.call("capture/open", open);
        assert_eq!(response["error"]["code"], RpcError::UNAVAILABLE);
        let response = host.call("capture/open", json!({ "interval_ms": 33 }));
        assert_eq!(response["error"]["code"], RpcError::INVALID_PARAMS);
    }

    #[test]
    fn display_set_is_not_available_off_windows() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let response = host.call(
            "display/set",
            json!({ "width": 1600, "height": 1000, "scale": 1 }),
        );
        assert_eq!(response["error"]["code"], RpcError::UNAVAILABLE);
        let response = host.call(
            "display/set",
            json!({ "width": 16000, "height": 1000, "scale": 1 }),
        );
        assert_eq!(response["error"]["code"], RpcError::INVALID_PARAMS);
    }

    #[test]
    fn reports_bad_requests_and_keeps_serving() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));

        protocol::write_message(&mut host.stream, b"not json", b"").unwrap();
        let (response, _) = host.receive();
        assert_eq!(response["id"], Value::Null);
        assert_eq!(response["error"]["code"], RpcError::PARSE_ERROR);

        protocol::write_message(&mut host.stream, b"{\"id\": 1}", b"").unwrap();
        assert_eq!(host.receive().0["error"]["code"], RpcError::INVALID_REQUEST);

        assert_eq!(
            host.call("exec", json!({ "argv": ["true"] }))["error"]["code"],
            RpcError::METHOD_NOT_FOUND
        );
        assert_eq!(
            host.call("process/start", json!({ "argv": "true" }))["error"]["code"],
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            host.call(
                "process/output",
                json!({ "process": "0123456789abcdef", "stream": "stdin", "offset": 0, "max": 1 })
            )["error"]["code"],
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            host.call(
                "clock/set",
                json!({ "seconds": 0, "nanoseconds": 2_000_000_000u64 })
            )["error"]["code"],
            RpcError::INVALID_PARAMS
        );
    }

    #[test]
    fn limits_the_requests_in_progress() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let process = sleeping(&mut host);
        for _ in 0..MAX_IN_FLIGHT {
            host.send(
                "process/wait",
                json!({ "process": process, "waitMs": 2000 }),
            );
        }
        let refused = host.send("process/wait", json!({ "process": process }));
        let (response, _) = host.receive();
        assert_eq!(response["id"], refused);
        assert_eq!(response["error"]["code"], RpcError::BUSY);
        PROCESSES
            .release(crate::process::ReleaseParams { process })
            .unwrap();
    }
}
