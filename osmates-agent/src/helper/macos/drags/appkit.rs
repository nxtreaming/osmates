// AppKit through the Objective-C runtime's C functions, as objc2 cannot be a dependency (ADR-0045 point 12).

use std::cell::RefCell;
use std::collections::{HashMap, VecDeque};
use std::ffi::{CStr, c_void};
use std::path::Path;
use std::sync::{Arc, Mutex, OnceLock, mpsc};

use super::{Display, Event, Frame, Surface, effect};
use crate::cf::{self, Cf, Raw};
use crate::dragdrop::{Effect, MAX_PATHS};
use crate::library::Library;
use crate::objc::{self, NewClass, Sel};
use crate::protocol::RpcError;

const APP_KIT: &CStr = c"/System/Library/Frameworks/AppKit.framework/AppKit";
const ACCESSORY: isize = 1;
const NONACTIVATING_PANEL: usize = 1 << 7;
const BUFFERED: usize = 2;
// NSScreenSaverWindowLevel: above every app's windows, the Dock and the menu bar.
const LEVEL: isize = 1000;
// Every space, stationary, out of the window cycle, beside full-screen windows.
const EVERY_SPACE: isize = 1 | (1 << 4) | (1 << 6) | (1 << 8);
// Copy and link: a share's file is never moved off the Mac.
const OFFERED: usize = 1 | 2;
// A window of alpha 0 lets the pointer through to the one below.
const NEARLY_CLEAR: f64 = 1.0 / 255.0;
const FILE_URL: &str = "public.file-url";
const ICON_SIDE: f64 = 32.0;
// NSActivityUserInitiatedAllowingIdleSystemSleep.
const USER_INITIATED: u64 = 0x00FF_FFFF & !(1 << 20);

#[repr(C)]
#[derive(Clone, Copy)]
struct Point {
    x: f64,
    y: f64,
}

#[repr(C)]
#[derive(Clone, Copy)]
struct Rect {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
}

#[repr(C)]
struct SourceContext {
    version: isize,
    info: *mut c_void,
    retain: *const c_void,
    release: *const c_void,
    copy_description: *const c_void,
    equal: *const c_void,
    hash: *const c_void,
    schedule: *const c_void,
    cancel: *const c_void,
    perform: Option<unsafe extern "C" fn(*mut c_void)>,
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFRunLoopGetMain() -> Raw;
    fn CFRunLoopSourceCreate(allocator: Raw, order: isize, context: *mut SourceContext) -> Raw;
    fn CFRunLoopAddSource(run_loop: Raw, source: Raw, mode: Raw);
    fn CFRunLoopSourceSignal(source: Raw);
    fn CFRunLoopWakeUp(run_loop: Raw);
    static kCFRunLoopCommonModes: Raw;
}

type Work = Box<dyn FnOnce() + Send>;

struct MainQueue {
    work: Mutex<VecDeque<Work>>,
    source: Cf,
    run_loop: Raw,
}

// SAFETY: CFRunLoopSourceSignal and CFRunLoopWakeUp may be called from any thread; the main run loop lives as long as
// the process.
unsafe impl Send for MainQueue {}
// SAFETY: as above.
unsafe impl Sync for MainQueue {}

static MAIN: OnceLock<MainQueue> = OnceLock::new();

unsafe extern "C" fn perform(_: *mut c_void) {
    let Some(main) = MAIN.get() else { return };
    loop {
        let next = main
            .work
            .lock()
            .expect("the main queue's lock is never poisoned")
            .pop_front();
        let Some(work) = next else { break };
        objc::autoreleasing(work);
    }
}

fn post(work: Work) -> bool {
    let Some(main) = MAIN.get() else {
        return false;
    };
    main.work
        .lock()
        .expect("the main queue's lock is never poisoned")
        .push_back(work);
    // SAFETY: a source on the main run loop, which stays.
    unsafe {
        CFRunLoopSourceSignal(main.source.raw());
        CFRunLoopWakeUp(main.run_loop);
    }
    true
}

#[derive(Clone, Copy)]
struct Classes {
    panel: Raw,
    color: Raw,
    item: Raw,
    workspace: Raw,
    drop_view: Raw,
    take_view: Raw,
}

// SAFETY: classes of frameworks and of the runtime that stay for the process's life.
unsafe impl Send for Classes {}
// SAFETY: as above.
unsafe impl Sync for Classes {}

static CLASSES: OnceLock<Classes> = OnceLock::new();

fn class(name: &CStr) -> Result<Raw, String> {
    objc::class(name).ok_or_else(|| format!("AppKit has no {}", name.to_string_lossy()))
}

// SAFETY, for each `method` below: the function's types are those the encoding gives, receiver and selector first.
fn make_classes() -> Result<Classes, String> {
    let mut drop_view = NewClass::begin(c"NSView", c"OSMatesDropView")
        .ok_or("the runtime made no OSMatesDropView")?;
    drop_view.conform(c"NSDraggingSource");
    let mut take_view = NewClass::begin(c"NSView", c"OSMatesTakeView")
        .ok_or("the runtime made no OSMatesTakeView")?;
    take_view.conform(c"NSDraggingDestination");
    // SAFETY: see above.
    let added = unsafe {
        [
            drop_view.method(c"acceptsFirstMouse:", accepts as *const c_void, c"B@:@"),
            drop_view.method(c"mouseDown:", mouse_down as *const c_void, c"v@:@"),
            drop_view.method(
                c"draggingSession:sourceOperationMaskForDraggingContext:",
                operations as *const c_void,
                c"Q@:@q",
            ),
            drop_view.method(
                c"draggingSession:willBeginAtPoint:",
                will_begin as *const c_void,
                c"v@:@{CGPoint=dd}",
            ),
            drop_view.method(
                c"draggingSession:endedAtPoint:operation:",
                ended as *const c_void,
                c"v@:@{CGPoint=dd}Q",
            ),
            take_view.method(c"draggingEntered:", entered as *const c_void, c"Q@:@"),
            take_view.method(c"draggingUpdated:", updated as *const c_void, c"Q@:@"),
            take_view.method(c"draggingExited:", left as *const c_void, c"v@:@"),
            take_view.method(c"draggingEnded:", left as *const c_void, c"v@:@"),
            take_view.method(c"performDragOperation:", refuse as *const c_void, c"B@:@"),
        ]
    };
    if added.contains(&false) {
        return Err("the runtime took not every method of the helper's views".into());
    }
    Ok(Classes {
        panel: class(c"NSPanel")?,
        color: class(c"NSColor")?,
        item: class(c"NSDraggingItem")?,
        workspace: class(c"NSWorkspace")?,
        drop_view: drop_view.register(),
        take_view: take_view.register(),
    })
}

// The process's NSApplication, made on the main thread before its run loop, and its activity.
pub struct Application {
    application: Cf,
    _awake: Cf,
}

// An app with no window on screen may take App Nap, which would slow the pasteboard's watch and AX's time limits.
pub(super) fn stay_awake() -> Result<Cf, String> {
    let info = objc::class(c"NSProcessInfo").ok_or("Foundation has no NSProcessInfo")?;
    let reason = cf::string(
        "Serves the clipboard, accessibility and drag and drop of the user at the screen",
    );
    objc::autoreleasing(|| {
        // SAFETY: +[NSProcessInfo processInfo] takes nothing; -beginActivityWithOptions:reason: takes
        // NSActivityOptions and an NSString and returns the activity, which is retained here.
        unsafe {
            let process =
                objc::object(info, c"processInfo").ok_or("Foundation gave no process info")?;
            let send: unsafe extern "C" fn(Raw, Sel, u64, Raw) -> Raw = objc::message();
            let activity = send(
                process.raw(),
                objc::selector(c"beginActivityWithOptions:reason:"),
                USER_INITIATED,
                reason.raw(),
            );
            Cf::retained(activity).ok_or_else(|| "Foundation began no activity".to_string())
        }
    })
}

// On the main thread: AppKit, the application, the classes and the main queue. An error names what did not load.
pub fn application() -> Result<Application, String> {
    Library::open(APP_KIT)?;
    let shared = class(c"NSApplication")?;
    // SAFETY: +[NSApplication sharedApplication] takes nothing and returns the application.
    let application = unsafe { objc::object(shared, c"sharedApplication") }
        .ok_or("AppKit made no application")?;
    // SAFETY: -[NSApplication setActivationPolicy:] takes an NSApplicationActivationPolicy and returns a BOOL.
    let accessory = unsafe {
        let send: unsafe extern "C" fn(Raw, Sel, isize) -> u8 = objc::message();
        send(
            application.raw(),
            objc::selector(c"setActivationPolicy:"),
            ACCESSORY,
        ) != 0
    };
    if !accessory {
        return Err("AppKit refused the accessory activation policy".into());
    }
    let awake = stay_awake()?;
    let classes = make_classes()?;
    CLASSES
        .set(classes)
        .map_err(|_| "the helper's classes were made twice")?;
    let mut context = SourceContext {
        version: 0,
        info: std::ptr::null_mut(),
        retain: std::ptr::null(),
        release: std::ptr::null(),
        copy_description: std::ptr::null(),
        equal: std::ptr::null(),
        hash: std::ptr::null(),
        schedule: std::ptr::null(),
        cancel: std::ptr::null(),
        perform: Some(perform),
    };
    // SAFETY: the context is copied by the call; the source comes back owned, and the main run loop takes it.
    let (source, run_loop) = unsafe {
        let source = Cf::owned(CFRunLoopSourceCreate(std::ptr::null(), 0, &mut context))
            .ok_or("CoreFoundation made no run loop source")?;
        let run_loop = CFRunLoopGetMain();
        CFRunLoopAddSource(run_loop, source.raw(), kCFRunLoopCommonModes);
        (source, run_loop)
    };
    MAIN.set(MainQueue {
        work: Mutex::new(VecDeque::new()),
        source,
        run_loop,
    })
    .map_err(|_| "the main queue was made twice")?;
    Ok(Application {
        application,
        _awake: awake,
    })
}

impl Application {
    // AppKit's run loop, which never returns.
    pub fn run(self) -> ! {
        // SAFETY: -[NSApplication run] takes nothing, on the main thread.
        unsafe { objc::perform(self.application.raw(), c"run") };
        std::process::exit(0)
    }
}

// The windows on the main thread, once the application runs there.
pub fn surface() -> Result<Arc<dyn Surface>, RpcError> {
    if MAIN.get().is_none() {
        return Err(RpcError::new(
            RpcError::SYSTEM_ERROR,
            "the session helper runs without AppKit's run loop",
        ));
    }
    Ok(Arc::new(AppKitSurface))
}

struct AppKitSurface;

impl Surface for AppKitSurface {
    fn show_drop(&self, id: u64, files: Vec<String>, at: (u32, u32), events: mpsc::Sender<Event>) {
        let failing = events.clone();
        let posted = post(Box::new(move || {
            let outcome = display()
                .and_then(|display| open(id, Kind::Drop(files), display.drop_frame(at), &events));
            let _ = events.send(outcome.map_or_else(Event::Failed, |()| Event::Shown));
        }));
        if !posted {
            let _ = failing.send(Event::Failed(unavailable()));
        }
    }

    fn show_take(&self, id: u64, at: (u32, u32), events: mpsc::Sender<Event>) {
        let failing = events.clone();
        let posted = post(Box::new(move || {
            let outcome =
                display().and_then(|display| open(id, Kind::Take, display.take_frame(at), &events));
            let _ = events.send(outcome.map_or_else(Event::Failed, |()| Event::Shown));
        }));
        if !posted {
            let _ = failing.send(Event::Failed(unavailable()));
        }
    }

    fn close(&self, id: u64) {
        post(Box::new(move || close(id)));
    }
}

fn unavailable() -> RpcError {
    RpcError::new(RpcError::SYSTEM_ERROR, "AppKit's main thread is gone")
}

fn display() -> Result<Display, RpcError> {
    let screen = crate::accessibility::macos::screen()?.ok_or_else(|| {
        RpcError::new(RpcError::SYSTEM_ERROR, "CoreGraphics gave no main display")
    })?;
    let (_, pixels) = crate::accessibility::ax::pixels(&screen);
    Ok(Display {
        points: screen.points,
        pixels,
    })
}

enum Kind {
    Drop(Vec<String>),
    Take,
}

// A window of the helper's, which only the main thread touches.
struct Open {
    window: Cf,
    view: Cf,
    events: mpsc::Sender<Event>,
    files: Vec<String>,
    began: bool,
    ended: bool,
    entered: bool,
    // Closed while its drag went on: it goes once the drag ends, as the drag's source.
    closing: bool,
}

thread_local! {
    static WINDOWS: RefCell<HashMap<u64, Open>> = RefCell::new(HashMap::new());
}

// The window of a view, changed with no borrow held while AppKit is called, as AppKit calls the views back.
fn with_open<T>(view: Raw, change: impl FnOnce(&mut Open) -> T) -> Option<T> {
    WINDOWS.with(|windows| {
        windows
            .borrow_mut()
            .values_mut()
            .find(|open| open.view.raw() == view)
            .map(change)
    })
}

fn failed(message: impl Into<String>) -> RpcError {
    RpcError::new(RpcError::SYSTEM_ERROR, message)
}

fn classes() -> Result<Classes, RpcError> {
    CLASSES
        .get()
        .copied()
        .ok_or_else(|| failed("the helper's classes are not made"))
}

fn rect(frame: Frame) -> Rect {
    Rect {
        x: frame.x,
        y: frame.y,
        width: frame.width,
        height: frame.height,
    }
}

// SAFETY: `class` is a class whose `alloc` and `initWith...` the caller's `init` sends.
unsafe fn made(class: Raw, init: impl FnOnce(Raw) -> Raw) -> Option<Cf> {
    // SAFETY: +alloc takes nothing and returns an object the initializer takes over.
    unsafe {
        let alloc: unsafe extern "C" fn(Raw, Sel) -> Raw = objc::message();
        let allocated = alloc(class, objc::selector(c"alloc"));
        if allocated.is_null() {
            return None;
        }
        Cf::owned(init(allocated))
    }
}

// A borderless panel at the top, nearly clear, that takes the pointer and never activates the helper.
fn open(id: u64, kind: Kind, frame: Frame, events: &mpsc::Sender<Event>) -> Result<(), RpcError> {
    let classes = classes()?;
    let view_class = match kind {
        Kind::Drop(_) => classes.drop_view,
        Kind::Take => classes.take_view,
    };
    // SAFETY: each message below is sent with the signature AppKit declares for it.
    unsafe {
        let window = made(classes.panel, |allocated| {
            let init: unsafe extern "C" fn(Raw, Sel, Rect, usize, usize, u8) -> Raw =
                objc::message();
            init(
                allocated,
                objc::selector(c"initWithContentRect:styleMask:backing:defer:"),
                rect(frame),
                NONACTIVATING_PANEL,
                BUFFERED,
                0,
            )
        })
        .ok_or_else(|| failed("AppKit made no window"))?;
        let bounds = Rect {
            x: 0.0,
            y: 0.0,
            width: frame.width,
            height: frame.height,
        };
        let view = made(view_class, |allocated| {
            let init: unsafe extern "C" fn(Raw, Sel, Rect) -> Raw = objc::message();
            init(allocated, objc::selector(c"initWithFrame:"), bounds)
        })
        .ok_or_else(|| failed("AppKit made no view"))?;
        let raw = window.raw();
        objc::set_flag(raw, c"setReleasedWhenClosed:", false);
        objc::set_flag(raw, c"setHidesOnDeactivate:", false);
        objc::set_flag(raw, c"setOpaque:", false);
        objc::set_flag(raw, c"setHasShadow:", false);
        objc::set_flag(raw, c"setIgnoresMouseEvents:", false);
        objc::set_integer(raw, c"setLevel:", LEVEL);
        objc::set_integer(raw, c"setCollectionBehavior:", EVERY_SPACE);
        let color: unsafe extern "C" fn(Raw, Sel, f64, f64) -> Raw = objc::message();
        let clear = color(
            classes.color,
            objc::selector(c"colorWithWhite:alpha:"),
            0.0,
            NEARLY_CLEAR,
        );
        objc::perform_with(raw, c"setBackgroundColor:", clear);
        objc::perform_with(raw, c"setContentView:", view.raw());
        if matches!(kind, Kind::Take) {
            let types = cf::array(&[cf::string(FILE_URL).raw()]);
            objc::perform_with(view.raw(), c"registerForDraggedTypes:", types.raw());
        }
        let files = match kind {
            Kind::Drop(files) => files,
            Kind::Take => Vec::new(),
        };
        WINDOWS.with(|windows| {
            windows.borrow_mut().insert(
                id,
                Open {
                    window: window.clone(),
                    view,
                    events: events.clone(),
                    files,
                    began: false,
                    ended: false,
                    entered: false,
                    closing: false,
                },
            )
        });
        objc::perform(raw, c"orderFrontRegardless");
    }
    Ok(())
}

fn close(id: u64) {
    let open = WINDOWS.with(|windows| {
        let mut windows = windows.borrow_mut();
        let goes_on = windows
            .get(&id)
            .is_some_and(|open| open.began && !open.ended);
        if goes_on {
            if let Some(open) = windows.get_mut(&id) {
                open.closing = true;
            }
            return None;
        }
        windows.remove(&id)
    });
    if let Some(open) = open {
        put_away(&open.window);
    }
}

fn put_away(window: &Cf) {
    // SAFETY: -orderOut: takes a sender, and -close nothing; the window is not released when closed.
    unsafe {
        objc::perform_with(window.raw(), c"orderOut:", std::ptr::null());
        objc::perform(window.raw(), c"close");
    }
}

unsafe extern "C" fn accepts(_: Raw, _: Sel, _: Raw) -> u8 {
    1
}

// The host's press: the drag of the staged files begins at it.
unsafe extern "C" fn mouse_down(view: Raw, _: Sel, event: Raw) {
    let taken = with_open(view, |open| {
        if open.began {
            return None;
        }
        open.began = true;
        Some((open.files.clone(), open.events.clone()))
    })
    .flatten();
    let Some((files, events)) = taken else {
        return;
    };
    if begin(view, event, &files).is_none() {
        with_open(view, |open| open.ended = true);
        let _ = events.send(Event::Ended(Effect::None));
    }
}

fn begin(view: Raw, event: Raw, files: &[String]) -> Option<Cf> {
    let classes = CLASSES.get()?;
    // SAFETY: each message below is sent with the signature AppKit declares for it.
    unsafe {
        let workspace = objc::object(classes.workspace, c"sharedWorkspace")?;
        let mut items = Vec::with_capacity(files.len());
        for (index, path) in files.iter().enumerate() {
            let url = cf::file_location(path, Path::new(path).is_dir())?;
            let item = made(classes.item, |allocated| {
                let init: unsafe extern "C" fn(Raw, Sel, Raw) -> Raw = objc::message();
                init(
                    allocated,
                    objc::selector(c"initWithPasteboardWriter:"),
                    url.raw(),
                )
            })?;
            let icon = objc::object_with(workspace.raw(), c"iconForFile:", cf::string(path).raw());
            let offset = index.min(4) as f64 * 6.0;
            let frame: unsafe extern "C" fn(Raw, Sel, Rect, Raw) = objc::message();
            frame(
                item.raw(),
                objc::selector(c"setDraggingFrame:contents:"),
                Rect {
                    x: offset,
                    y: -offset,
                    width: ICON_SIDE,
                    height: ICON_SIDE,
                },
                icon.as_ref().map_or(std::ptr::null(), Cf::raw),
            );
            items.push(item);
        }
        let pointers: Vec<Raw> = items.iter().map(Cf::raw).collect();
        let array = cf::array(&pointers);
        let send: unsafe extern "C" fn(Raw, Sel, Raw, Raw, Raw) -> Raw = objc::message();
        Cf::retained(send(
            view,
            objc::selector(c"beginDraggingSessionWithItems:event:source:"),
            array.raw(),
            event,
            view,
        ))
    }
}

unsafe extern "C" fn operations(_: Raw, _: Sel, _: Raw, _: isize) -> usize {
    OFFERED
}

// The window goes once the drag began, so that the drag finds the app beneath the pointer.
unsafe extern "C" fn will_begin(view: Raw, _: Sel, _: Raw, _: Point) {
    let found = with_open(view, |open| (open.window.clone(), open.events.clone()));
    if let Some((window, events)) = found {
        // SAFETY: -orderOut: takes a sender.
        unsafe { objc::perform_with(window.raw(), c"orderOut:", std::ptr::null()) };
        let _ = events.send(Event::Began);
    }
}

unsafe extern "C" fn ended(view: Raw, _: Sel, _: Raw, _: Point, operation: usize) {
    let found = with_open(view, |open| {
        open.ended = true;
        (open.events.clone(), open.closing)
    });
    let Some((events, closing)) = found else {
        return;
    };
    let _ = events.send(Event::Ended(effect(operation)));
    if closing {
        let gone = WINDOWS.with(|windows| {
            let mut windows = windows.borrow_mut();
            let id = windows
                .iter()
                .find(|(_, open)| open.view.raw() == view)
                .map(|(id, _)| *id)?;
            windows.remove(&id)
        });
        if let Some(open) = gone {
            put_away(&open.window);
        }
    }
}

// The take reads the drag's files once, and takes nothing.
unsafe extern "C" fn entered(view: Raw, _: Sel, info: Raw) -> usize {
    let first = with_open(view, |open| {
        let first = !open.entered;
        open.entered = true;
        first.then(|| open.events.clone())
    })
    .flatten();
    if let Some(events) = first {
        let _ = events.send(Event::Entered(dragged_paths(info)));
    }
    0
}

unsafe extern "C" fn updated(_: Raw, _: Sel, _: Raw) -> usize {
    0
}

unsafe extern "C" fn left(view: Raw, _: Sel, _: Raw) {
    if let Some(events) = with_open(view, |open| open.events.clone()) {
        let _ = events.send(Event::Done);
    }
}

unsafe extern "C" fn refuse(_: Raw, _: Sel, _: Raw) -> u8 {
    0
}

// The paths of the drag's file URLs, one more than a drop takes at most, so that the host sees there were too many.
fn dragged_paths(info: Raw) -> Vec<String> {
    let file_url = cf::string(FILE_URL);
    // SAFETY: an NSDraggingInfo, whose -draggingPasteboard returns its NSPasteboard; its -pasteboardItems an NSArray
    // of NSPasteboardItem, whose -stringForType: takes an NSString and returns one or nil.
    unsafe {
        let Some(pasteboard) = objc::object(info, c"draggingPasteboard") else {
            return Vec::new();
        };
        objc::object(pasteboard.raw(), c"pasteboardItems")
            .and_then(|items| items.items())
            .unwrap_or_default()
            .iter()
            .filter_map(|item| {
                objc::object_with(item.raw(), c"stringForType:", file_url.raw())?.file_path()
            })
            .take(MAX_PATHS + 1)
            .collect()
    }
}
