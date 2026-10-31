// `osmates-agent host`: a program's one request to OSMates through the agent, and its answer as text or one JSON
// object (ADR-0131 point 1). Exit status 0 done or accepted, 1 refused or failed, 3 reverted while it waited, 64 usage,
// 69 no agent or no host.

use std::io::{self, Read, Write};
use std::process::ExitCode;

use super::{Action, MAX_REPLY, OK, REVERTED, Reply, RevertParams, SnapshotParams, UNAVAILABLE};
use crate::protocol;

pub const USAGE: &str = "osmates-agent host status | list | snapshot [--name <name>] [--memory] | revert <snapshot> | restart [--json]";

pub const NOT_RUNNING: &str = "The guest agent is not running, so OSMates cannot be asked.";
pub const WENT_AWAY: &str =
    "The guest agent went away before OSMates answered; it may be updating.";
const UNREADABLE: &str = "The guest agent answered with something this command does not read.";

#[derive(Debug, PartialEq)]
pub struct Command {
    pub action: Action,
    pub json: bool,
}

pub fn parse(arguments: &[&str]) -> Result<Command, String> {
    let (verb, rest) = arguments
        .split_first()
        .ok_or_else(|| "name what to ask".to_string())?;
    let mut json = false;
    let mut name: Option<String> = None;
    let mut memory = false;
    let mut positional: Vec<&str> = Vec::new();
    let mut words = rest.iter();
    while let Some(word) = words.next() {
        match *word {
            "--json" => json = true,
            "--memory" if *verb == "snapshot" => memory = true,
            "--name" if *verb == "snapshot" => {
                let given = words
                    .next()
                    .ok_or_else(|| "--name takes a name".to_string())?;
                name = Some(given.to_string());
            }
            option if option.starts_with("--") => {
                return Err(format!("{option} is not an option of {verb}"));
            }
            value => positional.push(value),
        }
    }
    let action = match (*verb, positional.as_slice()) {
        ("status", []) => Action::Status,
        ("list", []) => Action::List,
        ("snapshot", []) => {
            if let Some(name) = &name {
                super::check_name(name, "a snapshot's name")?;
            }
            Action::Snapshot(SnapshotParams { name, memory })
        }
        ("revert", [snapshot]) => {
            super::check_name(snapshot, "a snapshot")?;
            Action::Revert(RevertParams {
                snapshot: snapshot.to_string(),
            })
        }
        ("revert", _) => return Err("revert takes one snapshot, by its name or id".to_string()),
        ("restart", []) => Action::Restart,
        (verb, [_, ..]) if ["status", "list", "snapshot", "restart"].contains(&verb) => {
            return Err(format!("{verb} takes no {}", positional[0]));
        }
        (verb, _) => return Err(format!("{verb} is not something to ask")),
    };
    Ok(Command { action, json })
}

// The agent's end is LocalSystem's or root's: a socket or pipe of anyone else's gets nothing.
#[cfg(unix)]
pub fn is_agents_uid(uid: u32) -> bool {
    uid == 0
}

#[cfg(any(windows, test))]
pub fn is_agents_owner(sid: &str) -> bool {
    matches!(sid, "S-1-5-18" | "S-1-5-32-544")
}

// One frame there, one frame back.
pub fn exchange(stream: &mut (impl Read + Write), action: &Action) -> Reply {
    let json = serde_json::to_vec(action).expect("a request always serialises");
    if protocol::write_message(stream, &json, b"").is_err() {
        return Reply::new(UNAVAILABLE, WENT_AWAY);
    }
    match protocol::read_message_within(stream, MAX_REPLY, 0) {
        Ok(Some(message)) => serde_json::from_slice(&message.json)
            .unwrap_or_else(|_| Reply::new(UNAVAILABLE, UNREADABLE)),
        Ok(None) | Err(_) => Reply::new(UNAVAILABLE, WENT_AWAY),
    }
}

#[cfg(unix)]
pub fn ask_at(path: &std::path::Path, server: impl Fn(u32) -> bool, action: &Action) -> Reply {
    use std::os::unix::net::UnixStream;
    let mut stream = match UnixStream::connect(path) {
        Ok(stream) => stream,
        Err(error) if error.kind() == io::ErrorKind::PermissionDenied => {
            #[cfg(target_os = "linux")]
            let words = super::listen_unix::LINUX_REFUSAL;
            #[cfg(target_os = "macos")]
            let words = super::listen_unix::MACOS_REFUSAL;
            return Reply::new(super::REFUSED, words);
        }
        Err(_) => return Reply::new(UNAVAILABLE, NOT_RUNNING),
    };
    match super::listen_unix::peer(&stream) {
        Ok(peer) if server(peer.uid) => exchange(&mut stream, action),
        _ => Reply::new(
            UNAVAILABLE,
            format!(
                "{} is not the guest agent's; nothing was sent.",
                path.display()
            ),
        ),
    }
}

#[cfg(unix)]
fn ask(action: &Action) -> Reply {
    let path = std::path::Path::new(super::listen_unix::FOLDER).join(super::listen_unix::SOCKET);
    ask_at(&path, is_agents_uid, action)
}

#[cfg(windows)]
fn ask(action: &Action) -> Reply {
    super::listen_windows::ask(action)
}

pub fn print(reply: &Reply, json: bool) {
    if json {
        println!(
            "{}",
            serde_json::to_string(reply).expect("a reply always serialises")
        );
        return;
    }
    if matches!(reply.code, OK | REVERTED) {
        let _ = writeln!(io::stdout(), "{}", reply.message);
    } else {
        let _ = writeln!(io::stderr(), "{}", reply.message);
    }
}

pub fn run(arguments: &[&str]) -> ExitCode {
    let command = match parse(arguments) {
        Ok(command) => command,
        Err(reason) => {
            eprintln!("{reason}\nusage: {USAGE}");
            return ExitCode::from(super::USAGE);
        }
    };
    let reply = ask(&command.action);
    print(&reply, command.json);
    ExitCode::from(reply.code)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_each_verb_and_refuses_the_rest() {
        let parsed = |text: &str| parse(&text.split_whitespace().collect::<Vec<_>>());
        assert_eq!(
            parsed("status --json"),
            Ok(Command {
                action: Action::Status,
                json: true
            })
        );
        assert_eq!(parsed("list").map(|c| c.action), Ok(Action::List));
        assert_eq!(
            parsed("snapshot --memory --name t1").map(|c| c.action),
            Ok(Action::Snapshot(SnapshotParams {
                name: Some("t1".into()),
                memory: true
            }))
        );
        assert_eq!(
            parsed("revert t1").map(|c| c.action),
            Ok(Action::Revert(RevertParams {
                snapshot: "t1".into()
            }))
        );
        assert_eq!(parsed("restart").map(|c| c.action), Ok(Action::Restart));
        for wrong in [
            "",
            "shutdown",
            "status now",
            "revert",
            "revert a b",
            "snapshot --name",
            "list --memory",
            "restart --force",
        ] {
            assert!(parsed(wrong).is_err(), "{wrong:?}");
        }
        let long = format!("snapshot --name {}", "a".repeat(101));
        assert!(parsed(&long).is_err());
    }
}
