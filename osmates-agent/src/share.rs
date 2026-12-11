// The host's shares in the guest (ADR-0082): `share/mount` mounts the virtio-fs device tagged `osmates` where
// Linux and macOS see the shares, again when the host's set of shares changed unless something in the guest uses the
// mount and it lists the new set already, and `share/replay` has the guest's watchers hear of the Mac's changes, which
// virtio-fs carries no notice of. A replay sets a modification time only to
// the one the guest reads, and only when it is the Mac's, so it never changes a file. Linux shows each share as a
// bind mount in a tmpfs: Virtualization.framework's root of the device answers statx with its type, mode and inode
// alone, and GLib, so GNOME Files, refuses such an answer with ERANGE.

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

// The virtio-fs device's tag, which the host gives every machine.
pub const TAG: &str = "osmates";
// The most items one replay takes, as the host batches them.
const MAX_ITEMS: usize = 2048;
// The most shares a machine has.
const MAX_SHARES: usize = 64;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MountParams {
    generation: String,
    // The served shares' names, which a mount in use lists when it already shows the new set.
    names: Vec<String>,
    // Windows mounts nothing itself.
    #[serde(default)]
    #[cfg_attr(all(windows, not(test)), expect(dead_code))]
    force: bool,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Mount {
    root: Option<String>,
    mounted: bool,
    remounted: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReplayParams {
    items: Vec<ReplayItem>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct ReplayItem {
    path: String,
    seconds: i64,
    nanoseconds: u32,
    // The guest cannot set a time there; Linux drops the file's cached pages all the same.
    #[serde(default)]
    read_only: bool,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Replayed {
    replayed: usize,
    unchanged: usize,
    failed: Vec<Failure>,
    // False when the guest read an older time than the Mac's: its client keeps stale times.
    fresh: bool,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Failure {
    path: String,
    error: String,
}

// What mounting needs of the guest, apart from the logic that decides when.
#[cfg(any(unix, test))]
trait Mounter {
    fn root(&self) -> &'static str;
    fn is_mounted(&self) -> std::io::Result<bool>;
    fn mount(&self) -> Result<(), RpcError>;
    fn unmount(&self) -> std::io::Result<()>;
    // The names the mounted device lists now.
    fn listed(&self) -> std::io::Result<Vec<String>>;
    // A mount kept, in use or after a restore, shows what the device lists, but for a share in use the device no
    // longer lists.
    fn follow(&self) -> std::io::Result<()>;
    // The generation the device was last mounted with, kept where a restart of the guest forgets it.
    fn generation(&self) -> Option<String>;
    fn record(&self, generation: &str) -> std::io::Result<()>;
}

pub fn mount(params: MountParams) -> Result<Mount, RpcError> {
    if params.generation.is_empty() || params.generation.len() > 128 {
        return Err(RpcError::invalid_params(
            "a generation is 1 to 128 characters",
        ));
    }
    if params.names.len() > MAX_SHARES {
        return Err(RpcError::invalid_params(format!(
            "a mount names {MAX_SHARES} shares at most"
        )));
    }
    #[cfg(unix)]
    {
        mount_with(&platform::System, &params)
    }
    #[cfg(windows)]
    {
        // virtiofs.exe mounts the drive by itself; the host reads where.
        let root = crate::info::shares_root();
        Ok(Mount {
            mounted: root.is_some(),
            root,
            remounted: false,
        })
    }
}

#[cfg(any(unix, test))]
fn mount_with(mounter: &impl Mounter, params: &MountParams) -> Result<Mount, RpcError> {
    let mounted = mounter
        .is_mounted()
        .map_err(|error| RpcError::system("cannot list the guest's mounts", &error))?;
    let root = mounter.root();
    let kept = Mount {
        root: Some(root.to_string()),
        mounted: true,
        remounted: false,
    };
    if mounted && !params.force && mounter.generation().as_deref() == Some(&params.generation) {
        mounter.follow().map_err(|error| {
            RpcError::system(&format!("cannot show the shares at {root} again"), &error)
        })?;
        return Ok(kept);
    }
    if mounted && let Err(error) = mounter.unmount() {
        let busy = error.kind() == std::io::ErrorKind::ResourceBusy;
        // A mounted share lists changes made while the machine runs without a remount.
        if busy && !params.force && lists(mounter, &params.names) {
            mounter.follow().map_err(|error| {
                RpcError::system(&format!("cannot show the new shares at {root}"), &error)
            })?;
            record(mounter, &params.generation)?;
            return Ok(kept);
        }
        let context = if busy {
            format!("cannot mount the shares again while something in the guest uses {root}")
        } else {
            format!("cannot unmount {root}")
        };
        return Err(RpcError::system(&context, &error));
    }
    mounter.mount()?;
    record(mounter, &params.generation)?;
    Ok(Mount {
        remounted: mounted,
        ..kept
    })
}

#[cfg(any(unix, test))]
fn lists(mounter: &impl Mounter, names: &[String]) -> bool {
    let Ok(mut listed) = mounter.listed() else {
        return false;
    };
    let mut names = names.to_vec();
    listed.sort();
    names.sort();
    listed == names
}

#[cfg(any(unix, test))]
fn record(mounter: &impl Mounter, generation: &str) -> Result<(), RpcError> {
    mounter
        .record(generation)
        .map_err(|error| RpcError::system("cannot keep the generation of the shares", &error))
}

// Where the guest sees the shares now, once the agent has mounted them.
#[cfg(unix)]
pub fn mounted_root() -> Option<String> {
    let system = platform::System;
    system
        .is_mounted()
        .ok()
        .filter(|&mounted| mounted)
        .map(|_| system.root().to_string())
}

pub fn replay(params: ReplayParams) -> Result<Replayed, RpcError> {
    if params.items.len() > MAX_ITEMS {
        return Err(RpcError::invalid_params(format!(
            "a replay takes {MAX_ITEMS} items at most"
        )));
    }
    #[cfg(unix)]
    let root = mounted_root();
    #[cfg(windows)]
    let root = crate::info::shares_root();
    let Some(root) = root else {
        return Err(RpcError::unavailable(
            "the guest has not mounted the shares",
        ));
    };
    let mut replayed = Replayed {
        replayed: 0,
        unchanged: 0,
        failed: Vec::new(),
        fresh: true,
    };
    for item in &params.items {
        let outcome = names_below(&root, &item.path).and_then(|names| {
            platform::replay(&root, &names, item).map_err(|error| format!("{error}"))
        });
        match outcome {
            Ok(Outcome::Replayed) => replayed.replayed += 1,
            Ok(Outcome::Unchanged) => replayed.unchanged += 1,
            Ok(Outcome::Stale) => {
                replayed.unchanged += 1;
                replayed.fresh = false;
            }
            Err(error) => replayed.failed.push(Failure {
                path: item.path.clone(),
                error,
            }),
        }
    }
    Ok(replayed)
}

#[derive(Debug, PartialEq)]
enum Outcome {
    // The time was the Mac's, and set again.
    Replayed,
    // The Mac changed it again since, or the share is read-only.
    Unchanged,
    // The guest read an older time than the Mac's.
    #[cfg_attr(windows, expect(dead_code))]
    Stale,
}

// The names below the root a path takes, none of them empty, `.` or `..`.
fn names_below(root: &str, path: &str) -> Result<Vec<String>, String> {
    let outside = || format!("{path} is not inside the shares at {root}");
    #[cfg(windows)]
    let (rest, separator) = {
        let length = root.len();
        if path.len() <= length || !path[..length].eq_ignore_ascii_case(root) {
            return Err(outside());
        }
        (&path[length..], '\\')
    };
    #[cfg(unix)]
    let (rest, separator) = (
        path.strip_prefix(root)
            .and_then(|rest| rest.strip_prefix('/'))
            .ok_or_else(outside)?,
        '/',
    );
    let names: Vec<String> = rest.split(separator).map(str::to_string).collect();
    if names
        .iter()
        .any(|name| name.is_empty() || name == "." || name == ".." || name.contains('\0'))
    {
        return Err(outside());
    }
    Ok(names)
}

// What is mounted at a point now, the last mount over it, as /proc/self/mounts lists it.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn kind_at(mounts: &str, point: &str) -> Option<String> {
    mounts
        .lines()
        .filter_map(|line| {
            let mut fields = line.split(' ');
            let at = crate::rosetta::unescaped(fields.nth(1)?);
            (at == point).then(|| fields.next().map(str::to_string))?
        })
        .next_back()
}

// The folders right below the root that something is mounted on, the last mounted first, each once.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn bound_below(mounts: &str, root: &str) -> Vec<String> {
    let mut names: Vec<String> = Vec::new();
    for line in mounts.lines().rev() {
        let Some(point) = line.split(' ').nth(1).map(crate::rosetta::unescaped) else {
            continue;
        };
        if let Some(name) = point
            .strip_prefix(root)
            .and_then(|rest| rest.strip_prefix('/'))
            .filter(|name| !name.is_empty() && !name.contains('/'))
            && !names.iter().any(|known| known == name)
        {
            names.push(name.to_string());
        }
    }
    names
}

#[cfg(unix)]
mod platform {
    use std::ffi::CString;
    use std::io;
    use std::path::Path;

    use super::{Mounter, Outcome, ReplayItem};
    use crate::protocol::RpcError;

    pub struct System;

    #[cfg(target_os = "linux")]
    const ROOT: &str = "/mnt/osmates";
    #[cfg(target_os = "linux")]
    const DEVICE: &str = "/run/osmates/share-device";
    #[cfg(target_os = "linux")]
    const STATE: &str = "/run/osmates/shares-generation";
    #[cfg(target_os = "macos")]
    const ROOT: &str = "/Volumes/osmates";
    #[cfg(target_os = "macos")]
    const STATE: &str = "/var/run/osmates/shares-generation";

    #[cfg(target_os = "macos")]
    impl Mounter for System {
        fn root(&self) -> &'static str {
            ROOT
        }

        fn is_mounted(&self) -> io::Result<bool> {
            is_mounted()
        }

        fn mount(&self) -> Result<(), RpcError> {
            std::fs::create_dir_all(ROOT)
                .map_err(|error| RpcError::system(&format!("cannot make {ROOT}"), &error))?;
            mount()
        }

        fn unmount(&self) -> io::Result<()> {
            unmount_point(ROOT)
        }

        fn listed(&self) -> io::Result<Vec<String>> {
            names(ROOT)
        }

        // The device's root is the shares' root.
        fn follow(&self) -> io::Result<()> {
            Ok(())
        }

        fn generation(&self) -> Option<String> {
            generation()
        }

        fn record(&self, generation: &str) -> io::Result<()> {
            record(generation)
        }
    }

    #[cfg(target_os = "linux")]
    impl Mounter for System {
        fn root(&self) -> &'static str {
            ROOT
        }

        fn is_mounted(&self) -> io::Result<bool> {
            let mounts = std::fs::read_to_string("/proc/self/mounts")?;
            Ok(
                super::kind_at(&mounts, DEVICE).as_deref() == Some("virtiofs")
                    && super::kind_at(&mounts, ROOT).as_deref() == Some("tmpfs"),
            )
        }

        fn mount(&self) -> Result<(), RpcError> {
            for folder in [DEVICE, ROOT] {
                std::fs::create_dir_all(folder)
                    .map_err(|error| RpcError::system(&format!("cannot make {folder}"), &error))?;
            }
            let mounts = std::fs::read_to_string("/proc/self/mounts")
                .map_err(|error| RpcError::system("cannot list the guest's mounts", &error))?;
            if super::kind_at(&mounts, ROOT).as_deref() != Some("tmpfs") {
                mount_root()?;
            }
            if super::kind_at(&mounts, DEVICE).as_deref() != Some("virtiofs") {
                mount()?;
            }
            self.follow().map_err(|error| {
                RpcError::system(&format!("cannot show the shares at {ROOT}"), &error)
            })
        }

        // Each share's bind mount, then the device; one in use leaves every share shown as it was.
        fn unmount(&self) -> io::Result<()> {
            let mut done: Vec<String> = Vec::new();
            for name in bound()? {
                if let Err(error) = unmount_point(&format!("{ROOT}/{name}")) {
                    rebind(&done);
                    return Err(error);
                }
                done.push(name);
            }
            if let Err(error) = unmount_point(DEVICE) {
                rebind(&done);
                return Err(error);
            }
            for name in &done {
                let _ = std::fs::remove_dir(format!("{ROOT}/{name}"));
            }
            Ok(())
        }

        fn listed(&self) -> io::Result<Vec<String>> {
            names(DEVICE)
        }

        fn follow(&self) -> io::Result<()> {
            let served = names(DEVICE)?;
            let bound = bound()?;
            for name in bound.iter().filter(|name| !served.contains(name)) {
                let point = format!("{ROOT}/{name}");
                if unmount_point(&point).is_ok() {
                    let _ = std::fs::remove_dir(&point);
                }
            }
            // A device restored with the machine's memory knows none of the nodes the guest held, a bind mount's root
            // among them. A program that held a file there keeps it; the share's new bind serves the next open.
            for name in bound
                .iter()
                .filter(|name| served.contains(name) && is_stale(name))
            {
                let point = format!("{ROOT}/{name}");
                if unmount_point(&point).is_err() {
                    detach_point(&point)?;
                }
                bind(name)?;
            }
            for name in served.iter().filter(|name| !bound.contains(name)) {
                match std::fs::create_dir(format!("{ROOT}/{name}")) {
                    Err(error) if error.kind() != io::ErrorKind::AlreadyExists => {
                        return Err(error);
                    }
                    _ => bind(name)?,
                }
            }
            Ok(())
        }

        fn generation(&self) -> Option<String> {
            generation()
        }

        fn record(&self, generation: &str) -> io::Result<()> {
            record(generation)
        }
    }

    fn names(folder: &str) -> io::Result<Vec<String>> {
        std::fs::read_dir(folder)?
            .map(|entry| entry.map(|entry| entry.file_name().to_string_lossy().into_owned()))
            .collect()
    }

    fn generation() -> Option<String> {
        std::fs::read_to_string(STATE).ok()
    }

    fn record(generation: &str) -> io::Result<()> {
        if let Some(folder) = Path::new(STATE).parent() {
            std::fs::create_dir_all(folder)?;
        }
        std::fs::write(STATE, generation)
    }

    // The names of the shares bound under the root, the last bound first.
    #[cfg(target_os = "linux")]
    fn bound() -> io::Result<Vec<String>> {
        Ok(super::bound_below(
            &std::fs::read_to_string("/proc/self/mounts")?,
            ROOT,
        ))
    }

    #[cfg(target_os = "linux")]
    fn bind(name: &str) -> io::Result<()> {
        let source =
            CString::new(format!("{DEVICE}/{name}")).map_err(|_| io::ErrorKind::InvalidInput)?;
        let point =
            CString::new(format!("{ROOT}/{name}")).map_err(|_| io::ErrorKind::InvalidInput)?;
        // SAFETY: the paths are NUL-terminated; a bind takes no type or data.
        let bound = unsafe {
            libc::mount(
                source.as_ptr(),
                point.as_ptr(),
                std::ptr::null(),
                libc::MS_BIND,
                std::ptr::null(),
            )
        };
        if bound != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    // The bind's root no longer answers while the device's folder does.
    #[cfg(target_os = "linux")]
    fn is_stale(name: &str) -> bool {
        let answers = |path: String| {
            let Ok(path) = CString::new(path) else {
                return false;
            };
            // SAFETY: `statx` is plain data, which the call fills in.
            let mut status: libc::statx = unsafe { std::mem::zeroed() };
            // SAFETY: the path is NUL-terminated and `status` valid.
            let read = unsafe {
                libc::statx(
                    libc::AT_FDCWD,
                    path.as_ptr(),
                    libc::AT_SYMLINK_NOFOLLOW | libc::AT_STATX_FORCE_SYNC,
                    libc::STATX_TYPE,
                    &mut status,
                )
            };
            read == 0
        };
        !answers(format!("{ROOT}/{name}")) && answers(format!("{DEVICE}/{name}"))
    }

    #[cfg(target_os = "linux")]
    fn detach_point(point: &str) -> io::Result<()> {
        let point = CString::new(point).map_err(|_| io::ErrorKind::InvalidInput)?;
        // SAFETY: the path is NUL-terminated.
        if unsafe { libc::umount2(point.as_ptr(), libc::MNT_DETACH) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    #[cfg(target_os = "linux")]
    fn rebind(names: &[String]) {
        for name in names {
            let _ = bind(name);
        }
    }

    // Small: it holds only the shares' folders.
    #[cfg(target_os = "linux")]
    fn mount_root() -> Result<(), RpcError> {
        let (source, root, kind, options) = (
            CString::new(super::TAG).expect("the tag holds no NUL"),
            CString::new(ROOT).expect("the root holds no NUL"),
            c"tmpfs",
            c"mode=0755,size=1m,nr_inodes=1024",
        );
        // SAFETY: the strings are NUL-terminated.
        let mounted = unsafe {
            libc::mount(
                source.as_ptr(),
                root.as_ptr(),
                kind.as_ptr(),
                libc::MS_NOSUID | libc::MS_NODEV | libc::MS_NOEXEC,
                options.as_ptr().cast(),
            )
        };
        if mounted != 0 {
            let error = io::Error::last_os_error();
            return Err(RpcError::system(
                &format!("cannot mount a tmpfs at {ROOT}"),
                &error,
            ));
        }
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn is_mounted() -> io::Result<bool> {
        use std::ffi::CStr;

        let mut mounts = std::ptr::null_mut();
        // SAFETY: getmntinfo points `mounts` at a list that libc owns.
        let count = unsafe { libc::getmntinfo(&mut mounts, libc::MNT_NOWAIT) };
        if count <= 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the list holds `count` entries until the next getmntinfo call.
        let mounts = unsafe { std::slice::from_raw_parts(mounts, count as usize) };
        Ok(mounts.iter().any(|mount| {
            // SAFETY: both names are NUL-terminated strings in the entry.
            let (point, kind) = unsafe {
                (
                    CStr::from_ptr(mount.f_mntonname.as_ptr()),
                    CStr::from_ptr(mount.f_fstypename.as_ptr()),
                )
            };
            is_share_mount(point.to_bytes(), kind.to_bytes())
        }))
    }

    // macOS's mount table names virtio-fs AppleVirtIOFS, where Linux's says virtiofs.
    #[cfg(target_os = "macos")]
    pub(super) fn is_share_mount(point: &[u8], kind: &[u8]) -> bool {
        point == ROOT.as_bytes() && kind == b"AppleVirtIOFS"
    }

    // The kernel loads the virtiofs module for the mount; an image without it fails here, naming it.
    #[cfg(target_os = "linux")]
    fn mount() -> Result<(), RpcError> {
        let (tag, root, kind) = (
            CString::new(super::TAG).expect("the tag holds no NUL"),
            CString::new(DEVICE).expect("the device's folder holds no NUL"),
            c"virtiofs",
        );
        // SAFETY: the strings are NUL-terminated and the data pointer may be null.
        let mounted = unsafe {
            libc::mount(
                tag.as_ptr(),
                root.as_ptr(),
                kind.as_ptr(),
                libc::MS_NOSUID | libc::MS_NODEV,
                std::ptr::null(),
            )
        };
        if mounted != 0 {
            let error = io::Error::last_os_error();
            let context = match error.raw_os_error() {
                Some(libc::ENODEV) => {
                    "cannot mount the shares: the guest's kernel has no virtiofs, which its module virtiofs gives"
                        .to_string()
                }
                _ => format!("cannot mount the share device {}", super::TAG),
            };
            return Err(RpcError::system(&context, &error));
        }
        Ok(())
    }

    #[cfg(target_os = "macos")]
    fn mount() -> Result<(), RpcError> {
        let output = std::process::Command::new("/sbin/mount_virtiofs")
            .args([super::TAG, ROOT])
            .output()
            .map_err(|error| RpcError::system("cannot run mount_virtiofs", &error))?;
        if !output.status.success() {
            return Err(RpcError::failed(format!(
                "mount_virtiofs could not mount the share device at {ROOT}: {}",
                String::from_utf8_lossy(&output.stderr).trim()
            )));
        }
        Ok(())
    }

    // Never detached: Linux gives a new mount of the device the old one's superblock while anything still uses it,
    // with what it cached, so a mount in use stays until what uses it lets go.
    fn unmount_point(point: &str) -> io::Result<()> {
        let root = CString::new(point).map_err(|_| io::ErrorKind::InvalidInput)?;
        #[cfg(target_os = "linux")]
        let unmounted = {
            // SAFETY: the path is NUL-terminated.
            unsafe { libc::umount2(root.as_ptr(), 0) }
        };
        #[cfg(target_os = "macos")]
        let unmounted = {
            // SAFETY: the path is NUL-terminated.
            unsafe { libc::unmount(root.as_ptr(), 0) }
        };
        if unmounted != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    // Each folder on the way is opened from the one before it, never through a link.
    fn parent(root: &str, names: &[String]) -> io::Result<Folder> {
        let root = CString::new(root.as_bytes()).map_err(|_| io::ErrorKind::InvalidInput)?;
        // SAFETY: the path is NUL-terminated.
        let mut folder = Folder(unsafe {
            libc::open(
                root.as_ptr(),
                libc::O_RDONLY | libc::O_DIRECTORY | libc::O_CLOEXEC,
            )
        });
        if folder.0 < 0 {
            return Err(io::Error::last_os_error());
        }
        for name in &names[..names.len() - 1] {
            let name = CString::new(name.as_bytes()).map_err(|_| io::ErrorKind::InvalidInput)?;
            // SAFETY: the folder is open and the name NUL-terminated.
            let next = unsafe {
                libc::openat(
                    folder.0,
                    name.as_ptr(),
                    libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                )
            };
            if next < 0 {
                return Err(io::Error::last_os_error());
            }
            folder = Folder(next);
        }
        Ok(folder)
    }

    struct Folder(i32);

    impl Drop for Folder {
        fn drop(&mut self) {
            if self.0 >= 0 {
                // SAFETY: the descriptor is open and owned here.
                unsafe { libc::close(self.0) };
            }
        }
    }

    pub fn replay(root: &str, names: &[String], item: &ReplayItem) -> io::Result<Outcome> {
        let folder = parent(root, names)?;
        let name = CString::new(names[names.len() - 1].as_bytes())
            .map_err(|_| io::ErrorKind::InvalidInput)?;
        let (mut seconds, mut nanoseconds, mut regular) = fresh_time(folder.0, &name)?;
        if older(seconds, nanoseconds, item) && cfg!(target_os = "linux") {
            // A file the Mac replaced by a rename keeps its old node under the name until the entry times out;
            // reading the folder gives the name its new node.
            read_folder(folder.0);
            (seconds, nanoseconds, regular) = fresh_time(folder.0, &name)?;
        }
        let mut outcome = Outcome::Unchanged;
        if !item.read_only && seconds == item.seconds && nanoseconds == item.nanoseconds {
            set_modification_time(folder.0, &name, seconds, nanoseconds)?;
            outcome = Outcome::Replayed;
        } else if !item.read_only && older(seconds, nanoseconds, item) && cfg!(target_os = "macos")
        {
            outcome = Outcome::Stale;
        }
        if regular {
            drop_pages(folder.0, &name);
        }
        Ok(outcome)
    }

    fn older(seconds: i64, nanoseconds: u32, item: &ReplayItem) -> bool {
        (seconds, nanoseconds) < (item.seconds, item.nanoseconds)
    }

    // FUSE's READDIRPLUS replaces an entry whose node the server changed.
    fn read_folder(folder: i32) {
        // SAFETY: a new descriptor of the open folder, which the stream owns and closes.
        let stream = unsafe {
            let copy = libc::dup(folder);
            if copy < 0 {
                return;
            }
            let stream = libc::fdopendir(copy);
            if stream.is_null() {
                libc::close(copy);
                return;
            }
            stream
        };
        // SAFETY: the stream is open until closed below.
        unsafe {
            while !libc::readdir(stream).is_null() {}
            libc::closedir(stream);
        }
    }

    // FUSE asks the server for the attributes again on a forced sync, so the time is the Mac's of now.
    #[cfg(target_os = "linux")]
    fn fresh_time(folder: i32, name: &CString) -> io::Result<(i64, u32, bool)> {
        // SAFETY: `statx` is plain data, which the call fills in.
        let mut status: libc::statx = unsafe { std::mem::zeroed() };
        // SAFETY: the folder is open, the name NUL-terminated and `status` valid.
        let read = unsafe {
            libc::statx(
                folder,
                name.as_ptr(),
                libc::AT_SYMLINK_NOFOLLOW | libc::AT_STATX_FORCE_SYNC,
                libc::STATX_TYPE | libc::STATX_MTIME,
                &mut status,
            )
        };
        if read != 0 {
            return Err(io::Error::last_os_error());
        }
        let regular = u32::from(status.stx_mode) & libc::S_IFMT == libc::S_IFREG;
        Ok((status.stx_mtime.tv_sec, status.stx_mtime.tv_nsec, regular))
    }

    // macOS has no forced sync: a descriptor opened now gives the attributes its open read, a link's are its own.
    #[cfg(target_os = "macos")]
    fn fresh_time(folder: i32, name: &CString) -> io::Result<(i64, u32, bool)> {
        // SAFETY: `stat` is plain data, which the calls fill in.
        let mut status: libc::stat = unsafe { std::mem::zeroed() };
        // SAFETY: the folder is open, the name NUL-terminated and `status` valid.
        if unsafe {
            libc::fstatat(
                folder,
                name.as_ptr(),
                &mut status,
                libc::AT_SYMLINK_NOFOLLOW,
            )
        } != 0
        {
            return Err(io::Error::last_os_error());
        }
        let kind = status.st_mode & libc::S_IFMT;
        if kind == libc::S_IFREG || kind == libc::S_IFDIR {
            // SAFETY: as above; the descriptor is closed below.
            let file = unsafe {
                libc::openat(
                    folder,
                    name.as_ptr(),
                    libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
                )
            };
            if file < 0 {
                return Err(io::Error::last_os_error());
            }
            // SAFETY: the descriptor is open and `status` valid.
            let read = unsafe { libc::fstat(file, &mut status) };
            let error = io::Error::last_os_error();
            // SAFETY: the descriptor is open and owned here.
            unsafe { libc::close(file) };
            if read != 0 {
                return Err(error);
            }
        }
        Ok((
            status.st_mtime,
            status.st_mtime_nsec as u32,
            kind == libc::S_IFREG,
        ))
    }

    // The modification time alone, which Linux reports as IN_MODIFY; the access time stays.
    fn set_modification_time(
        folder: i32,
        name: &CString,
        seconds: i64,
        nanoseconds: u32,
    ) -> io::Result<()> {
        let times = [
            libc::timespec {
                tv_sec: 0,
                tv_nsec: libc::UTIME_OMIT,
            },
            libc::timespec {
                tv_sec: seconds as _,
                tv_nsec: nanoseconds.into(),
            },
        ];
        // SAFETY: the folder is open, the name NUL-terminated and `times` holds two entries.
        if unsafe {
            libc::utimensat(
                folder,
                name.as_ptr(),
                times.as_ptr(),
                libc::AT_SYMLINK_NOFOLLOW,
            )
        } != 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    // The next read of the file comes from the Mac's bytes, not the guest's cached pages.
    #[cfg(target_os = "linux")]
    fn drop_pages(folder: i32, name: &CString) {
        // SAFETY: the folder is open and the name NUL-terminated; the descriptor is closed below.
        let file = unsafe {
            libc::openat(
                folder,
                name.as_ptr(),
                libc::O_RDONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK | libc::O_CLOEXEC,
            )
        };
        if file >= 0 {
            // SAFETY: the descriptor is open and owned here.
            unsafe {
                libc::posix_fadvise(file, 0, 0, libc::POSIX_FADV_DONTNEED);
                libc::close(file);
            }
        }
    }

    #[cfg(target_os = "macos")]
    fn drop_pages(_folder: i32, _name: &CString) {}
}

#[cfg(windows)]
mod platform {
    use std::io;

    use windows_sys::Win32::Foundation::{CloseHandle, FILETIME, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, CreateFileW, FILE_FLAG_BACKUP_SEMANTICS,
        FILE_FLAG_OPEN_REPARSE_POINT, FILE_READ_ATTRIBUTES, FILE_SHARE_DELETE, FILE_SHARE_READ,
        FILE_SHARE_WRITE, FILE_WRITE_ATTRIBUTES, GetFileInformationByHandle, OPEN_EXISTING,
        SetFileTime,
    };

    use super::{Outcome, ReplayItem};
    use crate::service::wide;

    // Seconds from 1601, where FILETIME counts from, to 1970.
    const EPOCH_DIFFERENCE: i64 = 11_644_473_600;

    pub fn filetime(seconds: i64, nanoseconds: u32) -> u64 {
        ((seconds + EPOCH_DIFFERENCE) as u64) * 10_000_000 + u64::from(nanoseconds / 100)
    }

    // A new handle reads the attributes from virtiofs.exe, which reads them from the Mac; only the last write time is
    // set, which WinFsp reports as FILE_ACTION_MODIFIED.
    pub fn replay(root: &str, names: &[String], item: &ReplayItem) -> io::Result<Outcome> {
        let path = format!("{root}{}", names.join("\\"));
        let wide = wide(&path);
        // SAFETY: the path is NUL-terminated; the handle is closed below.
        let handle = unsafe {
            CreateFileW(
                wide.as_ptr(),
                FILE_READ_ATTRIBUTES | FILE_WRITE_ATTRIBUTES,
                FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let outcome = (|| {
            // SAFETY: plain data, which the call fills in.
            let mut information: BY_HANDLE_FILE_INFORMATION = unsafe { std::mem::zeroed() };
            // SAFETY: the handle is open and `information` valid.
            if unsafe { GetFileInformationByHandle(handle, &mut information) } == 0 {
                return Err(io::Error::last_os_error());
            }
            let current = u64::from(information.ftLastWriteTime.dwHighDateTime) << 32
                | u64::from(information.ftLastWriteTime.dwLowDateTime);
            let expected = filetime(item.seconds, item.nanoseconds);
            if item.read_only || current != expected {
                return Ok(Outcome::Unchanged);
            }
            let time = FILETIME {
                dwLowDateTime: current as u32,
                dwHighDateTime: (current >> 32) as u32,
            };
            // SAFETY: the handle is open with FILE_WRITE_ATTRIBUTES; the other times are left.
            if unsafe { SetFileTime(handle, std::ptr::null(), std::ptr::null(), &time) } == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(Outcome::Replayed)
        })();
        // SAFETY: the handle is open and owned here.
        unsafe { CloseHandle(handle) };
        outcome
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;

    #[derive(Default)]
    struct FakeMounter {
        mounted: RefCell<bool>,
        generation: RefCell<Option<String>>,
        calls: RefCell<Vec<&'static str>>,
        // Why an unmount fails, as something in the guest using the mount makes it busy.
        refusal: RefCell<Option<std::io::ErrorKind>>,
        listed: RefCell<Vec<String>>,
    }

    impl Mounter for FakeMounter {
        fn root(&self) -> &'static str {
            "/mnt/osmates"
        }

        fn is_mounted(&self) -> std::io::Result<bool> {
            Ok(*self.mounted.borrow())
        }

        fn mount(&self) -> Result<(), RpcError> {
            self.calls.borrow_mut().push("mount");
            *self.mounted.borrow_mut() = true;
            Ok(())
        }

        fn unmount(&self) -> std::io::Result<()> {
            self.calls.borrow_mut().push("unmount");
            if let Some(kind) = *self.refusal.borrow() {
                return Err(kind.into());
            }
            *self.mounted.borrow_mut() = false;
            Ok(())
        }

        fn listed(&self) -> std::io::Result<Vec<String>> {
            Ok(self.listed.borrow().clone())
        }

        fn follow(&self) -> std::io::Result<()> {
            self.calls.borrow_mut().push("follow");
            Ok(())
        }

        fn generation(&self) -> Option<String> {
            self.generation.borrow().clone()
        }

        fn record(&self, generation: &str) -> std::io::Result<()> {
            *self.generation.borrow_mut() = Some(generation.to_string());
            Ok(())
        }
    }

    fn params(generation: &str, force: bool) -> MountParams {
        named(generation, &[], force)
    }

    fn named(generation: &str, names: &[&str], force: bool) -> MountParams {
        MountParams {
            generation: generation.to_string(),
            names: names.iter().map(|name| name.to_string()).collect(),
            force,
        }
    }

    #[test]
    fn mounts_again_when_the_generation_differs() {
        let mounter = FakeMounter::default();
        let first = mount_with(&mounter, &params("a", false)).unwrap();
        assert_eq!(
            first,
            Mount {
                root: Some("/mnt/osmates".to_string()),
                mounted: true,
                remounted: false
            }
        );
        let same = mount_with(&mounter, &params("a", false)).unwrap();
        assert!(!same.remounted);
        assert_eq!(*mounter.calls.borrow(), ["mount", "follow"]);

        let changed = mount_with(&mounter, &params("b", false)).unwrap();
        assert!(changed.remounted);
        assert_eq!(
            *mounter.calls.borrow(),
            ["mount", "follow", "unmount", "mount"]
        );
        assert_eq!(mounter.generation().as_deref(), Some("b"));

        let forced = mount_with(&mounter, &params("b", true)).unwrap();
        assert!(forced.remounted);
        assert_eq!(mounter.calls.borrow().len(), 6);
    }

    // A shell's folder on one share keeps the mount busy; the Mac's next share shows in it all the same.
    #[test]
    fn a_mount_in_use_takes_a_new_set_it_lists() {
        let mounter = FakeMounter::default();
        mount_with(&mounter, &named("a", &["work"], false)).unwrap();
        *mounter.refusal.borrow_mut() = Some(std::io::ErrorKind::ResourceBusy);
        *mounter.listed.borrow_mut() = vec!["work".to_string(), "docs".to_string()];

        let taken = mount_with(&mounter, &named("b", &["docs", "work"], false)).unwrap();
        assert_eq!(
            taken,
            Mount {
                root: Some("/mnt/osmates".to_string()),
                mounted: true,
                remounted: false
            }
        );
        assert_eq!(mounter.generation().as_deref(), Some("b"));
        assert_eq!(*mounter.calls.borrow(), ["mount", "unmount", "follow"]);
        assert!(
            !mount_with(&mounter, &named("b", &["docs", "work"], false))
                .unwrap()
                .remounted
        );
        assert_eq!(
            *mounter.calls.borrow(),
            ["mount", "unmount", "follow", "follow"],
            "the same set mounts nothing"
        );

        let forced = mount_with(&mounter, &named("b", &["docs", "work"], true)).unwrap_err();
        assert_eq!(forced.code, RpcError::SYSTEM_ERROR);
        assert!(
            forced
                .message
                .contains("something in the guest uses /mnt/osmates"),
            "{}",
            forced.message
        );
        let unlisted = mount_with(&mounter, &named("c", &["docs", "more", "work"], false));
        assert!(
            unlisted.is_err(),
            "a set the mount does not list is not mounted"
        );
        assert_eq!(mounter.generation().as_deref(), Some("b"));

        *mounter.refusal.borrow_mut() = Some(std::io::ErrorKind::PermissionDenied);
        let refused = mount_with(&mounter, &named("d", &["docs", "work"], false)).unwrap_err();
        assert!(
            refused.message.starts_with("cannot unmount /mnt/osmates"),
            "{}",
            refused.message
        );
        assert_eq!(mounter.generation().as_deref(), Some("b"));
    }

    // Linux's root is a tmpfs over the device's own mount, and a share's folder in it a bind of the device's.
    #[cfg(unix)]
    #[test]
    fn reads_what_is_mounted_at_the_root_and_below_it() {
        let mounts = "\
/dev/vda1 / ext4 rw,relatime 0 0
osmates /mnt/osmates virtiofs rw,nosuid,nodev,relatime 0 0
osmates /run/osmates/share-device virtiofs rw,nosuid,nodev,relatime 0 0
osmates /mnt/osmates tmpfs rw,nosuid,nodev,noexec,relatime,size=1024k,mode=755 0 0
osmates /mnt/osmates/work virtiofs rw,nosuid,nodev,relatime 0 0
osmates /mnt/osmates/My\\040Files virtiofs rw,nosuid,nodev,relatime 0 0
/dev/vdb /mnt/osmates/work/deep ext4 rw 0 0
osmates /mnt/osmatesx virtiofs rw 0 0
osmates /mnt/osmates/work virtiofs rw,nosuid,nodev,relatime 0 0
";
        assert_eq!(kind_at(mounts, "/mnt/osmates").as_deref(), Some("tmpfs"));
        assert_eq!(
            kind_at(mounts, "/run/osmates/share-device").as_deref(),
            Some("virtiofs")
        );
        assert_eq!(kind_at(mounts, "/mnt/elsewhere"), None);
        assert_eq!(
            bound_below(mounts, "/mnt/osmates"),
            ["work", "My Files"].map(str::to_string)
        );
    }

    #[test]
    fn refuses_a_path_outside_the_shares() {
        #[cfg(unix)]
        let (root, inside, outside) = (
            "/mnt/osmates",
            "/mnt/osmates/code/src/a.c",
            [
                "/mnt/osmatesx/a",
                "/mnt/osmates",
                "/mnt/osmates/",
                "/mnt/osmates/code/../../etc/passwd",
                "/mnt/osmates/code//a",
                "/mnt/osmates/./a",
                "/etc/passwd",
            ],
        );
        #[cfg(windows)]
        let (root, inside, outside) = (
            "Z:\\",
            "z:\\code\\src\\a.c",
            [
                "Y:\\code\\a",
                "Z:\\",
                "Z:\\code\\..\\..\\Windows",
                "Z:\\code\\\\a",
                "Z:\\.\\a",
                "C:\\Windows",
                "Z:",
            ],
        );
        assert_eq!(names_below(root, inside).unwrap(), ["code", "src", "a.c"]);
        for path in outside {
            assert!(names_below(root, path).is_err(), "{path}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn replays_only_an_unchanged_time() {
        use std::fs;
        use std::os::unix::fs::MetadataExt;
        use std::time::{Duration, SystemTime};

        let root =
            std::env::temp_dir().join(format!("osmates-share-replay-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(root.join("code")).unwrap();
        let file = root.join("code").join("a.txt");
        fs::write(&file, b"one").unwrap();
        let accessed = SystemTime::UNIX_EPOCH + Duration::new(1_000_000, 0);
        let modified = SystemTime::UNIX_EPOCH + Duration::new(2_000_000, 123_456_789);
        fs::File::options()
            .write(true)
            .open(&file)
            .unwrap()
            .set_times(
                fs::FileTimes::new()
                    .set_accessed(accessed)
                    .set_modified(modified),
            )
            .unwrap();
        let root = root.to_str().unwrap().to_string();
        let names = vec!["code".to_string(), "a.txt".to_string()];

        let same = ReplayItem {
            path: String::new(),
            seconds: 2_000_000,
            nanoseconds: 123_456_789,
            read_only: false,
        };
        assert_eq!(
            platform::replay(&root, &names, &same).unwrap(),
            Outcome::Replayed
        );
        let status = fs::metadata(&file).unwrap();
        assert_eq!(
            (status.mtime(), status.mtime_nsec()),
            (2_000_000, 123_456_789)
        );
        assert_eq!(status.atime(), 1_000_000, "the access time stays");

        let newer = ReplayItem {
            seconds: 3_000_000,
            ..same.clone()
        };
        assert_ne!(
            platform::replay(&root, &names, &newer).unwrap(),
            Outcome::Replayed
        );
        let status = fs::metadata(&file).unwrap();
        assert_eq!(
            status.mtime(),
            2_000_000,
            "a time the guest does not read is never set"
        );

        let read_only = ReplayItem {
            read_only: true,
            ..ReplayItem {
                path: String::new(),
                seconds: 2_000_000,
                nanoseconds: 123_456_789,
                read_only: false,
            }
        };
        assert_eq!(
            platform::replay(&root, &names, &read_only).unwrap(),
            Outcome::Unchanged
        );

        std::os::unix::fs::symlink("/etc", format!("{root}/code/etc")).unwrap();
        let through = vec!["code".to_string(), "etc".to_string(), "hosts".to_string()];
        assert!(
            platform::replay(&root, &through, &same).is_err(),
            "no link is followed on the way"
        );
        fs::remove_dir_all(&root).unwrap();
    }

    // A folder of its own for a watch test: in a guest, below OSMATES_SHARE_TEST_DIR, a folder on the share; elsewhere
    // a temporary one stands for it.
    #[cfg(unix)]
    fn watched_file(name: &str) -> (std::path::PathBuf, ReplayItem) {
        use std::fs;
        use std::time::{Duration, SystemTime};

        let base = std::env::var_os("OSMATES_SHARE_TEST_DIR")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(std::env::temp_dir);
        let folder = base.join(format!("osmates-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        fs::create_dir_all(&folder).unwrap();
        let file = folder.join("a.txt");
        fs::write(&file, b"one").unwrap();
        fs::File::options()
            .write(true)
            .open(&file)
            .unwrap()
            .set_modified(SystemTime::UNIX_EPOCH + Duration::new(2_000_000, 123_456_700))
            .unwrap();
        let item = ReplayItem {
            path: String::new(),
            seconds: 2_000_000,
            nanoseconds: 123_456_700,
            read_only: false,
        };
        (folder, item)
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_replay_reaches_an_inotify_watch() {
        let (folder, item) = watched_file("inotify");
        let path = std::ffi::CString::new(folder.to_str().unwrap()).unwrap();
        // SAFETY: plain calls on a descriptor this test owns; the path is NUL-terminated.
        let watch = unsafe { libc::inotify_init1(libc::IN_NONBLOCK | libc::IN_CLOEXEC) };
        assert!(watch >= 0);
        // SAFETY: as above.
        assert!(unsafe { libc::inotify_add_watch(watch, path.as_ptr(), libc::IN_MODIFY) } >= 0);
        assert_eq!(
            platform::replay(folder.to_str().unwrap(), &["a.txt".to_string()], &item).unwrap(),
            Outcome::Replayed
        );
        let mut events = [0u8; 4096];
        let mut read = -1;
        for _ in 0..100 {
            // SAFETY: the buffer is the length given.
            read = unsafe { libc::read(watch, events.as_mut_ptr().cast(), events.len()) };
            if read > 0 {
                break;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        // SAFETY: the descriptor is this test's.
        unsafe { libc::close(watch) };
        assert!(read > 0, "the watch heard nothing within a second");
        let mask = u32::from_ne_bytes(events[4..8].try_into().unwrap());
        assert_ne!(
            mask & libc::IN_MODIFY,
            0,
            "IN_MODIFY, as libuv reports a change"
        );
        std::fs::remove_dir_all(folder).unwrap();
    }

    // With OSMATES_SHARE_TEST_FILE, a file on the share in a macOS guest, it waits for the Mac's edit of it instead,
    // which the host's replay brings (ADR-0082). It creates OSMATES_SHARE_TEST_READY once it watches, and prints the
    // wall-clock time it heard the change, which the host compares with the time it wrote.
    #[cfg(target_os = "macos")]
    #[test]
    fn a_replay_reaches_a_kqueue_watch() {
        use std::os::fd::AsRawFd;

        let edited = std::env::var_os("OSMATES_SHARE_TEST_FILE").map(std::path::PathBuf::from);
        let (folder, item) = watched_file("kqueue");
        let path = edited.clone().unwrap_or_else(|| folder.join("a.txt"));
        let file = std::fs::File::open(&path).unwrap();
        // SAFETY: plain calls on descriptors this test owns.
        let queue = unsafe { libc::kqueue() };
        assert!(queue >= 0);
        let watch = libc::kevent {
            ident: file.as_raw_fd() as usize,
            filter: libc::EVFILT_VNODE,
            flags: libc::EV_ADD | libc::EV_CLEAR,
            fflags: libc::NOTE_ATTRIB | libc::NOTE_WRITE | libc::NOTE_EXTEND,
            data: 0,
            udata: std::ptr::null_mut(),
        };
        // SAFETY: one change, no events asked for.
        assert_eq!(
            unsafe { libc::kevent(queue, &watch, 1, std::ptr::null_mut(), 0, std::ptr::null()) },
            0
        );
        if let Some(ready) = std::env::var_os("OSMATES_SHARE_TEST_READY") {
            std::fs::write(ready, b"").unwrap();
        }
        let started = std::time::Instant::now();
        if edited.is_none() {
            assert_eq!(
                platform::replay(folder.to_str().unwrap(), &["a.txt".to_string()], &item).unwrap(),
                Outcome::Replayed
            );
        }
        // SAFETY: plain data, which the call fills in.
        let mut heard: libc::kevent = unsafe { std::mem::zeroed() };
        let wait = libc::timespec {
            tv_sec: if edited.is_some() { 10 } else { 1 },
            tv_nsec: 0,
        };
        // SAFETY: room for one event, with a timeout.
        let count = unsafe { libc::kevent(queue, std::ptr::null(), 0, &mut heard, 1, &wait) };
        // SAFETY: the queue is this test's.
        unsafe { libc::close(queue) };
        assert_eq!(count, 1, "the watch heard nothing");
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap();
        println!(
            "the watch heard the change after {:?}, at {} ms since 1970",
            started.elapsed(),
            now.as_millis()
        );
        assert_ne!(
            heard.fflags & (libc::NOTE_ATTRIB | libc::NOTE_WRITE | libc::NOTE_EXTEND),
            0
        );
        std::fs::remove_dir_all(folder).unwrap();
    }

    #[test]
    fn a_mount_names_a_bounded_set() {
        let names: Vec<String> = (0..=MAX_SHARES).map(|index| format!("s{index}")).collect();
        let params: MountParams =
            serde_json::from_value(serde_json::json!({ "generation": "a", "names": names }))
                .unwrap();
        assert_eq!(mount(params).unwrap_err().code, RpcError::INVALID_PARAMS);
    }

    #[test]
    fn a_replay_takes_a_bounded_batch() {
        let items: Vec<serde_json::Value> = (0..=MAX_ITEMS)
            .map(|index| serde_json::json!({ "path": format!("/mnt/osmates/a/{index}"), "seconds": 1, "nanoseconds": 0 }))
            .collect();
        let params: ReplayParams =
            serde_json::from_value(serde_json::json!({ "items": items })).unwrap();
        assert_eq!(replay(params).unwrap_err().code, RpcError::INVALID_PARAMS);
    }

    // As getmntinfo lists the agent's mount in a macOS 27.2.1 guest.
    #[cfg(target_os = "macos")]
    #[test]
    fn sees_the_share_device_mounted_as_macos_names_it() {
        assert!(platform::is_share_mount(
            b"/Volumes/osmates",
            b"AppleVirtIOFS"
        ));
        assert!(!platform::is_share_mount(b"/Volumes/osmates", b"apfs"));
        assert!(!platform::is_share_mount(
            b"/Volumes/My Shared Files",
            b"AppleVirtIOFS"
        ));
    }
}
