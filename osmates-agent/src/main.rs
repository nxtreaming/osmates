mod clipboard;
mod clock;
mod disks;
mod display;
mod files;
#[cfg(any(windows, test))]
mod helper;
mod identity;
mod info;
#[cfg(any(windows, test))]
mod install;
mod process;
mod protocol;
#[cfg(windows)]
mod serial;
mod server;
#[cfg(windows)]
mod service;
mod session;
mod update;
#[cfg(unix)]
mod users;
#[cfg(unix)]
mod vsock;

use std::process::ExitCode;

#[cfg(unix)]
fn main() -> ExitCode {
    let updates = update::this_agent();
    let listener = match vsock::Listener::bind(protocol::PORT) {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!("Cannot listen on vsock port {}: {error}", protocol::PORT);
            return ExitCode::FAILURE;
        }
    };
    let identity = updates.identity();
    eprintln!(
        "osmates-agent {} ({}) is listening on vsock port {}",
        identity.version,
        &identity.build[..8],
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
        let (writer, hang_up) = match (connection.try_clone(), vsock::hang_up(&connection)) {
            (Ok(writer), Ok(hang_up)) => (writer, hang_up),
            (Err(error), _) | (_, Err(error)) => {
                eprintln!("Cannot use a connection: {error}");
                continue;
            }
        };
        std::thread::spawn(move || server::serve(updates, connection, writer, Box::new(hang_up)));
    }
}

// `install` puts the agent in Program Files and starts it as a service, which runs it with `service`; `display`
// makes the virtio GPU's display the only one, at the scale `--scale` gives, 1 or 2; the service runs `session <pipe>`
// in the user's session to create desktop programs, set the clipboard and the display there. Without an argument it
// serves from the console.
#[cfg(windows)]
fn main() -> ExitCode {
    let outcome = match std::env::args().nth(1).as_deref() {
        Some("install") => service::install(),
        Some("display") => match display_scale(std::env::args().skip(2).collect()) {
            Some(scale) => display::show_only_gpu(scale),
            None => {
                eprintln!("usage: osmates-agent display [--scale 1|2]");
                return ExitCode::from(64);
            }
        },
        Some("service") => service::dispatch(),
        Some("session") => match std::env::args().nth(2) {
            // The agent reads why the helper stopped from its exit code.
            Some(pipe) => match helper::serve(&pipe) {
                Ok(()) => return ExitCode::SUCCESS,
                Err(error) => std::process::exit(error.raw_os_error().unwrap_or(1)),
            },
            None => {
                eprintln!("usage: osmates-agent session <pipe>");
                return ExitCode::from(64);
            }
        },
        None => serial::run(update::this_agent()),
        Some(other) => {
            eprintln!(
                "usage: osmates-agent [install | service | display [--scale 1|2] | session <pipe>], not {other}"
            );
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

#[cfg(any(windows, test))]
fn display_scale(arguments: Vec<String>) -> Option<u32> {
    match arguments.as_slice() {
        [] => Some(1),
        [flag, scale] if flag == "--scale" => scale
            .parse()
            .ok()
            .filter(|scale| display::SCALES.contains(scale)),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_takes_a_scale() {
        let arguments = |text: &str| text.split_whitespace().map(str::to_string).collect();
        assert_eq!(display_scale(arguments("")), Some(1));
        assert_eq!(display_scale(arguments("--scale 2")), Some(2));
        assert_eq!(display_scale(arguments("--scale 3")), None);
        assert_eq!(display_scale(arguments("--size 2")), None);
    }
}
