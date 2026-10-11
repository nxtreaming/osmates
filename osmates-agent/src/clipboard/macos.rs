use std::io::{self, Read, Write};
use std::os::unix::process::CommandExt;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::protocol::RpcError;
use crate::session;

const LIMIT: Duration = Duration::from_secs(10);

// The pasteboard belongs to the user's login session, which launchctl runs pbcopy in.
pub fn copy(text: Vec<u8>) -> Result<(), RpcError> {
    let (user, uid) = session::console_user().ok_or_else(|| RpcError::not_signed_in(None))?;
    let uid = uid.to_string();
    let mut child = Command::new("/bin/launchctl")
        .args([
            "asuser",
            &uid,
            "/usr/bin/sudo",
            "-u",
            &user,
            "/usr/bin/pbcopy",
        ])
        // pbcopy reads its input in the locale's encoding.
        .env("LANG", "en_US.UTF-8")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()
        .map_err(|error| RpcError::system("cannot run pbcopy", &error))?;
    let mut input = child.stdin.take().expect("stdin is piped");
    // A program that stops reading closes the pipe, which ends this write.
    thread::spawn(move || {
        let _ = input.write_all(&text);
    });
    let deadline = Instant::now() + LIMIT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                // SAFETY: no memory requirements; the group's leader is not reaped yet.
                unsafe { libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL) };
                let _ = child.wait();
                let error = io::Error::new(io::ErrorKind::TimedOut, "pbcopy did not finish");
                return Err(RpcError::system("cannot set the clipboard", &error));
            }
            Err(error) => return Err(RpcError::system("cannot wait for pbcopy", &error)),
        }
    };
    if !status.success() {
        let mut message = String::new();
        let _ = child
            .stderr
            .take()
            .expect("stderr is piped")
            .read_to_string(&mut message);
        let error = io::Error::other(format!("pbcopy {status}: {}", message.trim()));
        return Err(RpcError::system("cannot set the clipboard", &error));
    }
    Ok(())
}
