use std::io;

use crate::protocol::RpcError;

// Writes what the file systems hold in memory to their disks, so that a copy of the disks taken next has it.
pub fn flush() -> Result<(), RpcError> {
    flush_all().map_err(|error| RpcError::system("cannot write cached data to the disks", &error))
}

// sync(2) waits for the writes on Linux. They can still sit in a file system's journal, which GRUB does not read, so
// each file system on a disk is then frozen and thawed at once, which writes its journal out to where the files live:
// a copy of the disks then boots on its own, as a memory snapshot's does when its memory does not load (ADR-0079).
// Once sync has written, only a file system left frozen fails the flush.
#[cfg(not(any(target_os = "macos", windows)))]
fn flush_all() -> io::Result<()> {
    // SAFETY: sync takes no arguments and does not fail.
    unsafe { libc::sync() };
    let mountinfo = match std::fs::read("/proc/self/mountinfo") {
        Ok(mountinfo) => mountinfo,
        Err(error) => {
            eprintln!("Cannot read the mounts whose journals to write out: {error}");
            return Ok(());
        }
    };
    let mut failure = None;
    for mount_point in checkpointed(&mountinfo) {
        if let Err(error) = checkpoint(&mount_point) {
            failure = Some(error);
        }
    }
    failure.map_or(Ok(()), Err)
}

// _IOWR('X', 119, int) and _IOWR('X', 120, int) of <linux/fs.h>.
#[cfg(not(any(target_os = "macos", windows)))]
const FIFREEZE: u32 = 0xC004_5877;
#[cfg(not(any(target_os = "macos", windows)))]
const FITHAW: u32 = 0xC004_5878;

// A file system that cannot be opened or frozen, or one something else froze, keeps what sync wrote.
#[cfg(not(any(target_os = "macos", windows)))]
fn checkpoint(mount_point: &std::path::Path) -> io::Result<()> {
    use std::os::fd::AsRawFd;

    let folder = match std::fs::File::open(mount_point) {
        Ok(folder) => folder,
        Err(error) => {
            eprintln!(
                "Cannot open {} to write its journal out: {error}",
                mount_point.display()
            );
            return Ok(());
        }
    };
    // SAFETY: the descriptor is open, and FIFREEZE takes no argument.
    if unsafe { libc::ioctl(folder.as_raw_fd(), FIFREEZE as libc::Ioctl, 0) } != 0 {
        let error = io::Error::last_os_error();
        if !matches!(error.raw_os_error(), Some(libc::EOPNOTSUPP | libc::EBUSY)) {
            eprintln!(
                "Cannot freeze {} to write its journal out: {error}",
                mount_point.display()
            );
        }
        return Ok(());
    }
    // Writes of other requests wait only until this thaw; this thread writes nothing before it.
    // SAFETY: the descriptor is open, and FITHAW takes no argument.
    if unsafe { libc::ioctl(folder.as_raw_fd(), FITHAW as libc::Ioctl, 0) } != 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

// The mount points of /proc/self/mountinfo whose file system is on a device and writable, one per file system. A path
// is bytes, which need not be UTF-8.
#[cfg(any(not(any(target_os = "macos", windows)), all(test, unix)))]
fn checkpointed(mountinfo: &[u8]) -> Vec<std::path::PathBuf> {
    use std::os::unix::ffi::OsStrExt;

    let mut devices = std::collections::HashSet::new();
    let mut mount_points = Vec::new();
    for line in mountinfo.split(|byte| *byte == b'\n') {
        // ID, parent, major:minor, root, mount point, options, optional fields, "-", type, source, super options. The
        // kernel escapes the spaces of a path.
        let fields: Vec<&[u8]> = line.split(|byte| *byte == b' ').collect();
        let Some(separator) = fields.iter().position(|field| *field == b"-") else {
            continue;
        };
        let (Some(device), Some(mount_point), Some(options), Some(source), Some(super_options)) = (
            fields.get(2),
            fields.get(4),
            fields.get(5),
            fields.get(separator + 2),
            fields.get(separator + 3),
        ) else {
            continue;
        };
        let writable = |options: &[u8]| {
            !options
                .split(|byte| *byte == b',')
                .any(|option| option == b"ro")
        };
        if source.starts_with(b"/dev/")
            && writable(options)
            && writable(super_options)
            && devices.insert(*device)
        {
            let path = unescaped(mount_point);
            mount_points.push(std::path::PathBuf::from(std::ffi::OsStr::from_bytes(&path)));
        }
    }
    mount_points
}

// The kernel writes a space, a tab, a newline and a backslash of a path as three octal digits after a backslash.
#[cfg(any(not(any(target_os = "macos", windows)), all(test, unix)))]
fn unescaped(field: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(field.len());
    let mut index = 0;
    while index < field.len() {
        let digits = field.get(index + 1..index + 4);
        match digits {
            Some(digits)
                if field[index] == b'\\'
                    && digits[0] <= b'3'
                    && digits.iter().all(|digit| (b'0'..=b'7').contains(digit)) =>
            {
                out.push(
                    digits
                        .iter()
                        .fold(0, |value, digit| value * 8 + (digit - b'0')),
                );
                index += 4;
            }
            _ => {
                out.push(field[index]);
                index += 1;
            }
        }
    }
    out
}

// sync(2) only schedules the writes on macOS. sync_volume_np waits for them and for the drive's own cache, one
// mounted volume at a time.
#[cfg(target_os = "macos")]
fn flush_all() -> io::Result<()> {
    use std::ffi::{c_char, c_int};

    const SYNC_VOLUME_FULLSYNC: c_int = 0x01;
    const SYNC_VOLUME_WAIT: c_int = 0x02;
    unsafe extern "C" {
        fn sync_volume_np(path: *const c_char, flags: c_int) -> c_int;
    }

    let mut mounts = std::ptr::null_mut();
    // SAFETY: getmntinfo points `mounts` at a list that libc owns.
    let count = unsafe { libc::getmntinfo(&mut mounts, libc::MNT_NOWAIT) };
    if count <= 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the list holds `count` entries until the next getmntinfo call.
    let mounts = unsafe { std::slice::from_raw_parts(mounts, count as usize) };
    let mut failure = None;
    for mount in mounts {
        let flags = mount.f_flags as c_int;
        if flags & libc::MNT_LOCAL == 0 || flags & libc::MNT_RDONLY != 0 {
            continue;
        }
        // SAFETY: the mount point is a NUL-terminated string in the entry.
        let status = unsafe {
            sync_volume_np(
                mount.f_mntonname.as_ptr(),
                SYNC_VOLUME_FULLSYNC | SYNC_VOLUME_WAIT,
            )
        };
        // The error number is what it returns. devfs and a shared folder have no such call, and none of the
        // guest's disks to write to.
        if status != 0 && status != libc::ENOTSUP && status != libc::ENOTTY {
            failure = Some(io::Error::from_raw_os_error(status));
        }
    }
    failure.map_or(Ok(()), Err)
}

// FlushFileBuffers on a volume's handle writes every open file on it, which takes administrative rights. Only the
// volumes on the guest's disks: the shares' drive holds the Mac's folders, and virtiofs.exe ends when it is flushed.
#[cfg(windows)]
fn flush_all() -> io::Result<()> {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        FlushFileBuffers, GetDriveTypeW, GetLogicalDrives,
    };
    use windows_sys::Win32::System::WindowsProgramming::DRIVE_FIXED;

    use crate::service::wide;

    // SAFETY: GetLogicalDrives takes no arguments.
    let drives = unsafe { GetLogicalDrives() };
    let mut failure = None;
    for letter in (0..26u8).filter(|index| drives & (1 << index) != 0) {
        let letter = char::from(b'A' + letter);
        // SAFETY: the root path is NUL-terminated.
        if unsafe { GetDriveTypeW(wide(&format!("{letter}:\\")).as_ptr()) } != DRIVE_FIXED {
            continue;
        }
        let volume = match open_volume(letter) {
            Ok(volume) => volume,
            Err(error) => {
                failure = Some(error);
                continue;
            }
        };
        // SAFETY: `volume` is an open handle.
        if is_on_a_disk(volume) && unsafe { FlushFileBuffers(volume) } == 0 {
            failure = Some(io::Error::last_os_error());
        }
        // SAFETY: the handle is open and owned here.
        unsafe { CloseHandle(volume) };
    }
    failure.map_or(Ok(()), Err)
}

// For writing, which a flush needs; the caller closes the handle.
#[cfg(windows)]
fn open_volume(letter: char) -> io::Result<windows_sys::Win32::Foundation::HANDLE> {
    use windows_sys::Win32::Foundation::{GENERIC_WRITE, INVALID_HANDLE_VALUE};
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
    };

    // SAFETY: the volume path is NUL-terminated.
    let volume = unsafe {
        CreateFileW(
            crate::service::wide(&format!("\\\\.\\{letter}:")).as_ptr(),
            GENERIC_WRITE,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            std::ptr::null(),
            OPEN_EXISTING,
            0,
            std::ptr::null_mut(),
        )
    };
    if volume == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    Ok(volume)
}

// A volume of the guest's disks has extents on one, or more than the answer holds; WinFsp's has none.
#[cfg(windows)]
fn is_on_a_disk(volume: windows_sys::Win32::Foundation::HANDLE) -> bool {
    use windows_sys::Win32::Foundation::ERROR_MORE_DATA;
    use windows_sys::Win32::Storage::FileSystem::IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS;
    use windows_sys::Win32::System::IO::DeviceIoControl;
    use windows_sys::Win32::System::Ioctl::VOLUME_DISK_EXTENTS;

    // SAFETY: VOLUME_DISK_EXTENTS is plain data, for which zeros are valid.
    let mut extents: VOLUME_DISK_EXTENTS = unsafe { std::mem::zeroed() };
    let mut returned = 0;
    // SAFETY: the output is `extents`, of the size given, and the call is synchronous.
    let answered = unsafe {
        DeviceIoControl(
            volume,
            IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS,
            std::ptr::null(),
            0,
            (&raw mut extents).cast(),
            size_of::<VOLUME_DISK_EXTENTS>() as u32,
            &mut returned,
            std::ptr::null_mut(),
        )
    };
    answered != 0 || io::Error::last_os_error().raw_os_error() == Some(ERROR_MORE_DATA as i32)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_cached_data_out() {
        flush().unwrap();
    }

    // Debian's: the root and the EFI partition, a bind mount of the root, and file systems on no device or read-only.
    #[cfg(unix)]
    #[test]
    fn checkpoints_each_writable_file_system_on_a_device_once() {
        let mountinfo = "\
22 28 0:21 / /sys rw,nosuid,nodev,noexec,relatime shared:7 - sysfs sysfs rw
28 1 254:1 / / rw,relatime shared:1 - ext4 /dev/vda1 rw,discard,errors=remount-ro
30 28 0:24 / /run rw,nosuid,nodev,noexec,relatime shared:12 - tmpfs tmpfs rw,size=200424k,mode=755
52 28 254:15 / /boot/efi rw,relatime shared:31 - vfat /dev/vda15 rw,fmask=0022,dmask=0022
60 28 254:1 /srv /mnt/my\\040files rw,relatime shared:1 - ext4 /dev/vda1 rw,discard
61 28 7:0 / /snap/core rw,relatime shared:33 - squashfs /dev/loop0 ro
62 28 11:0 / /media/cdrom ro,relatime shared:34 - iso9660 /dev/sr0 ro
63 28 0:50 / /mnt/osmates rw,relatime shared:35 - virtiofs osmates rw
64 28 254:2 / /mnt/data rw,relatime shared:36 - xfs /dev/vdb rw
";
        assert_eq!(
            checkpointed(mountinfo.as_bytes()),
            ["/", "/boot/efi", "/mnt/data"]
                .map(std::path::PathBuf::from)
                .to_vec()
        );
    }

    #[cfg(unix)]
    #[test]
    fn reads_the_escapes_of_a_mount_point() {
        assert_eq!(unescaped(br"/mnt/my\040files\134x"), br"/mnt/my files\x");
        assert_eq!(unescaped(br"/mnt/a\9"), br"/mnt/a\9");
        assert_eq!(unescaped(br"/mnt/\04"), br"/mnt/\04");
    }

    #[cfg(unix)]
    #[test]
    fn keeps_a_mount_point_that_is_not_utf_8() {
        use std::os::unix::ffi::OsStrExt;

        let mountinfo =
            b"64 28 254:2 / /mnt/caf\xe9\\040x rw,relatime shared:36 - ext4 /dev/vdb rw\n";
        let mount_points = checkpointed(mountinfo);
        assert_eq!(mount_points.len(), 1);
        assert_eq!(mount_points[0].as_os_str().as_bytes(), b"/mnt/caf\xe9 x");
    }

    // The system's volume is on a disk; the shares' drive, once virtiofs.exe mounted it, is not.
    #[cfg(windows)]
    #[test]
    fn tells_the_guests_volumes_from_the_shares() {
        use windows_sys::Win32::Foundation::CloseHandle;

        let on_a_disk = |letter| {
            let volume = open_volume(letter).unwrap();
            let answer = is_on_a_disk(volume);
            // SAFETY: the handle is open and owned here.
            unsafe { CloseHandle(volume) };
            answer
        };
        assert!(on_a_disk('C'));
        if let Some(root) = crate::info::shares_root() {
            assert!(!on_a_disk(root.chars().next().unwrap()), "{root}");
        }
    }
}
