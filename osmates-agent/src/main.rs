// On other systems the agent only builds for its tests.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

mod clock;
mod exec;
mod files;
mod info;
mod protocol;
mod server;
mod users;
#[cfg(target_os = "linux")]
mod vsock;

use std::process::ExitCode;

#[cfg(target_os = "linux")]
fn main() -> ExitCode {
    let listener = match vsock::Listener::bind(protocol::PORT) {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!("Cannot listen on vsock port {}: {error}", protocol::PORT);
            return ExitCode::FAILURE;
        }
    };
    eprintln!(
        "osmates-agent {} is listening on vsock port {}",
        env!("CARGO_PKG_VERSION"),
        protocol::PORT
    );
    loop {
        let connection = match listener.accept() {
            Ok(connection) => connection,
            Err(error) => {
                eprintln!("Cannot accept a connection: {error}");
                return ExitCode::FAILURE;
            }
        };
        let writer = match connection.try_clone() {
            Ok(writer) => writer,
            Err(error) => {
                eprintln!("Cannot use a connection: {error}");
                continue;
            }
        };
        std::thread::spawn(move || server::serve(connection, writer));
    }
}

#[cfg(not(target_os = "linux"))]
fn main() -> ExitCode {
    eprintln!("osmates-agent runs in Linux guests");
    ExitCode::FAILURE
}
