// On the user's desktop, from `vm exec --desktop` with --ignored: windows of the test's own, read and acted on
// through UI Automation in this process, as the session helper does.

use std::process::Command;
use std::ptr;
use std::sync::atomic::{AtomicU32, AtomicUsize, Ordering};
use std::sync::mpsc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use osmates_agent::tree::walk::{
    ActResult, Bounds, Effect, Element, Pattern, Role, Source, State, Tree, act, tree,
};
use windows_sys::Win32::Foundation::{HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::UI::HiDpi::{
    DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
    SetThreadDpiAwarenessContext,
};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{
    INPUT, INPUT_0, INPUT_MOUSE, MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, MOUSEINPUT, SendInput,
};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, BM_GETCHECK, BN_CLICKED, BS_AUTOCHECKBOX, BS_PUSHBUTTON, CB_ADDSTRING,
    CB_GETDROPPEDSTATE, CBS_DROPDOWNLIST, CreateMenu, CreatePopupMenu, CreateWindowExW,
    DefWindowProcW, DestroyWindow, DispatchMessageW, ES_AUTOHSCROLL, ES_PASSWORD, FindWindowExW,
    FindWindowW, GUITHREADINFO, GetClassNameW, GetForegroundWindow, GetGUIThreadInfo,
    GetWindowRect, GetWindowTextW, IsWindowVisible, LB_ADDSTRING, LB_GETCURSEL, LBS_NOTIFY,
    MF_POPUP, MF_STRING, MSG, MsgWaitForMultipleObjects, PM_REMOVE, PeekMessageW, PostMessageW,
    QS_ALLINPUT, RegisterClassW, SMTO_BLOCK, SendMessageTimeoutW, SendMessageW, SetCursorPos,
    SetMenu, TranslateMessage, WM_COMMAND, WM_NULL, WM_USER, WNDCLASSW, WS_BORDER, WS_CHILD,
    WS_EX_TOPMOST, WS_OVERLAPPEDWINDOW, WS_TABSTOP, WS_VISIBLE, WS_VSCROLL,
};

use super::super::refs::Refs;
use super::super::{ActParams, Action, Scope, TreeParams};
use super::Uia;
use crate::protocol::RpcError;
use crate::service::wide;

const EPOCH: &str = "000000000000c0de";
const PRESS: usize = 1;
const CHECK: usize = 2;
const EDIT: usize = 3;
const SECRET: usize = 4;
const COMBO: usize = 5;
const LIST: usize = 6;
const COUNT: usize = 100;
const BST_CHECKED: LRESULT = 1;
// Asks the form's thread to destroy a child, which only its own thread may.
const DESTROY_CHILD: u32 = WM_USER + 1;

static PRESSES: AtomicU32 = AtomicU32::new(0);
static COUNTS: AtomicU32 = AtomicU32::new(0);
static CLASSES: AtomicUsize = AtomicUsize::new(0);

unsafe extern "system" fn form_procedure(
    window: HWND,
    message: u32,
    wparam: WPARAM,
    lparam: LPARAM,
) -> LRESULT {
    match message {
        WM_COMMAND if wparam & 0xFFFF == PRESS && (wparam >> 16) as u32 == BN_CLICKED => {
            PRESSES.fetch_add(1, Ordering::SeqCst);
            0
        }
        WM_COMMAND if wparam & 0xFFFF == COUNT => {
            COUNTS.fetch_add(1, Ordering::SeqCst);
            0
        }
        DESTROY_CHILD => {
            // SAFETY: the child is this thread's window.
            unsafe { DestroyWindow(wparam as HWND) };
            0
        }
        // SAFETY: the default procedure takes any message.
        _ => unsafe { DefWindowProcW(window, message, wparam, lparam) },
    }
}

// A top-level window with standard controls on a thread of its own, which pumps its messages until it is dropped.
struct Form {
    window: usize,
    children: Vec<(usize, usize)>,
    thread: u32,
    stop: mpsc::Sender<()>,
    joined: Option<JoinHandle<()>>,
}

struct Child {
    id: usize,
    class: &'static str,
    text: &'static str,
    style: u32,
    place: (i32, i32, i32, i32),
}

impl Form {
    fn open(title: &str, controls: Vec<Child>, menu: bool) -> Form {
        let (opened, wait) = mpsc::channel();
        let (stop, stopped) = mpsc::channel::<()>();
        let title = title.to_string();
        let joined = thread::spawn(move || {
            let class = wide(&format!(
                "OSMatesAccessibilityTest{}",
                CLASSES.fetch_add(1, Ordering::SeqCst)
            ));
            // SAFETY: the class and the windows are this thread's, and outlive their uses.
            unsafe {
                SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
                let instance = GetModuleHandleW(ptr::null());
                RegisterClassW(&WNDCLASSW {
                    lpfnWndProc: Some(form_procedure),
                    hInstance: instance,
                    lpszClassName: class.as_ptr(),
                    ..std::mem::zeroed()
                });
                let name = wide(&title);
                let window = CreateWindowExW(
                    WS_EX_TOPMOST,
                    class.as_ptr(),
                    name.as_ptr(),
                    WS_OVERLAPPEDWINDOW | WS_VISIBLE,
                    200,
                    200,
                    900,
                    700,
                    ptr::null_mut(),
                    ptr::null_mut(),
                    instance,
                    ptr::null(),
                );
                assert!(!window.is_null());
                if menu {
                    let bar = CreateMenu();
                    let file = CreatePopupMenu();
                    AppendMenuW(file, MF_STRING, COUNT, wide("Count").as_ptr());
                    AppendMenuW(bar, MF_POPUP, file as usize, wide("File").as_ptr());
                    SetMenu(window, bar);
                }
                let mut children = Vec::new();
                for control in controls {
                    let class = wide(control.class);
                    let text = wide(control.text);
                    let (x, y, width, height) = control.place;
                    let child = CreateWindowExW(
                        0,
                        class.as_ptr(),
                        text.as_ptr(),
                        WS_CHILD | WS_VISIBLE | WS_TABSTOP | control.style,
                        x,
                        y,
                        width,
                        height,
                        window,
                        control.id as _,
                        instance,
                        ptr::null(),
                    );
                    assert!(!child.is_null(), "{}", control.class);
                    for item in match control.id {
                        COMBO => ["one", "two"].as_slice(),
                        LIST => ["alpha", "beta"].as_slice(),
                        _ => [].as_slice(),
                    } {
                        let message = if control.id == COMBO {
                            CB_ADDSTRING
                        } else {
                            LB_ADDSTRING
                        };
                        let item = wide(item);
                        SendMessageW(child, message, 0, item.as_ptr() as LPARAM);
                    }
                    children.push((control.id, child as usize));
                }
                opened
                    .send((
                        window as usize,
                        children,
                        windows_sys::Win32::System::Threading::GetCurrentThreadId(),
                    ))
                    .unwrap();
                while stopped.try_recv() == Err(mpsc::TryRecvError::Empty) {
                    let mut message: MSG = std::mem::zeroed();
                    while PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) != 0 {
                        TranslateMessage(&message);
                        DispatchMessageW(&message);
                    }
                    // Sent messages, as UI Automation's, are taken as they come.
                    MsgWaitForMultipleObjects(0, ptr::null(), 0, 20, QS_ALLINPUT);
                }
                DestroyWindow(window);
            }
        });
        let (window, children, thread) = wait.recv().unwrap();
        let mut result = 0;
        // SAFETY: WM_NULL carries nothing; it returns once the form's thread reads its messages.
        unsafe {
            SendMessageTimeoutW(window as HWND, WM_NULL, 0, 0, SMTO_BLOCK, 5000, &mut result)
        };
        thread::sleep(Duration::from_millis(300));
        Form {
            window,
            children,
            thread,
            stop,
            joined: Some(joined),
        }
    }

    fn standard() -> Form {
        let control = |id, class, text, style: i32, place| Child {
            id,
            class,
            text,
            style: style as u32,
            place,
        };
        Form::open(
            "OSMates UIA test",
            vec![
                control(PRESS, "BUTTON", "Press", BS_PUSHBUTTON, (20, 20, 160, 50)),
                control(CHECK, "BUTTON", "Check", BS_AUTOCHECKBOX, (20, 90, 160, 50)),
                control(
                    EDIT,
                    "EDIT",
                    "edit",
                    (ES_AUTOHSCROLL as u32 | WS_BORDER) as i32,
                    (220, 20, 300, 40),
                ),
                control(
                    SECRET,
                    "EDIT",
                    "hunter2",
                    (ES_PASSWORD as u32 | WS_BORDER) as i32,
                    (220, 90, 300, 40),
                ),
                control(COMBO, "COMBOBOX", "", CBS_DROPDOWNLIST, (20, 160, 200, 300)),
                control(
                    LIST,
                    "LISTBOX",
                    "",
                    (LBS_NOTIFY as u32 | WS_BORDER | WS_VSCROLL) as i32,
                    (260, 160, 200, 200),
                ),
            ],
            true,
        )
    }

    fn child(&self, id: usize) -> HWND {
        self.children
            .iter()
            .find(|(child, _)| *child == id)
            .map(|(_, handle)| *handle as HWND)
            .unwrap()
    }
}

impl Drop for Form {
    fn drop(&mut self) {
        let _ = self.stop.send(());
        if let Some(joined) = self.joined.take() {
            joined.join().unwrap();
        }
    }
}

fn aware() {
    // SAFETY: no memory requirements; a second call in the process fails and changes nothing.
    unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
}

fn params(scope: Scope, timeout_ms: u64) -> TreeParams {
    TreeParams {
        scope,
        reference: None,
        max_depth: 30,
        max_elements: 2000,
        offscreen: false,
        timeout_ms,
        epoch: EPOCH.into(),
    }
}

fn read(uia: &mut Uia, refs: &mut Refs<<Uia as Source>::Node>, params: &TreeParams) -> Tree {
    tree(uia, refs, params, 0xc0de, Instant::now()).unwrap()
}

// The elements of the root named `title`, up to the next root.
fn window_elements<'a>(tree: &'a Tree, title: &str) -> &'a [Element] {
    let start = tree
        .elements
        .iter()
        .position(|element| element.depth == 0 && element.name == title)
        .unwrap_or_else(|| panic!("no window {title}"));
    let end = tree.elements[start + 1..]
        .iter()
        .position(|element| element.depth == 0)
        .map_or(tree.elements.len(), |end| start + 1 + end);
    &tree.elements[start..end]
}

fn find<'a>(elements: &'a [Element], role: Role, name: &str) -> &'a Element {
    elements
        .iter()
        .find(|element| element.role == role && element.name == name)
        .unwrap_or_else(|| panic!("no {role:?} {name:?} in {elements:#?}"))
}

fn rect_of(handle: HWND) -> RECT {
    let mut rect = RECT::default();
    // SAFETY: `rect` is valid; a per-monitor aware thread reads physical pixels.
    unsafe { GetWindowRect(handle, &mut rect) };
    rect
}

fn boxed(rect: RECT, display: &Bounds) -> [i32; 4] {
    [
        rect.left - display.x,
        rect.top - display.y,
        rect.right - rect.left,
        rect.bottom - rect.top,
    ]
}

fn act_on(
    uia: &mut Uia,
    refs: &mut Refs<<Uia as Source>::Node>,
    element: &Element,
    action: Action,
    value: Option<&str>,
) -> Result<ActResult, RpcError> {
    let params = ActParams {
        reference: element.reference.clone(),
        action,
        value: value.map(str::to_string),
        timeout_ms: 5000,
        epoch: EPOCH.into(),
    };
    act(uia, refs, &params, 0xc0de, Instant::now())
}

fn eventually(mut condition: impl FnMut() -> bool) -> bool {
    let deadline = Instant::now() + Duration::from_secs(3);
    while Instant::now() < deadline {
        if condition() {
            return true;
        }
        thread::sleep(Duration::from_millis(20));
    }
    condition()
}

fn text_of(handle: HWND) -> String {
    let mut buffer = [0u16; 256];
    // SAFETY: the buffer holds its length; the window belongs to this process.
    let length = unsafe { GetWindowTextW(handle, buffer.as_mut_ptr(), buffer.len() as i32) };
    String::from_utf16_lossy(&buffer[..length.max(0) as usize])
}

#[test]
#[ignore = "needs the user's desktop: run it as the user with --ignored"]
fn reads_standard_controls_with_their_boxes() {
    aware();
    let form = Form::standard();
    let mut uia = Uia::new().unwrap();
    let display = uia.display().unwrap().unwrap();
    let mut refs = Refs::new(1);
    let started = Instant::now();
    let tree = read(&mut uia, &mut refs, &params(Scope::Screen, 5000));
    println!(
        "screen: walked {} listed {} in {} ms ({:?}), truncated {:?}",
        tree.walked,
        tree.listed,
        tree.elapsed_ms,
        started.elapsed(),
        tree.truncated
    );
    let elements = window_elements(&tree, "OSMates UIA test");
    let window = &elements[0];
    assert_eq!(window.role, Role::Window);
    assert!(
        window
            .app
            .as_deref()
            .is_some_and(|app| app.ends_with(".exe"))
    );
    assert!(window.bounds.is_some());

    let press = find(elements, Role::Button, "Press");
    assert_eq!(press.actions, [Action::Invoke, Action::Focus]);
    assert_eq!(
        press.bounds,
        Some(boxed(rect_of(form.child(PRESS)), &display))
    );
    let check = find(elements, Role::Checkbox, "Check");
    assert!(check.actions.contains(&Action::Toggle));
    assert_eq!(
        check.bounds,
        Some(boxed(rect_of(form.child(CHECK)), &display))
    );
    let edits: Vec<&Element> = elements
        .iter()
        .filter(|element| element.role == Role::Textbox)
        .collect();
    let edit = edits
        .iter()
        .find(|element| element.value.as_deref() == Some("edit"))
        .expect("the edit with its value");
    assert!(edit.actions.contains(&Action::SetValue));
    assert_eq!(
        edit.bounds,
        Some(boxed(rect_of(form.child(EDIT)), &display))
    );
    let secret = edits
        .iter()
        .find(|element| element.states.contains(&State::Password))
        .expect("the password edit");
    assert_eq!(secret.value, None);
    assert_eq!(
        secret.bounds,
        Some(boxed(rect_of(form.child(SECRET)), &display))
    );
    let combo = elements
        .iter()
        .find(|element| element.role == Role::Combobox)
        .expect("the combo box");
    assert!(combo.actions.contains(&Action::Expand) && combo.actions.contains(&Action::Collapse));
    assert_eq!(
        combo.bounds,
        Some(boxed(rect_of(form.child(COMBO)), &display))
    );
    let list = elements
        .iter()
        .find(|element| element.role == Role::List)
        .expect("the list box");
    assert_eq!(
        list.bounds,
        Some(boxed(rect_of(form.child(LIST)), &display))
    );
    let beta = find(elements, Role::Listitem, "beta");
    assert!(beta.actions.contains(&Action::Select));
    assert!(beta.depth > list.depth);
}

#[test]
#[ignore = "needs the user's desktop: run it as the user with --ignored"]
fn acts_on_standard_controls() {
    aware();
    let form = Form::standard();
    let mut uia = Uia::new().unwrap();
    let mut refs = Refs::new(2);
    let tree = read(&mut uia, &mut refs, &params(Scope::Screen, 5000));
    let elements = window_elements(&tree, "OSMates UIA test").to_vec();

    PRESSES.store(0, Ordering::SeqCst);
    let pressed = act_on(
        &mut uia,
        &mut refs,
        find(&elements, Role::Button, "Press"),
        Action::Invoke,
        None,
    )
    .unwrap();
    assert_eq!((pressed.pattern, pressed.answered), (Pattern::Invoke, true));
    assert!(
        eventually(|| PRESSES.load(Ordering::SeqCst) == 1),
        "one BN_CLICKED"
    );
    thread::sleep(Duration::from_millis(200));
    assert_eq!(PRESSES.load(Ordering::SeqCst), 1);

    let toggled = act_on(
        &mut uia,
        &mut refs,
        find(&elements, Role::Checkbox, "Check"),
        Action::Toggle,
        None,
    )
    .unwrap();
    assert_eq!(
        (toggled.pattern, toggled.effect),
        (Pattern::Toggle, Effect::Changed)
    );
    // SAFETY: a message to a window of this process.
    assert_eq!(
        unsafe { SendMessageW(form.child(CHECK), BM_GETCHECK, 0, 0) },
        BST_CHECKED
    );

    let edit = elements
        .iter()
        .find(|element| element.role == Role::Textbox && element.value.as_deref() == Some("edit"))
        .unwrap()
        .clone();
    let set = act_on(
        &mut uia,
        &mut refs,
        &edit,
        Action::SetValue,
        Some("Xin chào OSMates 42"),
    )
    .unwrap();
    assert_eq!((set.pattern, set.effect), (Pattern::Value, Effect::Changed));
    assert_eq!(text_of(form.child(EDIT)), "Xin chào OSMates 42");

    let combo = elements
        .iter()
        .find(|element| element.role == Role::Combobox)
        .unwrap()
        .clone();
    act_on(&mut uia, &mut refs, &combo, Action::Expand, None).unwrap();
    // SAFETY: as above.
    assert!(eventually(|| unsafe {
        SendMessageW(form.child(COMBO), CB_GETDROPPEDSTATE, 0, 0)
    } != 0));
    act_on(&mut uia, &mut refs, &combo, Action::Collapse, None).unwrap();
    // SAFETY: as above.
    assert!(eventually(|| unsafe {
        SendMessageW(form.child(COMBO), CB_GETDROPPEDSTATE, 0, 0)
    } == 0));

    let selected = act_on(
        &mut uia,
        &mut refs,
        find(&elements, Role::Listitem, "beta"),
        Action::Select,
        None,
    )
    .unwrap();
    assert_eq!(
        (selected.pattern, selected.effect),
        (Pattern::SelectionItem, Effect::Changed)
    );
    // SAFETY: as above.
    assert_eq!(
        unsafe { SendMessageW(form.child(LIST), LB_GETCURSEL, 0, 0) },
        1
    );

    let focused = act_on(&mut uia, &mut refs, &edit, Action::Focus, None).unwrap();
    assert_eq!(focused.pattern, Pattern::SetFocus);
    let mut info = GUITHREADINFO {
        cbSize: size_of::<GUITHREADINFO>() as u32,
        ..Default::default()
    };
    // SAFETY: `info` says its size.
    assert!(unsafe { GetGUIThreadInfo(form.thread, &mut info) } != 0);
    assert_eq!(info.hwndFocus, form.child(EDIT));

    // A menu bar's item opens its menu, whose item runs its command with the focus left where it was.
    COUNTS.store(0, Ordering::SeqCst);
    let file = find(&elements, Role::Menuitem, "File");
    act_on(&mut uia, &mut refs, file, Action::Invoke, None).unwrap();
    let menu = read(&mut uia, &mut refs, &params(Scope::Focused, 5000));
    let count = menu
        .elements
        .iter()
        .find(|element| element.role == Role::Menuitem && element.name == "Count")
        .unwrap_or_else(|| panic!("no Count in {:#?}", menu.elements))
        .clone();
    act_on(&mut uia, &mut refs, &count, Action::Invoke, None).unwrap();
    assert!(
        eventually(|| COUNTS.load(Ordering::SeqCst) == 1),
        "one WM_COMMAND"
    );
    // SAFETY: as above.
    assert!(unsafe { GetGUIThreadInfo(form.thread, &mut info) } != 0);
    assert_eq!(info.hwndFocus, form.child(EDIT), "the edit keeps the focus");
}

#[test]
#[ignore = "needs the user's desktop: run it as the user with --ignored"]
fn an_unaware_window_has_physical_boxes() {
    aware();
    // PowerShell's WinForms windows are unaware of DPI, so Windows stretches them at scale 2.
    let script = "Add-Type -AssemblyName System.Windows.Forms; $f = New-Object Windows.Forms.Form; \
        $f.Text = 'OSMates unaware test'; $f.StartPosition = 'Manual'; $f.Left = 600; $f.Top = 300; \
        $f.Width = 600; $f.Height = 300; $b = New-Object Windows.Forms.Button; $b.Text = 'Unaware'; $b.Left = 20; \
        $b.Top = 20; $b.Width = 300; $b.Height = 60; $f.Controls.Add($b); [Windows.Forms.Application]::Run($f)";
    let form = Program::start(script);
    let window = opened("OSMates unaware test");
    let name = wide("Unaware");
    // SAFETY: the name is NUL-terminated.
    let button =
        shown(|| unsafe { FindWindowExW(window, ptr::null_mut(), ptr::null(), name.as_ptr()) });
    let mut uia = Uia::new().unwrap();
    let display = uia.display().unwrap().unwrap();
    let mut refs = Refs::new(3);
    let tree = read(&mut uia, &mut refs, &params(Scope::Screen, 5000));
    let elements = window_elements(&tree, "OSMates unaware test").to_vec();
    // The test's thread is per-monitor aware, so GetWindowRect gives physical pixels of the unaware window too.
    let physical = boxed(rect_of(button), &display);
    drop(form);
    let listed = find(&elements, Role::Button, "Unaware");
    println!(
        "unaware button: UIA {:?}, physical {physical:?}, window {:?}",
        listed.bounds, elements[0].bounds
    );
    assert_eq!(listed.bounds, Some(physical));
}

#[test]
#[ignore = "needs the user's desktop: run it as the user with --ignored"]
fn a_destroyed_control_is_stale() {
    aware();
    let form = Form::standard();
    let mut uia = Uia::new().unwrap();
    let mut refs = Refs::new(4);
    let tree = read(&mut uia, &mut refs, &params(Scope::Screen, 5000));
    let press = find(
        window_elements(&tree, "OSMates UIA test"),
        Role::Button,
        "Press",
    )
    .clone();
    // SAFETY: the form's thread destroys its own child.
    unsafe {
        PostMessageW(
            form.window as HWND,
            DESTROY_CHILD,
            form.child(PRESS) as WPARAM,
            0,
        )
    };
    thread::sleep(Duration::from_millis(300));
    let stale = act_on(&mut uia, &mut refs, &press, Action::Invoke, None).unwrap_err();
    assert_eq!(stale.code, RpcError::STALE, "{stale:?}");
}

// A form of another process whose thread stops reading its messages, with ghosting off. In this process GetWindowText
// would wait for the window itself, which the session helper never owns.
#[test]
#[ignore = "needs the user's desktop: run it as the user with --ignored"]
fn a_hung_window_is_unresponsive_in_time() {
    aware();
    let script = "Add-Type -AssemblyName System.Windows.Forms; Add-Type -Namespace OSMates -Name Ghosting \
        -MemberDefinition '[DllImport(\"user32.dll\")] public static extern void DisableProcessWindowsGhosting();'; \
        [OSMates.Ghosting]::DisableProcessWindowsGhosting(); $f = New-Object Windows.Forms.Form; \
        $f.Text = 'OSMates hung test'; $f.StartPosition = 'Manual'; $f.Left = 300; $f.Top = 300; $f.Width = 600; \
        $f.Height = 400; $f.Add_Shown({ [Threading.Thread]::Sleep(10000) }); [Windows.Forms.Application]::Run($f)";
    let form = Program::start(script);
    let window = opened("OSMates hung test");
    let start = Instant::now();
    let mut uia = Uia::new().unwrap();
    let display = uia.display().unwrap().unwrap();
    let mut refs = Refs::new(5);
    let mut answers = Vec::new();
    for at in [Duration::from_secs(1), Duration::from_secs(6)] {
        thread::sleep(at.saturating_sub(start.elapsed()));
        let asked = Instant::now();
        let tree = read(&mut uia, &mut refs, &params(Scope::Screen, 3000));
        let took = asked.elapsed();
        let root = tree
            .elements
            .iter()
            .find(|element| element.depth == 0 && element.name == "OSMates hung test")
            .cloned();
        println!(
            "hung window at {at:?}: answered in {took:?}, {root:?}, truncated {:?}",
            tree.truncated
        );
        answers.push((took, root));
    }
    let expected = frame_box(window, &display);
    drop(form);
    for (took, root) in answers {
        assert!(took < Duration::from_millis(3500), "{took:?}");
        let root = root.expect("the hung window is listed");
        assert!(root.states.contains(&State::Unresponsive), "{root:?}");
        assert_eq!(root.bounds, Some(expected));
    }
}

// A PowerShell form, ended when the test ends, also when it fails.
struct Program(std::process::Child);

impl Program {
    fn start(script: &str) -> Program {
        Program(
            Command::new("powershell.exe")
                .args(["-NoProfile", "-STA", "-Command", script])
                .spawn()
                .unwrap(),
        )
    }
}

impl Drop for Program {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

// A window titled `title`, which a program of its own shows within 30 seconds. WinForms creates the form, which
// FindWindow finds, before it creates its controls and shows it.
fn opened(title: &str) -> HWND {
    let title = wide(title);
    shown(|| {
        // SAFETY: the title is NUL-terminated.
        unsafe { FindWindowW(ptr::null(), title.as_ptr()) }
    })
}

fn shown(mut find: impl FnMut() -> HWND) -> HWND {
    let deadline = Instant::now() + Duration::from_secs(30);
    loop {
        let window = find();
        // SAFETY: no memory requirements; a null or destroyed window is not visible.
        if !window.is_null() && unsafe { IsWindowVisible(window) } != 0 {
            return window;
        }
        assert!(Instant::now() < deadline, "the window did not show");
        thread::sleep(Duration::from_millis(50));
    }
}

// DWM's frame of a window as the tree lists a root, which DWM may give only once the window shows.
fn frame_box(window: HWND, display: &Bounds) -> [i32; 4] {
    let frame = super::dwm::<RECT>(
        window as usize,
        windows_sys::Win32::Graphics::Dwm::DWMWA_EXTENDED_FRAME_BOUNDS,
    )
    .unwrap();
    [
        frame.left - display.x,
        frame.top - display.y,
        frame.right - frame.left,
        frame.bottom - frame.top,
    ]
}

fn click(x: i32, y: i32) {
    let button = |flags| INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 {
            mi: MOUSEINPUT {
                dwFlags: flags,
                ..Default::default()
            },
        },
    };
    let inputs = [button(MOUSEEVENTF_LEFTDOWN), button(MOUSEEVENTF_LEFTUP)];
    // SAFETY: a per-monitor aware process places the pointer in physical pixels; the inputs outlive the call.
    unsafe {
        assert!(SetCursorPos(x, y) != 0);
        assert_eq!(
            SendInput(
                inputs.len() as u32,
                inputs.as_ptr(),
                size_of::<INPUT>() as i32
            ),
            2
        );
    }
}

fn describe(window: HWND) -> String {
    let mut class = [0u16; 256];
    // SAFETY: the buffer holds its length.
    let length = unsafe { GetClassNameW(window, class.as_mut_ptr(), class.len() as i32) };
    format!(
        "{:?} of class {}",
        text_of(window),
        String::from_utf16_lossy(&class[..length.max(0) as usize])
    )
}

// The ghost Windows draws for a hung window of another process, which is not this test's. Windows ghosts the hung
// window in the foreground, which a form of a background process cannot make itself, so the test clicks the hung form
// as a person would, which brings it there.
#[test]
#[ignore = "needs the user's desktop: run it as the user with --ignored"]
fn a_ghosted_window_is_listed_as_windows_shows_it() {
    aware();
    let script = "Add-Type -AssemblyName System.Windows.Forms; $f = New-Object Windows.Forms.Form; \
        $f.Text = 'OSMates hang probe form'; $f.StartPosition = 'Manual'; $f.Left = 300; $f.Top = 300; \
        $f.Width = 900; $f.Height = 500; $b = New-Object Windows.Forms.Button; $b.Text = 'OSMates hang probe'; \
        $f.Controls.Add($b); $f.Add_Shown({ [Threading.Thread]::Sleep(20000) }); \
        [Windows.Forms.Application]::Run($f)";
    let form = Program::start(script);
    let window = opened("OSMates hang probe form");
    let start = Instant::now();
    let mut uia = Uia::new().unwrap();
    let display = uia.display().unwrap().unwrap();
    let frame = super::dwm::<RECT>(
        window as usize,
        windows_sys::Win32::Graphics::Dwm::DWMWA_EXTENDED_FRAME_BOUNDS,
    )
    .unwrap();
    // Windows takes a thread that has read no message for 5 seconds for hung.
    thread::sleep(Duration::from_secs(6).saturating_sub(start.elapsed()));
    click(
        (frame.left + frame.right) / 2,
        (frame.top + frame.bottom) / 2,
    );
    let ghost = wide("OSMates hang probe form (Not Responding)");
    let class = wide("Ghost");
    let clicked = Instant::now();
    // SAFETY: both names are NUL-terminated.
    while unsafe { FindWindowW(class.as_ptr(), ghost.as_ptr()) }.is_null() {
        // SAFETY: no memory requirements.
        let foreground = unsafe { GetForegroundWindow() };
        assert!(
            clicked.elapsed() < Duration::from_secs(8),
            "no ghost 8 s after the click; the foreground is {}",
            describe(foreground)
        );
        thread::sleep(Duration::from_millis(50));
    }
    let mut refs = Refs::new(6);
    let asked = Instant::now();
    let tree = read(&mut uia, &mut refs, &params(Scope::Screen, 3000));
    let took = asked.elapsed();
    let expected = frame_box(window, &display);
    drop(form);
    assert!(took < Duration::from_millis(3500), "{took:?}");
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "OSMates hang probe")
    );
    let roots: Vec<&Element> = tree
        .elements
        .iter()
        .filter(|element| element.depth == 0)
        .collect();
    let hung = window_elements(&tree, "OSMates hang probe form");
    assert_eq!(hung.len(), 1, "{hung:#?}");
    assert_eq!(hung[0].bounds, Some(expected));
    assert!(
        hung[0].states.contains(&State::Unresponsive) && hung[0].cut,
        "{:?}",
        hung[0]
    );
    let ghost = roots
        .iter()
        .position(|root| root.name.ends_with("(Not Responding)"))
        .unwrap_or_else(|| panic!("no ghost among {roots:#?}"));
    let form = roots
        .iter()
        .position(|root| root.name == "OSMates hang probe form")
        .unwrap();
    assert!(
        ghost < form,
        "the ghost is in front of the form: {roots:#?}"
    );
    let ghost = window_elements(&tree, &roots[ghost].name);
    assert_eq!(ghost.len(), 1, "{ghost:#?}");
    assert!(
        ghost[0]
            .app
            .as_deref()
            .is_some_and(|app| app.eq_ignore_ascii_case("dwm.exe")),
        "{:?}",
        ghost[0]
    );
    assert!(
        !ghost[0].states.contains(&State::Denied)
            && !ghost[0].states.contains(&State::Unresponsive),
        "{:?}",
        ghost[0]
    );
}
