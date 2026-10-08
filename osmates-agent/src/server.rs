use std::io::{Read, Write};
use std::panic::{self, AssertUnwindSafe};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use crate::process::PROCESSES;
use crate::protocol::{self, Request, RpcError};
use crate::{clipboard, clock, disks, files, info, session};

pub const MAX_IN_FLIGHT: usize = 64;

const METHODS: [&str; 15] = [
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
    "guest/info",
    "session/state",
    "clipboard/set",
];

#[derive(Debug, Deserialize)]
struct HelloParams {
    version: u32,
}

pub fn serve(mut reader: impl Read, writer: impl Write + Send + 'static) {
    let writer = Arc::new(Mutex::new(writer));
    let in_flight = Arc::new(AtomicUsize::new(0));
    let mut greeted = false;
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
            let outcome = hello(request.params).map(|result| (result, Vec::new()));
            greeted = greeted || outcome.is_ok();
            send(&writer, &id, &outcome);
            continue;
        }
        if !greeted {
            send(
                &writer,
                &id,
                &Err(RpcError::new(RpcError::HELLO_REQUIRED, "send hello first")),
            );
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
                dispatch(&request.method, request.params, &message.data)
            }))
            .unwrap_or_else(|_| Err(RpcError::new(RpcError::INTERNAL_ERROR, "the agent failed")));
            send(&writer, &id, &outcome);
            in_flight.fetch_sub(1, Ordering::SeqCst);
        });
    }
}

fn hello(params: Value) -> Result<Value, RpcError> {
    let params: HelloParams = serde_json::from_value(params)?;
    if !protocol::VERSIONS.contains(&params.version) {
        return Err(RpcError {
            code: RpcError::UNSUPPORTED_VERSION,
            message: format!("protocol version {} is not supported", params.version),
            data: Some(json!({ "versions": protocol::VERSIONS })),
        });
    }
    Ok(json!({
        "version": params.version,
        "agent": env!("CARGO_PKG_VERSION"),
        "os": std::env::consts::OS,
        "methods": METHODS,
    }))
}

// A method's result, and the bytes that go with it.
type Answer = Result<(Value, Vec<u8>), RpcError>;

fn dispatch(method: &str, params: Value, data: &[u8]) -> Answer {
    if !data.is_empty() && !matches!(method, "process/input" | "file/write") {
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
        "disk/flush" => done(disks::flush()),
        "clock/set" => done(clock::set(serde_json::from_value(params)?)),
        "guest/info" => answer(info::read()),
        "session/state" => answer(session::read()),
        "clipboard/set" => done(clipboard::set(serde_json::from_value(params)?)),
        _ => Err(RpcError::new(
            RpcError::METHOD_NOT_FOUND,
            format!("there is no method \"{method}\""),
        )),
    }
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

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixStream;

    struct Host {
        stream: UnixStream,
        next_id: u64,
    }

    impl Host {
        fn connect() -> Host {
            let (host, agent) = UnixStream::pair().unwrap();
            let writer = agent.try_clone().unwrap();
            thread::spawn(move || serve(agent, writer));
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
        let response = host.call("process/start", json!({ "argv": ["sleep", "30"] }));
        response["result"]["process"].as_str().unwrap().to_string()
    }

    #[test]
    fn hello_comes_first_and_names_the_methods() {
        let mut host = Host::connect();
        let response = host.call("guest/info", json!({}));
        assert_eq!(response["error"]["code"], RpcError::HELLO_REQUIRED);

        let response = host.call("hello", json!({ "version": 1 }));
        assert_eq!(response["error"]["code"], RpcError::UNSUPPORTED_VERSION);
        assert_eq!(response["error"]["data"]["versions"], json!([2]));

        let response = host.call("hello", json!({ "version": 2 }));
        assert_eq!(response["result"]["version"], 2);
        assert_eq!(response["result"]["agent"], env!("CARGO_PKG_VERSION"));
        assert_eq!(response["result"]["methods"], json!(METHODS));
        for method in METHODS {
            let response = host.call(method, json!({ "process": "0123456789abcdef" }));
            assert_ne!(
                response["error"]["code"],
                RpcError::METHOD_NOT_FOUND,
                "{method}"
            );
        }

        let response = host.call("guest/info", json!({}));
        assert_eq!(
            response["result"]["agentVersion"],
            env!("CARGO_PKG_VERSION")
        );
    }

    #[test]
    fn runs_a_process_through_its_methods() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 2 }));
        let response = host.call(
            "process/start",
            json!({ "argv": ["sh", "-c", "cat; exit 4"], "stdin": true }),
        );
        let process = response["result"]["process"].clone();
        let (response, _) = host.call_with(
            "process/input",
            json!({ "process": process, "close": true, "waitMs": 1000 }),
            b"hi",
        );
        assert_eq!(response["result"], json!({ "accepted": 2 }));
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
