use std::collections::BTreeMap;
use std::io;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::{Child, Command, Stdio};

use super::spawn::{Exit, Spawned};
use super::{Signal, StartParams};
use crate::protocol::RpcError;
use crate::users::Account;

pub const DEFAULT_PATH: &str = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin";

#[cfg(target_os = "linux")]
const SYSTEM: &str = "Linux";
#[cfg(target_os = "macos")]
const SYSTEM: &str = "macOS";

// In Linux the desktop is the session of the user at seat0's screen (ADR-0136); in macOS the session helper of the
// user at the screen starts the program there (ADR-0041).
pub fn spawn(params: &StartParams) -> Result<Spawned, RpcError> {
    if params.architecture.is_some() {
        return Err(RpcError::unavailable(format!(
            "the agent cannot choose a program's architecture in {SYSTEM} guests"
        )));
    }
    #[cfg(target_os = "macos")]
    if params.desktop {
        let started = crate::helper::macos::start_desktop(params)?;
        let pid = started.pid;
        return Ok(Spawned {
            process: Process(Kind::Desktop(started.desktop)),
            pid,
            group: Group(pid as libc::pid_t),
            stdin: started
                .stdin
                .map(|stdin| Box::new(stdin) as Box<dyn io::Write + Send>),
            stdout: Box::new(started.stdout),
            stderr: Box::new(started.stderr),
        });
    }
    let program = &params.argv[0];
    let mut command = Command::new(program);
    command
        .args(&params.argv[1..])
        .stdin(if params.stdin {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    prepare(&mut command, params)?;
    let mut child = command
        .spawn()
        .map_err(|error| RpcError::system(&format!("cannot run {program}"), &error))?;
    let pid = child.id();
    let group = Group(pid as libc::pid_t);
    let stdin = child
        .stdin
        .take()
        .map(|stdin| Box::new(stdin) as Box<dyn io::Write + Send>);
    let stdout = Box::new(child.stdout.take().expect("stdout is piped"));
    let stderr = Box::new(child.stderr.take().expect("stderr is piped"));
    Ok(Spawned {
        process: Process(Kind::Child(child)),
        pid,
        group,
        stdin,
        stdout,
        stderr,
    })
}

// macOS's directory finds an account by any of its names and its full name too, so "System Administrator" is root: the
// host decides what a program may do by the name it sent, and only the account's short name is that name.
fn account(name: &str) -> Result<Account, RpcError> {
    let account = Account::named(name)
        .map_err(|error| RpcError::system("cannot read the account database", &error))?
        .ok_or_else(|| RpcError::invalid_params(format!("there is no user \"{name}\"")))?;
    if account.name != name {
        return Err(RpcError::invalid_params(format!(
            "\"{name}\" is another name of the account \"{}\"; name it by that",
            account.name
        )));
    }
    Ok(account)
}

// A clean environment for the account the process runs as, in its home unless the request names a directory. A
// desktop program runs as the user at the screen, whom `user` then names, with the session's environment.
fn prepare(command: &mut Command, params: &StartParams) -> Result<(), RpcError> {
    let current = Account::current()
        .map_err(|error| RpcError::system("cannot read the agent's account", &error))?;
    #[cfg(target_os = "linux")]
    let desktop = if params.desktop {
        Some(crate::desktop::account_and_environment(
            params.user.as_deref(),
            &params.env,
        )?)
    } else {
        None
    };
    #[cfg(not(target_os = "linux"))]
    let desktop: Option<(Account, BTreeMap<String, String>)> = None;
    let (account, environment) = match desktop {
        Some(desktop) => desktop,
        None => {
            let account = match &params.user {
                Some(name) => account(name)?,
                None => current,
            };
            let mut environment = account_environment(&account);
            environment.extend(params.env.clone());
            (account, environment)
        }
    };
    let directory = match &params.cwd {
        Some(directory) => directory.as_str(),
        None if Path::new(&account.home).is_dir() => &account.home,
        None => "/",
    };
    command
        .env_clear()
        .envs(&environment)
        .current_dir(directory)
        // Own process group, so a timeout or a release reaches everything the process started.
        .process_group(0);
    drop_to(command, &account)
}

pub fn account_environment(account: &Account) -> BTreeMap<String, String> {
    BTreeMap::from([
        ("PATH".to_string(), DEFAULT_PATH.to_string()),
        ("HOME".to_string(), account.home.clone()),
        ("USER".to_string(), account.name.clone()),
        ("LOGNAME".to_string(), account.name.clone()),
        ("SHELL".to_string(), account.shell.clone()),
        ("LANG".to_string(), "C.UTF-8".to_string()),
    ])
}

// The command runs as `account`, with its groups, when the agent runs as another.
pub fn drop_to(command: &mut Command, account: &Account) -> Result<(), RpcError> {
    // SAFETY: geteuid cannot fail.
    if account.uid == unsafe { libc::geteuid() } {
        return Ok(());
    }
    let groups = account
        .groups()
        .map_err(|error| RpcError::system("cannot read the account's groups", &error))?;
    let (uid, gid) = (account.uid, account.gid);
    // SAFETY: runs between fork and exec and makes only async-signal-safe system calls.
    unsafe {
        command.pre_exec(move || {
            if libc::setgroups(groups.len() as _, groups.as_ptr()) != 0
                || libc::setgid(gid) != 0
                || libc::setuid(uid) != 0
            {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        });
    }
    Ok(())
}

pub struct Process(Kind);

enum Kind {
    Child(Child),
    // A child of the session helper, which keeps it a zombie until the daemon reaps it through the helper.
    #[cfg(target_os = "macos")]
    Desktop(crate::helper::macos::Desktop),
}

impl Process {
    // Leaves the process a zombie, so the id of its group cannot name another group until `reap` does.
    pub fn wait(&mut self) -> io::Result<Exit> {
        match &self.0 {
            Kind::Child(child) => wait_without_reaping(child.id()),
            #[cfg(target_os = "macos")]
            Kind::Desktop(desktop) => Ok(desktop.wait()),
        }
    }

    pub fn reap(self) {
        match self.0 {
            Kind::Child(mut child) => {
                let _ = child.wait();
            }
            #[cfg(target_os = "macos")]
            Kind::Desktop(desktop) => desktop.reap(),
        }
    }
}

// The end of a child of this process, which stays a zombie until it is reaped.
pub fn wait_without_reaping(pid: u32) -> io::Result<Exit> {
    // SAFETY: `siginfo_t` is plain data, which waitid fills in.
    let mut info: libc::siginfo_t = unsafe { std::mem::zeroed() };
    loop {
        // SAFETY: `info` is valid for the call.
        let result =
            unsafe { libc::waitid(libc::P_PID, pid, &mut info, libc::WEXITED | libc::WNOWAIT) };
        if result == 0 {
            break;
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
    // SAFETY: waitid filled in the state of a child that ended.
    let status = unsafe { info.si_status() };
    Ok(if info.si_code == libc::CLD_EXITED {
        Exit {
            code: Some(status),
            signal: None,
        }
    } else {
        Exit {
            code: None,
            signal: Some(status),
        }
    })
}

pub struct Group(libc::pid_t);

impl Group {
    pub fn signal(&self, signal: Signal) -> io::Result<()> {
        let number = match signal {
            Signal::Interrupt => libc::SIGINT,
            Signal::Terminate => libc::SIGTERM,
            Signal::Kill => libc::SIGKILL,
        };
        // SAFETY: no memory requirements.
        if unsafe { libc::kill(-self.0, number) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    pub fn kill(&self) {
        let _ = self.signal(Signal::Kill);
    }

    // A process of the group that has not ended; the leader the record keeps a zombie does not count.
    #[cfg(target_os = "linux")]
    pub fn runs(&self) -> bool {
        let Ok(entries) = std::fs::read_dir("/proc") else {
            return false;
        };
        entries.flatten().any(|entry| {
            let numbered = entry
                .file_name()
                .to_str()
                .is_some_and(|name| name.bytes().all(|byte| byte.is_ascii_digit()));
            numbered
                && std::fs::read_to_string(entry.path().join("stat"))
                    .is_ok_and(|stat| running_in(&stat, self.0))
        })
    }
}

// proc_pid_stat(5): pid, comm in parentheses that may hold any byte, state, ppid and pgrp.
#[cfg(any(target_os = "linux", test))]
fn running_in(stat: &str, group: libc::pid_t) -> bool {
    let Some((_, fields)) = stat.rsplit_once(')') else {
        return false;
    };
    let mut fields = fields.split_whitespace();
    let state = fields.next();
    let group_id = fields
        .nth(1)
        .and_then(|field| field.parse::<libc::pid_t>().ok());
    !matches!(state, None | Some("Z" | "X" | "x")) && group_id == Some(group)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_group_runs_while_a_member_has_not_ended() {
        assert!(running_in("4242 (xclip) S 1 4200 4200 0 -1 4194560", 4200));
        assert!(
            running_in("4243 (a) b) R 4242 4200 4200", 4200),
            "comm with a parenthesis"
        );
        assert!(
            !running_in("4200 (sh) Z 657 4200 4200", 4200),
            "the ended leader"
        );
        assert!(
            !running_in("4244 (xclip) S 1 4300 4300", 4200),
            "another group"
        );
        assert!(!running_in("garbled", 4200));
    }

    fn params(desktop: bool, architecture: Option<super::super::Architecture>) -> StartParams {
        StartParams {
            id: crate::process::test_id(),
            again: false,
            argv: vec!["true".into()],
            env: BTreeMap::new(),
            cwd: None,
            user: None,
            stdin: false,
            timeout_ms: None,
            desktop,
            architecture,
        }
    }

    #[test]
    fn architecture_is_not_available() {
        let error = spawn(&params(false, Some(super::super::Architecture::X64)))
            .err()
            .unwrap();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert!(error.message.ends_with(&format!("in {SYSTEM} guests")));
    }

    #[test]
    fn an_account_is_named_by_its_short_name() {
        let current = Account::current().unwrap();
        assert_eq!(account(&current.name).unwrap(), current);
        assert_eq!(
            account("osmates-no-such-user").err().unwrap().code,
            RpcError::INVALID_PARAMS
        );
    }

    // Open Directory's aliases of root, which getpwnam_r finds on any Mac.
    #[cfg(target_os = "macos")]
    #[test]
    fn another_name_of_an_account_is_refused() {
        for alias in ["System Administrator", "Root"] {
            assert_eq!(
                Account::named(alias).unwrap().map(|account| account.name),
                Some("root".to_string())
            );
            let error = account(alias).err().unwrap();
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
            assert!(error.message.contains("\"root\""), "{}", error.message);
        }
    }
}
