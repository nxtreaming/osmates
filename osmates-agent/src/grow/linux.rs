// cloud-init's growpart and resizefs run at every boot (ADR-0015), so the agent waits for cloud-init first.

use std::io;
#[cfg(target_os = "linux")]
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

use super::{Growth, Outcome, Ran, Sizes};
#[cfg(target_os = "linux")]
use super::{find, run};
use crate::protocol::RpcError;

#[cfg(target_os = "linux")]
const TOOL_FOLDERS: [&str; 4] = ["/usr/sbin", "/sbin", "/usr/bin", "/bin"];
const ENVIRONMENT: [(&str, &str); 2] = [("PATH", "/usr/sbin:/usr/bin:/sbin:/bin"), ("LC_ALL", "C")];
#[cfg(target_os = "linux")]
const CLOUD_INIT_WAIT: Duration = Duration::from_secs(120);

#[derive(Debug, PartialEq)]
pub struct RootMount {
    pub device: (u32, u32),
    pub file_system: String,
    pub source: String,
}

// The last mount at `/` in /proc/self/mountinfo, as a later one hides those before it.
pub fn root_mount(mountinfo: &str) -> Option<RootMount> {
    mountinfo
        .lines()
        .filter_map(|line| {
            let (before, after) = line.split_once(" - ")?;
            let fields: Vec<&str> = before.split(' ').collect();
            if fields.len() < 6 || fields[4] != "/" {
                return None;
            }
            let (major, minor) = fields[2].split_once(':')?;
            let mut rest = after.split(' ');
            Some(RootMount {
                device: (major.parse().ok()?, minor.parse().ok()?),
                file_system: rest.next()?.to_string(),
                source: rest.next()?.to_string(),
            })
        })
        .next_back()
}

#[derive(Debug, PartialEq)]
pub struct Resizer {
    pub program: &'static str,
    pub arguments: Vec<String>,
}

pub fn resizer(file_system: &str, partition: &str) -> Option<Resizer> {
    let (program, arguments) = match file_system {
        "ext4" | "ext3" | "ext2" => ("resize2fs", vec![format!("/dev/{partition}")]),
        "xfs" => ("xfs_growfs", vec!["/".to_string()]),
        "btrfs" => (
            "btrfs",
            ["filesystem", "resize", "max", "/"]
                .map(String::from)
                .to_vec(),
        ),
        _ => return None,
    };
    Some(Resizer { program, arguments })
}

// Why the root's block device, by its sysfs name, cannot grow by a partition.
pub fn refusal(name: &str, is_partition: bool) -> Option<String> {
    if name.starts_with("dm-") {
        Some("the root file system is on device-mapper, as LVM or encryption puts it, which the agent does not grow".into())
    } else if name.starts_with("loop") {
        Some("the root file system is on a loop device".into())
    } else if !is_partition {
        Some(format!(
            "the root file system is on {name}, a whole disk without a partition"
        ))
    } else {
        None
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Partition {
    pub name: String,
    pub start: u64,
    pub size: u64,
}

// What no partition holds after `partition`, up to the disk's end, and the first partition after it.
pub fn space_after(
    disk: u64,
    partition: &Partition,
    others: &[Partition],
) -> (u64, Option<String>) {
    let end = partition.start + partition.size;
    let after: Vec<&Partition> = others.iter().filter(|other| other.start >= end).collect();
    let held: u64 = after.iter().map(|other| other.size).sum();
    let follows = after
        .iter()
        .min_by_key(|other| other.start)
        .map(|other| other.name.clone());
    (disk.saturating_sub(end).saturating_sub(held), follows)
}

// What growpart's exit, the file system's tool and the sizes read again make of the growth. growpart's 1 is NOCHANGE:
// cloud-init grew the partition, and its file system may not have followed.
pub fn grow_partition(
    growpart: impl FnOnce() -> io::Result<Ran>,
    resize: impl FnOnce() -> io::Result<Ran>,
    reread: impl FnOnce() -> io::Result<Sizes>,
    resizer: &str,
    sizes: &Sizes,
) -> Result<Growth, RpcError> {
    let ran = growpart().map_err(|error| RpcError::system("cannot run growpart", &error))?;
    if !matches!(ran.code, Some(0 | 1)) {
        return Ok(Growth::because(
            Outcome::ToolFailed,
            ran.failure("growpart"),
            sizes,
        ));
    }
    let ran =
        resize().map_err(|error| RpcError::system("cannot grow the root file system", &error))?;
    if !ran.succeeded() {
        return Ok(Growth::because(
            Outcome::ToolFailed,
            ran.failure(resizer),
            sizes,
        ));
    }
    let sizes =
        reread().map_err(|error| RpcError::system("cannot read the root's sizes", &error))?;
    Ok(Growth::new(Outcome::Grown, &sizes))
}

// True once the program ended, whatever its exit: cloud-init's status exits 1 for an error and 2 for a degraded run,
// both finished (cloudinit/cmd/status.py). A program that cannot start counts as finished.
#[cfg_attr(all(windows, test), expect(dead_code))]
pub fn waits_for(program: &std::path::Path, arguments: &[&str], limit: Duration) -> bool {
    let Ok(mut child) = Command::new(program)
        .args(arguments)
        .env_clear()
        .envs(ENVIRONMENT)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
    else {
        return true;
    };
    let deadline = Instant::now() + limit;
    loop {
        match child.try_wait() {
            Ok(Some(_)) | Err(_) => return true,
            Ok(None) => {}
        }
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            return false;
        }
        std::thread::sleep(Duration::from_millis(100));
    }
}

#[cfg(target_os = "linux")]
pub fn grow(expected: u64) -> Result<Growth, RpcError> {
    let cannot = |reason: String| {
        Ok(Growth::because(
            Outcome::CannotGrow,
            reason,
            &Sizes::default(),
        ))
    };
    if let Some(cloud_init) = ["/usr/bin/cloud-init", "/bin/cloud-init"]
        .map(Path::new)
        .into_iter()
        .find(|path| path.is_file())
        && !waits_for(cloud_init, &["status", "--wait"], CLOUD_INIT_WAIT)
    {
        return Ok(Growth::because(
            Outcome::NotYet,
            "cloud-init has not finished after 2 minutes",
            &Sizes::default(),
        ));
    }
    let mountinfo = std::fs::read_to_string("/proc/self/mountinfo")
        .map_err(|error| RpcError::system("cannot read the mounts", &error))?;
    let Some(mount) = root_mount(&mountinfo) else {
        return cannot("no file system is mounted at /".into());
    };
    let located = match Located::find(block_device(&mount)) {
        Ok(Ok(located)) => located,
        Ok(Err(reason)) => return cannot(reason),
        Err(error) => {
            return Err(RpcError::system(
                "cannot read the root's block device",
                &error,
            ));
        }
    };
    let (sizes, follows) = located
        .sizes()
        .map_err(|error| RpcError::system("cannot read the root's sizes", &error))?;
    if sizes.disk < expected {
        return Ok(Growth::because(
            Outcome::NotYet,
            format!("Linux sees a disk of {} bytes, not {expected}", sizes.disk),
            &sizes,
        ));
    }
    if sizes.fills() {
        return Ok(Growth::new(Outcome::AlreadyFills, &sizes));
    }
    let refuse = |reason: String| Ok(Growth::because(Outcome::CannotGrow, reason, &sizes));
    let Some(resizer) = resizer(&mount.file_system, &located.name) else {
        return refuse(format!(
            "the root file system is {}, which the agent does not grow",
            mount.file_system
        ));
    };
    if let Some(next) = follows {
        return refuse(format!("partition {next} follows the root file system's"));
    }
    let Some(growpart) = find("growpart", &TOOL_FOLDERS) else {
        return refuse(
            "growpart is missing: install cloud-guest-utils, or cloud-utils-growpart on Fedora"
                .into(),
        );
    };
    let Some(resize) = find(resizer.program, &TOOL_FOLDERS) else {
        return refuse(format!("{} is missing", resizer.program));
    };
    let disk = format!("/dev/{}", located.disk);
    let number = located.number.to_string();
    let arguments: Vec<&str> = resizer.arguments.iter().map(String::as_str).collect();
    grow_partition(
        || run(&growpart, &[&disk, &number], &ENVIRONMENT),
        || run(&resize, &arguments, &ENVIRONMENT),
        || located.sizes().map(|(sizes, _)| sizes),
        resizer.program,
        &sizes,
    )
}

// btrfs's device numbers name no block device, so the mount's source comes first.
#[cfg(target_os = "linux")]
fn block_device(mount: &RootMount) -> (u32, u32) {
    use std::os::unix::fs::{FileTypeExt, MetadataExt};

    match std::fs::metadata(&mount.source) {
        Ok(metadata)
            if mount.source.starts_with("/dev/") && metadata.file_type().is_block_device() =>
        {
            let device = metadata.rdev();
            (libc::major(device), libc::minor(device))
        }
        _ => mount.device,
    }
}

#[cfg(target_os = "linux")]
struct Located {
    name: String,
    disk: String,
    number: u32,
}

#[cfg(target_os = "linux")]
impl Located {
    fn find(device: (u32, u32)) -> std::io::Result<Result<Located, String>> {
        let path = std::fs::canonicalize(format!("/sys/dev/block/{}:{}", device.0, device.1))?;
        let name = file_name(&path);
        let is_partition = path.join("partition").is_file();
        if let Some(reason) = refusal(&name, is_partition) {
            return Ok(Err(reason));
        }
        let number = read_number(&path.join("partition"))? as u32;
        let disk = path.parent().map(file_name).unwrap_or_default();
        Ok(Ok(Located { name, disk, number }))
    }

    fn sizes(&self) -> std::io::Result<(Sizes, Option<String>)> {
        let disk = PathBuf::from("/sys/block").join(&self.disk);
        let mut partitions = Vec::new();
        for entry in std::fs::read_dir(&disk)? {
            let path = entry?.path();
            if path.join("partition").is_file() {
                partitions.push(Partition {
                    name: file_name(&path),
                    start: read_number(&path.join("start"))? * 512,
                    size: read_number(&path.join("size"))? * 512,
                });
            }
        }
        let Some(root) = partitions
            .iter()
            .find(|partition| partition.name == self.name)
            .cloned()
        else {
            return Err(std::io::Error::new(
                std::io::ErrorKind::NotFound,
                format!("{} is not a partition of {}", self.name, self.disk),
            ));
        };
        let disk_size = read_number(&disk.join("size"))? * 512;
        let (space, follows) = space_after(disk_size, &root, &partitions);
        let (volume_size, volume_free) = file_system_sizes()?;
        Ok((
            Sizes {
                disk: disk_size,
                volume: "/".into(),
                partition: root.size,
                volume_size,
                volume_free,
                space_after: space,
            },
            follows,
        ))
    }
}

#[cfg(target_os = "linux")]
fn file_name(path: &Path) -> String {
    path.file_name()
        .map(|name| name.to_string_lossy().into_owned())
        .unwrap_or_default()
}

#[cfg(target_os = "linux")]
fn read_number(path: &Path) -> std::io::Result<u64> {
    std::fs::read_to_string(path)?.trim().parse().map_err(|_| {
        std::io::Error::new(
            std::io::ErrorKind::InvalidData,
            format!("{} is not a number", path.display()),
        )
    })
}

#[cfg(target_os = "linux")]
fn file_system_sizes() -> std::io::Result<(u64, u64)> {
    // SAFETY: statvfs is plain data, for which zeros are valid.
    let mut status: libc::statvfs = unsafe { std::mem::zeroed() };
    // SAFETY: the path is NUL-terminated and `status` is writable.
    if unsafe { libc::statvfs(c"/".as_ptr(), &mut status) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    let block = status.f_frsize as u64;
    Ok((
        status.f_blocks as u64 * block,
        status.f_bavail as u64 * block,
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    const MOUNTINFO: &str = "\
22 1 254:1 / / rw,relatime shared:1 - ext4 /dev/vda1 rw,discard,errors=remount-ro
23 22 0:21 / /proc rw,nosuid shared:12 - proc proc rw
24 22 0:22 / /sys rw,nosuid shared:7 - sysfs sysfs rw
30 22 254:15 / /boot/efi rw,relatime shared:31 - vfat /dev/vda15 rw
";

    #[test]
    fn finds_the_root_mount() {
        assert_eq!(
            root_mount(MOUNTINFO),
            Some(RootMount {
                device: (254, 1),
                file_system: "ext4".into(),
                source: "/dev/vda1".into()
            })
        );
        let fedora = "62 1 0:35 /root / rw,relatime shared:1 - btrfs /dev/vda4 rw,compress=zstd:1,subvol=/root\n";
        let mount = root_mount(fedora).unwrap();
        assert_eq!(mount.file_system, "btrfs");
        assert_eq!(mount.source, "/dev/vda4");
        let xfs = "70 1 252:4 / / rw,relatime - xfs /dev/vda4 rw,attr2\n";
        assert_eq!(root_mount(xfs).unwrap().file_system, "xfs");
        let overmounted = format!("{MOUNTINFO}90 22 7:0 / / rw - ext4 /dev/loop0 rw\n");
        assert_eq!(root_mount(&overmounted).unwrap().source, "/dev/loop0");
        assert_eq!(root_mount("23 22 0:21 / /proc rw - proc proc rw\n"), None);
    }

    #[test]
    fn grows_ext4_xfs_and_btrfs_only() {
        assert_eq!(resizer("ext4", "vda1").unwrap().arguments, ["/dev/vda1"]);
        assert_eq!(resizer("xfs", "vda4").unwrap().program, "xfs_growfs");
        assert_eq!(
            resizer("btrfs", "vda4").unwrap().arguments,
            ["filesystem", "resize", "max", "/"]
        );
        assert_eq!(resizer("zfs", "vda1"), None);
    }

    #[test]
    fn refuses_device_mapper_loops_and_whole_disks() {
        assert!(refusal("dm-0", false).unwrap().contains("device-mapper"));
        assert!(refusal("loop0", false).unwrap().contains("loop"));
        assert!(refusal("vda", false).unwrap().contains("whole disk"));
        assert_eq!(refusal("vda1", true), None);
        assert_eq!(refusal("nvme0n1p2", true), None);
    }

    // Debian's image: its root is the first partition by number and the last by place, after BIOS and EFI ones.
    #[test]
    fn counts_the_space_no_partition_holds() {
        let root = Partition {
            name: "vda1".into(),
            start: 262_144 * 512,
            size: 6_027_264 * 512,
        };
        let others = [
            Partition {
                name: "vda14".into(),
                start: 2048 * 512,
                size: 6144 * 512,
            },
            Partition {
                name: "vda15".into(),
                start: 8192 * 512,
                size: 253_952 * 512,
            },
            root.clone(),
        ];
        let disk = 40 << 30;
        let (space, follows) = space_after(disk, &root, &others);
        assert_eq!(space, disk - (262_144 + 6_027_264) * 512);
        assert_eq!(follows, None);
        let swap = Partition {
            name: "vda2".into(),
            start: root.start + root.size,
            size: 1 << 30,
        };
        let (space, follows) = space_after(disk, &root, &[root.clone(), swap]);
        assert_eq!(space, disk - (262_144 + 6_027_264) * 512 - (1 << 30));
        assert_eq!(follows.as_deref(), Some("vda2"));
    }

    fn exited(code: i32, last_line: &str) -> io::Result<Ran> {
        Ok(Ran {
            code: Some(code),
            last_line: last_line.into(),
            stdout: Vec::new(),
        })
    }

    fn before() -> Sizes {
        Sizes {
            disk: 40 << 30,
            volume: "/".into(),
            partition: 3 << 30,
            volume_size: 3 << 30,
            volume_free: 1 << 30,
            space_after: 37 << 30,
        }
    }

    fn after() -> Sizes {
        Sizes {
            partition: (40 << 30) - (130 << 20),
            volume_size: (40 << 30) - (130 << 20),
            volume_free: 38 << 30,
            space_after: 0,
            ..before()
        }
    }

    // 0 grew the partition and 1 found it grown, as cloud-init leaves it: either way the file system grows next.
    #[test]
    fn grows_the_file_system_after_growpart_grew_the_partition_or_found_it_grown() {
        for code in [0, 1] {
            let mut resized = false;
            let growth = grow_partition(
                || exited(code, ""),
                || {
                    resized = true;
                    exited(0, "")
                },
                || Ok(after()),
                "resize2fs",
                &before(),
            )
            .unwrap();
            assert!(resized, "growpart exited with {code}");
            assert_eq!(growth.result(), Outcome::Grown);
            let json = serde_json::to_value(&growth).unwrap();
            assert_eq!(json["volumeSize"], after().volume_size);
            assert_eq!(json["spaceAfter"], 0);
        }
    }

    #[test]
    fn a_failing_growpart_runs_no_resizer() {
        let growth = grow_partition(
            || exited(2, "FAILED: failed to resize"),
            || panic!("the resizer ran"),
            || panic!("the sizes were read again"),
            "resize2fs",
            &before(),
        )
        .unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert_eq!(
            growth.reason(),
            Some("growpart exited with 2: FAILED: failed to resize")
        );
        let json = serde_json::to_value(&growth).unwrap();
        assert_eq!(json["volumeSize"], before().volume_size);
    }

    #[test]
    fn a_failing_resizer_is_a_tools_failure() {
        let growth = grow_partition(
            || exited(0, "CHANGED: partition=1 start=262144"),
            || exited(1, "resize2fs: Permission denied to resize filesystem"),
            || panic!("the sizes were read again"),
            "resize2fs",
            &before(),
        )
        .unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert_eq!(
            growth.reason(),
            Some("resize2fs exited with 1: resize2fs: Permission denied to resize filesystem")
        );
    }

    #[test]
    fn a_tool_that_cannot_start_is_an_error() {
        let error = grow_partition(
            || Err(io::Error::from(io::ErrorKind::PermissionDenied)),
            || panic!("the resizer ran"),
            || panic!("the sizes were read again"),
            "xfs_growfs",
            &before(),
        )
        .unwrap_err();
        assert!(
            error.message.starts_with("cannot run growpart"),
            "{}",
            error.message
        );
    }

    // It runs /bin/sh, which the agent's tests on Windows lack.
    #[test]
    #[cfg(unix)]
    fn a_finished_cloud_init_counts_whatever_its_exit() {
        let shell = std::path::Path::new("/bin/sh");
        assert!(waits_for(shell, &["-c", "exit 2"], Duration::from_secs(10)));
        assert!(waits_for(shell, &["-c", "exit 1"], Duration::from_secs(10)));
        assert!(!waits_for(
            shell,
            &["-c", "sleep 5"],
            Duration::from_millis(200)
        ));
    }
}
