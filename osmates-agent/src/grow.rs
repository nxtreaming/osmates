// `disk/grow` (ADR-0088). Decisions come from exit codes, sysfs, plists and IOCTLs, never from localized text.

#[cfg(any(target_os = "linux", test))]
mod linux;
#[cfg(any(target_os = "macos", test))]
mod macos;
#[cfg(any(windows, test))]
mod windows;

use std::io;
use std::path::Path;
#[cfg(target_os = "linux")]
use std::path::PathBuf;
use std::process::{Command, Output, Stdio};
use std::sync::{Mutex, TryLockError};

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

// What may follow the system partition unused once it grew: the backup GPT, 1 MiB alignment and APFS's rounding.
pub const SPACE_LEFT: u64 = 16 << 20;
const MAX_REASON: usize = 512;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct GrowParams {
    disk_size: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "kebab-case")]
pub enum Outcome {
    Grown,
    AlreadyFills,
    NotYet,
    // Found before any tool ran: the layout, the file system, a missing tool.
    CannotGrow,
    ToolFailed,
}

// Windows' recovery partition, made again at the disk's end.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Recovery {
    pub size: u64,
    pub enabled: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Growth {
    result: Outcome,
    #[serde(skip_serializing_if = "Option::is_none")]
    reason: Option<String>,
    disk_size: u64,
    volume: String,
    partition_size: u64,
    volume_size: u64,
    volume_free: u64,
    space_after: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    recovery: Option<Recovery>,
}

// `space_after` is what no partition holds after the system partition, up to the disk's end.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Sizes {
    pub disk: u64,
    pub volume: String,
    pub partition: u64,
    pub volume_size: u64,
    pub volume_free: u64,
    pub space_after: u64,
}

impl Sizes {
    // As the host checks it. Windows plans on its partitions alone, as NTFS fills its partition.
    #[cfg_attr(all(windows, not(test)), expect(dead_code))]
    pub fn fills(&self) -> bool {
        self.space_after <= SPACE_LEFT && self.volume_size >= self.partition - self.partition / 10
    }
}

impl Growth {
    pub fn new(result: Outcome, sizes: &Sizes) -> Growth {
        Growth {
            result,
            reason: None,
            disk_size: sizes.disk,
            volume: sizes.volume.clone(),
            partition_size: sizes.partition,
            volume_size: sizes.volume_size,
            volume_free: sizes.volume_free,
            space_after: sizes.space_after,
            recovery: None,
        }
    }

    pub fn because(result: Outcome, reason: impl Into<String>, sizes: &Sizes) -> Growth {
        let reason: String = reason.into();
        let mut growth = Growth::new(result, sizes);
        growth.reason = Some(reason.chars().take(MAX_REASON).collect());
        growth
    }

    #[cfg(any(windows, test))]
    pub fn with_recovery(mut self, recovery: Option<Recovery>) -> Growth {
        self.recovery = recovery;
        self
    }

    #[cfg(test)]
    pub fn result(&self) -> Outcome {
        self.result
    }

    #[cfg(test)]
    pub fn reason(&self) -> Option<&str> {
        self.reason.as_deref()
    }
}

static GROWING: Mutex<()> = Mutex::new(());

pub fn grow(params: GrowParams) -> Result<Growth, RpcError> {
    let _turn = match GROWING.try_lock() {
        Ok(turn) => turn,
        Err(TryLockError::Poisoned(poisoned)) => poisoned.into_inner(),
        Err(TryLockError::WouldBlock) => {
            return Ok(Growth::because(
                Outcome::NotYet,
                "a growth is running",
                &Sizes::default(),
            ));
        }
    };
    grow_system_volume(params.disk_size)
}

#[cfg(target_os = "linux")]
fn grow_system_volume(expected: u64) -> Result<Growth, RpcError> {
    linux::grow(expected)
}

#[cfg(target_os = "macos")]
fn grow_system_volume(expected: u64) -> Result<Growth, RpcError> {
    macos::grow(expected)
}

#[cfg(windows)]
fn grow_system_volume(expected: u64) -> Result<Growth, RpcError> {
    windows::grow(expected)
}

#[derive(Debug)]
pub struct Ran {
    pub code: Option<i32>,
    pub last_line: String,
    // diskutil's plists and reagentc's report.
    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub stdout: Vec<u8>,
}

impl Ran {
    pub fn succeeded(&self) -> bool {
        self.code == Some(0)
    }

    pub fn failure(&self, tool: &str) -> String {
        let code = self
            .code
            .map_or_else(|| "a signal".to_string(), |code| code.to_string());
        if self.last_line.is_empty() {
            format!("{tool} exited with {code}")
        } else {
            format!("{tool} exited with {code}: {}", self.last_line)
        }
    }
}

impl From<Output> for Ran {
    fn from(output: Output) -> Ran {
        let last = |bytes: &[u8]| {
            String::from_utf8_lossy(bytes)
                .lines()
                .rev()
                .map(str::trim)
                .find(|line| !line.is_empty())
                .unwrap_or_default()
                .to_string()
        };
        let mut last_line = last(&output.stderr);
        if last_line.is_empty() {
            last_line = last(&output.stdout);
        }
        Ran {
            code: output.status.code(),
            last_line,
            stdout: output.stdout,
        }
    }
}

pub fn run(program: &Path, arguments: &[&str], environment: &[(&str, &str)]) -> io::Result<Ran> {
    let mut command = Command::new(program);
    command
        .args(arguments)
        .env_clear()
        .envs(environment.iter().copied())
        .stdin(Stdio::null());
    Ok(command.output()?.into())
}

#[cfg(target_os = "linux")]
pub fn find(name: &str, folders: &[&str]) -> Option<PathBuf> {
    folders
        .iter()
        .map(|folder| Path::new(folder).join(name))
        .find(|path| path.is_file())
}

#[cfg(test)]
mod tests {
    use super::*;

    // One growth at a time: a second call while the first holds the turn answers not yet.
    #[test]
    fn a_second_call_waits_for_the_first() {
        let turn = GROWING.lock().unwrap();
        let growth = grow(GrowParams { disk_size: 1 << 30 }).unwrap();
        drop(turn);
        assert_eq!(growth.result, Outcome::NotYet);
        assert_eq!(growth.reason.as_deref(), Some("a growth is running"));
    }

    #[test]
    fn fills_on_the_hosts_terms() {
        let sizes = Sizes {
            disk: 40 << 30,
            volume: "/".into(),
            partition: (40 << 30) - (2 << 20),
            volume_size: (39 << 30),
            volume_free: 30 << 30,
            space_after: 1 << 20,
        };
        assert!(sizes.fills());
        assert!(
            !Sizes {
                space_after: 20 << 20,
                ..sizes.clone()
            }
            .fills()
        );
        assert!(
            !Sizes {
                volume_size: (32 << 30),
                ..sizes
            }
            .fills()
        );
    }

    #[test]
    fn answers_in_the_hosts_words() {
        let growth = Growth::because(Outcome::ToolFailed, "x".repeat(2000), &Sizes::default());
        let json = serde_json::to_value(&growth).unwrap();
        assert_eq!(json["result"], "tool-failed");
        assert_eq!(json["reason"].as_str().unwrap().len(), MAX_REASON);
        assert_eq!(json["diskSize"], 0);
        assert!(json.get("recovery").is_none());
        let already =
            serde_json::to_value(Growth::new(Outcome::AlreadyFills, &Sizes::default())).unwrap();
        assert_eq!(already["result"], "already-fills");
    }

    #[test]
    fn a_tools_failure_names_its_last_line() {
        let ran = Ran {
            code: Some(2),
            last_line: "FAILED: failed to resize".into(),
            stdout: Vec::new(),
        };
        assert_eq!(
            ran.failure("growpart"),
            "growpart exited with 2: FAILED: failed to resize"
        );
    }
}
