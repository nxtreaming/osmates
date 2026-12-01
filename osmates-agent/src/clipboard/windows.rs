// On the resident helper's one thread, whose message-only window listens and owns what it sets (ADR-0045).

use std::borrow::Cow;
use std::ffi::OsString;
use std::fs;
use std::hash::{BuildHasher, Hasher, RandomState};
use std::io;
use std::os::windows::ffi::{OsStrExt, OsStringExt};
use std::path::{Path, PathBuf};
use std::ptr;
use std::thread;
use std::time::{Duration, Instant};

use osmates_agent::clipboard_formats::{self, DibError, DibLayout};
use serde_json::{Value, json};
use sha2::{Digest as _, Sha256};
use windows_sys::Win32::Foundation::{GlobalFree, HANDLE, HWND};
use windows_sys::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, CreateCompatibleDC, CreateDIBSection, DIB_RGB_COLORS,
    DeleteDC, DeleteObject, GdiFlush, SRCCOPY, SelectObject, StretchDIBits,
};
use windows_sys::Win32::Storage::FileSystem::{
    FILE_ATTRIBUTE_DIRECTORY, FILE_ATTRIBUTE_REPARSE_POINT, FindClose, FindFirstFileW,
    FindNextFileW, GetLongPathNameW, GetTempPath2W, WIN32_FIND_DATAW,
};
use windows_sys::Win32::System::DataExchange::{
    AddClipboardFormatListener, CloseClipboard, EmptyClipboard, GetClipboardData,
    GetClipboardOwner, GetClipboardSequenceNumber, IsClipboardFormatAvailable, OpenClipboard,
    RegisterClipboardFormatW, RemoveClipboardFormatListener, SetClipboardData,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Memory::{
    GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalSize, GlobalUnlock,
};
use windows_sys::Win32::System::Ole::{CF_DIBV5, CF_HDROP, CF_UNICODETEXT};
use windows_sys::Win32::UI::Shell::{DragQueryFileW, HDROP};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DestroyWindow, HWND_MESSAGE, RegisterClassW, WNDCLASSW,
};

use super::{MAX_FILE_BYTES, MAX_FILES, MAX_TEXT, Origin, Part, Range, ReadParams, SetParams};
use crate::identity::hex;
use crate::protocol::RpcError;
use crate::service::wide;

// Another program may hold the clipboard for a moment.
const OPEN_RETRIES: Duration = Duration::from_secs(2);
// The DWORD of the origin marker.
const HOST: u32 = 1;
const MAC: u32 = 2;
const DROPEFFECT_COPY: u32 = 1;

pub struct Service {
    window: HWND,
    formats: Formats,
    // Taken before the helper closes the clipboard, so that renders its own reads caused are no change.
    recorded: u32,
    generation: u64,
    snapshot: Option<Snapshot>,
    // What the helper set, from its own bytes: a paste right after a set fails while the helper reads it back.
    written: Option<Raw>,
    folder: PathBuf,
}

struct Formats {
    png: u32,
    origin: u32,
    exclude: u32,
    history: u32,
    cloud: u32,
    drop_effect: u32,
}

// The parts of one generation, read at once and kept for the chunks the host reads.
struct Snapshot {
    origin: Origin,
    concealed: bool,
    text: Option<Measured>,
    image: Option<Image>,
    files: Option<Files>,
}

// A part's size, and its bytes with their SHA-256 when it fits the limits.
struct Measured {
    size: u64,
    content: Option<(Vec<u8>, String)>,
}

struct Image {
    width: u32,
    height: u32,
    pixels: Option<(Vec<u8>, String)>,
}

// The walk's count and bytes, its digest when it stayed inside the limits, and the paths one a line.
struct Files {
    count: u64,
    bytes: u64,
    digest: Option<String>,
    list: (Vec<u8>, String),
}

// What is copied out while the clipboard is open, to be converted once it is closed.
struct Raw {
    origin: Origin,
    concealed: bool,
    text: Option<RawText>,
    dib: Option<RawDib>,
    files: Option<Vec<OsString>>,
}

enum RawText {
    Units(Vec<u16>),
    TooLarge(u64),
}

enum RawDib {
    Bytes(Vec<u8>),
    TooLarge { width: u32, height: u32 },
}

impl Raw {
    // With files on the clipboard, the text and image that describe them are left out.
    fn of(
        origin: Origin,
        concealed: bool,
        files: Option<Vec<OsString>>,
        text: impl FnOnce() -> Option<RawText>,
        dib: impl FnOnce() -> Option<RawDib>,
    ) -> Raw {
        let (text, dib) = if files.is_some() {
            (None, None)
        } else {
            (text(), dib())
        };
        Raw {
            origin,
            concealed,
            text,
            dib,
            files,
        }
    }
}

// Text up to its first null.
fn raw_text(units: impl Iterator<Item = u16> + Clone) -> RawText {
    let units = units.take_while(|&unit| unit != 0);
    let size = clipboard_formats::utf8_size(units.clone());
    if size > MAX_TEXT {
        return RawText::TooLarge(size);
    }
    RawText::Units(units.collect())
}

fn raw_dib(bytes: Cow<'_, [u8]>) -> Option<RawDib> {
    match clipboard_formats::dib_layout(&bytes) {
        Ok(_) => Some(RawDib::Bytes(bytes.into_owned())),
        Err(DibError::TooLarge { width, height }) => Some(RawDib::TooLarge { width, height }),
        Err(DibError::Malformed(_)) => None,
    }
}

impl Service {
    pub fn new() -> io::Result<Service> {
        let class_name = wide("OSMates Clipboard");
        // SAFETY: a null name is this executable.
        let instance = unsafe { GetModuleHandleW(ptr::null()) };
        let class = WNDCLASSW {
            lpfnWndProc: Some(DefWindowProcW),
            hInstance: instance,
            lpszClassName: class_name.as_ptr(),
            ..Default::default()
        };
        // SAFETY: the class and its name outlive the call.
        if unsafe { RegisterClassW(&class) } == 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the class is registered; HWND_MESSAGE makes a window that is never shown.
        let window = unsafe {
            CreateWindowExW(
                0,
                class_name.as_ptr(),
                ptr::null(),
                0,
                0,
                0,
                0,
                0,
                HWND_MESSAGE,
                ptr::null_mut(),
                instance,
                ptr::null(),
            )
        };
        if window.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the window belongs to this thread.
        if unsafe { AddClipboardFormatListener(window) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let register = |name: &str| {
            let name = wide(name);
            // SAFETY: the name outlives the call.
            match unsafe { RegisterClipboardFormatW(name.as_ptr()) } {
                0 => Err(io::Error::last_os_error()),
                format => Ok(format),
            }
        };
        let formats = Formats {
            png: register("PNG")?,
            origin: register("OSMates Clipboard Origin")?,
            exclude: register("ExcludeClipboardContentFromMonitorProcessing")?,
            history: register("CanIncludeInClipboardHistory")?,
            cloud: register("CanUploadToCloudClipboard")?,
            drop_effect: register("Preferred DropEffect")?,
        };
        Ok(Service {
            window,
            formats,
            // SAFETY: no memory requirements.
            recorded: unsafe { GetClipboardSequenceNumber() },
            generation: first_generation(),
            snapshot: None,
            written: None,
            folder: staging_folder()?,
        })
    }

    // A sequence number other than the recorded one is another program's change.
    pub fn notice(&mut self) {
        // SAFETY: no memory requirements.
        let now = unsafe { GetClipboardSequenceNumber() };
        if now != self.recorded {
            self.recorded = now;
            self.generation += 1;
            self.snapshot = None;
            self.written = None;
        }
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
                "sha256": image.pixels.as_ref().map(|(_, sha256)| sha256),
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
                .and_then(|image| image.pixels.as_ref()),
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

    // A PNG before CF_DIBV5, which Word reads badly, as Chromium does.
    pub fn set(&mut self, params: &SetParams, data: &[u8]) -> Result<Value, RpcError> {
        let bytes = |range: Range| {
            data.get(range.offset as usize..(range.offset + range.length) as usize)
                .ok_or_else(|| RpcError::invalid_params("a range runs past the bytes"))
        };
        let memory = |result: io::Result<Global>| {
            result.map_err(|error| RpcError::system("cannot make the clipboard's memory", &error))
        };
        let mut memories = Vec::new();
        let mut dib = None;
        if let Some(image) = params.image {
            let pixels = bytes(image.range())?;
            if let Some(png) = params.png {
                memories.push((self.formats.png, memory(Global::new(bytes(png)?))?));
            }
            let bytes = clipboard_formats::dibv5_from_bgra(image.width, image.height, pixels);
            memories.push((u32::from(CF_DIBV5), memory(Global::new(&bytes))?));
            dib = Some(bytes);
        }
        let mut units = None;
        if let Some(text) = params.text {
            let text = std::str::from_utf8(bytes(text)?)
                .map_err(|_| RpcError::invalid_params("the text is not UTF-8"))?;
            let text: Vec<u16> = text.encode_utf16().collect();
            let bytes: Vec<u8> = text
                .iter()
                .copied()
                .chain([0])
                .flat_map(u16::to_le_bytes)
                .collect();
            memories.push((u32::from(CF_UNICODETEXT), memory(Global::new(&bytes))?));
            units = Some(text);
        }
        if let Some(files) = &params.files {
            let paths: Vec<Vec<u16>> = files
                .iter()
                .map(|path| path.encode_utf16().collect())
                .collect();
            memories.push((
                u32::from(CF_HDROP),
                memory(Global::new(&clipboard_formats::dropfiles(&paths)))?,
            ));
            memories.push((
                self.formats.drop_effect,
                memory(Global::new(&DROPEFFECT_COPY.to_le_bytes()))?,
            ));
        }
        let (origin, marker) = if params.origin == Origin::Mac {
            (Origin::Mac, MAC)
        } else {
            (Origin::Host, HOST)
        };
        memories.push((
            self.formats.origin,
            memory(Global::new(&marker.to_le_bytes()))?,
        ));
        memories.push((
            self.formats.cloud,
            memory(Global::new(&0u32.to_le_bytes()))?,
        ));
        if params.concealed {
            memories.push((
                self.formats.exclude,
                memory(Global::new(&0u32.to_le_bytes()))?,
            ));
        }
        self.open()?;
        let outcome = put(memories);
        // After the close, whose synthesized formats move it, and before the owner: a later change moves it again.
        // SAFETY: no memory requirements; this thread has the clipboard open until it closes it.
        let owned = unsafe {
            CloseClipboard();
            let number = GetClipboardSequenceNumber();
            let owned = GetClipboardOwner() == self.window;
            if owned {
                self.recorded = number;
            }
            owned
        };
        self.generation += 1;
        self.snapshot = None;
        self.written = None;
        outcome.map_err(|error| RpcError::system("cannot set the clipboard", &error))?;
        if owned {
            let files = params
                .files
                .as_ref()
                .filter(|files| !files.is_empty())
                .map(|files| files.iter().map(OsString::from).collect());
            self.written = Some(Raw::of(
                origin,
                params.concealed,
                files,
                || units.map(|units| raw_text(units.into_iter())),
                || dib.and_then(|dib| raw_dib(Cow::Owned(dib))),
            ));
        }
        if let Some(files) = &params.files {
            self.prune(files);
        }
        Ok(json!({ "sequence": self.generation }))
    }

    fn ensure(&mut self) -> Result<(), RpcError> {
        self.notice();
        if self.snapshot.is_none()
            && let Some(written) = self.written.take()
        {
            self.snapshot = Some(convert(written));
        }
        if self.snapshot.is_none() {
            self.open()?;
            // SAFETY: no memory requirements; this thread has the clipboard open.
            if unsafe { GetClipboardSequenceNumber() } != self.recorded {
                self.generation += 1;
            }
            let raw = self.raw();
            // SAFETY: as above. While the clipboard is open only a render this read caused can move the number.
            unsafe {
                self.recorded = GetClipboardSequenceNumber();
                CloseClipboard();
            }
            self.snapshot = Some(convert(raw));
        }
        Ok(())
    }

    fn open(&self) -> Result<(), RpcError> {
        let deadline = Instant::now() + OPEN_RETRIES;
        loop {
            // SAFETY: the window belongs to this thread; it owns the clipboard after an EmptyClipboard.
            if unsafe { OpenClipboard(self.window) } != 0 {
                return Ok(());
            }
            let error = io::Error::last_os_error();
            if Instant::now() >= deadline {
                return Err(RpcError::system("cannot open the clipboard", &error));
            }
            thread::sleep(Duration::from_millis(50));
        }
    }

    // While the clipboard is open.
    fn raw(&self) -> Raw {
        let origin = match dword(self.formats.origin) {
            Some(HOST) => Origin::Host,
            Some(MAC) => Origin::Mac,
            _ => Origin::Guest,
        };
        let concealed = available(self.formats.exclude) || dword(self.formats.history) == Some(0);
        let files = available(u32::from(CF_HDROP)).then(dropped_files).flatten();
        let text = || {
            available(u32::from(CF_UNICODETEXT))
                .then(|| {
                    with_data(u32::from(CF_UNICODETEXT), |bytes| {
                        raw_text(
                            bytes
                                .as_chunks::<2>()
                                .0
                                .iter()
                                .map(|pair| u16::from_le_bytes(*pair)),
                        )
                    })
                })
                .flatten()
        };
        let dib = || {
            available(u32::from(CF_DIBV5))
                .then(|| with_data(u32::from(CF_DIBV5), |bytes| raw_dib(Cow::Borrowed(bytes))))
                .flatten()
                .flatten()
        };
        Raw::of(origin, concealed, files, text, dib)
    }

    // remove_dir_all removes a junction or a link, never what it names.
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

impl Drop for Service {
    fn drop(&mut self) {
        // SAFETY: the window belongs to this thread.
        unsafe {
            RemoveClipboardFormatListener(self.window);
            DestroyWindow(self.window);
        }
    }
}

// Below 2^53, so the host's JSON reads every sequence exactly, and at random, so that no two helpers, nor two runs of
// the agent, give one sequence to different content.
fn first_generation() -> u64 {
    // RandomState's keys come from the system's random source.
    1 + (RandomState::new().build_hasher().finish() >> 12)
}

fn convert(raw: Raw) -> Snapshot {
    let text = raw.text.map(|text| match text {
        RawText::TooLarge(size) => Measured {
            size,
            content: None,
        },
        RawText::Units(units) => {
            let bytes = String::from_utf16_lossy(&units).into_bytes();
            let size = bytes.len() as u64;
            Measured {
                size,
                content: (size <= MAX_TEXT).then(|| digested(bytes)),
            }
        }
    });
    let image = raw.dib.and_then(|dib| match dib {
        RawDib::TooLarge { width, height } => Some(Image {
            width,
            height,
            pixels: None,
        }),
        RawDib::Bytes(bytes) => {
            let layout = clipboard_formats::dib_layout(&bytes).ok()?;
            let pixels = if layout.alpha {
                clipboard_formats::bgra_from_dib(&bytes, &layout)
            } else {
                drawn(&bytes, &layout)?
            };
            Some(Image {
                width: layout.width,
                height: layout.height,
                pixels: Some(digested(pixels)),
            })
        }
    });
    Snapshot {
        origin: raw.origin,
        concealed: raw.concealed,
        text,
        image,
        files: raw.files.map(|paths| walk(&paths)),
    }
}

fn digested(bytes: Vec<u8>) -> (Vec<u8>, String) {
    let sha256 = hex(&Sha256::digest(&bytes));
    (bytes, sha256)
}

// A DIB without alpha, drawn into a top-down 32-bit DIB section, and opaque.
fn drawn(dib: &[u8], layout: &DibLayout) -> Option<Vec<u8>> {
    let (width, height) = (layout.width as i32, layout.height as i32);
    let info = BITMAPINFO {
        bmiHeader: BITMAPINFOHEADER {
            biSize: size_of::<BITMAPINFOHEADER>() as u32,
            biWidth: width,
            biHeight: -height,
            biPlanes: 1,
            biBitCount: 32,
            biCompression: BI_RGB,
            ..Default::default()
        },
        ..Default::default()
    };
    // SAFETY: a memory DC of the screen, deleted below.
    let dc = unsafe { CreateCompatibleDC(ptr::null_mut()) };
    if dc.is_null() {
        return None;
    }
    let mut bits = ptr::null_mut();
    // SAFETY: `info` describes the section; `bits` receives its pixels, which the section owns.
    let section =
        unsafe { CreateDIBSection(dc, &info, DIB_RGB_COLORS, &mut bits, ptr::null_mut(), 0) };
    let pixels = (!section.is_null()).then(|| {
        // SAFETY: the section stays selected while GDI draws; dib_layout checked that the pixels fit in `dib`.
        unsafe {
            let previous = SelectObject(dc, section);
            let lines = StretchDIBits(
                dc,
                0,
                0,
                width,
                height,
                0,
                0,
                width,
                height,
                dib.as_ptr().add(layout.offset).cast(),
                dib.as_ptr().cast(),
                DIB_RGB_COLORS,
                SRCCOPY,
            );
            GdiFlush();
            let copy = (lines != 0).then(|| {
                std::slice::from_raw_parts(
                    bits.cast::<u8>(),
                    layout.width as usize * layout.height as usize * 4,
                )
                .to_vec()
            });
            SelectObject(dc, previous);
            DeleteObject(section);
            copy
        }
    });
    // SAFETY: the DC was created above.
    unsafe { DeleteDC(dc) };
    let mut pixels = pixels.flatten()?;
    clipboard_formats::make_opaque(&mut pixels);
    Some(pixels)
}

// Name surrogates are not followed; OneDrive's placeholders count as files. A walk that stops at the limits, or at
// an item it cannot list, gives no digest.
fn walk(paths: &[OsString]) -> Files {
    let mut pending: Vec<(PathBuf, Option<WIN32_FIND_DATAW>)> = paths
        .iter()
        .rev()
        .map(|path| (PathBuf::from(path), None))
        .collect();
    let (mut count, mut bytes) = (0u64, 0u64);
    let mut hasher = Sha256::new();
    let mut whole = true;
    while let Some((path, found)) = pending.pop() {
        count += 1;
        let Some(data) = found.or_else(|| find(&path)) else {
            whole = false;
            break;
        };
        let attributes = data.dwFileAttributes;
        let link = attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
            && clipboard_formats::is_name_surrogate(data.dwReserved0);
        let folder = attributes & FILE_ATTRIBUTE_DIRECTORY != 0;
        let size = (u64::from(data.nFileSizeHigh) << 32) | u64::from(data.nFileSizeLow);
        let written = (u64::from(data.ftLastWriteTime.dwHighDateTime) << 32)
            | u64::from(data.ftLastWriteTime.dwLowDateTime);
        if !folder && !link {
            bytes += size;
        }
        hasher.update(format!("{}\t{size}\t{written}\n", path.display()).as_bytes());
        if count > MAX_FILES as u64 || bytes > MAX_FILE_BYTES {
            whole = false;
            break;
        }
        if folder && !link {
            let Some(entries) = entries(&path) else {
                whole = false;
                break;
            };
            for (name, data) in entries {
                pending.push((path.join(name), Some(data)));
            }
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

// FindFirstFileW takes a path past MAX_PATH only in its extended form.
fn extended(path: &Path) -> Vec<u16> {
    let units: Vec<u16> = path.as_os_str().encode_wide().collect();
    let mut name = clipboard_formats::extended_path(&units);
    name.push(0);
    name
}

fn find(path: &Path) -> Option<WIN32_FIND_DATAW> {
    let name = extended(path);
    let mut data = WIN32_FIND_DATAW::default();
    // SAFETY: the name and `data` outlive the call; the handle is closed below.
    let handle = unsafe { FindFirstFileW(name.as_ptr(), &mut data) };
    if handle == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE {
        return None;
    }
    // SAFETY: FindFirstFileW opened the handle.
    unsafe { FindClose(handle) };
    Some(data)
}

// A folder's entries, without . and ..
fn entries(folder: &Path) -> Option<Vec<(OsString, WIN32_FIND_DATAW)>> {
    let pattern = extended(&folder.join("*"));
    let mut data = WIN32_FIND_DATAW::default();
    // SAFETY: the pattern and `data` outlive the call; the handle is closed below.
    let handle = unsafe { FindFirstFileW(pattern.as_ptr(), &mut data) };
    if handle == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE {
        return None;
    }
    let mut entries = Vec::new();
    loop {
        let length = data
            .cFileName
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(data.cFileName.len());
        let name = OsString::from_wide(&data.cFileName[..length]);
        if name != "." && name != ".." {
            entries.push((name, data));
        }
        // SAFETY: the handle is open.
        if unsafe { FindNextFileW(handle, &mut data) } == 0 {
            break;
        }
    }
    // SAFETY: FindFirstFileW opened the handle.
    unsafe { FindClose(handle) };
    Some(entries)
}

// The user's %TEMP%\OSMates Clipboard, where the files the host copies in are unpacked.
fn staging_folder() -> io::Result<PathBuf> {
    let mut buffer = vec![0u16; 32768];
    // SAFETY: the buffer holds its length in units.
    let length = unsafe { GetTempPath2W(buffer.len() as u32, buffer.as_mut_ptr()) } as usize;
    if length == 0 || length > buffer.len() {
        return Err(io::Error::last_os_error());
    }
    let folder = PathBuf::from(OsString::from_wide(&buffer[..length])).join("OSMates Clipboard");
    fs::create_dir_all(&folder)?;
    // %TEMP% names a profile folder by its 8.3 name when the user's name is long.
    let path: Vec<u16> = folder.as_os_str().encode_wide().chain([0]).collect();
    // SAFETY: the path ends in a null and the buffer holds its length in units.
    let length =
        unsafe { GetLongPathNameW(path.as_ptr(), buffer.as_mut_ptr(), buffer.len() as u32) }
            as usize;
    if length == 0 || length > buffer.len() {
        return Err(io::Error::last_os_error());
    }
    Ok(PathBuf::from(OsString::from_wide(&buffer[..length])))
}

// While the clipboard is open.
fn available(format: u32) -> bool {
    // SAFETY: no memory requirements.
    unsafe { IsClipboardFormatAvailable(format) != 0 }
}

// The bytes of a format, while the clipboard is open; a program that renders late answers before this returns.
fn with_data<T>(format: u32, read: impl FnOnce(&[u8]) -> T) -> Option<T> {
    // SAFETY: the clipboard is open; the memory stays locked while `read` looks at it.
    unsafe {
        let handle = GetClipboardData(format);
        if handle.is_null() {
            return None;
        }
        let size = GlobalSize(handle);
        let pointer = GlobalLock(handle);
        if pointer.is_null() {
            return None;
        }
        let value = read(std::slice::from_raw_parts(pointer.cast::<u8>(), size));
        GlobalUnlock(handle);
        Some(value)
    }
}

fn dword(format: u32) -> Option<u32> {
    if !available(format) {
        return None;
    }
    with_data(format, |bytes| {
        bytes
            .get(..4)
            .map(|word| u32::from_le_bytes([word[0], word[1], word[2], word[3]]))
    })
    .flatten()
}

fn dropped_files() -> Option<Vec<OsString>> {
    // SAFETY: the clipboard is open; CF_HDROP's memory is an HDROP.
    unsafe {
        let drop: HDROP = GetClipboardData(u32::from(CF_HDROP));
        if drop.is_null() {
            return None;
        }
        let paths = hdrop_paths(drop);
        (!paths.is_empty()).then_some(paths)
    }
}

// SAFETY: `drop` is an HDROP, of the clipboard or of a drag (ADR-0043).
pub(crate) unsafe fn hdrop_paths(drop: HDROP) -> Vec<OsString> {
    // SAFETY: as above.
    unsafe {
        let count = DragQueryFileW(drop, u32::MAX, ptr::null_mut(), 0);
        let mut paths = Vec::with_capacity(count as usize);
        for index in 0..count {
            let length = DragQueryFileW(drop, index, ptr::null_mut(), 0);
            let mut path = vec![0u16; length as usize + 1];
            let copied = DragQueryFileW(drop, index, path.as_mut_ptr(), path.len() as u32);
            path.truncate(copied as usize);
            paths.push(OsString::from_wide(&path));
        }
        paths
    }
}

// A file or folder of a drag, measured as the clipboard's files are (ADR-0043): whether it is a folder, then the
// count and the bytes of the walk.
pub(crate) fn measure(path: &OsString) -> (bool, u64, u64) {
    let folder = find(Path::new(path)).is_some_and(|data| {
        let link = data.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT != 0
            && clipboard_formats::is_name_surrogate(data.dwReserved0);
        data.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY != 0 && !link
    });
    let files = walk(std::slice::from_ref(path));
    (folder, files.count, files.bytes)
}

// Memory that the clipboard owns once SetClipboardData takes it, and that is freed otherwise.
struct Global(HANDLE);

impl Global {
    fn new(bytes: &[u8]) -> io::Result<Global> {
        // SAFETY: no memory requirements; Drop frees it unless the clipboard takes it.
        let memory = Global(unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes.len().max(1)) });
        if memory.0.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the memory holds at least `bytes.len()` bytes, and stays locked while they are copied in.
        unsafe {
            let target = GlobalLock(memory.0);
            if target.is_null() {
                return Err(io::Error::last_os_error());
            }
            ptr::copy_nonoverlapping(bytes.as_ptr(), target.cast(), bytes.len());
            GlobalUnlock(memory.0);
        }
        Ok(memory)
    }
}

impl Drop for Global {
    fn drop(&mut self) {
        // SAFETY: the memory came from GlobalAlloc and the clipboard did not take it.
        unsafe { GlobalFree(self.0) };
    }
}

fn put(memories: Vec<(u32, Global)>) -> io::Result<()> {
    // SAFETY: this thread has the clipboard open.
    if unsafe { EmptyClipboard() } == 0 {
        return Err(io::Error::last_os_error());
    }
    for (format, memory) in memories {
        // SAFETY: as above; the clipboard owns the memory once it takes it.
        if unsafe { SetClipboardData(format, memory.0) }.is_null() {
            return Err(io::Error::last_os_error());
        }
        std::mem::forget(memory);
    }
    Ok(())
}

#[cfg(test)]
pub(crate) mod tests;
