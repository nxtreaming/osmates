mod clock;
#[cfg(windows)]
mod display;
mod exec;
mod files;
mod info;
mod protocol;
#[cfg(windows)]
mod serial;
mod server;
#[cfg(windows)]
mod service;
#[cfg(unix)]
mod users;
#[cfg(unix)]
mod vsock;

use std::process::ExitCode;

#[cfg(unix)]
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

// `install` puts the agent in Program Files and starts it as a service, which runs it with `service`; `display`
// makes the virtio GPU's display the only one. Without an argument it serves from the console.
#[cfg(windows)]
fn main() -> ExitCode {
    let outcome = match std::env::args().nth(1).as_deref() {
        Some("install") => service::install(),
        Some("display") => display::show_only_gpu(),
        Some("service") => service::dispatch(),
        None => serial::run(),
        Some(other) => {
            eprintln!("usage: osmates-agent [install | service | display], not {other}");
            return ExitCode::from(64);
        }
    };
    match outcome {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}
