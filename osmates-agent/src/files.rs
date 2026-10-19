#[cfg(unix)]
use std::fs::Permissions;
use std::fs::{File, OpenOptions};
use std::io::Read;
#[cfg(unix)]
use std::os::unix::fs::{FileExt, OpenOptionsExt, PermissionsExt};
#[cfg(unix)]
use std::os::unix::io::AsRawFd;
#[cfg(windows)]
use std::os::windows::fs::FileExt;

use serde::{Deserialize, Serialize};
use sha2::{Digest as _, Sha256};

use crate::protocol::RpcError;
#[cfg(unix)]
use crate::users::Account;

// A chunk is the bytes of one message.
pub const MAX_CHUNK: usize = 512 * 1024;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ReadParams {
    pub path: String,
    pub offset: u64,
    pub length: usize,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Chunk {
    pub eof: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WriteParams {
    pub path: String,
    pub offset: u64,
    #[serde(default)]
    pub truncate: bool,
    pub mode: Option<u32>,
    pub owner: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PathParams {
    pub path: String,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Stat {
    pub kind: Kind,
    pub size: u64,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "lowercase")]
pub enum Kind {
    File,
    Directory,
    Symlink,
    Other,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Digest {
    pub size: u64,
    pub sha256: String,
}

// A path that is absolute for the host may not be for this system, such as C:\x in Linux or /x in Windows.
fn check(path: &str) -> Result<(), RpcError> {
    if !std::path::Path::new(path).is_absolute() {
        return Err(RpcError::invalid_params(format!(
            "\"{path}\" is not an absolute path here"
        )));
    }
    Ok(())
}

// The chunk's bytes go with the answer.
pub fn read(params: ReadParams) -> Result<(Chunk, Vec<u8>), RpcError> {
    check(&params.path)?;
    if params.length > MAX_CHUNK {
        return Err(RpcError::invalid_params(format!(
            "length must be at most {MAX_CHUNK}"
        )));
    }
    let file = File::open(&params.path)
        .map_err(|error| RpcError::system(&format!("cannot open {}", params.path), &error))?;
    let mut data = vec![0u8; params.length];
    let mut filled = 0;
    while filled < data.len() {
        match read_at_again(&file, &mut data[filled..], params.offset + filled as u64) {
            Ok(0) => break,
            Ok(count) => filled += count,
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => {
                return Err(RpcError::system(
                    &format!("cannot read {}", params.path),
                    &error,
                ));
            }
        }
    }
    data.truncate(filled);
    let eof = filled < params.length;
    Ok((Chunk { eof }, data))
}

pub fn write(params: WriteParams, data: &[u8]) -> Result<(), RpcError> {
    check(&params.path)?;
    if data.len() > MAX_CHUNK {
        return Err(RpcError::invalid_params(format!(
            "data must be at most {MAX_CHUNK} bytes"
        )));
    }
    let file = if params.truncate {
        if params.mode.is_some_and(|mode| mode > 0o7777) {
            return Err(RpcError::invalid_params("mode must be at most 0o7777"));
        }
        create(&params)?
    } else {
        OpenOptions::new()
            .write(true)
            .open(&params.path)
            .map_err(|error| failure(&params, "open", error))?
    };
    write_all_at(&file, data, params.offset).map_err(|error| failure(&params, "write", error))
}

// Follows symbolic links, so only one that leads nowhere is described as a link.
pub fn stat(params: PathParams) -> Result<Stat, RpcError> {
    describe(&params.path)
}

fn describe(path: &str) -> Result<Stat, RpcError> {
    check(path)?;
    let metadata = match std::fs::metadata(path) {
        Ok(metadata) => metadata,
        Err(error) => match std::fs::symlink_metadata(path) {
            Ok(link) if link.is_symlink() => {
                return Ok(Stat {
                    kind: Kind::Symlink,
                    size: link.len(),
                });
            }
            _ => return Err(RpcError::system(&format!("cannot read {path}"), &error)),
        },
    };
    let kind = if metadata.is_file() {
        Kind::File
    } else if metadata.is_dir() {
        Kind::Directory
    } else {
        Kind::Other
    };
    Ok(Stat {
        kind,
        size: metadata.len(),
    })
}

pub fn digest(params: PathParams) -> Result<Digest, RpcError> {
    let path = params.path;
    // Opening a FIFO would wait for a writer.
    if describe(&path)?.kind != Kind::File {
        return Err(RpcError::invalid_params(format!(
            "{path} is not a regular file"
        )));
    }
    let failure =
        |action: &str, error| RpcError::system(&format!("cannot {action} {path}"), &error);
    let mut file = Reading::new(File::open(&path).map_err(|error| failure("open", error))?);
    let mut hasher = Sha256::new();
    let mut buffer = vec![0u8; 64 * 1024];
    let mut size = 0;
    loop {
        match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => {
                hasher.update(&buffer[..count]);
                size += count as u64;
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(failure("read", error)),
        }
    }
    let sha256 = hasher
        .finalize()
        .iter()
        .map(|byte| format!("{byte:02x}"))
        .collect();
    Ok(Digest { size, sha256 })
}

fn failure(params: &WriteParams, action: &str, error: std::io::Error) -> RpcError {
    RpcError::system(&format!("cannot {action} {}", params.path), &error)
}

// A file's first chunk creates or empties it, with the mode and owner the request gives.
#[cfg(unix)]
fn create(params: &WriteParams) -> Result<File, RpcError> {
    let owner = match &params.owner {
        Some(name) => Some(
            Account::named(name)
                .map_err(|error| RpcError::system("cannot read the account database", &error))?
                .ok_or_else(|| RpcError::invalid_params(format!("there is no user \"{name}\"")))?,
        ),
        None => None,
    };
    let mode = params.mode.unwrap_or(0o644);
    let file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(mode)
        .open(&params.path)
        .map_err(|error| failure(params, "create", error))?;
    // The create mode is reduced by the umask, and an existing file keeps its own mode.
    file.set_permissions(Permissions::from_mode(mode))
        .map_err(|error| failure(params, "set the permissions of", error))?;
    if let Some(owner) = owner {
        // SAFETY: the descriptor belongs to `file`, which is open.
        if unsafe { libc::fchown(file.as_raw_fd(), owner.uid, owner.gid) } != 0 {
            return Err(failure(
                params,
                "change the owner of",
                std::io::Error::last_os_error(),
            ));
        }
    }
    Ok(file)
}

// Windows files have no POSIX mode, so the request's goes unused, and their owners are not POSIX accounts.
#[cfg(windows)]
fn create(params: &WriteParams) -> Result<File, RpcError> {
    if params.owner.is_some() {
        return Err(RpcError::invalid_params(
            "files in Windows guests have no POSIX owner",
        ));
    }
    OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .open(&params.path)
        .map_err(|error| failure(params, "create", error))
}

#[cfg(unix)]
fn read_at(file: &File, buffer: &mut [u8], offset: u64) -> std::io::Result<usize> {
    file.read_at(buffer, offset)
}

#[cfg(windows)]
fn read_at(file: &File, buffer: &mut [u8], offset: u64) -> std::io::Result<usize> {
    file.seek_read(buffer, offset)
}

// viofs fails a read it hands over from its completion DPC with this, and the same read again works (ADR-0062).
#[cfg(windows)]
fn failed_page_in(error: &std::io::Error) -> bool {
    error.raw_os_error() == Some(windows_sys::Win32::Foundation::ERROR_SWAPERROR as i32)
}

#[cfg(not(windows))]
fn failed_page_in(_: &std::io::Error) -> bool {
    false
}

const READS: usize = 3;

fn again(
    mut read: impl FnMut() -> std::io::Result<usize>,
    transient: impl Fn(&std::io::Error) -> bool,
) -> std::io::Result<usize> {
    let mut reads = 1;
    loop {
        match read() {
            Err(error) if reads < READS && transient(&error) => reads += 1,
            result => return result,
        }
    }
}

fn read_at_again(file: &File, buffer: &mut [u8], offset: u64) -> std::io::Result<usize> {
    again(|| read_at(file, buffer, offset), failed_page_in)
}

// Reads at its own offset rather than the file's position, so a read that failed leaves nothing to undo.
pub struct Reading {
    file: File,
    offset: u64,
}

impl Reading {
    pub fn new(file: File) -> Self {
        Self { file, offset: 0 }
    }
}

impl Read for Reading {
    fn read(&mut self, buffer: &mut [u8]) -> std::io::Result<usize> {
        let count = read_at_again(&self.file, buffer, self.offset)?;
        self.offset += count as u64;
        Ok(count)
    }
}

#[cfg(unix)]
fn write_all_at(file: &File, data: &[u8], offset: u64) -> std::io::Result<()> {
    file.write_all_at(data, offset)
}

#[cfg(windows)]
fn write_all_at(file: &File, mut data: &[u8], mut offset: u64) -> std::io::Result<()> {
    while !data.is_empty() {
        match file.seek_write(data, offset) {
            Ok(0) => return Err(std::io::ErrorKind::WriteZero.into()),
            Ok(count) => {
                data = &data[count..];
                offset += count as u64;
            }
            Err(error) if error.kind() == std::io::ErrorKind::Interrupted => {}
            Err(error) => return Err(error),
        }
    }
    Ok(())
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::os::unix::fs::MetadataExt;

    fn scratch(name: &str) -> String {
        let directory = std::env::temp_dir().join(format!("osmates-agent-{}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        directory.join(name).to_string_lossy().into_owned()
    }

    fn write_chunk(
        path: &str,
        offset: u64,
        data: &[u8],
        truncate: bool,
        mode: Option<u32>,
    ) -> Result<(), RpcError> {
        write(
            WriteParams {
                path: path.into(),
                offset,
                truncate,
                mode,
                owner: None,
            },
            data,
        )
    }

    fn read_chunk(path: &str, offset: u64, length: usize) -> (Vec<u8>, bool) {
        let (chunk, data) = read(ReadParams {
            path: path.into(),
            offset,
            length,
        })
        .unwrap();
        (data, chunk.eof)
    }

    #[test]
    fn writes_and_reads_a_file_in_chunks() {
        let path = scratch("chunks");
        write_chunk(&path, 0, b"hello ", true, Some(0o600)).unwrap();
        write_chunk(&path, 6, b"world", false, None).unwrap();
        assert_eq!(std::fs::metadata(&path).unwrap().mode() & 0o7777, 0o600);

        assert_eq!(read_chunk(&path, 0, 6), (b"hello ".to_vec(), false));
        assert_eq!(read_chunk(&path, 6, 6), (b"world".to_vec(), true));
        assert_eq!(read_chunk(&path, 20, 6), (Vec::new(), true));
    }

    #[test]
    fn truncating_replaces_the_contents_and_sets_the_mode() {
        let path = scratch("replaced");
        write_chunk(&path, 0, b"a long first version", true, Some(0o600)).unwrap();
        write_chunk(&path, 0, b"short", true, Some(0o755)).unwrap();
        assert_eq!(std::fs::read(&path).unwrap(), b"short");
        assert_eq!(std::fs::metadata(&path).unwrap().mode() & 0o7777, 0o755);
    }

    #[test]
    fn refuses_paths_this_system_takes_as_relative() {
        for path in ["relative/file", "C:\\Users\\Public\\file"] {
            let error = write_chunk(path, 0, b"x", true, None).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
            let error = read(ReadParams {
                path: path.into(),
                offset: 0,
                length: 1,
            })
            .unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
        }
    }

    #[test]
    fn a_later_chunk_needs_the_file() {
        let error = write_chunk(&scratch("missing"), 4, b"x", false, None).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert_eq!(error.data.unwrap()["errno"], libc::ENOENT);
    }

    #[test]
    fn describes_files_directories_and_dangling_links() {
        let path = scratch("described");
        write_chunk(&path, 0, b"twelve bytes", true, None).unwrap();
        let link = scratch("dangling");
        let _ = std::fs::remove_file(&link);
        std::os::unix::fs::symlink(scratch("nowhere"), &link).unwrap();
        let stat = |path: &str| stat(PathParams { path: path.into() });

        assert_eq!(
            stat(&path).unwrap(),
            Stat {
                kind: Kind::File,
                size: 12
            }
        );
        assert_eq!(stat("/").unwrap().kind, Kind::Directory);
        assert_eq!(stat("/dev/null").unwrap().kind, Kind::Other);
        assert_eq!(stat(&link).unwrap().kind, Kind::Symlink);
        let error = stat(&scratch("nowhere")).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert_eq!(error.data.unwrap()["errno"], libc::ENOENT);
    }

    #[test]
    fn digests_a_regular_file() {
        let path = scratch("digested");
        write_chunk(&path, 0, b"abc", true, None).unwrap();
        let digest = |path: &str| digest(PathParams { path: path.into() });
        assert_eq!(
            digest(&path).unwrap(),
            Digest {
                size: 3,
                sha256: "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad".into()
            }
        );
        assert_eq!(digest("/").unwrap_err().code, RpcError::INVALID_PARAMS);
        assert_eq!(
            digest(&scratch("absent")).unwrap_err().code,
            RpcError::SYSTEM_ERROR
        );
    }

    #[test]
    fn refuses_oversized_chunks_and_bad_modes() {
        let path = scratch("limits");
        let error = read(ReadParams {
            path: path.clone(),
            offset: 0,
            length: MAX_CHUNK + 1,
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        let error = write_chunk(&path, 0, &vec![0; MAX_CHUNK + 1], true, None).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        let error = write_chunk(&path, 0, b"x", true, Some(0o10000)).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
    }
}

#[cfg(test)]
mod reading {
    use super::*;
    use std::io::{Seek, SeekFrom};

    fn page_in() -> std::io::Error {
        std::io::Error::other("page-in")
    }

    #[test]
    fn reads_again_after_a_failed_page_in() {
        let mut calls = 0;
        let result = again(
            || {
                calls += 1;
                if calls < 3 { Err(page_in()) } else { Ok(7) }
            },
            |_| true,
        );
        assert_eq!(result.unwrap(), 7);
        assert_eq!(calls, 3);
    }

    #[test]
    fn stops_after_three_reads() {
        let mut calls = 0;
        let result = again(
            || {
                calls += 1;
                Err(page_in())
            },
            |_| true,
        );
        assert_eq!(result.unwrap_err().to_string(), "page-in");
        assert_eq!(calls, 3);
    }

    #[test]
    fn does_not_read_again_after_another_error() {
        let mut calls = 0;
        let result = again(
            || {
                calls += 1;
                Err(page_in())
            },
            |_| false,
        );
        assert!(result.is_err());
        assert_eq!(calls, 1);
    }

    #[test]
    fn reads_on_from_its_own_offset() {
        let path =
            std::env::temp_dir().join(format!("osmates-agent-reading-{}", std::process::id()));
        let contents: Vec<u8> = (0..(1 << 20) + 3)
            .map(|index| (index % 251) as u8)
            .collect();
        std::fs::write(&path, &contents).unwrap();
        let mut file = File::open(&path).unwrap();
        file.seek(SeekFrom::End(0)).unwrap();
        let mut reading = Reading::new(file);
        let mut read = Vec::new();
        reading
            .by_ref()
            .take(1 << 20)
            .read_to_end(&mut read)
            .unwrap();
        std::io::copy(&mut reading, &mut read).unwrap();
        std::fs::remove_file(&path).unwrap();
        assert_eq!(read, contents);
    }
}
