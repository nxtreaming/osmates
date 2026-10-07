// On other systems the agent only builds for its tests.
#![cfg_attr(not(any(target_os = "linux", target_os = "macos")), allow(dead_code))]

mod clock;
mod exec;
mod files;
mod info;
mod protocol;
mod server;
mod users;
#[cfg(any(target_os = "linux", target_os = "macos"))]
mod vsock;

use std::process::ExitCode;

#[cfg(any(target_os = "linux", target_os = "macos"))]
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

#[cfg(not(any(target_os = "linux", target_os = "macos")))]
fn main() -> ExitCode {
    eprintln!("osmates-agent runs in Linux and macOS guests");
    ExitCode::FAILURE
}
