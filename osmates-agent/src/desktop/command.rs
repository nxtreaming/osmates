use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Command, ExitStatus, Stdio};
use std::sync::mpsc;
use std::thread;
use std::time::{Duration, Instant};

use crate::protocol::RpcError;
use crate::users::Account;

const MAX_DIAGNOSTIC: usize = 4096;

enum Pipe {
    Output,
    Diagnostic,
    Input,
}

pub struct Output {
    pub status: ExitStatus,
    pub bytes: Vec<u8>,
    pub oversized: bool,
    pub diagnostic: Vec<u8>,
}

pub fn run(
    account: &Account,
    environment: &BTreeMap<String, String>,
    argv: &[&str],
    input: Option<&[u8]>,
    limit: usize,
    deadline: Instant,
) -> Result<Output, RpcError> {
    run_inner(account, environment, argv, input, limit, deadline, false)
}

pub fn read_with_diagnostics(
    account: &Account,
    environment: &BTreeMap<String, String>,
    argv: &[&str],
    limit: usize,
    deadline: Instant,
) -> Result<Output, RpcError> {
    run_inner(account, environment, argv, None, limit, deadline, true)
}

fn run_inner(
    account: &Account,
    environment: &BTreeMap<String, String>,
    argv: &[&str],
    input: Option<&[u8]>,
    limit: usize,
    deadline: Instant,
    diagnostics: bool,
) -> Result<Output, RpcError> {
    let program = argv[0];
    let timeout = || {
        RpcError::new(
            RpcError::SYSTEM_ERROR,
            format!("{program} did not answer in time"),
        )
    };
    if Instant::now() >= deadline {
        return Err(timeout());
    }
    let mut command = Command::new(program);
    command
        .args(&argv[1..])
        .env_clear()
        .envs(environment)
        .current_dir(if Path::new(&account.home).is_dir() {
            &account.home
        } else {
            "/"
        })
        .process_group(0)
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(if limit > 0 {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stderr(if diagnostics {
            Stdio::piped()
        } else {
            Stdio::null()
        });
    crate::process::unix::drop_to(&mut command, account)?;
    let mut child = command.spawn().map_err(|error| {
        if error.kind() == std::io::ErrorKind::NotFound {
            RpcError::unavailable(format!(
                "the desktop needs {program}; install it in the guest"
            ))
        } else {
            RpcError::system(&format!("cannot run {program}"), &error)
        }
    })?;
    let (send, receive) = mpsc::channel();
    if let Some(mut stdout) = child.stdout.take() {
        let send = send.clone();
        thread::spawn(move || {
            let mut bytes = Vec::new();
            let result = (&mut stdout)
                .take(limit as u64 + 1)
                .read_to_end(&mut bytes)
                .map(|_| bytes);
            let _ = send.send((Pipe::Output, result));
        });
    }
    if let Some(mut stderr) = child.stderr.take() {
        let send = send.clone();
        thread::spawn(move || {
            let mut bytes = Vec::new();
            let result = (&mut stderr)
                .take(MAX_DIAGNOSTIC as u64 + 1)
                .read_to_end(&mut bytes)
                .map(|_| bytes);
            let _ = send.send((Pipe::Diagnostic, result));
        });
    }
    if let Some(bytes) = input {
        let bytes = bytes.to_vec();
        let mut stdin = child.stdin.take().expect("stdin is piped");
        thread::spawn(move || {
            let result = stdin.write_all(&bytes).map(|_| Vec::new());
            drop(stdin);
            let _ = send.send((Pipe::Input, result));
        });
    }
    let result = (|| {
        let mut bytes = Vec::new();
        let mut diagnostic = Vec::new();
        let mut pending =
            usize::from(limit > 0) + usize::from(input.is_some()) + usize::from(diagnostics);
        let mut status = None;
        loop {
            while let Ok((output, result)) = receive.try_recv() {
                let data = result.map_err(|error| RpcError::system(program, &error))?;
                if matches!(output, Pipe::Output) {
                    if data.len() > limit {
                        // SAFETY: this child owns the process group created above.
                        unsafe {
                            libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL);
                        }
                        let status = child
                            .wait()
                            .map_err(|error| RpcError::system(program, &error))?;
                        return Ok(Output {
                            status,
                            bytes: data,
                            oversized: true,
                            diagnostic,
                        });
                    }
                    bytes = data;
                } else if matches!(output, Pipe::Diagnostic) {
                    if data.len() > MAX_DIAGNOSTIC {
                        return Err(RpcError::new(
                            RpcError::SYSTEM_ERROR,
                            format!("{program} returned too much diagnostic output"),
                        ));
                    }
                    diagnostic = data;
                }
                pending -= 1;
            }
            if status.is_none() {
                status = child
                    .try_wait()
                    .map_err(|error| RpcError::system(program, &error))?;
            }
            if let Some(status) = status {
                if pending == 0 {
                    return Ok(Output {
                        status,
                        bytes,
                        oversized: false,
                        diagnostic,
                    });
                }
            }
            if Instant::now() >= deadline {
                return Err(timeout());
            }
            thread::sleep(
                Duration::from_millis(5).min(deadline.saturating_duration_since(Instant::now())),
            );
        }
    })();
    if result.is_err() {
        // SAFETY: this child owns the group, including any processes still holding its pipes.
        unsafe {
            libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL);
        }
        let _ = child.wait();
    }
    result
}

pub fn text(
    account: &Account,
    environment: &BTreeMap<String, String>,
    argv: &[&str],
    deadline: Instant,
) -> Result<String, RpcError> {
    let output = run(account, environment, argv, None, 1 << 20, deadline)?;
    if output.oversized {
        return Err(RpcError::new(
            RpcError::SYSTEM_ERROR,
            format!("{} returned too much output", argv[0]),
        ));
    }
    if !output.status.success() {
        return Err(RpcError::new(
            RpcError::SYSTEM_ERROR,
            format!("{} failed: {}", argv[0], output.status),
        ));
    }
    String::from_utf8(output.bytes).map_err(|_| {
        RpcError::new(
            RpcError::SYSTEM_ERROR,
            format!("{} returned invalid UTF-8", argv[0]),
        )
    })
}
