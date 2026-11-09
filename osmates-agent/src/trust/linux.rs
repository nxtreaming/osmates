use std::io;
use std::path::{Path, PathBuf};
use std::process::Output;

use super::{State, pem, remove_file, write_public};
use crate::protocol::RpcError;

pub const FILE: &str = "/etc/osmates/authority.pem";
const TOOL_FOLDERS: [&str; 4] = ["/usr/sbin", "/sbin", "/usr/bin", "/bin"];

// Where a family of distributions keeps the anchors its tool adds to the system's bundle.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Distribution {
    pub anchors: &'static str,
    pub file: &'static str,
    pub tool: &'static str,
    pub arguments: &'static [&'static str],
}

pub const DISTRIBUTIONS: [Distribution; 3] = [
    // Debian and Ubuntu: update-ca-certificates(8) reads .crt files here.
    Distribution {
        anchors: "/usr/local/share/ca-certificates",
        file: "osmates-authority.crt",
        tool: "update-ca-certificates",
        arguments: &[],
    },
    // Fedora: update-ca-trust(8).
    Distribution {
        anchors: "/etc/pki/ca-trust/source/anchors",
        file: "osmates-authority.pem",
        tool: "update-ca-trust",
        arguments: &["extract"],
    },
    // Arch, which Omarchy is built on: its update-ca-trust reads the local trust source.
    Distribution {
        anchors: "/etc/ca-certificates/trust-source/anchors",
        file: "osmates-authority.crt",
        tool: "update-ca-trust",
        arguments: &[],
    },
];

// The guest's file system under `root`, `/` but in tests, and the tool runner.
pub struct Linux<R> {
    pub root: PathBuf,
    pub run: R,
}

#[cfg(target_os = "linux")]
pub fn system() -> Linux<impl Fn(&Path, &[&str]) -> io::Result<Output>> {
    use std::process::{Command, Stdio};
    Linux {
        root: PathBuf::from("/"),
        run: |tool: &Path, arguments: &[&str]| {
            Command::new(tool)
                .args(arguments)
                .env_clear()
                .env("PATH", "/usr/sbin:/usr/bin:/sbin:/bin")
                .env("LC_ALL", "C")
                .stdin(Stdio::null())
                .output()
        },
    }
}

impl<R: Fn(&Path, &[&str]) -> io::Result<Output>> Linux<R> {
    fn path(&self, absolute: &str) -> PathBuf {
        self.root.join(absolute.trim_start_matches('/'))
    }

    // The first family whose anchor folder and tool the guest has.
    pub fn distribution(&self) -> Option<(Distribution, PathBuf)> {
        DISTRIBUTIONS.iter().find_map(|distribution| {
            if !self.path(distribution.anchors).is_dir() {
                return None;
            }
            let tool = TOOL_FOLDERS
                .iter()
                .map(|folder| self.path(folder).join(distribution.tool))
                .find(|path| path.is_file())?;
            Some((*distribution, tool))
        })
    }

    pub fn install(&self, der: &[u8]) -> Result<State, RpcError> {
        let text = pem(der);
        write_public(&self.path(FILE), &text)
            .map_err(|error| RpcError::system(&format!("cannot write {FILE}"), &error))?;
        let Some((distribution, tool)) = self.distribution() else {
            return Err(RpcError::unavailable(format!(
                "the guest has neither update-ca-certificates nor update-ca-trust; the authority is only in {FILE}"
            )));
        };
        let anchor = self.path(distribution.anchors).join(distribution.file);
        write_public(&anchor, &text).map_err(|error| {
            RpcError::system(&format!("cannot write {}", anchor.display()), &error)
        })?;
        self.update(distribution, &tool)?;
        Ok(State::Trusted)
    }

    pub fn remove(&self) -> Result<State, RpcError> {
        let mut removed = false;
        for distribution in DISTRIBUTIONS {
            let anchor = self.path(distribution.anchors).join(distribution.file);
            removed |= remove_file(&anchor).map_err(|error| {
                RpcError::system(&format!("cannot remove {}", anchor.display()), &error)
            })?;
        }
        if removed && let Some((distribution, tool)) = self.distribution() {
            self.update(distribution, &tool)?;
        }
        remove_file(&self.path(FILE))
            .map_err(|error| RpcError::system(&format!("cannot remove {FILE}"), &error))?;
        Ok(State::Removed)
    }

    fn update(&self, distribution: Distribution, tool: &Path) -> Result<(), RpcError> {
        let output = (self.run)(tool, distribution.arguments).map_err(|error| {
            RpcError::system(&format!("cannot run {}", distribution.tool), &error)
        })?;
        if output.status.success() {
            return Ok(());
        }
        let message = String::from_utf8_lossy(&output.stderr);
        let error = io::Error::other(format!(
            "{} {}: {}",
            distribution.tool,
            output.status,
            message.trim()
        ));
        Err(RpcError::system("cannot update the system's trust", &error))
    }
}

#[cfg(test)]
mod tests {
    use std::cell::RefCell;
    use std::fs;
    use std::os::unix::process::ExitStatusExt;
    use std::process::ExitStatus;

    use super::super::tests::AUTHORITY;
    use super::*;

    struct Root(PathBuf);

    impl Root {
        fn new(name: &str) -> Root {
            let path =
                std::env::temp_dir().join(format!("osmates-trust-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            Root(path)
        }

        fn folder(&self, path: &str) {
            fs::create_dir_all(self.0.join(path.trim_start_matches('/'))).unwrap();
        }

        fn tool(&self, path: &str) {
            let path = self.0.join(path.trim_start_matches('/'));
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, "").unwrap();
        }

        fn has(&self, path: &str) -> bool {
            self.0.join(path.trim_start_matches('/')).exists()
        }
    }

    impl Drop for Root {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn ran(code: i32) -> io::Result<Output> {
        Ok(Output {
            status: ExitStatus::from_raw(code << 8),
            stdout: Vec::new(),
            stderr: b"it failed".to_vec(),
        })
    }

    fn system<'a>(
        root: &Root,
        calls: &'a RefCell<Vec<String>>,
        code: i32,
    ) -> Linux<impl Fn(&Path, &[&str]) -> io::Result<Output> + 'a> {
        let base = root.0.clone();
        Linux {
            root: root.0.clone(),
            run: move |tool: &Path, arguments: &[&str]| {
                let tool = tool.strip_prefix(&base).unwrap().display().to_string();
                calls.borrow_mut().push(
                    [tool]
                        .into_iter()
                        .chain(arguments.iter().map(|a| a.to_string()))
                        .collect::<Vec<_>>()
                        .join(" "),
                );
                ran(code)
            },
        }
    }

    #[test]
    fn linux_picks_the_anchor_directory_of_its_distribution() {
        let cases = [
            (
                "debian",
                "/usr/local/share/ca-certificates",
                "/usr/sbin/update-ca-certificates",
                "usr/sbin/update-ca-certificates",
            ),
            (
                "fedora",
                "/etc/pki/ca-trust/source/anchors",
                "/usr/bin/update-ca-trust",
                "usr/bin/update-ca-trust extract",
            ),
            (
                "arch",
                "/etc/ca-certificates/trust-source/anchors",
                "/usr/bin/update-ca-trust",
                "usr/bin/update-ca-trust",
            ),
        ];
        for (name, anchors, tool, call) in cases {
            let root = Root::new(name);
            root.folder(anchors);
            root.tool(tool);
            let calls = RefCell::new(Vec::new());
            let linux = system(&root, &calls, 0);
            let (distribution, _) = linux.distribution().unwrap();
            assert_eq!(distribution.anchors, anchors, "{name}");
            assert_eq!(linux.install(AUTHORITY).unwrap(), State::Trusted);
            let anchor = format!("{anchors}/{}", distribution.file);
            let written = fs::read_to_string(root.0.join(anchor.trim_start_matches('/'))).unwrap();
            assert_eq!(written, pem(AUTHORITY), "{name}");
            assert_eq!(*calls.borrow(), [call], "{name}");
        }
    }

    #[test]
    fn an_anchor_folder_without_its_tool_is_not_the_distribution() {
        let root = Root::new("no-tool");
        root.folder("/etc/pki/ca-trust/source/anchors");
        root.folder("/usr/local/share/ca-certificates");
        root.tool("/usr/sbin/update-ca-trust");
        let calls = RefCell::new(Vec::new());
        let (distribution, _) = system(&root, &calls, 0).distribution().unwrap();
        assert_eq!(distribution.tool, "update-ca-trust");
    }

    #[test]
    fn linux_writes_the_fixed_authority_file() {
        let root = Root::new("fixed");
        root.folder("/usr/local/share/ca-certificates");
        root.tool("/usr/sbin/update-ca-certificates");
        let calls = RefCell::new(Vec::new());
        system(&root, &calls, 0).install(AUTHORITY).unwrap();
        let path = root.0.join(FILE.trim_start_matches('/'));
        assert_eq!(fs::read_to_string(&path).unwrap(), pem(AUTHORITY));
        use std::os::unix::fs::PermissionsExt;
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o644
        );
    }

    #[test]
    fn linux_without_a_trust_tool_is_unavailable() {
        let root = Root::new("bare");
        root.folder("/usr/local/share/ca-certificates");
        let calls = RefCell::new(Vec::new());
        let error = system(&root, &calls, 0).install(AUTHORITY).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert!(root.has(FILE));
        assert!(calls.borrow().is_empty());
    }

    #[test]
    fn a_failing_tool_fails_the_install() {
        let root = Root::new("failing");
        root.folder("/usr/local/share/ca-certificates");
        root.tool("/usr/sbin/update-ca-certificates");
        let calls = RefCell::new(Vec::new());
        let error = system(&root, &calls, 1).install(AUTHORITY).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(error.message.contains("it failed"));
    }

    #[test]
    fn removing_takes_out_the_anchor_and_the_file() {
        let root = Root::new("remove");
        root.folder("/usr/local/share/ca-certificates");
        root.tool("/usr/sbin/update-ca-certificates");
        let calls = RefCell::new(Vec::new());
        let linux = system(&root, &calls, 0);
        linux.install(AUTHORITY).unwrap();
        assert_eq!(linux.remove().unwrap(), State::Removed);
        assert!(!root.has("/usr/local/share/ca-certificates/osmates-authority.crt"));
        assert!(!root.has(FILE));
        assert_eq!(calls.borrow().len(), 2);
        // Nothing left to remove runs no tool.
        assert_eq!(linux.remove().unwrap(), State::Removed);
        assert_eq!(calls.borrow().len(), 2);
    }
}
