// The shell thread: the apps folder, icons and ShellExecuteEx want a pumping apartment, and a read takes seconds.

use std::collections::HashMap;
use std::io;
use std::marker::PhantomData;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::ptr;
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use windows::Win32::Foundation::{PROPERTYKEY, SIZE};
use windows::Win32::System::Com::{COINIT_APARTMENTTHREADED, CoInitializeEx, CoUninitialize};
use windows::Win32::UI::Shell::{
    BHID_EnumItems, FOLDERID_AppsFolder, IEnumShellItems, IShellItem, IShellItem2,
    IShellItemImageFactory, KF_FLAG_DEFAULT, SHCreateItemInKnownFolder, SHGetKnownFolderItem,
    SIGDN_NORMALDISPLAY, SIGDN_PARENTRELATIVEPARSING, SIIGBF_ICONONLY,
};
use windows::core::{HSTRING, Interface};
use windows_sys::Win32::Foundation::{HANDLE, INVALID_HANDLE_VALUE, WAIT_FAILED, WAIT_OBJECT_0};
use windows_sys::Win32::Graphics::Gdi::{
    BI_RGB, BITMAP, BITMAPINFO, BITMAPINFOHEADER, CreateCompatibleDC, DIB_RGB_COLORS, DeleteDC,
    DeleteObject, GetDIBits, GetObjectW, HBITMAP,
};
use windows_sys::Win32::Storage::FileSystem::{
    FILE_NOTIFY_CHANGE_DIR_NAME, FILE_NOTIFY_CHANGE_FILE_NAME, FILE_NOTIFY_CHANGE_LAST_WRITE,
    FindCloseChangeNotification, FindFirstChangeNotificationW, FindNextChangeNotification,
};
use windows_sys::Win32::System::Com::CoTaskMemFree;
use windows_sys::Win32::System::Threading::{CreateEventW, INFINITE, ResetEvent, SetEvent};
use windows_sys::Win32::UI::Shell::{
    FOLDERID_CommonPrograms, FOLDERID_Programs, FOLDERID_Windows, SEE_MASK_FLAG_NO_UI,
    SEE_MASK_NOASYNC, SHELLEXECUTEINFOW, SHGetKnownFolderPath, ShellExecuteExW,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    DispatchMessageW, MSG, MWMO_INPUTAVAILABLE, MsgWaitForMultipleObjectsEx, PM_REMOVE,
    PeekMessageW, QS_ALLINPUT, SW_SHOWNORMAL, TranslateMessage,
};

use super::{
    App, AppList, FILE_EXPLORER, Found, ICON_BYTES, ICON_SIDE, fitted_icon, icon_hash, kept,
    launches,
};
use crate::protocol::RpcError;

// While a list call is parked the apps folder is read this often, as installing a packaged app changes no folder.
const REREAD: Duration = Duration::from_secs(60);
// An installer writes several shortcuts; the list is read once they have been still this long.
const SETTLE: Duration = Duration::from_secs(2);
// An app's icon is drawn again at a read this long after it was drawn, as an update may change it.
const ICON_FRESH: Duration = Duration::from_secs(600);
const MAX_ITEMS: usize = 4096;
// PKEY_Link_TargetParsingPath.
const TARGET: PROPERTYKEY = PROPERTYKEY {
    fmtid: windows::core::GUID::from_u128(0xb9b4b3fc_2b51_4a42_b5d8_324146afcf25),
    pid: 2,
};

pub enum Job {
    List,
    // Whether a list call is parked, which has the thread read again on a change or every minute.
    Watch(bool),
    Icon { call: u64, id: String },
    Open { call: u64, id: String },
}

pub enum Done {
    // After every read.
    Listed(AppList),
    Failed(RpcError),
    Answer(u64, Result<(Value, Vec<u8>), RpcError>),
}

pub struct Shell {
    jobs: Sender<Job>,
    wake: Arc<OwnedHandle>,
    done: Arc<Mutex<Vec<Done>>>,
    thread: thread::JoinHandle<()>,
}

impl Shell {
    // `notify` runs on the shell thread after each answer it leaves for `take`.
    pub fn start(notify: impl Fn() + Send + 'static) -> io::Result<Shell> {
        // SAFETY: a manual-reset, unsignalled, unnamed event, owned below.
        let event = unsafe { CreateEventW(ptr::null(), 1, 0, ptr::null()) };
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the event was just made and is owned only here.
        let wake = Arc::new(unsafe { OwnedHandle::from_raw_handle(event) });
        let done = Arc::new(Mutex::new(Vec::new()));
        let (jobs, received) = mpsc::channel();
        let (thread_wake, thread_done) = (Arc::clone(&wake), Arc::clone(&done));
        let thread = thread::Builder::new()
            .name("shell".into())
            .stack_size(8 << 20)
            .spawn(move || {
                Apps {
                    done: thread_done,
                    notify: Box::new(notify),
                    list: None,
                    items: HashMap::new(),
                    icons: HashMap::new(),
                    last_read: None,
                    changed: None,
                    watched: false,
                }
                .serve(&received, &thread_wake)
            })?;
        Ok(Shell {
            jobs,
            wake,
            done,
            thread,
        })
    }

    pub fn send(&self, job: Job) {
        if self.jobs.send(job).is_ok() {
            // SAFETY: the event is open while `self` holds it.
            unsafe { SetEvent(self.wake.as_raw_handle()) };
        }
    }

    // False once the thread has ended, which leaves its jobs unanswered.
    pub fn alive(&self) -> bool {
        !self.thread.is_finished()
    }

    pub fn take(&self) -> Vec<Done> {
        std::mem::take(
            &mut *self
                .done
                .lock()
                .expect("the shell's lock is never poisoned"),
        )
    }
}

struct Icon {
    hash: String,
    drawn: Instant,
}

struct Apps {
    done: Arc<Mutex<Vec<Done>>>,
    notify: Box<dyn Fn() + Send>,
    list: Option<AppList>,
    // The last read's items, which draw `apps/icon` as they drew the list's hashes.
    items: HashMap<String, IShellItem>,
    icons: HashMap<String, Icon>,
    last_read: Option<Instant>,
    // The first change to the Start menu's folders since the last read.
    changed: Option<Instant>,
    watched: bool,
}

impl Apps {
    fn serve(mut self, jobs: &Receiver<Job>, wake: &OwnedHandle) {
        let _apartment = Apartment::single();
        let changes = Changes::watch();
        loop {
            let now = Instant::now();
            let due = self.watched.then(|| {
                let reread = self.last_read.map_or(now, |last| last + REREAD);
                self.changed
                    .map_or(reread, |changed| reread.min(changed + SETTLE))
            });
            let milliseconds = due.map_or(INFINITE, |due| {
                due.saturating_duration_since(now).as_millis().min(60_000) as u32
            });
            let mut handles = vec![wake.as_raw_handle()];
            handles.extend(changes.0.iter().copied());
            // SAFETY: the handles are open.
            let waited = unsafe {
                MsgWaitForMultipleObjectsEx(
                    handles.len() as u32,
                    handles.as_ptr(),
                    milliseconds,
                    QS_ALLINPUT,
                    MWMO_INPUTAVAILABLE,
                )
            };
            if waited == WAIT_FAILED {
                let error = io::Error::last_os_error();
                self.report(Done::Failed(RpcError::system(
                    "the shell thread cannot wait",
                    &error,
                )));
                return;
            }
            let index = waited.wrapping_sub(WAIT_OBJECT_0) as usize;
            let mut asked = false;
            if index == 0 {
                // SAFETY: the event is open. Reset before the jobs are taken, so a later one sets it again.
                unsafe { ResetEvent(wake.as_raw_handle()) };
                loop {
                    match jobs.try_recv() {
                        Ok(Job::List) => asked = true,
                        Ok(Job::Watch(watched)) => self.watched = watched,
                        Ok(Job::Icon { call, id }) => {
                            let outcome = self.icon(&id);
                            self.report(Done::Answer(call, outcome));
                        }
                        Ok(Job::Open { call, id }) => {
                            let outcome = self.open(&id).map(|()| (json!({}), Vec::new()));
                            self.report(Done::Answer(call, outcome));
                        }
                        Err(TryRecvError::Empty) => break,
                        Err(TryRecvError::Disconnected) => return,
                    }
                }
            } else if index < handles.len() {
                // SAFETY: the handle is an open change notification.
                unsafe { FindNextChangeNotification(handles[index]) };
                self.changed.get_or_insert(now);
            } else if index == handles.len() {
                pump();
            }
            let now = Instant::now();
            if asked || due.is_some_and(|due| now >= due) {
                let _ = self.read();
            }
        }
    }

    fn report(&self, done: Done) {
        self.done
            .lock()
            .expect("the shell's lock is never poisoned")
            .push(done);
        (self.notify)();
    }

    // Each read reports its list, or why there is none.
    fn read(&mut self) -> Result<(), RpcError> {
        let now = Instant::now();
        self.last_read = Some(now);
        self.changed = None;
        let found = match enumerate() {
            Ok(found) => found,
            Err(error) => {
                let error = RpcError::failed(format!("cannot read the Start menu's apps: {error}"));
                self.report(Done::Failed(error.clone()));
                return Err(error);
            }
        };
        let mut icons = HashMap::new();
        let mut items = HashMap::new();
        let mut apps = Vec::new();
        let mut targets = Vec::new();
        for found in kept(found) {
            if let Some(target) = found.target {
                targets.push((target, found.id.clone()));
            }
            let icon = match self.icons.remove(&found.id) {
                Some(icon) if now < icon.drawn + ICON_FRESH => icon,
                _ => Icon {
                    hash: icon_hash(&draw(&found.item)),
                    drawn: Instant::now(),
                },
            };
            apps.push(App {
                icon: icon.hash.clone(),
                id: found.id.clone(),
                name: found.name,
            });
            icons.insert(found.id.clone(), icon);
            items.insert(found.id, found.item);
        }
        self.icons = icons;
        self.items = items;
        let list = AppList::new(apps, targets);
        self.list = Some(list.clone());
        self.report(Done::Listed(list));
        Ok(())
    }

    // Only an app of the list; the first call reads it.
    fn listed(&mut self, id: &str, again: bool) -> Result<bool, RpcError> {
        if self.list.is_none() || (again && !self.list.as_ref().is_some_and(|list| list.has(id))) {
            self.read()?;
        }
        Ok(self.list.as_ref().is_some_and(|list| list.has(id)))
    }

    // Drawn again each time; a hash that changed is the list's from now on.
    fn icon(&mut self, id: &str) -> Result<(Value, Vec<u8>), RpcError> {
        if !self.listed(id, false)? {
            return Err(not_listed());
        }
        let item = self.items.get(id).cloned().or_else(|| {
            // SAFETY: the thread is in an apartment; the item is released as it drops.
            unsafe {
                SHCreateItemInKnownFolder(&FOLDERID_AppsFolder, KF_FLAG_DEFAULT, &HSTRING::from(id))
            }
            .ok()
        });
        let pixels = item.map_or_else(|| vec![0; ICON_BYTES], |item| draw(&item));
        let hash = icon_hash(&pixels);
        if let Some(list) = &self.list
            && list.apps.iter().any(|app| app.id == id && app.icon != hash)
        {
            let apps = list
                .apps
                .iter()
                .cloned()
                .map(|mut app| {
                    if app.id == id {
                        app.icon.clone_from(&hash);
                    }
                    app
                })
                .collect();
            let list = AppList::new(apps, list.targets.clone());
            self.icons.insert(
                id.to_string(),
                Icon {
                    hash: hash.clone(),
                    drawn: Instant::now(),
                },
            );
            self.list = Some(list.clone());
            self.report(Done::Listed(list));
        }
        Ok((
            json!({ "width": ICON_SIDE, "height": ICON_SIDE, "icon": hash }),
            pixels,
        ))
    }

    // An app installed since the last read is read in before it is refused.
    fn open(&mut self, id: &str) -> Result<(), RpcError> {
        if !self.listed(id, true)? {
            return Err(not_listed());
        }
        let file: Vec<u16> = format!(r"shell:AppsFolder\{id}")
            .encode_utf16()
            .chain([0])
            .collect();
        let mut info = SHELLEXECUTEINFOW {
            cbSize: size_of::<SHELLEXECUTEINFOW>() as u32,
            fMask: SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI,
            lpFile: file.as_ptr(),
            nShow: SW_SHOWNORMAL,
            ..Default::default()
        };
        // SAFETY: `info` says its size, and `file` outlives the call.
        if unsafe { ShellExecuteExW(&mut info) } == 0 {
            return Err(RpcError::system(
                "cannot open the app",
                &io::Error::last_os_error(),
            ));
        }
        Ok(())
    }
}

fn not_listed() -> RpcError {
    RpcError::invalid_params("no app of the Start menu has that id")
}

fn pump() {
    let mut message = MSG::default();
    // SAFETY: `message` is valid; the thread's windows are COM's.
    while unsafe { PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) } != 0 {
        // SAFETY: as above.
        unsafe {
            TranslateMessage(&message);
            DispatchMessageW(&message);
        }
    }
}

fn enumerate() -> windows::core::Result<Vec<Found<IShellItem>>> {
    let mut found = Vec::new();
    let mut scanned = 0;
    // SAFETY: the thread is in an apartment; the objects are released as they drop.
    unsafe {
        let folder: IShellItem = SHGetKnownFolderItem(&FOLDERID_AppsFolder, KF_FLAG_DEFAULT, None)?;
        let items: IEnumShellItems = folder.BindToHandler(None, &BHID_EnumItems)?;
        while scanned < MAX_ITEMS {
            let mut batch: [Option<IShellItem>; 32] = Default::default();
            let mut fetched = 0;
            items.Next(&mut batch, Some(&mut fetched))?;
            if fetched == 0 {
                break;
            }
            scanned += fetched as usize;
            for item in batch.into_iter().take(fetched as usize).flatten() {
                let Ok(id) = item.GetDisplayName(SIGDN_PARENTRELATIVEPARSING) else {
                    continue;
                };
                let id = taken(id.0);
                let mut shortcut = None;
                if !launches(&id, || {
                    shortcut = target(&item);
                    shortcut.clone()
                }) {
                    continue;
                }
                if id == FILE_EXPLORER {
                    shortcut = known_folder_path(&FOLDERID_Windows)
                        .map(|windows| format!(r"{windows}\explorer.exe"));
                }
                let name = item
                    .GetDisplayName(SIGDN_NORMALDISPLAY)
                    .map(|name| taken(name.0))
                    .unwrap_or_default();
                found.push(Found {
                    id,
                    name,
                    item,
                    target: shortcut,
                });
            }
        }
    }
    Ok(found)
}

// The path a shortcut that names its own AppUserModelID points at.
fn target(item: &IShellItem) -> Option<String> {
    // SAFETY: the thread is in an apartment; the string is freed by `taken`.
    unsafe {
        let item: IShellItem2 = item.cast().ok()?;
        let path = item.GetString(&TARGET).ok()?;
        Some(taken(path.0))
    }
}

// Transparent when the shell draws no icon.
fn draw(item: &IShellItem) -> Vec<u8> {
    // SAFETY: the thread is in an apartment; the bitmap is deleted below.
    let drawn = unsafe {
        item.cast::<IShellItemImageFactory>().and_then(|factory| {
            factory.GetImage(
                SIZE {
                    cx: ICON_SIDE as i32,
                    cy: ICON_SIDE as i32,
                },
                SIIGBF_ICONONLY,
            )
        })
    };
    let Ok(bitmap) = drawn else {
        return vec![0; ICON_BYTES];
    };
    let pixels = bitmap_pixels(bitmap.0);
    // SAFETY: the bitmap is the factory's gift to the caller, selected into no device context.
    unsafe { DeleteObject(bitmap.0) };
    match pixels {
        Some((pixels, width, height)) => fitted_icon(&pixels, width, height),
        None => vec![0; ICON_BYTES],
    }
}

// A bitmap's pixels as 32-bit BGRA, top row first.
fn bitmap_pixels(bitmap: HBITMAP) -> Option<(Vec<u8>, usize, usize)> {
    let mut info = BITMAP::default();
    // SAFETY: `info` holds a BITMAP.
    let read = unsafe { GetObjectW(bitmap, size_of::<BITMAP>() as i32, (&raw mut info).cast()) };
    let (width, height) = (info.bmWidth, info.bmHeight.abs());
    if read == 0 || !(1..=1024).contains(&width) || !(1..=1024).contains(&height) {
        return None;
    }
    let mut header = BITMAPINFO {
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
    let mut pixels = vec![0u8; width as usize * height as usize * 4];
    // SAFETY: the buffer holds `height` rows of `width` 32-bit pixels; the device context is deleted below.
    let rows = unsafe {
        let context = CreateCompatibleDC(ptr::null_mut());
        let rows = GetDIBits(
            context,
            bitmap,
            0,
            height as u32,
            pixels.as_mut_ptr().cast(),
            &mut header,
            DIB_RGB_COLORS,
        );
        DeleteDC(context);
        rows
    };
    (rows == height).then_some((pixels, width as usize, height as usize))
}

// Change notifications of the person's and everyone's Start menu programs.
struct Changes(Vec<HANDLE>);

impl Changes {
    fn watch() -> Changes {
        let handles = [FOLDERID_Programs, FOLDERID_CommonPrograms]
            .iter()
            .filter_map(known_folder_path)
            .filter_map(|path| {
                let path: Vec<u16> = path.encode_utf16().chain([0]).collect();
                // SAFETY: the path is terminated; the handle is closed as `Changes` drops.
                let handle = unsafe {
                    FindFirstChangeNotificationW(
                        path.as_ptr(),
                        1,
                        FILE_NOTIFY_CHANGE_FILE_NAME
                            | FILE_NOTIFY_CHANGE_DIR_NAME
                            | FILE_NOTIFY_CHANGE_LAST_WRITE,
                    )
                };
                (handle != INVALID_HANDLE_VALUE && !handle.is_null()).then_some(handle)
            })
            .collect();
        Changes(handles)
    }
}

impl Drop for Changes {
    fn drop(&mut self) {
        for handle in self.0.drain(..) {
            // SAFETY: each handle came from FindFirstChangeNotificationW and is closed once.
            unsafe { FindCloseChangeNotification(handle) };
        }
    }
}

pub fn known_folder_path(id: &windows_sys::core::GUID) -> Option<String> {
    let mut path = ptr::null_mut();
    // SAFETY: the path is freed by `taken`, also when the call fails and leaves it null.
    let result =
        unsafe { SHGetKnownFolderPath(id, KF_FLAG_DEFAULT.0 as _, ptr::null_mut(), &mut path) };
    // SAFETY: as above.
    let text = unsafe { taken(path) };
    (result == 0).then_some(text)
}

// SAFETY: `text` is null or a terminated string from CoTaskMemAlloc that nothing else frees, as the shell's are.
pub unsafe fn taken(text: *mut u16) -> String {
    if text.is_null() {
        return String::new();
    }
    // SAFETY: the string is terminated.
    let length = (0..)
        .take_while(|&index| unsafe { *text.add(index) } != 0)
        .count();
    // SAFETY: as above.
    let value = String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(text, length) });
    // SAFETY: the caller gave the string up.
    unsafe { CoTaskMemFree(text.cast()) };
    value
}

// None when the thread already has another apartment, which then serves.
pub struct Apartment(PhantomData<*const ()>);

impl Apartment {
    pub fn single() -> Option<Apartment> {
        // SAFETY: no memory requirements; Drop pairs it with CoUninitialize on this thread.
        unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED) }
            .ok()
            .ok()?;
        Some(Apartment(PhantomData))
    }
}

impl Drop for Apartment {
    fn drop(&mut self) {
        // SAFETY: single() joined the apartment on this thread, which the type cannot leave.
        unsafe { CoUninitialize() };
    }
}
