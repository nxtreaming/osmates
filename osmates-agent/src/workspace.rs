// `osmates-agent workspace changes <root>`, the guest's end of a workspace's diff (ADR-0082 point 8). Standard input
// holds a line of the host's settings, then the manifest of what went in, one JSON object a line. Standard output
// gets a record per change, a 4-byte big-endian length and that much JSON, with a changed file's bytes after it,
// records of what is left out, progress records while it hashes, and an end record. Every path of the manifest is
// checked whatever the rules say; new paths are those no gitignore(5) rule ignores. Nothing follows a link.

use std::collections::{BTreeSet, HashMap};
use std::fs::{self, File, Metadata};
use std::io::{self, BufRead, BufWriter, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::gitignore::{Matcher, Rules};

// The host's bounds: past them a change is left out rather than sent.
const MAX_FILE: u64 = 100 << 20;
const MAX_TOTAL: u64 = 2 << 30;
const MAX_CHANGES: u64 = 50_000;
const MAX_HEADER: usize = 64 << 10;
// The host ends a list that sends nothing for a minute.
const PROGRESS_EVERY: Duration = Duration::from_secs(5);
// The manifest's and the settings' lines.
const MAX_LINE: usize = 1 << 20;
// git's PATTERN_MAX_FILE_SIZE: a larger `.gitignore` adds no rules.
const MAX_RULES: u64 = 100 << 20;

pub fn run(arguments: &[&str]) -> io::Result<()> {
    match arguments {
        ["changes", root] => {
            let input = read_input(&mut io::stdin().lock())?;
            let mut output = BufWriter::with_capacity(1 << 20, io::stdout().lock());
            changes(Path::new(root), &input, &mut output, MAX_RULES)?;
            output.flush()
        }
        _ => Err(invalid("usage: osmates-agent workspace changes <root>")),
    }
}

fn invalid(message: impl Into<String>) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidInput, message.into())
}

#[derive(Debug, Deserialize)]
struct Settings {
    // The excludes file the Mac's git reads for the tree.
    #[serde(default)]
    excludes: String,
    // A git work tree's copy follows its ignore rules; a plain folder's has none.
    #[serde(default)]
    ignores: bool,
}

#[derive(Debug, Clone, Deserialize, PartialEq)]
#[serde(rename_all = "lowercase")]
enum Kind {
    File,
    Link,
}

#[derive(Debug, Clone, Deserialize)]
struct Entry {
    path: String,
    kind: Kind,
    #[serde(default)]
    executable: bool,
    size: u64,
    sha256: String,
    #[serde(default)]
    target: Option<String>,
}

#[derive(Debug)]
struct Input {
    settings: Settings,
    manifest: Vec<Entry>,
}

fn read_input(input: &mut impl BufRead) -> io::Result<Input> {
    let mut lines = Vec::new();
    loop {
        let mut line = Vec::new();
        let read = input
            .by_ref()
            .take(MAX_LINE as u64 + 1)
            .read_until(b'\n', &mut line)?;
        if read == 0 {
            break;
        }
        if line.len() > MAX_LINE {
            return Err(invalid("a line of the manifest is too long"));
        }
        lines.push(line);
    }
    let mut lines = lines
        .into_iter()
        .filter(|line| line.iter().any(|byte| !byte.is_ascii_whitespace()));
    let settings = lines
        .next()
        .ok_or_else(|| invalid("the input names no settings"))
        .and_then(|line| {
            serde_json::from_slice(&line).map_err(|error| invalid(error.to_string()))
        })?;
    let manifest = lines
        .map(|line| serde_json::from_slice(&line).map_err(|error| invalid(error.to_string())))
        .collect::<io::Result<Vec<Entry>>>()?;
    Ok(Input { settings, manifest })
}

#[derive(Debug, Serialize)]
struct Change<'a> {
    path: &'a str,
    change: &'static str,
    kind: &'static str,
    executable: bool,
    size: u64,
    #[serde(skip_serializing_if = "str::is_empty")]
    sha256: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    target: Option<&'a str>,
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
struct LeftOut<'a> {
    left_out: &'a str,
    reason: &'a str,
}

#[derive(Debug, Serialize)]
struct End {
    end: bool,
    scanned: u64,
}

#[derive(Debug, Serialize)]
struct Progress {
    scanned: u64,
}

struct Writer<'a, W: Write> {
    output: &'a mut W,
    flushed: Instant,
    changes: u64,
    bytes: u64,
}

impl<'a, W: Write> Writer<'a, W> {
    fn new(output: &'a mut W) -> Self {
        Writer {
            output,
            flushed: Instant::now(),
            changes: 0,
            bytes: 0,
        }
    }

    fn record(&mut self, header: &impl Serialize) -> io::Result<()> {
        let json = serde_json::to_vec(header).map_err(io::Error::other)?;
        if json.len() > MAX_HEADER {
            return Err(invalid("a record is too long for the host"));
        }
        self.output.write_all(&(json.len() as u32).to_be_bytes())?;
        self.output.write_all(&json)
    }

    fn left_out(&mut self, path: &str, reason: &str) -> io::Result<()> {
        self.record(&LeftOut {
            left_out: path,
            reason,
        })
    }

    // A change within the host's bounds, or why it is left out.
    fn change(&mut self, change: &Change, body: Option<&[u8]>) -> io::Result<()> {
        let size = body.map_or(0, |body| body.len() as u64);
        if self.changes >= MAX_CHANGES {
            return self.left_out(
                change.path,
                &format!("past the {MAX_CHANGES} changes a diff takes"),
            );
        }
        if self.bytes + size > MAX_TOTAL {
            return self.left_out(
                change.path,
                &format!("past the {MAX_TOTAL} bytes a diff takes"),
            );
        }
        self.changes += 1;
        self.bytes += size;
        self.record(change)?;
        if let Some(body) = body {
            self.output.write_all(body)?;
        }
        Ok(())
    }

    // Between items: what waits in the buffer goes out, with a progress record when nothing did for a while.
    fn progress(&mut self, scanned: u64) -> io::Result<()> {
        if self.flushed.elapsed() < PROGRESS_EVERY {
            return Ok(());
        }
        self.record(&Progress { scanned })?;
        self.output.flush()?;
        self.flushed = Instant::now();
        Ok(())
    }
}

// What the guest has at a path now.
enum Item {
    Missing,
    File {
        metadata: Metadata,
    },
    // Windows takes a link as a reparse point, which is left out.
    #[cfg_attr(windows, expect(dead_code))]
    Link {
        target: Vec<u8>,
    },
    Folder,
    // A pipe, a socket, a device, or a Windows reparse point.
    Other,
}

fn changes(
    root: &Path,
    input: &Input,
    output: &mut impl Write,
    rules_limit: u64,
) -> io::Result<()> {
    if !fs::symlink_metadata(root).is_ok_and(|metadata| metadata.is_dir()) {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            format!("the workspace at {} is gone", root.display()),
        ));
    }
    let mut writer = Writer::new(output);
    let mut scanned = 0u64;
    let listed: HashMap<&str, &Entry> = input
        .manifest
        .iter()
        .map(|entry| (entry.path.as_str(), entry))
        .collect();
    // Folders that hold a path of the manifest, which are walked even when they hold a repository's .git.
    let mut holders: BTreeSet<&str> = BTreeSet::new();
    for entry in &input.manifest {
        let mut path = entry.path.as_str();
        while let Some((folder, _)) = path.rsplit_once('/') {
            holders.insert(folder);
            path = folder;
        }
    }

    for entry in &input.manifest {
        scanned += 1;
        check(root, entry, &mut writer)?;
        writer.progress(scanned)?;
    }

    let mut matcher = Matcher::new(cfg!(any(windows, target_os = "macos")));
    if input.settings.ignores {
        matcher.push(Rules::parse("", input.settings.excludes.as_bytes()));
        // Only through plain folders: the walk follows no link, though git follows one to info/exclude.
        if matches!(item(root, ".git/info/exclude"), Item::File { .. })
            && let Ok(Some(text)) =
                read_rules(&root.join(".git").join("info").join("exclude"), rules_limit)
        {
            matcher.push(Rules::parse("", &text));
        }
    }
    let mut walk = Walk {
        root,
        listed: &listed,
        holders: &holders,
        ignores: input.settings.ignores,
        matcher,
        rules_limit,
        scanned: &mut scanned,
    };
    walk.folder("", false, &mut writer)?;
    writer.record(&End { end: true, scanned })
}

// One path of the manifest against what the guest has there now, which a program in the guest may still change.
fn check(root: &Path, entry: &Entry, writer: &mut Writer<impl Write>) -> io::Result<()> {
    let item = item(root, &entry.path);
    match (&entry.kind, item) {
        (_, Item::Missing) => deleted(entry, writer),
        (Kind::File, Item::File { metadata }) => {
            let executable = executable(&metadata, entry);
            let Some((size, digest)) = hash(&root.join(native(&entry.path)))? else {
                return match self::item(root, &entry.path) {
                    Item::Missing => deleted(entry, writer),
                    _ => writer.left_out(&entry.path, CHANGED_WHILE_READ),
                };
            };
            if size == entry.size && digest == entry.sha256 && executable == entry.executable {
                return Ok(());
            }
            changed(root, &entry.path, "modified", executable, writer)
        }
        (Kind::Link, Item::Link { target }) => {
            if Some(target.as_slice()) == entry.target.as_deref().map(str::as_bytes) {
                return Ok(());
            }
            link(&entry.path, "modified", &target, writer)
        }
        // Windows unpacked the link as a file holding its target, as Git for Windows does.
        (Kind::Link, Item::File { metadata }) if cfg!(windows) => {
            if metadata.len() as usize == entry.target.as_deref().map_or(0, str::len)
                && fs::read(root.join(native(&entry.path))).ok().as_deref()
                    == Some(entry.target.as_deref().map_or(&[][..], str::as_bytes))
            {
                return Ok(());
            }
            changed(root, &entry.path, "modified", false, writer)
        }
        (Kind::File, Item::Link { target }) => link(&entry.path, "modified", &target, writer),
        (Kind::Link, Item::File { metadata }) => changed(
            root,
            &entry.path,
            "modified",
            executable(&metadata, entry),
            writer,
        ),
        (_, Item::Folder) => {
            // The file became a folder: it is gone, and the folder's files are new, which the walk finds.
            deleted(entry, writer)
        }
        (_, Item::Other) => {
            deleted(entry, writer)?;
            writer.left_out(
                &entry.path,
                "a special file, such as a pipe, a socket or a reparse point",
            )
        }
    }
}

fn deleted(entry: &Entry, writer: &mut Writer<impl Write>) -> io::Result<()> {
    writer.change(
        &Change {
            path: &entry.path,
            change: "deleted",
            kind: match entry.kind {
                Kind::File => "file",
                Kind::Link => "link",
            },
            executable: entry.executable,
            size: 0,
            sha256: "",
            target: None,
        },
        None,
    )
}

fn link(
    path: &str,
    change: &'static str,
    target: &[u8],
    writer: &mut Writer<impl Write>,
) -> io::Result<()> {
    let Ok(target) = std::str::from_utf8(target) else {
        return writer.left_out(path, "a link whose target is not UTF-8");
    };
    writer.change(
        &Change {
            path,
            change,
            kind: "link",
            executable: false,
            size: target.len() as u64,
            sha256: "",
            target: Some(target),
        },
        None,
    )
}

const CHANGED_WHILE_READ: &str = "it changed while it was read";

// A file's record and the bytes it was hashed from, read once, so that a write meanwhile cannot make them differ.
fn changed(
    root: &Path,
    path: &str,
    change: &'static str,
    executable: bool,
    writer: &mut Writer<impl Write>,
) -> io::Result<()> {
    let full = root.join(native(path));
    let Some(file) = open_plain(&full)? else {
        return writer.left_out(path, CHANGED_WHILE_READ);
    };
    let size = file.metadata()?.len();
    if size > MAX_FILE {
        return writer.left_out(
            path,
            &format!("{size} bytes, over the {MAX_FILE} a file in a diff may have"),
        );
    }
    let mut bytes = Vec::with_capacity(size as usize);
    file.take(MAX_FILE + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > MAX_FILE {
        return writer.left_out(path, CHANGED_WHILE_READ);
    }
    let digest = crate::identity::hex(&Sha256::digest(&bytes));
    writer.change(
        &Change {
            path,
            change,
            kind: "file",
            executable,
            size: bytes.len() as u64,
            sha256: &digest,
            target: None,
        },
        Some(&bytes),
    )
}

struct HashWriter<'a>(&'a mut Sha256);

impl Write for HashWriter<'_> {
    fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
        self.0.update(bytes);
        Ok(bytes.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

// None when the file went or is no longer a plain file.
fn hash(path: &Path) -> io::Result<Option<(u64, String)>> {
    let Some(mut file) = open_plain(path)? else {
        return Ok(None);
    };
    let mut hasher = Sha256::new();
    let size = io::copy(&mut file, &mut HashWriter(&mut hasher))?;
    Ok(Some((size, crate::identity::hex(&hasher.finalize()))))
}

// Never through a link at the last name; the folders on the way were checked by the walk or by `item`. None when
// nothing is there now, or something other than a plain file.
fn open_plain(path: &Path) -> io::Result<Option<File>> {
    let mut options = fs::OpenOptions::new();
    options.read(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        options.custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
    }
    #[cfg(windows)]
    {
        use std::os::windows::fs::OpenOptionsExt;
        // FILE_FLAG_OPEN_REPARSE_POINT
        options.custom_flags(0x0020_0000);
    }
    let file = match options.open(path) {
        Ok(file) => file,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        // A link at the last name, which O_NOFOLLOW refuses.
        #[cfg(unix)]
        Err(error) if error.raw_os_error() == Some(libc::ELOOP) => return Ok(None),
        Err(error) => return Err(error),
    };
    Ok(file.metadata()?.is_file().then_some(file))
}

// A rules file as git reads a `.gitignore`: never through a link at the last name, only a plain file, and None past
// `limit` bytes; open_plain's O_NONBLOCK keeps a FIFO from blocking the walk.
fn read_rules(path: &Path, limit: u64) -> io::Result<Option<Vec<u8>>> {
    let Some(file) = open_plain(path)? else {
        return Ok(None);
    };
    let mut text = Vec::new();
    file.take(limit + 1).read_to_end(&mut text)?;
    Ok((text.len() as u64 <= limit).then_some(text))
}

// A path of the manifest in the system's form below the root.
fn native(path: &str) -> PathBuf {
    path.split('/').collect()
}

// What is at a path of the manifest, with every folder on the way a plain folder; a link or a file in a folder's
// place makes the path missing.
fn item(root: &Path, path: &str) -> Item {
    let names: Vec<&str> = path.split('/').collect();
    let mut current = root.to_path_buf();
    for name in &names[..names.len() - 1] {
        current.push(name);
        match fs::symlink_metadata(&current) {
            Ok(metadata) if metadata.is_dir() && !is_reparse_point(&metadata) => {}
            _ => return Item::Missing,
        }
    }
    current.push(names[names.len() - 1]);
    let Ok(metadata) = fs::symlink_metadata(&current) else {
        return Item::Missing;
    };
    kind(&current, metadata)
}

fn kind(path: &Path, metadata: Metadata) -> Item {
    let kind = metadata.file_type();
    if kind.is_symlink() {
        #[cfg(unix)]
        {
            use std::os::unix::ffi::OsStrExt;
            return match fs::read_link(path) {
                Ok(target) => Item::Link {
                    target: target.as_os_str().as_bytes().to_vec(),
                },
                Err(_) => Item::Other,
            };
        }
        #[cfg(windows)]
        {
            let _ = path;
            return Item::Other;
        }
    }
    if is_reparse_point(&metadata) {
        return Item::Other;
    }
    if kind.is_dir() {
        return Item::Folder;
    }
    if kind.is_file() {
        return Item::File { metadata };
    }
    Item::Other
}

#[cfg(windows)]
fn is_reparse_point(metadata: &Metadata) -> bool {
    use std::os::windows::fs::MetadataExt;
    // FILE_ATTRIBUTE_REPARSE_POINT
    metadata.file_attributes() & 0x400 != 0
}

#[cfg(unix)]
fn is_reparse_point(_metadata: &Metadata) -> bool {
    false
}

// The user's execute bit, as git reads it; Windows has none, so a file keeps what the manifest says.
fn executable(metadata: &Metadata, entry: &Entry) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = entry;
        metadata.permissions().mode() & 0o100 != 0
    }
    #[cfg(windows)]
    {
        let _ = metadata;
        entry.kind == Kind::File && entry.executable
    }
}

struct Walk<'a> {
    root: &'a Path,
    listed: &'a HashMap<&'a str, &'a Entry>,
    holders: &'a BTreeSet<&'a str>,
    ignores: bool,
    matcher: Matcher,
    rules_limit: u64,
    scanned: &'a mut u64,
}

impl Walk<'_> {
    // The new paths of a folder and of the folders below it that no rule ignores. Below an ignored folder that holds
    // paths of the manifest nothing is new, as git cannot include a file again under an excluded folder.
    fn folder(
        &mut self,
        prefix: &str,
        excluded: bool,
        writer: &mut Writer<impl Write>,
    ) -> io::Result<()> {
        let folder = if prefix.is_empty() {
            self.root.to_path_buf()
        } else {
            self.root.join(native(prefix))
        };
        let mut names = Vec::new();
        match fs::read_dir(&folder) {
            Ok(entries) => {
                for entry in entries {
                    names.push(entry?.file_name());
                }
            }
            // A folder a program in the guest removed meanwhile; the root's absence was checked first.
            Err(error) if error.kind() == io::ErrorKind::NotFound && !prefix.is_empty() => {
                return Ok(());
            }
            Err(error) => return Err(error),
        }
        names.sort();
        let mut pushed = false;
        if self.ignores
            && let Ok(Some(text)) = read_rules(&folder.join(".gitignore"), self.rules_limit)
        {
            let rules = Rules::parse(prefix, &text);
            if !rules.is_empty() {
                self.matcher.push(rules);
                pushed = true;
            }
        }
        for name in names {
            *self.scanned += 1;
            writer.progress(*self.scanned)?;
            let Some(text) = name.to_str() else {
                writer.left_out(&escaped(prefix, &name), "a name that is not UTF-8")?;
                continue;
            };
            let path = if prefix.is_empty() {
                text.to_string()
            } else {
                format!("{prefix}/{text}")
            };
            if text.eq_ignore_ascii_case(".git") {
                continue;
            }
            let full = folder.join(&name);
            let Ok(metadata) = fs::symlink_metadata(&full) else {
                continue;
            };
            let item = kind(&full, metadata);
            let is_folder = matches!(item, Item::Folder);
            let listed = self.listed.contains_key(path.as_str());
            if is_folder {
                let holds = self.holders.contains(path.as_str());
                let ignored = excluded || (self.ignores && self.matcher.is_ignored(&path, true));
                if !holds {
                    if ignored {
                        continue;
                    }
                    if !listed && fs::symlink_metadata(full.join(".git")).is_ok() {
                        writer.left_out(&path, "a repository of its own")?;
                        continue;
                    }
                }
                self.folder(&path, ignored, writer)?;
                continue;
            }
            if listed || excluded {
                continue;
            }
            if self.ignores && self.matcher.is_ignored(&path, false) {
                continue;
            }
            match item {
                Item::File { metadata } => {
                    #[cfg(unix)]
                    let executable = {
                        use std::os::unix::fs::PermissionsExt;
                        metadata.permissions().mode() & 0o100 != 0
                    };
                    #[cfg(windows)]
                    let executable = {
                        let _ = metadata;
                        false
                    };
                    changed(self.root, &path, "added", executable, writer)?;
                }
                Item::Link { target } => link(&path, "added", &target, writer)?,
                Item::Other => writer.left_out(
                    &path,
                    "a special file, such as a pipe, a socket or a reparse point",
                )?,
                Item::Missing | Item::Folder => {}
            }
        }
        if pushed {
            self.matcher.pop();
        }
        Ok(())
    }
}

// A name that is not UTF-8, with each byte that is not printable ASCII as \xNN.
fn escaped(prefix: &str, name: &std::ffi::OsStr) -> String {
    #[cfg(unix)]
    let bytes: Vec<u8> = {
        use std::os::unix::ffi::OsStrExt;
        name.as_bytes().to_vec()
    };
    #[cfg(windows)]
    let bytes: Vec<u8> = {
        use std::os::windows::ffi::OsStrExt;
        name.encode_wide().flat_map(u16::to_be_bytes).collect()
    };
    let mut text = if prefix.is_empty() {
        String::new()
    } else {
        format!("{prefix}/")
    };
    for byte in bytes {
        if byte.is_ascii_graphic() && byte != b'\\' || byte == b' ' {
            text.push(char::from(byte));
        } else {
            text.push_str(&format!("\\x{byte:02x}"));
        }
    }
    text
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use serde_json::{Value, json};
    use std::os::unix::fs::PermissionsExt;

    fn folder(name: &str) -> PathBuf {
        let folder =
            std::env::temp_dir().join(format!("osmates-workspace-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&folder);
        fs::create_dir_all(&folder).unwrap();
        folder
    }

    fn sha256(bytes: &[u8]) -> String {
        crate::identity::hex(&Sha256::digest(bytes))
    }

    fn file(root: &Path, path: &str, bytes: &[u8]) -> Value {
        let full = root.join(path);
        fs::create_dir_all(full.parent().unwrap()).unwrap();
        fs::write(&full, bytes).unwrap();
        json!({ "path": path, "kind": "file", "executable": false, "size": bytes.len(), "sha256": sha256(bytes) })
    }

    // The records of the stream: each header, with a file's bytes after it as "body".
    fn stream(root: &Path, settings: Value, manifest: &[Value]) -> io::Result<Vec<Value>> {
        stream_within(root, settings, manifest, MAX_RULES)
    }

    fn stream_within(
        root: &Path,
        settings: Value,
        manifest: &[Value],
        rules_limit: u64,
    ) -> io::Result<Vec<Value>> {
        let mut text = serde_json::to_vec(&settings).unwrap();
        text.push(b'\n');
        for entry in manifest {
            text.extend(serde_json::to_vec(entry).unwrap());
            text.push(b'\n');
        }
        let input = read_input(&mut text.as_slice())?;
        let mut output = Vec::new();
        changes(root, &input, &mut output, rules_limit)?;
        let mut records = Vec::new();
        let mut rest = output.as_slice();
        while !rest.is_empty() {
            let length = u32::from_be_bytes(rest[..4].try_into().unwrap()) as usize;
            let mut header: Value = serde_json::from_slice(&rest[4..4 + length]).unwrap();
            rest = &rest[4 + length..];
            let has_body = header["kind"] == "file" && header["change"] != "deleted";
            if has_body {
                let size = header["size"].as_u64().unwrap() as usize;
                header["body"] = json!(String::from_utf8_lossy(&rest[..size]));
                rest = &rest[size..];
            }
            records.push(header);
        }
        Ok(records)
    }

    fn paths(records: &[Value], change: &str) -> Vec<String> {
        records
            .iter()
            .filter(|record| record["change"] == change)
            .map(|record| record["path"].as_str().unwrap().to_string())
            .collect()
    }

    #[test]
    fn streams_changes_with_their_digests() {
        let root = folder("stream");
        let kept = file(&root, "src/kept.c", b"same\n");
        let edited = file(&root, "src/edited.c", b"old\n");
        let gone = file(&root, "gone.txt", b"bye\n");
        fs::write(root.join("src/edited.c"), b"new\n").unwrap();
        fs::remove_file(root.join("gone.txt")).unwrap();
        fs::write(root.join("added.txt"), b"hello\n").unwrap();
        let records = stream(
            &root,
            json!({ "excludes": "", "ignores": true }),
            &[kept, edited, gone],
        )
        .unwrap();

        assert_eq!(paths(&records, "modified"), ["src/edited.c"]);
        assert_eq!(paths(&records, "deleted"), ["gone.txt"]);
        assert_eq!(paths(&records, "added"), ["added.txt"]);
        let edited = records
            .iter()
            .find(|record| record["path"] == "src/edited.c")
            .unwrap();
        assert_eq!(edited["sha256"], sha256(b"new\n"));
        assert_eq!(edited["body"], "new\n");
        assert_eq!(edited["size"], 4);
        let end = records.last().unwrap();
        assert_eq!(end["end"], true);
        assert!(end["scanned"].as_u64().unwrap() >= 5);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn checks_every_listed_path_even_if_ignored() {
        let root = folder("ignored");
        fs::write(root.join(".gitignore"), b"*.log\nbuild/\n").unwrap();
        let tracked = file(&root, "build/tracked.log", b"one\n");
        let ignore_rules = file(&root, ".gitignore", b"*.log\nbuild/\n");
        fs::write(root.join("build/tracked.log"), b"two\n").unwrap();
        fs::write(root.join("build/new.txt"), b"new\n").unwrap();
        fs::write(root.join("debug.log"), b"noise\n").unwrap();
        fs::create_dir_all(root.join("node_modules/x")).unwrap();
        fs::write(root.join("node_modules/x/index.js"), b"x\n").unwrap();
        let records = stream(
            &root,
            json!({ "excludes": "node_modules/\n", "ignores": true }),
            &[tracked, ignore_rules],
        )
        .unwrap();
        assert_eq!(paths(&records, "modified"), ["build/tracked.log"]);
        assert!(
            paths(&records, "added").is_empty(),
            "new files below an ignored folder stay out: {records:?}"
        );
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn cannot_reinclude_under_an_excluded_folder() {
        let root = folder("reinclude");
        let rules = file(&root, ".gitignore", b"out/\n!out/keep.txt\n");
        fs::create_dir_all(root.join("out")).unwrap();
        fs::write(root.join("out/keep.txt"), b"k\n").unwrap();
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[rules]).unwrap();
        assert!(paths(&records, "added").is_empty(), "{records:?}");

        // A plain folder's copy takes no rules.
        let records = stream(&root, json!({ "excludes": "", "ignores": false }), &[]).unwrap();
        assert_eq!(paths(&records, "added"), [".gitignore", "out/keep.txt"]);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn leaves_out_special_files_and_nested_repositories() {
        let root = folder("special");
        let module = file(&root, "module/lib.c", b"lib\n");
        fs::write(
            root.join("module/.git"),
            b"gitdir: ../.git/modules/module\n",
        )
        .unwrap();
        fs::create_dir_all(root.join(".git/objects")).unwrap();
        fs::write(root.join(".git/HEAD"), b"ref: refs/heads/main\n").unwrap();
        fs::create_dir_all(root.join("vendor/other/.git")).unwrap();
        fs::write(root.join("vendor/other/file.c"), b"x\n").unwrap();
        let fifo = std::ffi::CString::new(root.join("pipe").to_str().unwrap()).unwrap();
        // SAFETY: the path is NUL-terminated.
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o644) }, 0);
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[module]).unwrap();
        let left_out: Vec<(&str, &str)> = records
            .iter()
            .filter_map(|record| Some((record["leftOut"].as_str()?, record["reason"].as_str()?)))
            .collect();
        assert!(left_out.contains(&(
            "pipe",
            "a special file, such as a pipe, a socket or a reparse point"
        )));
        assert!(left_out.contains(&("vendor/other", "a repository of its own")));
        assert!(
            records
                .iter()
                .all(|record| !record["path"].as_str().unwrap_or("").contains(".git")),
            "{records:?}"
        );
        assert!(paths(&records, "added").is_empty(), "{records:?}");
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn leaves_out_names_that_are_not_utf8() {
        use std::os::unix::ffi::OsStrExt;
        let root = folder("names");
        let name = std::ffi::OsStr::from_bytes(b"caf\xe9.txt");
        if fs::write(root.join(name), b"latin-1\n").is_err() {
            // APFS refuses names that are not UTF-8; Linux's file systems take them.
            fs::remove_dir_all(&root).unwrap();
            return;
        }
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[]).unwrap();
        assert_eq!(records[0]["leftOut"], "caf\\xe9.txt");
        assert_eq!(records[0]["reason"], "a name that is not UTF-8");
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn fails_when_the_root_is_gone() {
        let root = folder("gone");
        fs::remove_dir_all(&root).unwrap();
        let error = stream(&root, json!({ "excludes": "", "ignores": true }), &[]).unwrap_err();
        assert!(error.to_string().contains("is gone"), "{error}");
    }

    #[test]
    fn links_and_modes() {
        let root = folder("links");
        let script = file(&root, "run.sh", b"#!/bin/sh\n");
        let tool = file(&root, "tool.sh", b"#!/bin/sh\necho 1\n");
        let mut tool = tool;
        tool["executable"] = json!(true);
        fs::set_permissions(root.join("tool.sh"), fs::Permissions::from_mode(0o755)).unwrap();
        std::os::unix::fs::symlink("run.sh", root.join("old-link")).unwrap();
        let old_link = json!({ "path": "old-link", "kind": "link", "size": 6, "sha256": sha256(b"run.sh"), "target": "run.sh" });
        fs::set_permissions(root.join("run.sh"), fs::Permissions::from_mode(0o755)).unwrap();
        fs::write(root.join("tool.sh"), b"#!/bin/sh\necho 2\n").unwrap();
        fs::remove_file(root.join("old-link")).unwrap();
        std::os::unix::fs::symlink("tool.sh", root.join("old-link")).unwrap();
        std::os::unix::fs::symlink("../outside", root.join("new-link")).unwrap();
        let records = stream(
            &root,
            json!({ "excludes": "", "ignores": true }),
            &[script, tool, old_link],
        )
        .unwrap();

        let find = |path: &str| {
            records
                .iter()
                .find(|record| record["path"] == path)
                .unwrap()
                .clone()
        };
        assert_eq!(find("run.sh")["change"], "modified");
        assert_eq!(find("run.sh")["executable"], true);
        assert_eq!(find("tool.sh")["executable"], true);
        assert_eq!(find("old-link")["target"], "tool.sh");
        assert_eq!(find("new-link")["change"], "added");
        assert_eq!(find("new-link")["kind"], "link");
        assert_eq!(find("new-link")["target"], "../outside");
        fs::remove_dir_all(&root).unwrap();
    }

    fn records_of(output: &[u8]) -> Vec<Value> {
        let mut records = Vec::new();
        let mut rest = output;
        while !rest.is_empty() {
            let length = u32::from_be_bytes(rest[..4].try_into().unwrap()) as usize;
            records.push(serde_json::from_slice(&rest[4..4 + length]).unwrap());
            rest = &rest[4 + length..];
        }
        records
    }

    #[test]
    fn a_file_gone_while_it_is_read_is_left_out() {
        let root = folder("gone-file");
        let mut output = Vec::new();
        let mut writer = Writer::new(&mut output);
        changed(&root, "vanished.txt", "added", false, &mut writer).unwrap();
        assert!(hash(&root.join("vanished.txt")).unwrap().is_none());
        assert_eq!(
            records_of(&output),
            [json!({ "leftOut": "vanished.txt", "reason": CHANGED_WHILE_READ })]
        );
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn keeps_within_the_hosts_bounds_and_says_it_is_alive() {
        let mut output = Vec::new();
        let mut writer = Writer::new(&mut output);
        writer.changes = MAX_CHANGES;
        let entry = Entry {
            path: "a.txt".to_string(),
            kind: Kind::File,
            executable: false,
            size: 1,
            sha256: String::new(),
            target: None,
        };
        deleted(&entry, &mut writer).unwrap();
        writer.changes = 0;
        writer.bytes = MAX_TOTAL;
        let root = folder("bounds");
        fs::write(root.join("b.txt"), b"b").unwrap();
        changed(&root, "b.txt", "added", false, &mut writer).unwrap();
        writer.progress(7).unwrap();
        writer.flushed = Instant::now() - PROGRESS_EVERY;
        writer.progress(8).unwrap();
        assert_eq!(
            records_of(&output),
            [
                json!({ "leftOut": "a.txt", "reason": format!("past the {MAX_CHANGES} changes a diff takes") }),
                json!({ "leftOut": "b.txt", "reason": format!("past the {MAX_TOTAL} bytes a diff takes") }),
                json!({ "scanned": 8 }),
            ]
        );
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn a_folder_swapped_for_a_link_is_not_followed() {
        let root = folder("swap");
        let inner = file(&root, "src/a.c", b"a\n");
        let outside = folder("swap-outside");
        fs::write(outside.join("a.c"), b"a\n").unwrap();
        fs::remove_dir_all(root.join("src")).unwrap();
        std::os::unix::fs::symlink(&outside, root.join("src")).unwrap();
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[inner]).unwrap();
        assert_eq!(paths(&records, "deleted"), ["src/a.c"]);
        assert_eq!(paths(&records, "added"), ["src"]);
        fs::remove_dir_all(&root).unwrap();
        fs::remove_dir_all(&outside).unwrap();
    }

    // git does not follow a link at a `.gitignore` in the working tree, and the walk follows none (ADR-0082 point 8).
    #[test]
    fn a_linked_gitignore_is_not_read() {
        let root = folder("linked-rules");
        let outside = folder("linked-rules-outside");
        fs::write(outside.join("rules"), b"*.txt\n").unwrap();
        std::os::unix::fs::symlink(outside.join("rules"), root.join(".gitignore")).unwrap();
        fs::write(root.join("a.txt"), b"a\n").unwrap();
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[]).unwrap();
        assert_eq!(paths(&records, "added"), [".gitignore", "a.txt"]);
        fs::remove_dir_all(&root).unwrap();
        fs::remove_dir_all(&outside).unwrap();
    }

    #[test]
    fn a_linked_git_folder_keeps_its_exclude_unread() {
        let root = folder("linked-git");
        let outside = folder("linked-git-outside");
        fs::create_dir_all(outside.join("info")).unwrap();
        fs::write(outside.join("info/exclude"), b"*.txt\n").unwrap();
        std::os::unix::fs::symlink(&outside, root.join(".git")).unwrap();
        fs::write(root.join("a.txt"), b"a\n").unwrap();
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[]).unwrap();
        assert_eq!(paths(&records, "added"), ["a.txt"]);
        fs::remove_file(root.join(".git")).unwrap();

        fs::create_dir_all(root.join(".git")).unwrap();
        std::os::unix::fs::symlink(outside.join("info"), root.join(".git/info")).unwrap();
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[]).unwrap();
        assert_eq!(paths(&records, "added"), ["a.txt"]);
        fs::remove_file(root.join(".git/info")).unwrap();

        fs::create_dir_all(root.join(".git/info")).unwrap();
        std::os::unix::fs::symlink(outside.join("info/exclude"), root.join(".git/info/exclude"))
            .unwrap();
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[]).unwrap();
        assert_eq!(paths(&records, "added"), ["a.txt"]);

        fs::remove_file(root.join(".git/info/exclude")).unwrap();
        fs::write(root.join(".git/info/exclude"), b"*.txt\n").unwrap();
        let records = stream(&root, json!({ "excludes": "", "ignores": true }), &[]).unwrap();
        assert!(paths(&records, "added").is_empty(), "{records:?}");
        fs::remove_dir_all(&root).unwrap();
        fs::remove_dir_all(&outside).unwrap();
    }

    // A FIFO in a rules file's place held the walk until the host's minute of silence ended the diff.
    #[test]
    fn a_fifo_gitignore_does_not_block() {
        let root = folder("fifo-rules");
        let fifo = std::ffi::CString::new(root.join(".gitignore").to_str().unwrap()).unwrap();
        // SAFETY: a path the test made, as a NUL-terminated string.
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o644) }, 0);
        fs::write(root.join("a.txt"), b"a\n").unwrap();
        let (sender, receiver) = std::sync::mpsc::channel();
        let walked = root.clone();
        std::thread::spawn(move || {
            let records = stream(&walked, json!({ "excludes": "", "ignores": true }), &[]);
            let _ = sender.send(records.map(|records| paths(&records, "added")));
        });
        let added = receiver
            .recv_timeout(std::time::Duration::from_secs(10))
            .expect("the walk ended within 10 seconds")
            .unwrap();
        assert_eq!(added, ["a.txt"]);
        fs::remove_dir_all(&root).unwrap();
    }

    #[test]
    fn rules_past_the_limit_are_not_read() {
        let root = folder("large-rules");
        fs::write(root.join(".gitignore"), b"*.txt\n").unwrap();
        fs::write(root.join("a.txt"), b"a\n").unwrap();
        let settings = json!({ "excludes": "", "ignores": true });
        let records = stream_within(&root, settings.clone(), &[], 4).unwrap();
        assert_eq!(paths(&records, "added"), [".gitignore", "a.txt"]);
        let records = stream_within(&root, settings, &[], 6).unwrap();
        assert_eq!(paths(&records, "added"), [".gitignore"]);
        fs::remove_dir_all(&root).unwrap();
    }
}

// Run in a Windows guest, where `archive extract --links-as-files` left a workspace's links (ADR-0082).
#[cfg(all(test, windows))]
mod windows_tests {
    use super::*;

    #[test]
    fn a_link_file_holding_its_target_is_unchanged() {
        let root =
            std::env::temp_dir().join(format!("osmates-workspace-links-{}", std::process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("kept"), b"tool.sh").unwrap();
        fs::write(root.join("edited"), b"tool.sh").unwrap();
        let manifest = [("kept", "tool.sh"), ("edited", "tool.sh")]
            .map(|(path, target)| {
                format!(
                    r#"{{"path":"{path}","kind":"link","size":{},"sha256":"","target":"{target}"}}"#,
                    target.len()
                )
            })
            .join("\n");
        fs::write(root.join("edited"), b"a file now\r\n").unwrap();
        let text = format!("{{\"excludes\":\"\",\"ignores\":true}}\n{manifest}\n");
        let input = read_input(&mut text.as_bytes()).unwrap();
        let mut output = Vec::new();
        changes(&root, &input, &mut output, MAX_RULES).unwrap();
        let mut records = Vec::new();
        let mut rest = output.as_slice();
        while !rest.is_empty() {
            let length = u32::from_be_bytes(rest[..4].try_into().unwrap()) as usize;
            let header: serde_json::Value = serde_json::from_slice(&rest[4..4 + length]).unwrap();
            rest = &rest[4 + length..];
            if header["kind"] == "file" && header["change"] != "deleted" {
                rest = &rest[header["size"].as_u64().unwrap() as usize..];
            }
            records.push(header);
        }
        let changed: Vec<_> = records
            .iter()
            .filter(|record| record.get("change").is_some())
            .collect();
        assert_eq!(changed.len(), 1, "{records:?}");
        assert_eq!(changed[0]["path"], "edited");
        assert_eq!(changed[0]["kind"], "file");
        fs::remove_dir_all(&root).unwrap();
    }
}
