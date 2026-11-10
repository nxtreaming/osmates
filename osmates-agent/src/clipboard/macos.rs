// The user's pasteboard, which only the session helper reaches (ADR-0045, ADR-0081). The helper's pasteboard thread
// keeps one Service; AppKit and ImageIO load there, never in the LaunchDaemon.

pub mod appkit;

use std::fs;
use std::hash::{BuildHasher, Hasher, RandomState};
use std::io;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};

use super::{MAX_FILE_BYTES, MAX_FILES, MAX_TEXT, Origin, Part, Range, ReadParams, SetParams};
use crate::identity::hex;
use crate::protocol::RpcError;

// What a pasteboard of the session gives and takes, which the tests fake.
pub trait Pasteboard {
    fn change_count(&mut self) -> Result<i64, RpcError>;
    fn contents(&mut self) -> Result<Contents, RpcError>;
    // Returns the change count the write left.
    fn put(&mut self, put: &Put<'_>) -> Result<i64, RpcError>;
}

#[derive(Debug, Clone, PartialEq)]
pub enum Text {
    Bytes(Vec<u8>),
    TooLarge(u64),
}

#[derive(Debug, Clone, PartialEq)]
pub enum Picture {
    // 32-bit BGRA, top-down and premultiplied.
    Pixels {
        width: u32,
        height: u32,
        bgra: Vec<u8>,
    },
    TooLarge {
        width: u32,
        height: u32,
    },
}

#[derive(Debug, Clone, PartialEq)]
pub struct Contents {
    pub origin: Origin,
    pub concealed: bool,
    pub text: Option<Text>,
    pub image: Option<Picture>,
    pub files: Option<Vec<PathBuf>>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Image<'a> {
    pub width: u32,
    pub height: u32,
    pub bgra: &'a [u8],
}

// What a set puts, from the host or the Mac.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Put<'a> {
    pub origin: Origin,
    pub concealed: bool,
    pub text: Option<&'a [u8]>,
    pub png: Option<&'a [u8]>,
    pub image: Option<Image<'a>>,
    pub files: Option<&'a [String]>,
}

impl Put<'_> {
    pub fn is_empty(&self) -> bool {
        self.text.is_none() && self.image.is_none() && self.files.is_none_or(<[_]>::is_empty)
    }
}

pub struct Service {
    pasteboard: Box<dyn Pasteboard>,
    // The change count this helper last saw or left; another means another program's change.
    recorded: Option<i64>,
    generation: u64,
    snapshot: Option<Snapshot>,
    folder: PathBuf,
}

// The parts of one generation, read at once and kept for the chunks the host reads.
#[derive(Clone)]
struct Snapshot {
    origin: Origin,
    concealed: bool,
    text: Option<Measured>,
    image: Option<Pixels>,
    files: Option<Files>,
}

#[derive(Clone)]
struct Measured {
    size: u64,
    content: Option<(Vec<u8>, String)>,
}

#[derive(Clone)]
struct Pixels {
    width: u32,
    height: u32,
    content: Option<(Vec<u8>, String)>,
}

// The walk's count and bytes, its digest when it stayed inside the limits, and the paths one a line.
#[derive(Clone)]
struct Files {
    count: u64,
    bytes: u64,
    digest: Option<String>,
    list: (Vec<u8>, String),
}

impl Service {
    pub fn new(mut pasteboard: Box<dyn Pasteboard>, folder: PathBuf) -> Service {
        let recorded = pasteboard.change_count().ok();
        Service {
            pasteboard,
            recorded,
            generation: first_generation(),
            snapshot: None,
            folder,
        }
    }

    // Whether another program changed the pasteboard since the helper last looked.
    pub fn notice(&mut self) -> bool {
        let Ok(count) = self.pasteboard.change_count() else {
            return false;
        };
        if Some(count) == self.recorded {
            return false;
        }
        self.recorded = Some(count);
        self.generation += 1;
        self.snapshot = None;
        true
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }

    pub fn describe(&mut self) -> Result<Value, RpcError> {
        self.ensure()?;
        let snapshot = self.snapshot.as_ref().expect("ensure reads a snapshot");
        let mut state = json!({
            "origin": snapshot.origin,
            "concealed": snapshot.concealed,
        });
        if let Some(text) = &snapshot.text {
            state["text"] = json!({
                "bytes": text.size,
                "sha256": text.content.as_ref().map(|(_, sha256)| sha256),
            });
        }
        if let Some(image) = &snapshot.image {
            state["image"] = json!({
                "width": image.width,
                "height": image.height,
                "sha256": image.content.as_ref().map(|(_, sha256)| sha256),
            });
        }
        if let Some(files) = &snapshot.files {
            state["files"] = json!({
                "count": files.count,
                "bytes": files.bytes,
                "digest": files.digest,
            });
        }
        state["sequence"] = json!(self.generation);
        state["folder"] = json!(self.folder.to_string_lossy());
        Ok(state)
    }

    pub fn read(&mut self, params: &ReadParams) -> Result<(Value, Vec<u8>), RpcError> {
        self.ensure()?;
        let snapshot = self.snapshot.as_ref().expect("ensure reads a snapshot");
        if params.sequence != self.generation {
            return Err(RpcError::clipboard_changed(params.sequence));
        }
        let content = match params.part {
            Part::Text => snapshot
                .text
                .as_ref()
                .and_then(|text| text.content.as_ref()),
            Part::Image => snapshot
                .image
                .as_ref()
                .and_then(|image| image.content.as_ref()),
            Part::Files => snapshot
                .files
                .as_ref()
                .filter(|files| files.digest.is_some())
                .map(|files| &files.list),
        };
        let Some((bytes, sha256)) = content else {
            return Err(RpcError::invalid_params(format!(
                "the clipboard holds no {:?} part within the limits",
                params.part
            )));
        };
        let total = bytes.len() as u64;
        if params.offset > total {
            return Err(RpcError::invalid_params(format!(
                "the part has {total} bytes, not {}",
                params.offset
            )));
        }
        let start = params.offset as usize;
        let end = (start + params.length).min(bytes.len());
        Ok((
            json!({ "total": total, "sha256": sha256 }),
            bytes[start..end].to_vec(),
        ))
    }

    // Described from the bytes it put, so that the helper does not read back its own write.
    pub fn set(&mut self, params: &SetParams, data: &[u8]) -> Result<Value, RpcError> {
        let bytes = |range: Range| {
            data.get(range.offset as usize..(range.offset + range.length) as usize)
                .ok_or_else(|| RpcError::invalid_params("a range runs past the bytes"))
        };
        let text = params.text.map(bytes).transpose()?;
        if let Some(text) = text
            && std::str::from_utf8(text).is_err()
        {
            return Err(RpcError::invalid_params("the text is not UTF-8"));
        }
        let image = params
            .image
            .map(|image| {
                Ok::<_, RpcError>(Image {
                    width: image.width,
                    height: image.height,
                    bgra: bytes(image.range())?,
                })
            })
            .transpose()?;
        let put = Put {
            origin: if params.origin == Origin::Mac {
                Origin::Mac
            } else {
                Origin::Host
            },
            concealed: params.concealed,
            text,
            png: params.png.map(bytes).transpose()?,
            image,
            files: params.files.as_deref(),
        };
        let outcome = self.pasteboard.put(&put);
        self.generation += 1;
        self.snapshot = None;
        let count = outcome?;
        self.recorded = Some(count);
        let files = put
            .files
            .filter(|files| !files.is_empty())
            .map(|files| files.iter().map(PathBuf::from).collect::<Vec<_>>());
        self.snapshot = Some(convert(Contents {
            origin: put.origin,
            concealed: put.concealed,
            text: put.text.map(|text| Text::Bytes(text.to_vec())),
            image: put.image.map(|image| Picture::Pixels {
                width: image.width,
                height: image.height,
                bgra: image.bgra.to_vec(),
            }),
            files,
        }));
        if let Some(files) = &params.files {
            self.prune(files);
        }
        Ok(json!({ "sequence": self.generation }))
    }

    // Read again when the pasteboard changed while it was read.
    fn ensure(&mut self) -> Result<(), RpcError> {
        self.notice();
        if self.snapshot.is_none() {
            let mut contents = self.pasteboard.contents()?;
            for _ in 0..2 {
                if !self.notice() {
                    break;
                }
                contents = self.pasteboard.contents()?;
            }
            self.snapshot = Some(convert(contents));
        }
        Ok(())
    }

    // Removes the folders of the staging folder other than the one the set names.
    fn prune(&self, files: &[String]) {
        let mut kept = files.iter().map(|path| {
            Path::new(path)
                .strip_prefix(&self.folder)
                .ok()
                .and_then(|inside| inside.components().next())
                .map(|folder| folder.as_os_str().to_owned())
        });
        let Some(Some(first)) = kept.next() else {
            return;
        };
        if !kept.all(|folder| folder.as_ref() == Some(&first)) {
            return;
        }
        for entry in fs::read_dir(&self.folder).into_iter().flatten().flatten() {
            if entry.file_name() != first {
                let path = entry.path();
                let _ = fs::remove_dir_all(&path).or_else(|_| fs::remove_file(&path));
            }
        }
    }
}

// Below 2^53, so the host's JSON reads every sequence exactly, and at random, so that no two helpers give one
// sequence to different content.
fn first_generation() -> u64 {
    1 + (RandomState::new().build_hasher().finish() >> 12)
}

// With files on the pasteboard, the text and image that describe them are left out.
fn convert(contents: Contents) -> Snapshot {
    let files = contents
        .files
        .filter(|files| !files.is_empty())
        .map(|paths| walk(&paths));
    let (text, image) = if files.is_some() {
        (None, None)
    } else {
        (contents.text, contents.image)
    };
    Snapshot {
        origin: contents.origin,
        concealed: contents.concealed,
        text: text.map(|text| match text {
            Text::TooLarge(size) => Measured {
                size,
                content: None,
            },
            Text::Bytes(bytes) => {
                let size = bytes.len() as u64;
                Measured {
                    size,
                    content: (size <= MAX_TEXT).then(|| digested(bytes)),
                }
            }
        }),
        image: image.map(|image| match image {
            Picture::TooLarge { width, height } => Pixels {
                width,
                height,
                content: None,
            },
            Picture::Pixels {
                width,
                height,
                bgra,
            } => Pixels {
                width,
                height,
                content: Some(digested(bgra)),
            },
        }),
        files,
    }
}

fn digested(bytes: Vec<u8>) -> (Vec<u8>, String) {
    let sha256 = hex(&Sha256::digest(&bytes));
    (bytes, sha256)
}

// Links are not followed. A walk that stops at the limits, at an item it cannot list, or at a path the list cannot
// carry, one a line, gives no digest.
fn walk(paths: &[PathBuf]) -> Files {
    let mut pending: Vec<PathBuf> = paths.iter().rev().cloned().collect();
    let (mut count, mut bytes) = (0u64, 0u64);
    let mut hasher = Sha256::new();
    let mut whole = paths.iter().all(|path| {
        path.to_str()
            .is_some_and(|path| !path.contains(['\n', '\r']) && path.starts_with('/'))
    });
    while whole && let Some(path) = pending.pop() {
        count += 1;
        let Ok(metadata) = fs::symlink_metadata(&path) else {
            whole = false;
            break;
        };
        let link = metadata.file_type().is_symlink();
        let folder = metadata.is_dir();
        let size = metadata.len();
        let written = metadata
            .modified()
            .ok()
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map_or(0, |since| since.as_nanos());
        if !folder && !link {
            bytes += size;
        }
        hasher.update(format!("{}\t{size}\t{written}\n", path.display()).as_bytes());
        if count > MAX_FILES as u64 || bytes > MAX_FILE_BYTES {
            whole = false;
            break;
        }
        if folder && !link {
            let Ok(mut entries) = fs::read_dir(&path)
                .and_then(Iterator::collect::<io::Result<Vec<_>>>)
                .map(|entries| {
                    entries
                        .into_iter()
                        .map(|entry| entry.path())
                        .collect::<Vec<_>>()
                })
            else {
                whole = false;
                break;
            };
            entries.sort();
            pending.extend(entries.into_iter().rev());
        }
    }
    let list: Vec<String> = paths
        .iter()
        .map(|path| path.to_string_lossy().into_owned())
        .collect();
    Files {
        count,
        bytes,
        digest: whole.then(|| hex(&hasher.finalize())),
        list: digested(list.join("\n").into_bytes()),
    }
}

// A dragged item as the clipboard's files are measured: whether it is a folder, then it and what it holds, and the
// bytes of its files, past which the walk stops.
pub fn measure(path: &Path) -> (bool, u64, u64) {
    let folder = fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_dir());
    let files = walk(&[path.to_path_buf()]);
    (folder, files.count, files.bytes)
}

// The user's temporary folder, as the session's programs have it in TMPDIR.
pub fn user_temporary_folder() -> Option<String> {
    let mut buffer = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: the buffer holds its length.
    let length = unsafe {
        libc::confstr(
            libc::_CS_DARWIN_USER_TEMP_DIR,
            buffer.as_mut_ptr().cast(),
            buffer.len(),
        )
    };
    if length == 0 || length > buffer.len() {
        return None;
    }
    buffer.truncate(length - 1);
    String::from_utf8(buffer).ok()
}

// The `OSMates Clipboard` folder in it, where the files the host copies in are unpacked.
pub fn staging_folder() -> io::Result<PathBuf> {
    let temporary = user_temporary_folder()
        .ok_or_else(|| io::Error::other("macOS gave no temporary folder for the user"))?;
    let folder = Path::new(&temporary).join("OSMates Clipboard");
    fs::create_dir_all(&folder)?;
    Ok(folder)
}

#[cfg(test)]
pub(crate) mod tests;
