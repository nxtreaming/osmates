// A program the agent runs for itself, waited for until a deadline and killed past it.

use std::io;
#[cfg(target_os = "linux")]
use std::io::Read;
use std::process::{Child, ExitStatus};
use std::thread;
#[cfg(target_os = "linux")]
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

#[derive(Clone, Copy)]
pub enum Kill {
    #[cfg_attr(all(target_os = "macos", not(test)), expect(dead_code))]
    Child,
    // The process group a child started with `process_group(0)` leads, with whatever it started.
    #[cfg(unix)]
    Group,
}

// The child's exit, or None once `deadline` passed. Past it, or when the wait fails, the child is killed and reaped.
pub fn wait_until(
    child: &mut Child,
    deadline: Instant,
    poll: Duration,
    kill: Kill,
) -> io::Result<Option<ExitStatus>> {
    let outcome = loop {
        match child.try_wait() {
            Ok(Some(status)) => return Ok(Some(status)),
            Ok(None) => {
                let left = deadline.saturating_duration_since(Instant::now());
                if left.is_zero() {
                    break Ok(None);
                }
                thread::sleep(left.min(poll));
            }
            Err(error) => break Err(error),
        }
    };
    stop(child, kill);
    let _ = child.wait();
    outcome
}

pub fn stop(child: &mut Child, kill: Kill) {
    match kill {
        Kill::Child => {
            let _ = child.kill();
        }
        #[cfg(unix)]
        Kill::Group => {
            // SAFETY: no memory requirements; the leader is not reaped yet, so its id still names its group.
            unsafe { libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL) };
        }
    }
}

#[cfg(target_os = "linux")]
pub fn read_at_most(stream: impl Read + Send + 'static, limit: u64) -> JoinHandle<Vec<u8>> {
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let _ = stream.take(limit).read_to_end(&mut bytes);
        bytes
    })
}
