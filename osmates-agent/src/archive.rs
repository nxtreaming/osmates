// `archive extract [--links-as-files] [--owner <account>] <folder>` and `archive create (-C <folder> <name>...)...`,
// the guest's end of the clipboard's files in Windows and macOS (ADR-0045) and of a workspace's copy in Windows
// (ADR-0082). Windows' tar names entries in the ANSI code page, so it cannot unpack or name a file whose name holds an
// emoji or a letter of most scripts. This writes and reads ustar with the pax records bsdtar uses for such names, and
// takes names in Windows' wide form; in macOS it keeps them as they are, and unpacks no extended attribute.

use std::fs::{self, File};
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, UNIX_EPOCH};

const BLOCK: usize = 512;
const MAX_PAX: u64 = 1 << 20;
const MAX_OCTAL_SIZE: u64 = 0o77_777_777_777;

#[cfg(any(windows, target_os = "macos"))]
pub fn run(arguments: &[&str]) -> io::Result<()> {
    match arguments {
        ["extract", rest @ ..] => {
            let (options, folder) = extraction(rest)?;
            extract_with(&mut io::stdin().lock(), Path::new(folder), &options)
        }
        ["create", rest @ ..] => {
            let mut output = io::BufWriter::with_capacity(1 << 20, io::stdout().lock());
            create(&mut output, &groups(rest)?)?;
            output.flush()
        }
        _ => Err(invalid(
            "usage: osmates-agent archive extract [--links-as-files] [--owner <account>] <folder> | create (-C <folder> <name>...)..."
                .to_string(),
        )),
    }
}

fn invalid(message: String) -> io::Error {
    io::Error::new(io::ErrorKind::InvalidData, message)
}

fn about(path: &Path, error: io::Error) -> io::Error {
    io::Error::new(error.kind(), format!("{}: {error}", path.display()))
}

// -C starts the names of a folder, as it does for tar.
fn groups(arguments: &[&str]) -> io::Result<Vec<(PathBuf, Vec<String>)>> {
    let mut groups: Vec<(PathBuf, Vec<String>)> = Vec::new();
    let mut arguments = arguments.iter();
    while let Some(&argument) = arguments.next() {
        if argument == "-C" {
            let folder = arguments
                .next()
                .ok_or_else(|| invalid("-C names no folder".to_string()))?;
            groups.push((PathBuf::from(folder), Vec::new()));
        } else {
            let (_, names) = groups
                .last_mut()
                .ok_or_else(|| invalid(format!("{argument} comes before any -C")))?;
            names.push(argument.to_string());
        }
    }
    Ok(groups)
}

// What a workspace's copy asks of an extraction beside the clipboard's: a link as a file holding its target, as Git
// for Windows checks one out, and every item it makes owned by the account, whose git refuses a repository another
// owns.
#[derive(Default)]
struct Extraction {
    links_as_files: bool,
    owner: Option<GiveOwner>,
    // A macOS guest's names as the Mac gives them, where Windows' have : * ? " < > | as _ and are composed.
    keeps_names: bool,
    // A macOS guest's links as the Mac packs them, such as those of an app's frameworks.
    keeps_links: bool,
}

type GiveOwner = Box<dyn Fn(&Path) -> io::Result<()>>;

#[cfg(any(windows, target_os = "macos"))]
fn extraction<'a>(arguments: &[&'a str]) -> io::Result<(Extraction, &'a str)> {
    let mut options = Extraction {
        keeps_names: cfg!(target_os = "macos"),
        keeps_links: cfg!(target_os = "macos"),
        ..Extraction::default()
    };
    let mut arguments = arguments.iter();
    while let Some(&argument) = arguments.next() {
        match argument {
            "--links-as-files" => options.links_as_files = true,
            #[cfg(windows)]
            "--owner" => {
                let account = arguments
                    .next()
                    .ok_or_else(|| invalid("--owner names no account".to_string()))?;
                let owner = owner::Owner::of(account)?;
                options.owner = Some(Box::new(move |path| owner.give(path)));
            }
            folder if arguments.len() == 0 => return Ok((options, folder)),
            other => return Err(invalid(format!("{other} is not an option of extract"))),
        }
    }
    Err(invalid("extract names no folder".to_string()))
}

#[cfg(test)]
fn extract(input: &mut impl Read, folder: &Path) -> io::Result<()> {
    extract_with(input, folder, &Extraction::default())
}

// Files and folders, and links as files or as links when asked, never over what is there. Links come last, so that
// no entry is written through one.
fn extract_with(input: &mut impl Read, folder: &Path, options: &Extraction) -> io::Result<()> {
    fs::create_dir_all(folder).map_err(|error| about(folder, error))?;
    let mut long_name: Option<String> = None;
    let mut long_link: Option<String> = None;
    let mut long_size: Option<u64> = None;
    let mut links: Vec<(PathBuf, String)> = Vec::new();
    let mut header = [0u8; BLOCK];
    loop {
        if !fill(input, &mut header)? || header.iter().all(|&byte| byte == 0) {
            return make_links(folder, &links);
        }
        if checksum(&header) != octal(&header[148..156])? {
            return Err(invalid("a header's checksum does not match".to_string()));
        }
        let size = match long_size.take() {
            Some(size) => size,
            None => octal(&header[124..136])?,
        };
        match header[156] {
            b'x' => {
                for (key, value) in pax_records(&data(input, size)?)? {
                    refuse_sparse(&key)?;
                    match key.as_str() {
                        "path" => long_name = Some(utf8(&value)?),
                        "linkpath" => long_link = Some(utf8(&value)?),
                        "size" => {
                            long_size = Some(
                                utf8(&value)?
                                    .parse()
                                    .map_err(|_| invalid("a pax size".to_string()))?,
                            );
                        }
                        _ => {}
                    }
                }
                continue;
            }
            b'g' => {
                data(input, size)?;
                continue;
            }
            b'L' => {
                long_name = Some(utf8(until_nul(&data(input, size)?))?);
                continue;
            }
            b'K' => {
                long_link = Some(utf8(until_nul(&data(input, size)?))?);
                continue;
            }
            _ => {}
        }
        let name = match long_name.take() {
            Some(name) => name,
            None => ustar_name(&header)?,
        };
        let inside = relative(&name, options.keeps_names)?;
        let target = folder.join(&inside);
        let link = long_link.take();
        match header[156] {
            b'2' if options.links_as_files => {
                let destination = match link {
                    Some(link) => link,
                    None => utf8(until_nul(&header[157..257]))?,
                };
                make_parents(folder, &inside, options)?;
                let mut file = File::create_new(&target).map_err(|error| about(&target, error))?;
                if !file.metadata().is_ok_and(|metadata| metadata.is_file()) {
                    return Err(invalid(format!("{name} names a device in Windows")));
                }
                file.write_all(destination.as_bytes())
                    .map_err(|error| about(&target, error))?;
                skip(input, size + padding(size))?;
                give(options, &target)?;
            }
            b'2' if options.keeps_links => {
                let destination = match link {
                    Some(link) => link,
                    None => utf8(until_nul(&header[157..257]))?,
                };
                if destination.is_empty() || destination.contains('\0') {
                    return Err(invalid(format!("{name} is a link to no file")));
                }
                skip(input, size + padding(size))?;
                links.push((inside, destination));
            }
            0 | b'0' | b'7' => {
                make_parents(folder, &inside, options)?;
                let mode = octal(&header[100..108])?;
                let mut file = create_file(&target, mode).map_err(|error| about(&target, error))?;
                // Windows 11 takes CON or LPT1 in a folder as a name, and NUL still as its device.
                if !file.metadata().is_ok_and(|metadata| metadata.is_file()) {
                    return Err(invalid(format!("{name} names a device in Windows")));
                }
                let copied = io::copy(&mut input.by_ref().take(size), &mut file)
                    .map_err(|error| about(&target, error))?;
                if copied != size {
                    return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
                }
                skip(input, padding(size))?;
                let modified = UNIX_EPOCH + Duration::from_secs(octal(&header[136..148])?);
                file.set_modified(modified)
                    .map_err(|error| about(&target, error))?;
                drop(file);
                give(options, &target)?;
            }
            b'5' => {
                make_parents(folder, &inside, options)?;
                if !target.is_dir() {
                    fs::create_dir(&target).map_err(|error| about(&target, error))?;
                    give(options, &target)?;
                }
                skip(input, size + padding(size))?;
            }
            b'S' => {
                return Err(invalid(format!(
                    "{name} is a sparse file, which the archive does not take"
                )));
            }
            _ => {
                return Err(invalid(format!(
                    "{name} is a link or a special file, which the clipboard does not carry"
                )));
            }
        }
    }
}

// Each link where the archive put it, below folders the extraction made and through no link, never over an entry.
#[cfg(unix)]
fn make_links(folder: &Path, links: &[(PathBuf, String)]) -> io::Result<()> {
    for (inside, destination) in links {
        let mut current = folder.to_path_buf();
        for name in inside.parent().into_iter().flat_map(Path::components) {
            current.push(name);
            match fs::symlink_metadata(&current) {
                Ok(metadata) if metadata.is_dir() => {}
                Ok(_) => {
                    return Err(invalid(format!(
                        "{} is on the way to a link and is no folder",
                        current.display()
                    )));
                }
                Err(error) if error.kind() == io::ErrorKind::NotFound => {
                    fs::create_dir(&current).map_err(|error| about(&current, error))?;
                }
                Err(error) => return Err(about(&current, error)),
            }
        }
        let target = folder.join(inside);
        std::os::unix::fs::symlink(destination, &target).map_err(|error| about(&target, error))?;
    }
    Ok(())
}

#[cfg(not(unix))]
fn make_links(_folder: &Path, links: &[(PathBuf, String)]) -> io::Result<()> {
    match links.first() {
        Some((inside, _)) => Err(invalid(format!(
            "{} is a link, which the archive does not make here",
            inside.display()
        ))),
        None => Ok(()),
    }
}

// A GNU sparse entry would land as its map and data blocks; the Mac's bsdtar packs none (ADR-0045 point 5).
fn refuse_sparse(key: &str) -> io::Result<()> {
    if key.starts_with("GNU.sparse.") {
        return Err(invalid(format!(
            "a sparse file ({key}), which the archive does not take"
        )));
    }
    Ok(())
}

// The folders above an entry that are not there yet, each owned as the entry is.
fn make_parents(folder: &Path, inside: &Path, options: &Extraction) -> io::Result<()> {
    let mut current = folder.to_path_buf();
    let Some(parent) = inside.parent() else {
        return Ok(());
    };
    for name in parent.components() {
        current.push(name);
        if !current.is_dir() {
            fs::create_dir(&current).map_err(|error| about(&current, error))?;
            give(options, &current)?;
        }
    }
    Ok(())
}

// The entry's permission bits less the umask, as bsdtar unpacks for an account, so an app's executables still run; no
// set-ID or sticky bit.
#[cfg(unix)]
fn create_file(path: &Path, mode: u64) -> io::Result<File> {
    use std::os::unix::fs::OpenOptionsExt;
    File::options()
        .write(true)
        .create_new(true)
        .mode((mode & 0o777) as u32)
        .open(path)
}

#[cfg(not(unix))]
fn create_file(path: &Path, _mode: u64) -> io::Result<File> {
    File::create_new(path)
}

fn give(options: &Extraction, path: &Path) -> io::Result<()> {
    match &options.owner {
        Some(owner) => owner(path).map_err(|error| about(path, error)),
        None => Ok(()),
    }
}

// False at the end of the input before the block, which ends an archive without its two empty blocks too.
fn fill(input: &mut impl Read, block: &mut [u8; BLOCK]) -> io::Result<bool> {
    let mut filled = 0;
    while filled < BLOCK {
        match input.read(&mut block[filled..])? {
            0 if filled == 0 => return Ok(false),
            0 => return Err(io::Error::from(io::ErrorKind::UnexpectedEof)),
            read => filled += read,
        }
    }
    Ok(true)
}

fn data(input: &mut impl Read, size: u64) -> io::Result<Vec<u8>> {
    if size > MAX_PAX {
        return Err(invalid(format!("a header of {size} bytes")));
    }
    let mut bytes = vec![0u8; size as usize];
    input.read_exact(&mut bytes)?;
    skip(input, padding(size))?;
    Ok(bytes)
}

fn skip(input: &mut impl Read, count: u64) -> io::Result<()> {
    if io::copy(&mut input.by_ref().take(count), &mut io::sink())? != count {
        return Err(io::Error::from(io::ErrorKind::UnexpectedEof));
    }
    Ok(())
}

fn padding(size: u64) -> u64 {
    (BLOCK as u64 - size % BLOCK as u64) % BLOCK as u64
}

fn until_nul(bytes: &[u8]) -> &[u8] {
    &bytes[..bytes
        .iter()
        .position(|&byte| byte == 0)
        .unwrap_or(bytes.len())]
}

fn utf8(bytes: &[u8]) -> io::Result<String> {
    String::from_utf8(bytes.to_vec()).map_err(|_| invalid("a name that is not UTF-8".to_string()))
}

fn ustar_name(header: &[u8; BLOCK]) -> io::Result<String> {
    let name = utf8(until_nul(&header[..100]))?;
    let prefix = until_nul(&header[345..500]);
    if &header[257..262] == b"ustar" && !prefix.is_empty() {
        return Ok(format!("{}/{name}", utf8(prefix)?));
    }
    Ok(name)
}

// The sum of the header's bytes, with its checksum's as spaces.
fn checksum(header: &[u8; BLOCK]) -> u64 {
    header
        .iter()
        .enumerate()
        .map(|(index, &byte)| {
            if (148..156).contains(&index) {
                u64::from(b' ')
            } else {
                u64::from(byte)
            }
        })
        .sum()
}

// Octal digits between spaces and NULs, or base 256 when the first byte has its high bit.
fn octal(field: &[u8]) -> io::Result<u64> {
    if field.first().is_some_and(|byte| byte & 0x80 != 0) {
        return field[1..]
            .iter()
            .try_fold(u64::from(field[0] & 0x7F), |value, &byte| {
                value
                    .checked_mul(256)
                    .map(|value| value + u64::from(byte))
                    .ok_or_else(|| invalid("a number too large for a header".to_string()))
            });
    }
    let mut digits = field
        .iter()
        .skip_while(|&&byte| byte == b' ' || byte == 0)
        .take_while(|&&byte| byte != b' ' && byte != 0);
    digits.try_fold(0u64, |value, &byte| {
        if !(b'0'..=b'7').contains(&byte) {
            return Err(invalid("a header's number is not octal".to_string()));
        }
        value
            .checked_mul(8)
            .map(|value| value + u64::from(byte - b'0'))
            .ok_or_else(|| invalid("a number too large for a header".to_string()))
    })
}

// "<length> <key>=<value>\n", where the length counts the whole record. A value can be bytes, as an extended
// attribute's is.
fn pax_records(bytes: &[u8]) -> io::Result<Vec<(String, Vec<u8>)>> {
    let malformed = || invalid("a malformed pax header".to_string());
    let mut records = Vec::new();
    let mut rest = bytes;
    while !rest.is_empty() {
        let space = rest
            .iter()
            .position(|&byte| byte == b' ')
            .ok_or_else(malformed)?;
        let length: usize = std::str::from_utf8(&rest[..space])
            .ok()
            .and_then(|digits| digits.parse().ok())
            .ok_or_else(malformed)?;
        if length <= space + 1 || length > rest.len() || rest[length - 1] != b'\n' {
            return Err(malformed());
        }
        let record = &rest[space + 1..length - 1];
        let equals = record
            .iter()
            .position(|&byte| byte == b'=')
            .ok_or_else(malformed)?;
        records.push((utf8(&record[..equals])?, record[equals + 1..].to_vec()));
        rest = &rest[length..];
    }
    Ok(records)
}

// The account a workspace's copy belongs to, by its SID.
#[cfg(windows)]
mod owner {
    use std::io;
    use std::os::windows::ffi::OsStrExt;
    use std::path::Path;

    use windows_sys::Win32::Foundation::ERROR_SUCCESS;
    use windows_sys::Win32::Security::Authorization::{SE_FILE_OBJECT, SetNamedSecurityInfoW};
    use windows_sys::Win32::Security::{
        LookupAccountNameW, OWNER_SECURITY_INFORMATION, SE_RESTORE_NAME, SID_NAME_USE,
    };

    use crate::service::wide;

    pub struct Owner {
        sid: Vec<u8>,
    }

    impl Owner {
        // LocalSystem names another account as an owner with SeRestorePrivilege, which its token holds disabled.
        pub fn of(account: &str) -> io::Result<Owner> {
            crate::privilege::enable(SE_RESTORE_NAME)?;
            let name = wide(account);
            let (mut sid_size, mut domain_size, mut kind): (u32, u32, SID_NAME_USE) = (0, 0, 0);
            // SAFETY: asks for the sizes only; the name is NUL-terminated.
            unsafe {
                LookupAccountNameW(
                    std::ptr::null(),
                    name.as_ptr(),
                    std::ptr::null_mut(),
                    &mut sid_size,
                    std::ptr::null_mut(),
                    &mut domain_size,
                    &mut kind,
                )
            };
            if sid_size == 0 {
                return Err(io::Error::last_os_error());
            }
            let mut sid = vec![0u8; sid_size as usize];
            let mut domain = vec![0u16; domain_size as usize];
            // SAFETY: the buffers hold the sizes the first call gave.
            let found = unsafe {
                LookupAccountNameW(
                    std::ptr::null(),
                    name.as_ptr(),
                    sid.as_mut_ptr().cast(),
                    &mut sid_size,
                    domain.as_mut_ptr(),
                    &mut domain_size,
                    &mut kind,
                )
            };
            if found == 0 {
                return Err(io::Error::last_os_error());
            }
            Ok(Owner { sid })
        }

        pub fn give(&self, path: &Path) -> io::Result<()> {
            let name: Vec<u16> = path.as_os_str().encode_wide().chain([0]).collect();
            // SAFETY: the path is NUL-terminated and the SID is the one LookupAccountNameW wrote; nothing else is set.
            let status = unsafe {
                SetNamedSecurityInfoW(
                    name.as_ptr(),
                    SE_FILE_OBJECT,
                    OWNER_SECURITY_INFORMATION,
                    self.sid.as_ptr().cast_mut().cast(),
                    std::ptr::null_mut(),
                    std::ptr::null(),
                    std::ptr::null(),
                )
            };
            if status != ERROR_SUCCESS {
                return Err(io::Error::from_raw_os_error(status as i32));
            }
            Ok(())
        }
    }
}

// A path in the folder and never out of it, with each name as Windows takes it unless kept.
fn relative(name: &str, keeps_names: bool) -> io::Result<PathBuf> {
    let refused = || invalid(format!("{name:?} cannot be a name in the folder"));
    if name.starts_with('/') {
        return Err(refused());
    }
    let mut path = PathBuf::new();
    for component in name.split('/') {
        match component {
            "" | "." => {}
            ".." => return Err(refused()),
            component if !keeps_names => path.push(guest_name(component).ok_or_else(refused)?),
            component if component.chars().any(char::is_control) => return Err(refused()),
            component => path.push(component),
        }
    }
    if path.as_os_str().is_empty() {
        return Err(refused());
    }
    Ok(path)
}

// Composed, and with : * ? " < > | as _, as the host names the files it lists.
fn guest_name(name: &str) -> Option<String> {
    if name.chars().any(|c| c == '\\' || c.is_control()) {
        return None;
    }
    let mapped: String = name
        .chars()
        .map(|c| if ":*?\"<>|".contains(c) { '_' } else { c })
        .collect();
    composed(&mapped)
}

#[cfg(windows)]
fn composed(name: &str) -> Option<String> {
    use windows_sys::Win32::Globalization::{NormalizationC, NormalizeString};
    let source: Vec<u16> = name.encode_utf16().collect();
    // SAFETY: asks only for the length the result needs.
    let mut capacity = unsafe {
        NormalizeString(
            NormalizationC,
            source.as_ptr(),
            source.len() as i32,
            std::ptr::null_mut(),
            0,
        )
    };
    for _ in 0..4 {
        if capacity <= 0 {
            return None;
        }
        let mut buffer = vec![0u16; capacity as usize];
        // SAFETY: the buffer holds `capacity` units.
        let length = unsafe {
            NormalizeString(
                NormalizationC,
                source.as_ptr(),
                source.len() as i32,
                buffer.as_mut_ptr(),
                capacity,
            )
        };
        if length > 0 {
            return String::from_utf16(&buffer[..length as usize]).ok();
        }
        // ERROR_INSUFFICIENT_BUFFER gives an estimate as the negative of the length.
        capacity = -length;
    }
    None
}

#[cfg(not(windows))]
fn composed(name: &str) -> Option<String> {
    Some(name.to_string())
}

fn create(output: &mut impl Write, groups: &[(PathBuf, Vec<String>)]) -> io::Result<()> {
    for (folder, names) in groups {
        for name in names {
            add(output, &folder.join(name), name)?;
        }
    }
    output.write_all(&[0u8; 2 * BLOCK])
}

// Junctions, symbolic links and mount points are left out, as the helper's walk does not follow them; OneDrive's
// placeholders are files.
fn add(output: &mut impl Write, path: &Path, name: &str) -> io::Result<()> {
    let metadata = fs::symlink_metadata(path).map_err(|error| about(path, error))?;
    let kind = metadata.file_type();
    let modified = metadata
        .modified()
        .ok()
        .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |since| since.as_secs());
    if kind.is_symlink() {
        return Ok(());
    }
    if kind.is_dir() {
        entry(output, &format!("{name}/"), b'5', 0, 0o755, modified)?;
        let mut children = fs::read_dir(path)
            .and_then(Iterator::collect::<io::Result<Vec<_>>>)
            .map_err(|error| about(path, error))?;
        children.sort_by_key(fs::DirEntry::file_name);
        for child in children {
            let child_name = child
                .file_name()
                .into_string()
                .map_err(|_| invalid(format!("a name in {} is not Unicode", path.display())))?;
            add(output, &child.path(), &format!("{name}/{child_name}"))?;
        }
    } else if kind.is_file() {
        let size = metadata.len();
        let file = File::open(path).map_err(|error| about(path, error))?;
        entry(output, name, b'0', size, 0o644, modified)?;
        let copied = io::copy(&mut crate::files::Reading::new(file).take(size), output)
            .map_err(|error| about(path, error))?;
        if copied != size {
            return Err(invalid(format!(
                "{} changed while it was read",
                path.display()
            )));
        }
        output.write_all(&[0u8; BLOCK][..padding(size) as usize])?;
    }
    Ok(())
}

// A pax header before the entry holds a name that is not ASCII or is too long for ustar, and a size past its field.
fn entry(
    output: &mut impl Write,
    name: &str,
    kind: u8,
    size: u64,
    mode: u64,
    modified: u64,
) -> io::Result<()> {
    let mut records = Vec::new();
    if !name.is_ascii() || name.len() > 100 {
        records.extend(pax_record("path", name));
    }
    if size > MAX_OCTAL_SIZE {
        records.extend(pax_record("size", &size.to_string()));
    }
    let fallback: String = name
        .chars()
        .map(|c| if c.is_ascii() { c } else { '_' })
        .collect();
    if !records.is_empty() {
        let pax_name = format!("PaxHeader/{}", fallback.trim_end_matches('/'));
        output.write_all(&header(
            &pax_name,
            b'x',
            records.len() as u64,
            0o644,
            modified,
        ))?;
        output.write_all(&records)?;
        output.write_all(&[0u8; BLOCK][..padding(records.len() as u64) as usize])?;
    }
    output.write_all(&header(
        &fallback,
        kind,
        size.min(MAX_OCTAL_SIZE),
        mode,
        modified,
    ))
}

fn pax_record(key: &str, value: &str) -> Vec<u8> {
    let base = key.len() + value.len() + 3;
    let mut length = base + base.to_string().len();
    if length.to_string().len() != base.to_string().len() {
        length = base + length.to_string().len();
    }
    format!("{length} {key}={value}\n").into_bytes()
}

fn header(name: &str, kind: u8, size: u64, mode: u64, modified: u64) -> [u8; BLOCK] {
    let mut block = [0u8; BLOCK];
    let name = name.as_bytes();
    let length = name.len().min(100);
    block[..length].copy_from_slice(&name[..length]);
    put_octal(&mut block[100..108], mode);
    put_octal(&mut block[108..116], 0);
    put_octal(&mut block[116..124], 0);
    put_octal(&mut block[124..136], size);
    put_octal(&mut block[136..148], modified);
    block[156] = kind;
    block[257..263].copy_from_slice(b"ustar\0");
    block[263..265].copy_from_slice(b"00");
    let sum = checksum(&block);
    put_octal(&mut block[148..155], sum);
    block[155] = b' ';
    block
}

// Zero-padded digits and a NUL; a number too large for the field keeps its low digits, which the caller avoids.
fn put_octal(field: &mut [u8], value: u64) {
    let digits = format!("{value:0width$o}", width = field.len() - 1);
    let digits = &digits.as_bytes()[digits.len() - (field.len() - 1)..];
    field[..digits.len()].copy_from_slice(digits);
    field[field.len() - 1] = 0;
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(windows)]
    use crate::process::windows::create::AGENT;

    fn scratch(name: &str) -> PathBuf {
        let path =
            std::env::temp_dir().join(format!("osmates-archive-{}-{name}", std::process::id()));
        let _ = fs::remove_dir_all(&path);
        fs::create_dir_all(&path).unwrap();
        path
    }

    fn archive(entries: &[(&str, u8, &[u8])]) -> Vec<u8> {
        let mut bytes = Vec::new();
        for (name, kind, data) in entries {
            entry(
                &mut bytes,
                name,
                *kind,
                data.len() as u64,
                0o644,
                1_700_000_000,
            )
            .unwrap();
            bytes.extend_from_slice(data);
            bytes.extend_from_slice(&[0u8; BLOCK][..padding(data.len() as u64) as usize]);
        }
        bytes.extend_from_slice(&[0u8; 2 * BLOCK]);
        bytes
    }

    #[test]
    fn files_and_folders_round_trip_with_any_name() {
        let source = scratch("source");
        let long = "l".repeat(150);
        fs::create_dir_all(source.join("Thư mục 😀").join(&long)).unwrap();
        fs::write(
            source.join("Thư mục 😀").join(&long).join("dữ liệu.bin"),
            [7u8; 1000],
        )
        .unwrap();
        fs::write(source.join("Ghi chú.txt"), "ghi chú").unwrap();
        fs::write(source.join("empty"), "").unwrap();
        let mut bytes = Vec::new();
        create(
            &mut bytes,
            &groups(&[
                "-C",
                source.to_str().unwrap(),
                "Thư mục 😀",
                "Ghi chú.txt",
                "empty",
            ])
            .unwrap(),
        )
        .unwrap();
        assert_eq!(bytes.len() % BLOCK, 0);

        let target = scratch("target").join("unpacked");
        extract(&mut bytes.as_slice(), &target).unwrap();
        let deep = target.join("Thư mục 😀").join(&long).join("dữ liệu.bin");
        assert_eq!(fs::read(deep).unwrap(), [7u8; 1000]);
        assert_eq!(
            fs::read_to_string(target.join("Ghi chú.txt")).unwrap(),
            "ghi chú"
        );
        assert_eq!(fs::read(target.join("empty")).unwrap(), b"");
        let modified = fs::metadata(source.join("Ghi chú.txt"))
            .unwrap()
            .modified()
            .unwrap();
        let copied = fs::metadata(target.join("Ghi chú.txt"))
            .unwrap()
            .modified()
            .unwrap();
        assert_eq!(
            modified.duration_since(UNIX_EPOCH).unwrap().as_secs(),
            copied.duration_since(UNIX_EPOCH).unwrap().as_secs()
        );
    }

    #[test]
    fn names_are_made_windows_names() {
        let target = scratch("names");
        let bytes = archive(&[("a/b:c?.txt", b'0', b"x"), ("./d<e>.txt", b'0', b"y")]);
        extract(&mut bytes.as_slice(), &target).unwrap();
        assert_eq!(fs::read(target.join("a").join("b_c_.txt")).unwrap(), b"x");
        assert_eq!(fs::read(target.join("d_e_.txt")).unwrap(), b"y");
        assert_eq!(guest_name("con"), Some("con".to_string()));
        assert_eq!(guest_name("a\\b"), None);
        assert_eq!(guest_name("a\u{7}"), None);
    }

    #[test]
    fn macos_keeps_names_as_they_are() {
        let target = scratch("macos-names");
        let mac = Extraction {
            keeps_names: true,
            ..Extraction::default()
        };
        let bytes = archive(&[("a/b:c?.txt", b'0', b"x"), ("d\\e.txt", b'0', b"y")]);
        extract_with(&mut bytes.as_slice(), &target, &mac).unwrap();
        assert_eq!(fs::read(target.join("a").join("b:c?.txt")).unwrap(), b"x");
        assert_eq!(fs::read(target.join("d\\e.txt")).unwrap(), b"y");
        let control = archive(&[("a\u{7}", b'0', b"z")]);
        assert!(extract_with(&mut control.as_slice(), &scratch("macos-control"), &mac).is_err());
    }

    #[test]
    fn refuses_entries_that_leave_the_folder_or_are_not_files() {
        for (name, kind) in [
            ("../out.txt", b'0'),
            ("/etc/out.txt", b'0'),
            ("a/../../out.txt", b'0'),
            ("link", b'2'),
            ("hard", b'1'),
            ("device", b'3'),
        ] {
            let target = scratch("refused");
            let error =
                extract(&mut archive(&[(name, kind, b"")]).as_slice(), &target).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidData, "{name}");
            assert!(!target.parent().unwrap().join("out.txt").exists());
        }
    }

    fn link_entry(name: &str, target: &str) -> Vec<u8> {
        let mut block = header(name, b'2', 0, 0o777, 1_700_000_000);
        block[157..157 + target.len()].copy_from_slice(target.as_bytes());
        block[148..156].copy_from_slice(b"        ");
        let sum = checksum(&block);
        put_octal(&mut block[148..155], sum);
        block[155] = b' ';
        block.to_vec()
    }

    #[test]
    fn extracts_links_as_files_owned_by_the_account() {
        let mut bytes = archive(&[("repo/", b'5', b""), ("repo/src/a.c", b'0', b"int a;\n")]);
        bytes.truncate(bytes.len() - 2 * BLOCK);
        bytes.extend(link_entry("repo/src/link", "../README.md"));
        bytes.extend_from_slice(&[0u8; 2 * BLOCK]);
        let target = scratch("links-as-files");
        let owned = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
        let recorded = std::rc::Rc::clone(&owned);
        let options = Extraction {
            links_as_files: true,
            owner: Some(Box::new(move |path: &Path| {
                recorded.borrow_mut().push(path.to_path_buf());
                Ok(())
            })),
            ..Extraction::default()
        };
        extract_with(&mut bytes.as_slice(), &target, &options).unwrap();
        assert_eq!(
            fs::read(target.join("repo/src/link")).unwrap(),
            b"../README.md"
        );
        assert!(
            fs::symlink_metadata(target.join("repo/src/link"))
                .unwrap()
                .is_file()
        );
        let owned = owned.borrow();
        for path in ["repo", "repo/src", "repo/src/a.c", "repo/src/link"] {
            assert!(
                owned.contains(&target.join(path)),
                "{path} is given to the account: {owned:?}"
            );
        }

        // The clipboard still refuses links.
        let refused = scratch("links-refused");
        let error = extract(&mut bytes.as_slice(), &refused).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
    }

    #[cfg(unix)]
    fn with_links(files: &[(&str, u8, &[u8])], links: &[(&str, &str)]) -> Vec<u8> {
        let mut bytes = archive(files);
        bytes.truncate(bytes.len() - 2 * BLOCK);
        for (name, target) in links {
            bytes.extend(link_entry(name, target));
        }
        bytes.extend_from_slice(&[0u8; 2 * BLOCK]);
        bytes
    }

    #[cfg(unix)]
    #[test]
    fn keeps_links_last_and_through_no_link() {
        let keeps = Extraction {
            keeps_names: true,
            keeps_links: true,
            ..Extraction::default()
        };
        let framework = "A.app/Contents/Frameworks/F.framework";
        let bytes = with_links(
            &[(&format!("{framework}/Versions/A/F"), b'0', b"binary")],
            &[
                (&format!("{framework}/F"), "Versions/Current/F"),
                (&format!("{framework}/Versions/Current"), "A"),
            ],
        );
        let target = scratch("links-kept");
        extract_with(&mut bytes.as_slice(), &target, &keeps).unwrap();
        let link = target.join(framework).join("F");
        assert_eq!(
            fs::read_link(&link).unwrap(),
            Path::new("Versions/Current/F")
        );
        assert_eq!(fs::read(&link).unwrap(), b"binary");
        assert_eq!(
            fs::read_link(target.join(framework).join("Versions/Current")).unwrap(),
            Path::new("A")
        );

        // An entry below a link's name, after it in the archive, lands in a folder, and the link then fails over it.
        let outside = scratch("links-outside");
        let mut through = link_entry("a", outside.to_str().unwrap());
        through.extend(archive(&[("a/evil", b'0', b"x")]));
        let error =
            extract_with(&mut through.as_slice(), &scratch("links-through"), &keeps).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::AlreadyExists, "{error}");
        assert!(!outside.join("evil").exists());
        // A link below another link is refused.
        let nested = with_links(&[], &[("a", outside.to_str().unwrap()), ("a/b", "x")]);
        let error =
            extract_with(&mut nested.as_slice(), &scratch("links-nested"), &keeps).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData, "{error}");
        assert!(fs::symlink_metadata(outside.join("b")).is_err());
        // A link's name stays inside the folder.
        let escaping = with_links(&[], &[("../out", "x")]);
        assert!(extract_with(&mut escaping.as_slice(), &scratch("links-escape"), &keeps).is_err());
    }

    // An app bundle dropped on a macOS guest, packed as HostFiles packs it, unpacks with its frameworks' links and its
    // executables' permission bits.
    #[cfg(target_os = "macos")]
    #[test]
    fn unpacks_an_app_bundle_as_bsdtar_packs_it() {
        use std::os::unix::fs::{PermissionsExt, symlink};
        let source = scratch("bundle");
        let framework = source.join("Tệp 😀.app/Contents/Frameworks/F.framework");
        fs::create_dir_all(framework.join("Versions/A/Resources")).unwrap();
        fs::write(framework.join("Versions/A/F"), "binary").unwrap();
        fs::write(framework.join("Versions/A/Resources/Info.plist"), "plist").unwrap();
        symlink("A", framework.join("Versions/Current")).unwrap();
        symlink("Versions/Current/F", framework.join("F")).unwrap();
        symlink("Versions/Current/Resources", framework.join("Resources")).unwrap();
        fs::create_dir_all(source.join("Tệp 😀.app/Contents/MacOS")).unwrap();
        fs::write(source.join("Tệp 😀.app/Contents/MacOS/app"), "main").unwrap();
        for (file, mode) in [
            ("Tệp 😀.app/Contents/MacOS/app", 0o755),
            (
                "Tệp 😀.app/Contents/Frameworks/F.framework/Versions/A/F",
                0o4755,
            ),
            (
                "Tệp 😀.app/Contents/Frameworks/F.framework/Versions/A/Resources/Info.plist",
                0o644,
            ),
        ] {
            fs::set_permissions(source.join(file), fs::Permissions::from_mode(mode)).unwrap();
        }
        let packed = std::process::Command::new("/usr/bin/tar")
            .args([
                "-c",
                "-f",
                "-",
                "--no-mac-metadata",
                "--no-xattrs",
                "--no-read-sparse",
            ])
            .args(["-C", source.to_str().unwrap(), "./Tệp 😀.app"])
            .env("LC_ALL", "en_US.UTF-8")
            .output()
            .unwrap();
        assert!(packed.status.success());
        let keeps = Extraction {
            keeps_names: true,
            keeps_links: true,
            ..Extraction::default()
        };
        let target = scratch("bundle-target");
        extract_with(&mut packed.stdout.as_slice(), &target, &keeps).unwrap();
        let copied = target.join("Tệp 😀.app/Contents/Frameworks/F.framework");
        for (link, destination) in [
            ("Versions/Current", "A"),
            ("F", "Versions/Current/F"),
            ("Resources", "Versions/Current/Resources"),
        ] {
            assert_eq!(
                fs::read_link(copied.join(link)).unwrap(),
                Path::new(destination)
            );
        }
        assert_eq!(fs::read(copied.join("F")).unwrap(), b"binary");
        assert_eq!(
            fs::read(copied.join("Resources/Info.plist")).unwrap(),
            b"plist"
        );
        assert_eq!(
            fs::read(target.join("Tệp 😀.app/Contents/MacOS/app")).unwrap(),
            b"main"
        );
        let mode = |path: PathBuf| fs::metadata(path).unwrap().permissions().mode() & 0o7777;
        let app = mode(target.join("Tệp 😀.app/Contents/MacOS/app"));
        let library = mode(copied.join("Versions/A/F"));
        assert!(app & 0o111 == 0o111, "the app's executable is {app:o}");
        assert!(
            library & 0o111 == 0o111 && library & 0o7000 == 0,
            "the library is {library:o}"
        );
        let plist = mode(copied.join("Versions/A/Resources/Info.plist"));
        assert_eq!(plist & 0o111, 0, "Info.plist is {plist:o}");
        // Without links kept, as in Windows, the bundle is refused whole.
        let refused =
            extract(&mut packed.stdout.as_slice(), &scratch("bundle-refused")).unwrap_err();
        assert!(
            refused.to_string().contains("a link or a special file"),
            "{refused}"
        );
    }

    #[test]
    fn refuses_sparse_entries() {
        let records = |pairs: &[(&str, &str)]| -> Vec<u8> {
            pairs
                .iter()
                .flat_map(|(key, value)| pax_record(key, value))
                .collect()
        };
        let map = b"2\n0\n0\n1048576\n0\n";
        let one = records(&[
            ("GNU.sparse.major", "1"),
            ("GNU.sparse.minor", "0"),
            ("GNU.sparse.name", "a.bin"),
            ("GNU.sparse.realsize", "1048576"),
        ]);
        let named = records(&[
            ("path", "Ảnh 😀.bin"),
            ("GNU.sparse.major", "1"),
            ("GNU.sparse.minor", "0"),
            ("GNU.sparse.name", "Ảnh 😀.bin"),
            ("GNU.sparse.realsize", "1048576"),
        ]);
        let old = records(&[("GNU.sparse.map", "0,5"), ("GNU.sparse.size", "1048576")]);
        let cases = [
            archive(&[
                ("PaxHeader/a.bin", b'x', &one[..]),
                ("GNUSparseFile.0/a.bin", b'0', &map[..]),
            ]),
            archive(&[
                ("PaxHeader/_ _.bin", b'x', &named[..]),
                ("GNUSparseFile.0/_ _.bin", b'0', &map[..]),
            ]),
            archive(&[
                ("PaxHeader/a.bin", b'x', &old[..]),
                ("a.bin", b'0', b"hello"),
            ]),
            archive(&[("a.bin", b'S', b"")]),
        ];
        for (index, bytes) in cases.iter().enumerate() {
            let target = scratch(&format!("sparse-{index}"));
            let error = extract(&mut bytes.as_slice(), &target).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidData, "{index}");
            assert!(error.to_string().contains("sparse"), "{index}: {error}");
            assert!(
                fs::read_dir(&target).unwrap().next().is_none(),
                "{index}: nothing is written"
            );
        }
    }

    #[test]
    fn refuses_a_damaged_or_short_archive() {
        let mut bytes = archive(&[("a.txt", b'0', b"hello")]);
        bytes[0] ^= 1;
        let target = scratch("damaged");
        assert!(extract(&mut bytes.as_slice(), &target.join("x")).is_err());
        let short = archive(&[("a.txt", b'0', b"hello")]);
        assert!(extract(&mut &short[..BLOCK + 2], &target.join("y")).is_err());
        assert!(
            extract(
                &mut archive(&[("a.txt", b'0', b"1"), ("a.txt", b'0', b"2")]).as_slice(),
                &target.join("z")
            )
            .is_err(),
            "an entry does not replace another"
        );
    }

    #[test]
    fn reads_numbers_and_pax_records_as_tar_writes_them() {
        assert_eq!(octal(b"0000644\0").unwrap(), 0o644);
        assert_eq!(octal(b"   755 \0").unwrap(), 0o755);
        assert_eq!(
            octal(&[0x80, 0, 0, 0, 0, 0, 0, 2, 0, 0, 0, 0]).unwrap(),
            1 << 33
        );
        assert!(octal(b"0009\0").is_err());
        let record = pax_record("path", "Thư mục 😀/a");
        assert_eq!(
            record.len().to_string(),
            String::from_utf8_lossy(&record).split(' ').next().unwrap()
        );
        assert_eq!(
            pax_records(&record).unwrap(),
            [("path".to_string(), "Thư mục 😀/a".as_bytes().to_vec())]
        );
        assert_eq!(pax_records(b"10 x.y=\x01\xfe\n").unwrap()[0].1, [1, 0xfe]);
        assert!(pax_records(b"99 path=a\n").is_err());
        let refused = [
            (&b"99 path=a\n"[..], "malformed"),
            (&b"11 size=x5\n"[..], "size"),
        ];
        for (index, (records, word)) in refused.into_iter().enumerate() {
            let target = scratch(&format!("pax-{index}"));
            let bytes = archive(&[("PaxHeader/a", b'x', records), ("a.txt", b'0', b"hello")]);
            let error = extract(&mut bytes.as_slice(), &target).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidData, "{word}");
            assert!(error.to_string().contains(word), "{word}: {error}");
            assert!(fs::read_dir(&target).unwrap().next().is_none(), "{word}");
        }
        let global = scratch("pax-global");
        let bytes = archive(&[
            ("pax_global_header", b'g', b"15 comment=abc\n"),
            ("after.txt", b'0', b"after"),
        ]);
        extract(&mut bytes.as_slice(), &global).unwrap();
        assert_eq!(
            fs::read_to_string(global.join("after.txt")).unwrap(),
            "after"
        );
        let mut field = [0u8; 12];
        put_octal(&mut field, 1 << 30);
        assert_eq!(octal(&field).unwrap(), 1 << 30);
    }

    #[cfg(unix)]
    #[test]
    fn leaves_out_symbolic_links() {
        let source = scratch("links");
        fs::create_dir_all(source.join("folder")).unwrap();
        fs::write(source.join("folder").join("kept.txt"), "kept").unwrap();
        std::os::unix::fs::symlink("/etc/hosts", source.join("folder").join("link")).unwrap();
        let mut bytes = Vec::new();
        create(
            &mut bytes,
            &groups(&["-C", source.to_str().unwrap(), "folder"]).unwrap(),
        )
        .unwrap();
        let target = scratch("links-target");
        extract(&mut bytes.as_slice(), &target).unwrap();
        assert!(target.join("folder").join("kept.txt").exists());
        assert!(fs::symlink_metadata(target.join("folder").join("link")).is_err());
    }

    // An all-hole APFS file, which bsdtar packs as a sparse entry unless told not to (HostFiles.packingForGuest).
    #[cfg(target_os = "macos")]
    #[test]
    fn reads_what_bsdtar_writes() {
        let source = scratch("bsdtar");
        fs::create_dir_all(source.join("Thư mục 😀")).unwrap();
        fs::write(source.join("Thư mục 😀").join("😀 ảnh.txt"), "emoji").unwrap();
        File::create(source.join("Thư mục 😀").join("rỗng.bin"))
            .unwrap()
            .set_len(1 << 20)
            .unwrap();
        let pack = |sparse: &[&str]| {
            let packed = std::process::Command::new("/usr/bin/tar")
                .args(["-c", "-f", "-", "--no-mac-metadata", "--no-xattrs"])
                .args(sparse)
                .args(["-C", source.to_str().unwrap(), "Thư mục 😀"])
                .env("LC_ALL", "en_US.UTF-8")
                .output()
                .unwrap();
            assert!(packed.status.success());
            packed.stdout
        };
        let has = |bytes: &[u8], text: &str| {
            bytes
                .windows(text.len())
                .any(|window| window == text.as_bytes())
        };

        let whole = pack(&["--no-read-sparse"]);
        assert!(!has(&whole, "GNU.sparse."));
        let target = scratch("bsdtar-target");
        extract(&mut whole.as_slice(), &target).unwrap();
        assert_eq!(
            fs::read_to_string(target.join("Thư mục 😀").join("😀 ảnh.txt")).unwrap(),
            "emoji"
        );
        assert_eq!(
            fs::read(target.join("Thư mục 😀").join("rỗng.bin")).unwrap(),
            vec![0u8; 1 << 20]
        );

        let sparse = pack(&[]);
        assert!(has(&sparse, "GNU.sparse.major"), "bsdtar wrote no hole");
        let refused = scratch("bsdtar-sparse");
        let error = extract(&mut sparse.as_slice(), &refused).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);
        assert!(error.to_string().contains("sparse"), "{error}");
        assert!(!refused.join("Thư mục 😀").join("rỗng.bin").exists());
    }

    // The host's bsdtar, as it unpacks the guest's files on the Mac.
    #[cfg(target_os = "macos")]
    #[test]
    fn bsdtar_reads_what_create_writes() {
        use std::io::Write as _;
        let source = scratch("to-bsdtar");
        let long = "đ".repeat(80);
        fs::create_dir_all(source.join("Báo cáo 😀").join(&long)).unwrap();
        fs::write(
            source.join("Báo cáo 😀").join(&long).join("ảnh.txt"),
            "x".repeat(700),
        )
        .unwrap();
        let mut bytes = Vec::new();
        create(
            &mut bytes,
            &groups(&["-C", source.to_str().unwrap(), "Báo cáo 😀"]).unwrap(),
        )
        .unwrap();
        let target = scratch("from-create");
        let mut tar = std::process::Command::new("/usr/bin/tar")
            .args(["-x", "-f", "-", "-C", target.to_str().unwrap()])
            .env("LC_ALL", "en_US.UTF-8")
            .stdin(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        tar.stdin.take().unwrap().write_all(&bytes).unwrap();
        assert!(tar.wait().unwrap().success());
        let copied = target.join("Báo cáo 😀").join(&long).join("ảnh.txt");
        assert_eq!(fs::read_to_string(copied).unwrap(), "x".repeat(700));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn bsdtar_and_the_archive_agree_on_names_outside_the_ansi_code_page() {
        use std::io::Write as _;
        use std::process::{Command, Stdio};
        let has = |bytes: &[u8], text: &str| {
            bytes
                .windows(text.len())
                .any(|window| window == text.as_bytes())
        };
        let pack = |folder: &Path, names: &[&str]| {
            let packed = Command::new("/usr/bin/tar")
                .args(["-c", "-f", "-", "--no-mac-metadata", "--no-xattrs"])
                .args(["--no-read-sparse", "-C"])
                .arg(folder)
                .args(names)
                .env("LC_ALL", "en_US.UTF-8")
                .output()
                .unwrap();
            assert!(packed.status.success());
            packed.stdout
        };
        let source = scratch("ansi-source");
        let split = ["p".repeat(50), "q".repeat(50), "r".repeat(50)].join("/");
        fs::create_dir_all(source.join(&split)).unwrap();
        let files = [
            "你好 世界.txt".to_string(),
            "مرحبا.txt".to_string(),
            "😀🇻🇳 ảnh.txt".to_string(),
            format!("{}.txt", "a".repeat(150)),
            format!("{split}/x.txt"),
        ];
        for (index, name) in files.iter().enumerate() {
            fs::write(source.join(name), format!("{index} {name}")).unwrap();
        }
        let top = "p".repeat(50);
        let names = [&files[0], &files[1], &files[2], &files[3], &top].map(String::as_str);
        let same = |folder: &Path| {
            for (index, name) in files.iter().enumerate() {
                assert_eq!(
                    fs::read_to_string(folder.join(name)).unwrap(),
                    format!("{index} {name}"),
                    "{name}"
                );
            }
        };

        let from_mac = pack(&source, &names);
        assert!(has(&from_mac, &format!("path={}", files[3])));
        assert!(!has(&from_mac, &format!("path={split}")), "a ustar prefix");
        let unpacked = scratch("ansi-from-mac");
        extract(&mut from_mac.as_slice(), &unpacked).unwrap();
        same(&unpacked);

        let mut to_mac = Vec::new();
        let source_text = source.to_str().unwrap();
        create(
            &mut to_mac,
            &groups(&[&["-C", source_text][..], &names[..]].concat()).unwrap(),
        )
        .unwrap();
        let mac = scratch("ansi-to-mac");
        let mut tar = Command::new("/usr/bin/tar")
            .args([
                "-x",
                "-f",
                "-",
                "--no-mac-metadata",
                "--no-xattrs",
                "--no-acls",
            ])
            .args(["--no-fflags", "-C", mac.to_str().unwrap()])
            .env("LC_ALL", "en_US.UTF-8")
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        tar.stdin.take().unwrap().write_all(&to_mac).unwrap();
        assert!(tar.wait().unwrap().success());
        same(&mac);

        let links = scratch("ansi-links");
        let destination = format!("../Tài liệu 😀/{}.md", "đ".repeat(60));
        std::os::unix::fs::symlink(&destination, links.join("liên kết 😀")).unwrap();
        let pushed = pack(&links, &["liên kết 😀"]);
        assert!(has(&pushed, "linkpath="));
        let workspace = scratch("ansi-workspace");
        let options = Extraction {
            links_as_files: true,
            ..Extraction::default()
        };
        extract_with(&mut pushed.as_slice(), &workspace, &options).unwrap();
        let link = workspace.join("liên kết 😀");
        assert!(fs::symlink_metadata(&link).unwrap().is_file());
        assert_eq!(fs::read(&link).unwrap(), destination.as_bytes());
    }

    // A name the Mac decomposed is the one Windows composes.
    #[cfg(windows)]
    #[test]
    fn composes_names() {
        let target = scratch("composed");
        extract(
            &mut archive(&[("Ba\u{301}o ca\u{301}o.txt", b'0', b"x")]).as_slice(),
            &target,
        )
        .unwrap();
        assert_eq!(
            fs::read(target.join("B\u{e1}o c\u{e1}o.txt")).unwrap(),
            b"x"
        );
    }

    // As Windows 11 takes them: CON and LPT1 are names in a folder, and NUL is the device.
    #[cfg(windows)]
    #[test]
    fn leaves_device_names_to_windows() {
        let target = scratch("devices");
        let names = archive(&[("con/CON.txt", b'0', b"c"), ("lpt1", b'0', b"l")]);
        extract(&mut names.as_slice(), &target).unwrap();
        assert_eq!(fs::read(target.join("con").join("CON.txt")).unwrap(), b"c");
        let error = extract(
            &mut archive(&[("nul", b'0', b"n")]).as_slice(),
            &scratch("nul"),
        )
        .unwrap_err();
        assert!(error.to_string().contains("device"), "{error}");
    }

    // As the host runs it: the agent's own program on the user's desktop, with names Windows' tar cannot take.
    #[cfg(windows)]
    #[test]
    fn the_user_packs_and_unpacks_any_name() {
        use crate::process::PROCESSES;
        use serde_json::json;
        let _turn = crate::clipboard::windows::tests::turn();
        // Where the user can read and write, unlike LocalSystem's temporary folder.
        let public = |name: &str| {
            let path = PathBuf::from(std::env::var("PUBLIC").unwrap())
                .join(format!("osmates-archive-{name}"));
            let _ = fs::remove_dir_all(&path);
            fs::create_dir_all(&path).unwrap();
            path
        };
        let source = public("source");
        fs::create_dir_all(source.join("Thư mục 😀")).unwrap();
        fs::write(source.join("Thư mục 😀").join("dữ liệu.bin"), [9u8; 3000]).unwrap();
        fs::write(source.join("😀 ảnh.txt"), "emoji").unwrap();
        let target = public("target").join("unpacked");
        let start = |argv: Vec<&str>, stdin: bool| {
            let params = json!({
                "id": crate::process::test_id(), "argv": argv, "stdin": stdin, "desktop": true,
                "timeoutMs": 60_000,
            });
            PROCESSES
                .start(serde_json::from_value(params).unwrap())
                .unwrap()
                .process
        };
        let finish = |process: &str| loop {
            let params = json!({ "process": process, "waitMs": 10_000 });
            let status = serde_json::to_value(
                PROCESSES
                    .wait(serde_json::from_value(params).unwrap())
                    .unwrap(),
            )
            .unwrap();
            if status["running"] == false {
                return status["exitCode"].as_i64();
            }
        };
        let source_text = source.to_str().unwrap();
        let packer = start(
            vec![
                AGENT,
                "archive",
                "create",
                "-C",
                source_text,
                "Thư mục 😀",
                "😀 ảnh.txt",
            ],
            false,
        );
        assert_eq!(finish(&packer), Some(0));
        let mut packed = Vec::new();
        loop {
            let params = json!({ "process": packer, "stream": "stdout", "offset": packed.len(), "max": 524_288 });
            let (chunk, data) = PROCESSES
                .output(serde_json::from_value(params).unwrap())
                .unwrap();
            packed.extend_from_slice(&data);
            if chunk.end {
                break;
            }
        }
        let unpacker = start(
            vec![AGENT, "archive", "extract", target.to_str().unwrap()],
            true,
        );
        let params = json!({ "process": unpacker, "offset": 0, "close": true });
        PROCESSES
            .input(serde_json::from_value(params).unwrap(), &packed)
            .unwrap();
        assert_eq!(finish(&unpacker), Some(0));
        for process in [packer, unpacker] {
            PROCESSES
                .release(serde_json::from_value(json!({ "process": process })).unwrap())
                .unwrap();
        }
        assert_eq!(
            fs::read(target.join("Thư mục 😀").join("dữ liệu.bin")).unwrap(),
            [9u8; 3000]
        );
        let copied = target.join("😀 ảnh.txt");
        assert_eq!(fs::read_to_string(&copied).unwrap(), "emoji");
        let owner = std::process::Command::new("powershell.exe")
            .args([
                "-NoProfile",
                "-Command",
                "(Get-Acl -LiteralPath $env:FILE).Owner",
            ])
            .env("FILE", &copied)
            .output()
            .unwrap();
        let owner = String::from_utf8_lossy(&owner.stdout).trim().to_string();
        assert!(!owner.is_empty() && !owner.ends_with("SYSTEM"), "{owner}");
    }

    #[test]
    fn takes_names_after_minus_c() {
        let groups = groups(&["-C", "C:\\a", "x", "y", "-C", "C:\\b", "z"]).unwrap();
        assert_eq!(
            groups,
            [
                (
                    PathBuf::from("C:\\a"),
                    vec!["x".to_string(), "y".to_string()]
                ),
                (PathBuf::from("C:\\b"), vec!["z".to_string()])
            ]
        );
        assert!(super::groups(&["x"]).is_err());
        assert!(super::groups(&["-C"]).is_err());
    }
}
