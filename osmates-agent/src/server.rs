use std::io::{Read, Write};
use std::panic::{self, AssertUnwindSafe};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

use serde::Deserialize;
use serde_json::{Value, json};

use crate::protocol::{self, Request, RpcError};
use crate::{clock, exec, files, info};

pub const MAX_IN_FLIGHT: usize = 16;

const METHODS: [&str; 5] = ["exec", "file/read", "file/write", "clock/set", "guest/info"];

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
        let request: Request = match serde_json::from_slice(&message) {
            Ok(request) => request,
            Err(error) => {
                let code = if serde_json::from_slice::<Value>(&message).is_ok() {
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
            let outcome = hello(request.params);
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
                dispatch(&request.method, request.params)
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

fn dispatch(method: &str, params: Value) -> Result<Value, RpcError> {
    match method {
        "exec" => Ok(serde_json::to_value(exec::run(serde_json::from_value(
            params,
        )?)?)?),
        "file/read" => Ok(serde_json::to_value(files::read(serde_json::from_value(
            params,
        )?)?)?),
        "file/write" => files::write(serde_json::from_value(params)?).map(|()| json!({})),
        "clock/set" => clock::set(serde_json::from_value(params)?).map(|()| json!({})),
        "guest/info" => Ok(serde_json::to_value(info::read()?)?),
        _ => Err(RpcError::new(
            RpcError::METHOD_NOT_FOUND,
            format!("there is no method \"{method}\""),
        )),
    }
}

fn send(writer: &Mutex<impl Write>, id: &Value, outcome: &Result<Value, RpcError>) {
    let mut writer = writer.lock().expect("the writer lock is never poisoned");
    if let Err(error) = protocol::write_message(&mut *writer, &protocol::response(id, outcome)) {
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
            let id = self.next_id;
            self.next_id += 1;
            let request = json!({ "jsonrpc": "2.0", "id": id, "method": method, "params": params });
            protocol::write_message(&mut self.stream, &serde_json::to_vec(&request).unwrap())
                .unwrap();
            id
        }

        fn receive(&mut self) -> Value {
            serde_json::from_slice(&protocol::read_message(&mut self.stream).unwrap().unwrap())
                .unwrap()
        }

        fn call(&mut self, method: &str, params: Value) -> Value {
            let id = self.send(method, params);
            let response = self.receive();
            assert_eq!(response["id"], id);
            response
        }
    }

    #[test]
    fn hello_comes_first_and_names_the_methods() {
        let mut host = Host::connect();
        let response = host.call(
            "exec",
            json!({ "argv": ["true"], "timeoutMs": 1000, "outputLimit": 0 }),
        );
        assert_eq!(response["error"]["code"], RpcError::HELLO_REQUIRED);

        let response = host.call("hello", json!({ "version": 2 }));
        assert_eq!(response["error"]["code"], RpcError::UNSUPPORTED_VERSION);
        assert_eq!(response["error"]["data"]["versions"], json!([1]));

        let response = host.call("hello", json!({ "version": 1 }));
        assert_eq!(response["result"]["version"], 1);
        assert_eq!(response["result"]["methods"], json!(METHODS));

        let response = host.call(
            "exec",
            json!({ "argv": ["true"], "timeoutMs": 1000, "outputLimit": 0 }),
        );
        assert_eq!(response["result"]["exitCode"], 0);
    }

    #[test]
    fn answers_requests_as_they_finish() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 1 }));
        let slow = host.send(
            "exec",
            json!({ "argv": ["sleep", "1"], "timeoutMs": 5000, "outputLimit": 0 }),
        );
        let fast = host.send(
            "exec",
            json!({ "argv": ["true"], "timeoutMs": 5000, "outputLimit": 0 }),
        );
        assert_eq!(host.receive()["id"], fast);
        assert_eq!(host.receive()["id"], slow);
    }

    #[test]
    fn reports_bad_requests_and_keeps_serving() {
        let mut host = Host::connect();
        host.call("hello", json!({ "version": 1 }));

        protocol::write_message(&mut host.stream, b"not json").unwrap();
        let response = host.receive();
        assert_eq!(response["id"], Value::Null);
        assert_eq!(response["error"]["code"], RpcError::PARSE_ERROR);

        protocol::write_message(&mut host.stream, b"{\"id\": 1}").unwrap();
        assert_eq!(host.receive()["error"]["code"], RpcError::INVALID_REQUEST);

        assert_eq!(
            host.call("reboot", json!({}))["error"]["code"],
            RpcError::METHOD_NOT_FOUND
        );
        assert_eq!(
            host.call("exec", json!({ "argv": "true" }))["error"]["code"],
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
        host.call("hello", json!({ "version": 1 }));
        for _ in 0..MAX_IN_FLIGHT {
            host.send(
                "exec",
                json!({ "argv": ["sleep", "1"], "timeoutMs": 5000, "outputLimit": 0 }),
            );
        }
        let refused = host.send(
            "exec",
            json!({ "argv": ["true"], "timeoutMs": 5000, "outputLimit": 0 }),
        );
        let response = host.receive();
        assert_eq!(response["id"], refused);
        assert_eq!(response["error"]["code"], RpcError::BUSY);
    }
}
