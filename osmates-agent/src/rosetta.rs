// Rosetta for Linux (ADR-0134): `rosetta/register`, and the boot unit's `osmates-agent rosetta`, mount the virtio-fs
// device tagged `rosetta` read-only at /run/osmates/rosetta and register its runtime with binfmt_misc as Apple's steps
// do. The same line goes to /run/binfmt.d first, so that systemd-binfmt, which drops every entry when it runs, registers
// it again. /run and the kernel's entries end with the boot.

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

#[cfg(any(target_os = "linux", all(test, unix)))]
const TAG: &str = "rosetta";
#[cfg(any(target_os = "linux", all(test, unix)))]
const MOUNT_POINT: &str = "/run/osmates/rosetta";
#[cfg(any(target_os = "linux", all(test, unix)))]
const INTERPRETER: &str = "/run/osmates/rosetta/rosetta";
// SELinux reads the share as unlabeled_t, which container_t may not map; container_ro_file_t it may.
#[cfg(any(target_os = "linux", all(test, unix)))]
const SELINUX_CONTEXT: &str = "system_u:object_r:container_ro_file_t:s0";

// Apple's magic and mask for x86_64 ELF programs, with preserve, credentials (which implies open-binary) and
// fix-binary, so that containers and chroots find the runtime opened at registration.
#[cfg(any(target_os = "linux", all(test, unix)))]
const LINE: &str = concat!(
    r":rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00",
    r":\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff",
    ":/run/osmates/rosetta/rosetta:PCF",
);

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RegisterParams {
    // After a restore: the saved run's entry and mount go, and both are made anew.
    #[serde(default)]
    #[cfg_attr(not(any(target_os = "linux", all(test, unix))), expect(dead_code))]
    again: bool,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Registered {
    // An entry the guest registered itself, for a runtime on the share, serves.
    by_guest: bool,
}

#[cfg(target_os = "linux")]
pub fn register(params: RegisterParams) -> Result<Registered, RpcError> {
    answer(register_with(&platform::System, params.again))
}

#[cfg(not(target_os = "linux"))]
pub fn register(_params: RegisterParams) -> Result<Registered, RpcError> {
    Err(RpcError::unavailable(
        "Rosetta for Linux runs in Linux guests only",
    ))
}

// The boot unit's: a machine without the share is no failure, and a failure goes to the journal (ADR-0134).
#[cfg(target_os = "linux")]
pub fn run() -> std::process::ExitCode {
    exit_code(register_with(&platform::System, false))
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn answer(outcome: Result<Outcome, RpcError>) -> Result<Registered, RpcError> {
    match outcome? {
        Outcome::Registered { by_guest } => Ok(Registered { by_guest }),
        Outcome::NoShare => Err(RpcError::unavailable("the machine has no Rosetta share")),
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn exit_code(outcome: Result<Outcome, RpcError>) -> std::process::ExitCode {
    match outcome {
        Ok(_) => std::process::ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("osmates-agent rosetta: {}", error.message);
            std::process::ExitCode::FAILURE
        }
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
#[derive(Debug, PartialEq)]
enum Outcome {
    Registered { by_guest: bool },
    NoShare,
}

// What registering needs of the guest, apart from the logic that decides what to do.
#[cfg(any(target_os = "linux", all(test, unix)))]
trait System {
    fn has_register(&self) -> bool;
    fn mount_binfmt_misc(&self) -> std::io::Result<()>;
    // The entry's file, None when there is no entry `rosetta`.
    fn entry(&self) -> std::io::Result<Option<String>>;
    fn remove_entry(&self) -> std::io::Result<()>;
    // /proc/self/mounts.
    fn mounts(&self) -> std::io::Result<String>;
    // Whether SELinux runs and its policy has the context; false without SELinux.
    fn selinux_knows(&self, context: &str) -> bool;
    // `data` is mount(2)'s, such as an SELinux context.
    fn mount_share(&self, data: Option<&str>) -> std::io::Result<()>;
    fn detach_share(&self) -> std::io::Result<()>;
    fn write_conf(&self, line: &str) -> std::io::Result<()>;
    fn register(&self, line: &str) -> std::io::Result<()>;
}

#[cfg(any(target_os = "linux", all(test, unix)))]
#[derive(Debug, PartialEq)]
enum Owner {
    Agent,
    Guest,
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn register_with(system: &impl System, again: bool) -> Result<Outcome, RpcError> {
    // A machine without the share is told by the mount alone, so binfmt_misc stays untouched there.
    if !again
        && share_mounts(&mounts(system)?).next().is_none()
        && let Err(error) = mount_share(system)
    {
        return share_refusal(error);
    }
    if !system.has_register() {
        system
            .mount_binfmt_misc()
            .map_err(|error| match error.raw_os_error() {
                Some(libc::ENODEV) => RpcError::unavailable(
                    "the guest's kernel has no binfmt_misc, which its module binfmt_misc gives",
                ),
                _ => RpcError::system(
                    "cannot mount binfmt_misc at /proc/sys/fs/binfmt_misc",
                    &error,
                ),
            })?;
    }
    if let Some(entry) = entry(system)? {
        match owner(&entry, &mounts(system)?)? {
            Owner::Guest => return Ok(Outcome::Registered { by_guest: true }),
            Owner::Agent if !again => return Ok(Outcome::Registered { by_guest: false }),
            Owner::Agent => {
                system.remove_entry().map_err(|error| {
                    RpcError::system("cannot remove the binfmt_misc entry rosetta", &error)
                })?;
            }
        }
    }
    // The saved run's mount goes even when its entry did not make the save.
    if again && is_mounted(&mounts(system)?) {
        system
            .detach_share()
            .map_err(|error| RpcError::system(&format!("cannot detach {MOUNT_POINT}"), &error))?;
    }
    if !is_mounted(&mounts(system)?)
        && let Err(error) = mount_share(system)
    {
        return share_refusal(error);
    }
    system.write_conf(LINE).map_err(|error| {
        RpcError::system("cannot write /run/binfmt.d/zz-osmates-rosetta.conf", &error)
    })?;
    match system.register(LINE) {
        Ok(()) => Ok(Outcome::Registered { by_guest: false }),
        // systemd-binfmt registered it from the conf meanwhile.
        Err(error) if error.raw_os_error() == Some(libc::EEXIST) => {
            let entry = entry(system)?.ok_or_else(|| {
                RpcError::system("cannot register Rosetta with binfmt_misc", &error)
            })?;
            let by_guest = owner(&entry, &mounts(system)?)? == Owner::Guest;
            Ok(Outcome::Registered { by_guest })
        }
        Err(error) => Err(RpcError::system(
            "cannot register Rosetta with binfmt_misc",
            &error,
        )),
    }
}

// An unlabeled share still serves programs outside containers, so a policy that refuses the label gets that one.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn mount_share(system: &impl System) -> std::io::Result<()> {
    if !system.selinux_knows(SELINUX_CONTEXT) {
        return system.mount_share(None);
    }
    match system.mount_share(Some(&format!("context=\"{SELINUX_CONTEXT}\""))) {
        Err(error) if matches!(error.raw_os_error(), Some(libc::EACCES | libc::EPERM)) => {
            system.mount_share(None)
        }
        mounted => mounted,
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn share_refusal(error: std::io::Error) -> Result<Outcome, RpcError> {
    match error.raw_os_error() {
        // virtio-fs answers a tag the machine lacks with EINVAL.
        Some(libc::EINVAL) => Ok(Outcome::NoShare),
        Some(libc::ENODEV) => Err(RpcError::system(
            "cannot mount Rosetta: the guest's kernel has no virtiofs, which its module virtiofs gives",
            &error,
        )),
        _ => Err(RpcError::system(
            &format!("cannot mount the share device {TAG} at {MOUNT_POINT}"),
            &error,
        )),
    }
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn entry(system: &impl System) -> Result<Option<String>, RpcError> {
    system
        .entry()
        .map_err(|error| RpcError::system("cannot read the binfmt_misc entry rosetta", &error))
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn mounts(system: &impl System) -> Result<String, RpcError> {
    system
        .mounts()
        .map_err(|error| RpcError::system("cannot list the guest's mounts", &error))
}

// An entry for the runtime at the agent's mount is its own; one for a runtime on another mount of the share, such as
// Apple's steps run by hand, is the guest's and serves as well.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn owner(entry: &str, mounts: &str) -> Result<Owner, RpcError> {
    let mut lines = entry.lines();
    if lines.next() != Some("enabled") {
        return Err(RpcError::unavailable(
            "the guest turned off its binfmt_misc entry rosetta",
        ));
    }
    let interpreter = lines.find_map(|line| line.strip_prefix("interpreter "));
    match interpreter {
        Some(INTERPRETER) => Ok(Owner::Agent),
        Some(path) if on_share(path, mounts) => Ok(Owner::Guest),
        _ => Err(RpcError::unavailable(format!(
            "the guest registers its own binfmt_misc entry rosetta, for {}; OSMates leaves it",
            interpreter.unwrap_or("no interpreter")
        ))),
    }
}

// The virtio-fs mounts of the share, by their mount points.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn share_mounts(mounts: &str) -> impl Iterator<Item = String> + '_ {
    mounts.lines().filter_map(|line| {
        let mut fields = line.split(' ');
        let (source, point, kind) = (fields.next()?, fields.next()?, fields.next()?);
        (unescaped(source) == TAG && kind == "virtiofs").then(|| unescaped(point))
    })
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn is_mounted(mounts: &str) -> bool {
    share_mounts(mounts).any(|point| point == MOUNT_POINT)
}

#[cfg(any(target_os = "linux", all(test, unix)))]
fn on_share(path: &str, mounts: &str) -> bool {
    share_mounts(mounts).any(|point| {
        point == "/"
            || path
                .strip_prefix(point.as_str())
                .is_some_and(|rest| rest.starts_with('/'))
    })
}

// /proc/self/mounts writes a space, a tab, a newline and a backslash as octal escapes.
#[cfg(any(target_os = "linux", all(test, unix)))]
pub(crate) fn unescaped(field: &str) -> String {
    let bytes = field.as_bytes();
    let mut result = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        let octal = bytes.get(index + 1..index + 4).and_then(|digits| {
            digits
                .iter()
                .all(|digit| (b'0'..=b'7').contains(digit))
                .then(|| {
                    digits
                        .iter()
                        .fold(0u32, |value, digit| value * 8 + u32::from(digit - b'0'))
                })
        });
        match octal {
            Some(value) if bytes[index] == b'\\' && value <= 0xFF => {
                result.push(value as u8);
                index += 4;
            }
            _ => {
                result.push(bytes[index]);
                index += 1;
            }
        }
    }
    String::from_utf8_lossy(&result).into_owned()
}

#[cfg(target_os = "linux")]
mod platform {
    use std::ffi::CString;
    use std::io;
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt};

    use super::MOUNT_POINT;

    const BINFMT_MISC: &str = "/proc/sys/fs/binfmt_misc";
    const SELINUX_FS: &str = "/sys/fs/selinux";
    const CONF_FOLDER: &str = "/run/binfmt.d";
    const CONF: &str = "/run/binfmt.d/zz-osmates-rosetta.conf";

    pub struct System;

    impl super::System for System {
        fn has_register(&self) -> bool {
            std::path::Path::new(BINFMT_MISC).join("register").exists()
        }

        fn mount_binfmt_misc(&self) -> io::Result<()> {
            mount(c"binfmt_misc", BINFMT_MISC, c"binfmt_misc", 0, None)
        }

        fn entry(&self) -> io::Result<Option<String>> {
            match std::fs::read_to_string(format!("{BINFMT_MISC}/rosetta")) {
                Ok(entry) => Ok(Some(entry)),
                Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
                Err(error) => Err(error),
            }
        }

        fn remove_entry(&self) -> io::Result<()> {
            std::fs::write(format!("{BINFMT_MISC}/rosetta"), "-1")
        }

        fn mounts(&self) -> io::Result<String> {
            std::fs::read_to_string("/proc/self/mounts")
        }

        // As libselinux's security_check_context does: selinuxfs's context node takes a context the policy has.
        fn selinux_knows(&self, context: &str) -> bool {
            if !std::path::Path::new(SELINUX_FS).join("enforce").exists() {
                return false;
            }
            let mut written = context.as_bytes().to_vec();
            written.push(0);
            std::fs::OpenOptions::new()
                .read(true)
                .write(true)
                .open(format!("{SELINUX_FS}/context"))
                .and_then(|mut node| io::Write::write_all(&mut node, &written))
                .is_ok()
        }

        fn mount_share(&self, data: Option<&str>) -> io::Result<()> {
            std::fs::DirBuilder::new()
                .recursive(true)
                .mode(0o755)
                .create(MOUNT_POINT)?;
            let tag = CString::new(super::TAG).map_err(|_| io::ErrorKind::InvalidInput)?;
            let data = data
                .map(CString::new)
                .transpose()
                .map_err(|_| io::ErrorKind::InvalidInput)?;
            mount(
                &tag,
                MOUNT_POINT,
                c"virtiofs",
                libc::MS_RDONLY | libc::MS_NOSUID | libc::MS_NODEV,
                data.as_deref(),
            )
        }

        fn detach_share(&self) -> io::Result<()> {
            let point = CString::new(MOUNT_POINT).map_err(|_| io::ErrorKind::InvalidInput)?;
            // SAFETY: the path is NUL-terminated.
            if unsafe { libc::umount2(point.as_ptr(), libc::MNT_DETACH) } != 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(())
        }

        fn write_conf(&self, line: &str) -> io::Result<()> {
            std::fs::DirBuilder::new()
                .recursive(true)
                .mode(0o755)
                .create(CONF_FOLDER)?;
            let staged = format!("{CONF}.new");
            let mut file = std::fs::OpenOptions::new()
                .write(true)
                .create(true)
                .truncate(true)
                .mode(0o644)
                .open(&staged)?;
            io::Write::write_all(&mut file, format!("{line}\n").as_bytes())?;
            drop(file);
            std::fs::rename(staged, CONF)
        }

        // One write, as the kernel takes one rule per write.
        fn register(&self, line: &str) -> io::Result<()> {
            std::fs::write(format!("{BINFMT_MISC}/register"), line)
        }
    }

    fn mount(
        source: &std::ffi::CStr,
        point: &str,
        kind: &std::ffi::CStr,
        flags: libc::c_ulong,
        data: Option<&std::ffi::CStr>,
    ) -> io::Result<()> {
        let point = CString::new(point).map_err(|_| io::ErrorKind::InvalidInput)?;
        let data = data.map_or(std::ptr::null(), |data| {
            data.as_ptr().cast::<libc::c_void>()
        });
        // SAFETY: the strings are NUL-terminated and the data pointer is null or one of them.
        let mounted =
            unsafe { libc::mount(source.as_ptr(), point.as_ptr(), kind.as_ptr(), flags, data) };
        if mounted != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::io;

    const OURS: &str = "enabled\ninterpreter /run/osmates/rosetta/rosetta\nflags: POCF\noffset 0\n";
    const MOUNTED: &str = "rosetta /run/osmates/rosetta virtiofs ro,nosuid,nodev,relatime 0 0\n";

    // A guest as the agent sees it: its mounts, its entry, and what each call does or refuses with.
    struct FakeSystem {
        register_present: RefCell<bool>,
        entry: RefCell<Option<String>>,
        mounts: RefCell<String>,
        calls: RefCell<Vec<String>>,
        binfmt_misc_refusal: Option<i32>,
        mount_refusal: Option<i32>,
        register_refusal: Option<i32>,
        // What another registers between the conf and the agent's write, as systemd-binfmt does.
        registered_meanwhile: Option<String>,
        // The contexts SELinux's policy has; none without SELinux.
        selinux_policy: Vec<&'static str>,
        // What a mount with a label is refused with.
        labeled_mount_refusal: Option<i32>,
    }

    impl Default for FakeSystem {
        fn default() -> Self {
            FakeSystem {
                register_present: RefCell::new(true),
                entry: RefCell::new(None),
                mounts: RefCell::new(
                    "/dev/vda1 / ext4 rw 0 0\nosmates /mnt/osmates virtiofs rw 0 0\n".to_string(),
                ),
                calls: RefCell::new(Vec::new()),
                binfmt_misc_refusal: None,
                mount_refusal: None,
                register_refusal: None,
                registered_meanwhile: None,
                selinux_policy: Vec::new(),
                labeled_mount_refusal: None,
            }
        }
    }

    impl FakeSystem {
        fn call(&self, name: &str) {
            self.calls.borrow_mut().push(name.to_string());
        }

        fn calls(&self) -> Vec<String> {
            self.calls.borrow().clone()
        }
    }

    impl System for FakeSystem {
        fn has_register(&self) -> bool {
            *self.register_present.borrow()
        }

        fn mount_binfmt_misc(&self) -> io::Result<()> {
            self.call("mount binfmt_misc");
            if let Some(errno) = self.binfmt_misc_refusal {
                return Err(io::Error::from_raw_os_error(errno));
            }
            *self.register_present.borrow_mut() = true;
            Ok(())
        }

        fn entry(&self) -> io::Result<Option<String>> {
            Ok(self.entry.borrow().clone())
        }

        fn remove_entry(&self) -> io::Result<()> {
            self.call("remove entry");
            *self.entry.borrow_mut() = None;
            Ok(())
        }

        fn mounts(&self) -> io::Result<String> {
            Ok(self.mounts.borrow().clone())
        }

        fn selinux_knows(&self, context: &str) -> bool {
            self.selinux_policy.contains(&context)
        }

        fn mount_share(&self, data: Option<&str>) -> io::Result<()> {
            match data {
                Some(data) => self.call(&format!("mount share {data}")),
                None => self.call("mount share"),
            }
            if let (Some(errno), Some(_)) = (self.labeled_mount_refusal, data) {
                return Err(io::Error::from_raw_os_error(errno));
            }
            if let Some(errno) = self.mount_refusal {
                return Err(io::Error::from_raw_os_error(errno));
            }
            self.mounts.borrow_mut().push_str(MOUNTED);
            Ok(())
        }

        fn detach_share(&self) -> io::Result<()> {
            self.call("detach share");
            let left = self.mounts.borrow().replace(MOUNTED, "");
            *self.mounts.borrow_mut() = left;
            Ok(())
        }

        fn write_conf(&self, line: &str) -> io::Result<()> {
            self.call(&format!("conf {line}"));
            if let Some(entry) = &self.registered_meanwhile {
                *self.entry.borrow_mut() = Some(entry.clone());
            }
            Ok(())
        }

        fn register(&self, line: &str) -> io::Result<()> {
            self.call(&format!("register {line}"));
            if let Some(errno) = self.register_refusal {
                return Err(io::Error::from_raw_os_error(errno));
            }
            if self.entry.borrow().is_some() {
                return Err(io::Error::from_raw_os_error(libc::EEXIST));
            }
            *self.entry.borrow_mut() = Some(OURS.to_string());
            Ok(())
        }
    }

    fn registered(by_guest: bool) -> Result<Outcome, RpcError> {
        Ok(Outcome::Registered { by_guest })
    }

    #[test]
    fn register_line_is_apples_magic_mask_and_flags() {
        let fields: Vec<&str> = LINE.split(':').collect();
        assert_eq!(fields.len(), 8);
        assert_eq!(&fields[1..4], ["rosetta", "M", ""]);
        assert_eq!(
            fields[4],
            r"\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00"
        );
        assert_eq!(
            fields[5],
            r"\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff"
        );
        assert_eq!(fields[6], INTERPRETER);
        assert_eq!(fields[7], "PCF");
        // Linux takes a line of at most 1920 characters, and an interpreter of at most 127.
        assert!(LINE.len() <= 1920 && INTERPRETER.len() <= 127);
    }

    #[test]
    fn writes_the_conf_before_registering() {
        let system = FakeSystem::default();
        assert_eq!(register_with(&system, false), registered(false));
        assert_eq!(
            system.calls(),
            [
                "mount share".to_string(),
                format!("conf {LINE}"),
                format!("register {LINE}"),
            ]
        );
    }

    // container_t may map and execute container_ro_file_t, as unconfined processes may, so a container finds the
    // runtime binfmt_misc opened for it.
    #[test]
    fn mounts_the_share_with_a_label_containers_map_under_selinux() {
        let system = FakeSystem {
            selinux_policy: vec!["system_u:object_r:container_ro_file_t:s0"],
            ..FakeSystem::default()
        };
        assert_eq!(register_with(&system, false), registered(false));
        assert_eq!(
            system.calls()[0],
            r#"mount share context="system_u:object_r:container_ro_file_t:s0""#
        );

        // After a restore the share is mounted anew, with the label again.
        assert_eq!(register_with(&system, true), registered(false));
        assert!(
            system.calls().contains(
                &r#"mount share context="system_u:object_r:container_ro_file_t:s0""#.to_string()
            ),
            "{:?}",
            system.calls()
        );
    }

    // A guest without SELinux, or whose policy lacks the label or refuses it to the agent, mounts the share as it
    // was, so that Rosetta stays for programs outside containers.
    #[test]
    fn mounts_the_share_without_a_label_otherwise() {
        let system = FakeSystem {
            selinux_policy: vec!["system_u:object_r:bin_t:s0"],
            ..FakeSystem::default()
        };
        assert_eq!(register_with(&system, false), registered(false));
        assert_eq!(system.calls()[0], "mount share");

        let refused = FakeSystem {
            selinux_policy: vec!["system_u:object_r:container_ro_file_t:s0"],
            labeled_mount_refusal: Some(libc::EACCES),
            ..FakeSystem::default()
        };
        assert_eq!(register_with(&refused, false), registered(false));
        assert_eq!(
            &refused.calls()[..2],
            [
                r#"mount share context="system_u:object_r:container_ro_file_t:s0""#,
                "mount share"
            ]
        );

        // A labeled mount refused because the tag is missing is no share, as without the label.
        let missing = FakeSystem {
            selinux_policy: vec!["system_u:object_r:container_ro_file_t:s0"],
            labeled_mount_refusal: Some(libc::EINVAL),
            ..FakeSystem::default()
        };
        assert_eq!(register_with(&missing, false), Ok(Outcome::NoShare));
    }

    #[test]
    fn keeps_its_own_enabled_entry() {
        let system = FakeSystem::default();
        *system.entry.borrow_mut() = Some(OURS.to_string());
        system.mounts.borrow_mut().push_str(MOUNTED);
        assert_eq!(register_with(&system, false), registered(false));
        assert!(system.calls().is_empty());
    }

    #[test]
    fn a_disabled_entry_is_named() {
        let system = FakeSystem::default();
        *system.entry.borrow_mut() = Some(OURS.replace("enabled", "disabled"));
        let error = register_with(&system, false).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert_eq!(
            error.message,
            "the guest turned off its binfmt_misc entry rosetta"
        );
        assert_eq!(system.calls(), ["mount share"]);
    }

    // Apple's steps run by hand mount the share elsewhere and register its runtime: that entry serves, and the agent
    // writes nothing.
    #[test]
    fn counts_the_guests_own_entry_on_a_rosetta_mount() {
        let system = FakeSystem::default();
        system
            .mounts
            .borrow_mut()
            .push_str("rosetta /media/rosetta\\040share virtiofs ro 0 0\n");
        *system.entry.borrow_mut() =
            Some("enabled\ninterpreter /media/rosetta share/rosetta\nflags: OCF\n".to_string());
        assert_eq!(register_with(&system, false), registered(true));
        assert_eq!(register_with(&system, true), registered(true));
        assert!(system.calls().is_empty());
    }

    #[test]
    fn leaves_another_interpreter() {
        let system = FakeSystem::default();
        *system.entry.borrow_mut() = Some(
            "enabled\ninterpreter /usr/libexec/qemu-binfmt/x86_64-binfmt-P\nflags: PF\n"
                .to_string(),
        );
        let error = register_with(&system, false).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert_eq!(
            error.message,
            "the guest registers its own binfmt_misc entry rosetta, for \
             /usr/libexec/qemu-binfmt/x86_64-binfmt-P; OSMates leaves it"
        );
        assert_eq!(system.calls(), ["mount share"]);
    }

    #[test]
    fn rereads_the_entry_after_eexist() {
        let system = FakeSystem {
            registered_meanwhile: Some(OURS.to_string()),
            ..FakeSystem::default()
        };
        assert_eq!(register_with(&system, false), registered(false));

        let refused = FakeSystem {
            registered_meanwhile: Some(OURS.replace("enabled", "disabled")),
            ..FakeSystem::default()
        };
        assert_eq!(
            register_with(&refused, false).unwrap_err().code,
            RpcError::UNAVAILABLE
        );
    }

    #[test]
    fn again_removes_unmounts_and_registers() {
        let system = FakeSystem::default();
        *system.entry.borrow_mut() = Some(OURS.to_string());
        system.mounts.borrow_mut().push_str(MOUNTED);
        assert_eq!(register_with(&system, true), registered(false));
        assert_eq!(
            system.calls(),
            [
                "remove entry".to_string(),
                "detach share".to_string(),
                "mount share".to_string(),
                format!("conf {LINE}"),
                format!("register {LINE}"),
            ]
        );
    }

    #[test]
    fn again_mounts_anew_without_an_entry() {
        let system = FakeSystem::default();
        system.mounts.borrow_mut().push_str(MOUNTED);
        assert_eq!(register_with(&system, true), registered(false));
        assert_eq!(
            system.calls(),
            [
                "detach share".to_string(),
                "mount share".to_string(),
                format!("conf {LINE}"),
                format!("register {LINE}"),
            ]
        );
    }

    #[test]
    fn mounts_the_share_only_when_not_mounted() {
        let system = FakeSystem::default();
        system.mounts.borrow_mut().push_str(MOUNTED);
        assert_eq!(register_with(&system, false), registered(false));
        assert!(!system.calls().contains(&"mount share".to_string()));

        // A mount of another file system at the place is not the share.
        let other = FakeSystem::default();
        other
            .mounts
            .borrow_mut()
            .push_str("tmpfs /run/osmates/rosetta tmpfs rw 0 0\n");
        assert_eq!(register_with(&other, false), registered(false));
        assert_eq!(other.calls()[0], "mount share");
    }

    #[test]
    fn mounts_binfmt_misc_when_register_is_missing() {
        let system = FakeSystem::default();
        *system.register_present.borrow_mut() = false;
        assert_eq!(register_with(&system, false), registered(false));
        assert_eq!(&system.calls()[..2], ["mount share", "mount binfmt_misc"]);
    }

    #[test]
    fn names_a_kernel_without_binfmt_misc_or_virtiofs() {
        let system = FakeSystem {
            binfmt_misc_refusal: Some(libc::ENODEV),
            ..FakeSystem::default()
        };
        *system.register_present.borrow_mut() = false;
        let error = register_with(&system, false).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert_eq!(
            error.message,
            "the guest's kernel has no binfmt_misc, which its module binfmt_misc gives"
        );

        let system = FakeSystem {
            mount_refusal: Some(libc::ENODEV),
            ..FakeSystem::default()
        };
        let error = register_with(&system, false).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(
            error
                .message
                .starts_with("cannot mount Rosetta: the guest's kernel has no virtiofs"),
            "{}",
            error.message
        );
        assert!(
            !system
                .calls()
                .iter()
                .any(|call| call.starts_with("register"))
        );
    }

    #[test]
    fn a_machine_without_the_share_registers_nothing() {
        let system = FakeSystem {
            mount_refusal: Some(libc::EINVAL),
            ..FakeSystem::default()
        };
        assert_eq!(register_with(&system, false), Ok(Outcome::NoShare));
        assert_eq!(system.calls(), ["mount share"]);
        // ENOENT is a mount point that went away, not a missing tag.
        let system = FakeSystem {
            mount_refusal: Some(libc::ENOENT),
            ..FakeSystem::default()
        };
        let error = register_with(&system, false).unwrap_err();
        assert!(
            error
                .message
                .starts_with("cannot mount the share device rosetta"),
            "{}",
            error.message
        );
        let error = answer(Ok(Outcome::NoShare)).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert_eq!(error.message, "the machine has no Rosetta share");
    }

    // The boot unit runs on every systemd machine: without the share, a kernel without binfmt_misc or a foreign entry
    // is no failure.
    #[test]
    fn a_machine_without_the_share_leaves_binfmt_misc_alone() {
        let system = FakeSystem {
            mount_refusal: Some(libc::EINVAL),
            binfmt_misc_refusal: Some(libc::ENODEV),
            ..FakeSystem::default()
        };
        *system.register_present.borrow_mut() = false;
        *system.entry.borrow_mut() = Some(
            "enabled\ninterpreter /usr/libexec/qemu-binfmt/x86_64-binfmt-P\nflags: PF\n"
                .to_string(),
        );
        assert_eq!(register_with(&system, false), Ok(Outcome::NoShare));
        assert_eq!(system.calls(), ["mount share"]);
    }

    #[test]
    fn a_kernel_that_refuses_the_line_says_why() {
        let system = FakeSystem {
            register_refusal: Some(libc::EINVAL),
            ..FakeSystem::default()
        };
        let error = register_with(&system, false).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(
            error
                .message
                .starts_with("cannot register Rosetta with binfmt_misc: "),
            "{}",
            error.message
        );
    }

    // The boot unit's exit: no share and a registration are no failure; a failure is.
    #[test]
    fn the_boot_unit_fails_only_on_a_failure() {
        use std::process::ExitCode;
        assert_eq!(exit_code(Ok(Outcome::NoShare)), ExitCode::SUCCESS);
        assert_eq!(
            exit_code(Ok(Outcome::Registered { by_guest: false })),
            ExitCode::SUCCESS
        );
        assert_eq!(
            exit_code(Err(RpcError::unavailable("no"))),
            ExitCode::FAILURE
        );
    }

    #[test]
    fn answers_by_guest_and_takes_again() {
        assert_eq!(
            serde_json::to_value(answer(registered(true)).unwrap()).unwrap(),
            serde_json::json!({ "byGuest": true })
        );
        let params: RegisterParams = serde_json::from_value(serde_json::json!({})).unwrap();
        assert!(!params.again);
        let params: RegisterParams =
            serde_json::from_value(serde_json::json!({ "again": true })).unwrap();
        assert!(params.again);
    }

    #[test]
    fn reads_escaped_mount_points() {
        assert_eq!(unescaped(r"/media/a\040b\134c"), r"/media/a b\c");
        assert_eq!(unescaped(r"/a\9"), r"/a\9");
        assert!(on_share(
            "/media/a b/rosetta",
            "rosetta /media/a\\040b virtiofs ro 0 0\n"
        ));
        assert!(!on_share(
            "/media/ab/rosetta",
            "rosetta /media/a virtiofs ro 0 0\n"
        ));
        assert!(!on_share(
            "/media/rosetta/rosetta",
            "osmates /media/rosetta virtiofs ro 0 0\n"
        ));
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn answers_unavailable_outside_linux() {
        let error = register(RegisterParams { again: false }).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert_eq!(error.message, "Rosetta for Linux runs in Linux guests only");
    }
}
