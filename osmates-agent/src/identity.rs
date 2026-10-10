// Who the agent is (ADR-0040): its version, for people, and its build, the SHA-256 of its own executable, which
// tells two builds apart.

use std::fs::File;
use std::io::{self, Read};
use std::path::Path;
use std::sync::OnceLock;

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

// The reason of a failed update, at most this long, so that a hello stays small.
pub const MAX_REASON: usize = 1024;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Identity {
    pub version: String,
    pub build: String,
    pub os: String,
    pub arch: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub failed_update: Option<Failure>,
}

impl Identity {
    // This agent, with the build read once.
    pub fn current() -> Identity {
        Identity {
            version: env!("CARGO_PKG_VERSION").to_string(),
            build: build().to_string(),
            os: std::env::consts::OS.to_string(),
            arch: std::env::consts::ARCH.to_string(),
            failed_update: None,
        }
    }
}

// An update that did not replace the agent: the build it would have installed, and why. Windows keeps it in
// update-failure.json beside the agent, which a later agent reads at its start.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct Failure {
    pub build: String,
    pub reason: String,
}

impl Failure {
    pub fn new(build: &str, reason: &str) -> Failure {
        let mut end = reason.len().min(MAX_REASON);
        while !reason.is_char_boundary(end) {
            end -= 1;
        }
        Failure {
            build: build.to_string(),
            reason: reason[..end].to_string(),
        }
    }

    pub fn read(record: &Path) -> Option<Failure> {
        let text = std::fs::read(record).ok()?;
        let failure: Failure = serde_json::from_slice(&text).ok()?;
        Some(Failure::new(&failure.build, &failure.reason))
    }
}

static BUILD: OnceLock<String> = OnceLock::new();

// The running executable, read when the agent starts: something may replace the file while it runs.
pub fn build() -> &'static str {
    BUILD.get_or_init(|| {
        sha256(&executable()).unwrap_or_else(|error| {
            eprintln!("Cannot read the agent's own executable: {error}");
            std::process::exit(1)
        })
    })
}

// Linux names the file the process runs even after something renamed another over its path.
#[cfg(target_os = "linux")]
fn executable() -> std::path::PathBuf {
    "/proc/self/exe".into()
}

#[cfg(not(target_os = "linux"))]
fn executable() -> std::path::PathBuf {
    std::env::current_exe().unwrap_or_else(|error| {
        eprintln!("Cannot find the agent's own executable: {error}");
        std::process::exit(1)
    })
}

pub fn sha256(path: &Path) -> io::Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 64 * 1024];
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => hasher.update(&buffer[..count]),
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    }
    Ok(hex(&hasher.finalize()))
}

pub fn hex(bytes: &[u8]) -> String {
    bytes.iter().map(|byte| format!("{byte:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_build_is_the_executables_sha256() {
        let executable = std::env::current_exe().unwrap();
        let contents = std::fs::read(executable).unwrap();
        assert_eq!(build(), hex(&Sha256::digest(&contents)));
        assert_eq!(build().len(), 64);
    }

    #[test]
    fn cuts_a_long_reason_at_a_character() {
        let failure = Failure::new("b", &"é".repeat(MAX_REASON));
        assert_eq!(failure.reason.len(), MAX_REASON);
        let failure = Failure::new("b", &format!("x{}", "é".repeat(MAX_REASON)));
        assert_eq!(failure.reason.len(), MAX_REASON - 1);
    }

    #[test]
    fn keeps_a_failure_in_a_record() {
        let record =
            std::env::temp_dir().join(format!("osmates-failure-{}.json", std::process::id()));
        let failure = Failure::new(&"a".repeat(64), "the new agent did not answer");
        std::fs::write(&record, serde_json::to_vec(&failure).unwrap()).unwrap();
        assert_eq!(Failure::read(&record), Some(failure));
        std::fs::write(&record, b"{\"build\": 1}").unwrap();
        assert_eq!(Failure::read(&record), None);
        std::fs::remove_file(&record).unwrap();
        assert_eq!(Failure::read(&record), None);
    }
}
