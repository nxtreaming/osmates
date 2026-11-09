use std::fs;
use std::path::PathBuf;

use sha2::{Digest, Sha256};

use super::{State, der_of_pem, pem, remove_file, write_public};
use crate::identity::hex;
use crate::protocol::RpcError;

pub const FILE: &str = "/Library/Application Support/OSMates/authority.pem";
pub const SYSTEM_KEYCHAIN: &str = "/Library/Keychains/System.keychain";

// What the agent asks of macOS: the admin trust settings, the account at the screen, and security(1).
pub trait Session {
    fn trusted(&self, der: &[u8]) -> Result<bool, RpcError>;
    fn console(&self) -> Option<u32>;
    // As root, in the console user's session with `uid`, where an administrator's prompt can show.
    fn security(&self, uid: Option<u32>, arguments: &[&str]) -> Result<(), RpcError>;
}

pub struct Mac<S> {
    pub root: PathBuf,
    pub session: S,
}

#[cfg(target_os = "macos")]
pub fn system() -> Mac<impl Session> {
    Mac {
        root: PathBuf::from("/"),
        session: real::System,
    }
}

impl<S: Session> Mac<S> {
    fn path(&self) -> PathBuf {
        self.root.join(FILE.trim_start_matches('/'))
    }

    // A launch daemon can't change trust settings, so nothing prompts unless the person asked (ADR-0160 point 7).
    pub fn install(&self, der: &[u8], approve: bool) -> Result<State, RpcError> {
        write_public(&self.path(), &pem(der))
            .map_err(|error| RpcError::system(&format!("cannot write {FILE}"), &error))?;
        if self.session.trusted(der)? {
            return Ok(State::Trusted);
        }
        if !approve {
            return Ok(State::AwaitingApproval);
        }
        let uid = self
            .session
            .console()
            .ok_or_else(|| RpcError::not_signed_in(None))?;
        self.session.security(
            Some(uid),
            &[
                "add-trusted-cert",
                "-d",
                "-r",
                "trustRoot",
                "-p",
                "ssl",
                "-k",
                SYSTEM_KEYCHAIN,
                FILE,
            ],
        )?;
        Ok(if self.session.trusted(der)? {
            State::Trusted
        } else {
            State::AwaitingApproval
        })
    }

    pub fn remove(&self) -> Result<State, RpcError> {
        let path = self.path();
        let Some(der) = fs::read_to_string(&path)
            .ok()
            .as_deref()
            .and_then(der_of_pem)
        else {
            remove_file(&path)
                .map_err(|error| RpcError::system(&format!("cannot remove {FILE}"), &error))?;
            return Ok(State::Removed);
        };
        if self.session.trusted(&der)? {
            let uid = self
                .session
                .console()
                .ok_or_else(|| RpcError::not_signed_in(None))?;
            self.session
                .security(Some(uid), &["remove-trusted-cert", "-d", FILE])?;
            let digest = hex(&Sha256::digest(&der));
            // add-trusted-cert put it in the System keychain, where nothing else needs it.
            if let Err(error) = self.session.security(
                None,
                &["delete-certificate", "-Z", &digest, SYSTEM_KEYCHAIN],
            ) {
                eprintln!(
                    "The authority stays in the System keychain: {}",
                    error.message
                );
            }
        }
        remove_file(&path)
            .map_err(|error| RpcError::system(&format!("cannot remove {FILE}"), &error))?;
        Ok(State::Removed)
    }
}

#[cfg(target_os = "macos")]
mod real {
    use std::io::{self, Read};
    use std::os::unix::process::CommandExt;
    use std::process::{Command, Stdio};
    use std::thread;
    use std::time::{Duration, Instant};

    use super::Session;
    use crate::cf::{self, Cf, Raw};
    use crate::protocol::RpcError;
    use crate::session;

    // The person answers the administrator's prompt within this.
    const APPROVAL_WAIT: Duration = Duration::from_secs(60);
    const ADMIN_DOMAIN: u32 = 1;
    const ITEM_NOT_FOUND: i32 = -25300;
    const TRUST_ROOT: i32 = 1;
    const TRUST_AS_ROOT: i32 = 2;

    #[link(name = "Security", kind = "framework")]
    unsafe extern "C" {
        fn SecCertificateCreateWithData(allocator: Raw, data: Raw) -> Raw;
        fn SecTrustSettingsCopyTrustSettings(
            certificate: Raw,
            domain: u32,
            settings: *mut Raw,
        ) -> i32;
    }

    pub struct System;

    impl Session for System {
        // An empty list, or a setting without a result, trusts as a root (SecTrustSettings.h).
        fn trusted(&self, der: &[u8]) -> Result<bool, RpcError> {
            let data = cf::data(der);
            // SAFETY: a CFData of the bytes; the certificate comes back owned or null.
            let certificate =
                unsafe { Cf::owned(SecCertificateCreateWithData(std::ptr::null(), data.raw())) }
                    .ok_or_else(|| {
                        RpcError::invalid_params("the bytes are not a certificate macOS reads")
                    })?;
            let mut settings: Raw = std::ptr::null();
            // SAFETY: a valid certificate; the settings come back owned.
            let status = unsafe {
                SecTrustSettingsCopyTrustSettings(certificate.raw(), ADMIN_DOMAIN, &mut settings)
            };
            if status == ITEM_NOT_FOUND {
                return Ok(false);
            }
            if status != 0 {
                let error = io::Error::other(format!(
                    "SecTrustSettingsCopyTrustSettings answered {status}"
                ));
                return Err(RpcError::system(
                    "cannot read the system's trust settings",
                    &error,
                ));
            }
            // SAFETY: the call succeeded, so `settings` is an owned array.
            let Some(items) = unsafe { Cf::owned(settings) }.and_then(|settings| settings.items())
            else {
                return Ok(false);
            };
            // A CFSTR macro in SecTrustSettings.h, not an exported symbol.
            let key = cf::string("kSecTrustSettingsResult");
            Ok(items.is_empty()
                || items.iter().any(|setting| {
                    setting
                        .get(key.raw())
                        .and_then(|result| result.integer())
                        .is_none_or(|result| result == TRUST_ROOT || result == TRUST_AS_ROOT)
                }))
        }

        fn console(&self) -> Option<u32> {
            session::console_user().map(|(_, uid)| uid)
        }

        fn security(&self, uid: Option<u32>, arguments: &[&str]) -> Result<(), RpcError> {
            let mut command = match uid {
                Some(uid) => {
                    let mut command = Command::new("/bin/launchctl");
                    command.args(["asuser", &uid.to_string(), "/usr/bin/security"]);
                    command
                }
                None => Command::new("/usr/bin/security"),
            };
            let mut child = command
                .args(arguments)
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::piped())
                .process_group(0)
                .spawn()
                .map_err(|error| RpcError::system("cannot run security", &error))?;
            let deadline = Instant::now() + APPROVAL_WAIT;
            let status = loop {
                match child.try_wait() {
                    Ok(Some(status)) => break status,
                    Ok(None) if Instant::now() < deadline => {
                        thread::sleep(Duration::from_millis(100))
                    }
                    Ok(None) => {
                        // SAFETY: no memory requirements; the group's leader is not reaped yet.
                        unsafe { libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL) };
                        let _ = child.wait();
                        return Err(RpcError::unavailable(
                            "no administrator answered the prompt within 60 seconds",
                        ));
                    }
                    Err(error) => return Err(RpcError::system("cannot wait for security", &error)),
                }
            };
            if status.success() {
                return Ok(());
            }
            let mut message = String::new();
            if let Some(mut stderr) = child.stderr.take() {
                let _ = stderr.read_to_string(&mut message);
            }
            Err(RpcError::unavailable(format!(
                "security {} {status}: {}",
                arguments.first().unwrap_or(&""),
                message.trim()
            )))
        }
    }
}

#[cfg(test)]
mod tests {
    use std::cell::{Cell, RefCell};

    use super::super::tests::AUTHORITY;
    use super::*;

    #[derive(Default)]
    struct Fake {
        trusted: Cell<bool>,
        approves: bool,
        console: Option<u32>,
        calls: RefCell<Vec<String>>,
    }

    impl Session for &Fake {
        fn trusted(&self, _der: &[u8]) -> Result<bool, RpcError> {
            Ok(self.trusted.get())
        }

        fn console(&self) -> Option<u32> {
            self.console
        }

        fn security(&self, uid: Option<u32>, arguments: &[&str]) -> Result<(), RpcError> {
            self.calls
                .borrow_mut()
                .push(format!("{uid:?} {}", arguments.join(" ")));
            match arguments.first() {
                Some(&"add-trusted-cert") if self.approves => self.trusted.set(true),
                Some(&"add-trusted-cert") => {
                    return Err(RpcError::unavailable(
                        "security add-trusted-cert exit status: 1",
                    ));
                }
                Some(&"remove-trusted-cert") => self.trusted.set(false),
                _ => {}
            }
            Ok(())
        }
    }

    fn root(name: &str) -> PathBuf {
        let path =
            std::env::temp_dir().join(format!("osmates-trust-mac-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        path
    }

    #[test]
    fn macos_writes_the_file_and_prompts_only_when_asked() {
        let fake = Fake {
            approves: true,
            console: Some(501),
            ..Fake::default()
        };
        let mac = Mac {
            root: root("install"),
            session: &fake,
        };
        assert_eq!(
            mac.install(AUTHORITY, false).unwrap(),
            State::AwaitingApproval
        );
        assert_eq!(fs::read_to_string(mac.path()).unwrap(), pem(AUTHORITY));
        assert!(fake.calls.borrow().is_empty());

        assert_eq!(mac.install(AUTHORITY, true).unwrap(), State::Trusted);
        assert_eq!(
            *fake.calls.borrow(),
            [format!(
                "Some(501) add-trusted-cert -d -r trustRoot -p ssl -k {SYSTEM_KEYCHAIN} {FILE}"
            )]
        );
        // Trusted already: no second prompt.
        assert_eq!(mac.install(AUTHORITY, true).unwrap(), State::Trusted);
        assert_eq!(fake.calls.borrow().len(), 1);
        let _ = fs::remove_dir_all(&mac.root);
    }

    #[test]
    fn macos_approval_needs_someone_at_the_screen() {
        let fake = Fake {
            approves: true,
            ..Fake::default()
        };
        let mac = Mac {
            root: root("console"),
            session: &fake,
        };
        let error = mac.install(AUTHORITY, true).unwrap_err();
        assert_eq!(error.code, RpcError::NOT_SIGNED_IN);
        assert!(fake.calls.borrow().is_empty());
        let _ = fs::remove_dir_all(&mac.root);
    }

    #[test]
    fn macos_refused_approval_says_why() {
        let fake = Fake {
            console: Some(501),
            ..Fake::default()
        };
        let mac = Mac {
            root: root("refused"),
            session: &fake,
        };
        let error = mac.install(AUTHORITY, true).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        let _ = fs::remove_dir_all(&mac.root);
    }

    #[test]
    fn macos_remove_asks_only_when_trusted() {
        let fake = Fake {
            approves: true,
            console: Some(501),
            ..Fake::default()
        };
        let mac = Mac {
            root: root("remove"),
            session: &fake,
        };
        mac.install(AUTHORITY, false).unwrap();
        assert_eq!(mac.remove().unwrap(), State::Removed);
        assert!(fake.calls.borrow().is_empty());
        assert!(!mac.path().exists());

        mac.install(AUTHORITY, true).unwrap();
        fake.calls.borrow_mut().clear();
        assert_eq!(mac.remove().unwrap(), State::Removed);
        let digest = hex(&Sha256::digest(AUTHORITY));
        assert_eq!(
            *fake.calls.borrow(),
            [
                format!("Some(501) remove-trusted-cert -d {FILE}"),
                format!("None delete-certificate -Z {digest} {SYSTEM_KEYCHAIN}"),
            ]
        );
        assert!(!fake.trusted.get());
        assert!(!mac.path().exists());
        let _ = fs::remove_dir_all(&mac.root);
    }
}
