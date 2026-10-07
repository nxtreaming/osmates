use std::fs::{File, OpenOptions, Permissions};
use std::os::unix::fs::{FileExt, OpenOptionsExt, PermissionsExt};
use std::os::unix::io::AsRawFd;

use base64::Engine;
use base64::engine::general_purpose::STANDARD as BASE64;
use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;
use crate::users::Account;

// Base64 encoded, a chunk still fits in one message.
pub const MAX_CHUNK: usize = 512 * 1024;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ReadParams {
    pub path: String,
    pub offset: u64,
    pub length: usize,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Chunk {
    pub data: String,
    pub eof: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct WriteParams {
    pub path: String,
    pub offset: u64,
    pub data: String,
    #[serde(default)]
    pub truncate: bool,
    pub mode: Option<u32>,
    pub owner: Option<String>,
}

pub fn read(params: ReadParams) -> Result<Chunk, RpcError> {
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
        match file.read_at(&mut data[filled..], params.offset + filled as u64) {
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
    Ok(Chunk {
        data: BASE64.encode(&data),
        eof: filled < params.length,
    })
}

pub fn write(params: WriteParams) -> Result<(), RpcError> {
    let data = BASE64
        .decode(&params.data)
        .map_err(|error| RpcError::invalid_params(format!("data: {error}")))?;
    if data.len() > MAX_CHUNK {
        return Err(RpcError::invalid_params(format!(
            "data must be at most {MAX_CHUNK} bytes"
        )));
    }
    let failure = |action: &str, error: std::io::Error| {
        RpcError::system(&format!("cannot {action} {}", params.path), &error)
    };
    let file = if params.truncate {
        let owner = match &params.owner {
            Some(name) => Some(
                Account::named(name)
                    .map_err(|error| RpcError::system("cannot read the account database", &error))?
                    .ok_or_else(|| {
                        RpcError::invalid_params(format!("there is no user \"{name}\""))
                    })?,
            ),
            None => None,
        };
        let mode = params.mode.unwrap_or(0o644);
        if mode > 0o7777 {
            return Err(RpcError::invalid_params("mode must be at most 0o7777"));
        }
        let file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(mode)
            .open(&params.path)
            .map_err(|error| failure("create", error))?;
        // The create mode is reduced by the umask, and an existing file keeps its own mode.
        file.set_permissions(Permissions::from_mode(mode))
            .map_err(|error| failure("set the permissions of", error))?;
        if let Some(owner) = owner {
            // SAFETY: the descriptor belongs to `file`, which is open.
            if unsafe { libc::fchown(file.as_raw_fd(), owner.uid, owner.gid) } != 0 {
                return Err(failure(
                    "change the owner of",
                    std::io::Error::last_os_error(),
                ));
            }
        }
        file
    } else {
        OpenOptions::new()
            .write(true)
            .open(&params.path)
            .map_err(|error| failure("open", error))?
    };
    file.write_all_at(&data, params.offset)
        .map_err(|error| failure("write", error))
}

#[cfg(test)]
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
        write(WriteParams {
            path: path.into(),
            offset,
            data: BASE64.encode(data),
            truncate,
            mode,
            owner: None,
        })
    }

    fn read_chunk(path: &str, offset: u64, length: usize) -> (Vec<u8>, bool) {
        let chunk = read(ReadParams {
            path: path.into(),
            offset,
            length,
        })
        .unwrap();
        (BASE64.decode(chunk.data).unwrap(), chunk.eof)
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
    fn a_later_chunk_needs_the_file() {
        let error = write_chunk(&scratch("missing"), 4, b"x", false, None).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert_eq!(error.data.unwrap()["errno"], libc::ENOENT);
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
