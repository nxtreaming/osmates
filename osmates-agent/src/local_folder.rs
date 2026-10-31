// A folder of root's for the agent's Unix sockets: the macOS session helpers' (ADR-0081) and, on Linux and macOS,
// `osmates-agent host` (ADR-0131).

use std::ffi::CString;
use std::fs;
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};

fn is_ready(meta: &fs::Metadata, owner: u32) -> bool {
    meta.is_dir() && meta.uid() == owner && meta.mode() & 0o7777 == 0o755
}

// The socket's folder, held open.
pub struct Folder {
    path: PathBuf,
    directory: fs::File,
}

// /var/run is writable by group daemon, so the folder is made again unless it is a real directory of `owner`'s with
// mode 0755, and set up through a descriptor opened without following a link.
pub fn prepare(path: &Path, owner: u32) -> io::Result<Folder> {
    let fresh = match fs::symlink_metadata(path) {
        Ok(meta) if is_ready(&meta, owner) => false,
        Ok(meta) if meta.is_dir() => {
            fs::remove_dir_all(path)?;
            true
        }
        Ok(_) => {
            fs::remove_file(path)?;
            true
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => true,
        Err(error) => return Err(error),
    };
    if fresh {
        fs::DirBuilder::new().mode(0o755).create(path)?;
    }
    let directory = fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
        .open(path)?;
    if fresh {
        directory.set_permissions(fs::Permissions::from_mode(0o755))?;
        if owner == 0 {
            std::os::unix::fs::fchown(&directory, Some(0), Some(0))?;
        }
    }
    if !is_ready(&directory.metadata()?, owner) {
        return Err(io::Error::other(format!(
            "{} is not a folder of uid {owner} with mode 0755",
            path.display()
        )));
    }
    Ok(Folder {
        path: path.to_path_buf(),
        directory,
    })
}

impl Folder {
    // With mode 0666 any user may connect and the agent checks each peer; with 0600 the kernel lets only the owner
    // connect. Names resolve through the folder held open.
    pub fn bind(&self, name: &str, mode: libc::mode_t) -> io::Result<UnixListener> {
        let entry = CString::new(name).map_err(io::Error::other)?;
        let folder = self.directory.as_raw_fd();
        // SAFETY: the descriptor is open and the name NUL-terminated.
        if unsafe { libc::unlinkat(folder, entry.as_ptr(), 0) } != 0 {
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::NotFound {
                return Err(error);
            }
        }
        let named = fs::symlink_metadata(&self.path)?;
        let held = self.directory.metadata()?;
        if !named.is_dir() || (named.dev(), named.ino()) != (held.dev(), held.ino()) {
            return Err(io::Error::other(format!(
                "{} is no longer the folder it was",
                self.path.display()
            )));
        }
        let listener = UnixListener::bind(self.path.join(name))?;
        // SAFETY: as above.
        if unsafe { libc::fchmodat(folder, entry.as_ptr(), mode, libc::AT_SYMLINK_NOFOLLOW) } != 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(listener)
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;

    pub fn me() -> u32 {
        // SAFETY: no memory requirements.
        unsafe { libc::getuid() }
    }

    pub fn folder(name: &str) -> PathBuf {
        let folder =
            std::env::temp_dir().join(format!("osmates-folder-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        let _ = fs::remove_file(&folder);
        folder
    }

    #[test]
    fn a_socket_folder_of_another_owner_mode_or_a_link_is_made_again() {
        let folder = folder("prepare");
        let marker = folder.join("marker");
        let mode = |folder: &Path| fs::symlink_metadata(folder).unwrap().mode() & 0o7777;

        prepare(&folder, me()).unwrap();
        assert!(fs::symlink_metadata(&folder).unwrap().is_dir());
        assert_eq!(mode(&folder), 0o755);
        fs::write(&marker, b"kept").unwrap();
        prepare(&folder, me()).unwrap();
        assert!(marker.exists(), "a right folder stays");

        fs::set_permissions(&folder, fs::Permissions::from_mode(0o777)).unwrap();
        prepare(&folder, me()).unwrap();
        assert_eq!(mode(&folder), 0o755);
        assert!(!marker.exists(), "another mode is made again");

        fs::write(&marker, b"kept").unwrap();
        assert!(
            prepare(&folder, me() + 1).is_err(),
            "only root makes a folder another user's"
        );
        assert!(!marker.exists(), "another owner's is made again");

        let target = folder.with_extension("target");
        fs::create_dir_all(&target).unwrap();
        fs::remove_dir_all(&folder).unwrap();
        std::os::unix::fs::symlink(&target, &folder).unwrap();
        prepare(&folder, me()).unwrap();
        assert!(fs::symlink_metadata(&folder).unwrap().is_dir());
        assert!(target.exists(), "a link is removed, not what it names");

        fs::remove_dir_all(&folder).unwrap();
        fs::write(&folder, b"file").unwrap();
        let prepared = prepare(&folder, me()).unwrap();
        assert!(fs::symlink_metadata(&folder).unwrap().is_dir());

        let socket = folder.join("session");
        fs::write(&socket, b"stale").unwrap();
        let listener = prepared.bind("session", 0o666).unwrap();
        assert_eq!(mode(&socket) & 0o777, 0o666);
        drop(listener);
        let listener = prepared.bind("host", 0o600).unwrap();
        assert_eq!(mode(&folder.join("host")) & 0o777, 0o600);
        drop(listener);

        // A folder swapped for a link after it was made: nothing is bound through the link.
        let moved = folder.with_extension("moved");
        fs::rename(&folder, &moved).unwrap();
        std::os::unix::fs::symlink(&target, &folder).unwrap();
        assert!(prepared.bind("session", 0o666).is_err());
        assert!(!target.join("session").exists());

        fs::remove_file(&folder).unwrap();
        fs::remove_dir_all(&moved).unwrap();
        fs::remove_dir_all(&target).unwrap();
    }
}
