use std::process::ExitCode;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::Duration;

use crate::{protocol, server, update, vsock};

const CONNECTION_WAIT: Duration = Duration::from_secs(10 * 60);
// EX_TEMPFAIL: the shell's `&& exit` then leaves Terminal's window open with what was printed.
const NO_CONNECTION: i32 = 75;

// Terminal runs this from the share as the account while a new macOS machine is created (ADR-0080).
pub fn run() -> ExitCode {
    println!("OSMates is installing its guest agent. This window closes when it is done.");
    let listener = match vsock::Listener::bind(protocol::SETUP_PORT) {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!(
                "Cannot listen on vsock port {}: {error}",
                protocol::SETUP_PORT
            );
            return ExitCode::FAILURE;
        }
    };
    let connected = Arc::new(AtomicBool::new(false));
    let waited = Arc::clone(&connected);
    thread::spawn(move || {
        thread::sleep(CONNECTION_WAIT);
        if !waited.load(Ordering::SeqCst) {
            eprintln!("OSMates did not connect within 10 minutes.");
            std::process::exit(NO_CONNECTION);
        }
    });
    let connection = match listener.accept() {
        Ok(connection) => connection,
        Err(error) => {
            eprintln!("Cannot accept a connection: {error}");
            return ExitCode::FAILURE;
        }
    };
    connected.store(true, Ordering::SeqCst);
    drop(listener);
    let (writer, hang_up) = match (connection.try_clone(), vsock::hang_up(&connection)) {
        (Ok(writer), Ok(hang_up)) => (writer, hang_up),
        (Err(error), _) | (_, Err(error)) => {
            eprintln!("Cannot use the connection: {error}");
            return ExitCode::FAILURE;
        }
    };
    server::serve(update::this_agent(), connection, writer, Box::new(hang_up));
    ExitCode::SUCCESS
}
