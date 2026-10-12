use std::io;

use crate::protocol::RpcError;

// Writes what the file systems hold in memory to their disks, so that a copy of the disks taken next has it.
pub fn flush() -> Result<(), RpcError> {
    flush_all().map_err(|error| RpcError::system("cannot write cached data to the disks", &error))
}

// sync(2) waits for the writes on Linux.
#[cfg(not(any(target_os = "macos", windows)))]
fn flush_all() -> io::Result<()> {
    // SAFETY: sync takes no arguments and does not fail.
    unsafe { libc::sync() };
    Ok(())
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
