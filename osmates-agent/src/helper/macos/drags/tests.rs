use std::collections::HashMap;
use std::fs;
use std::path::PathBuf;
use std::thread;

use super::*;

// A window shown: its id, a drop's files, and the point.
pub type Shown = (u64, Option<Vec<String>>, (u32, u32));

// Windows that show at once and report what the test makes happen in them.
#[derive(Default)]
pub struct FakeSurface {
    pub shown: Mutex<Vec<Shown>>,
    pub closed: Mutex<Vec<u64>>,
    events: Mutex<HashMap<u64, mpsc::Sender<Event>>>,
    pub refuses: Mutex<Option<RpcError>>,
}

impl FakeSurface {
    fn opened(
        &self,
        id: u64,
        files: Option<Vec<String>>,
        at: (u32, u32),
        events: mpsc::Sender<Event>,
    ) {
        if let Some(error) = self.refuses.lock().unwrap().clone() {
            let _ = events.send(Event::Failed(error));
            return;
        }
        self.shown.lock().unwrap().push((id, files, at));
        self.events.lock().unwrap().insert(id, events.clone());
        let _ = events.send(Event::Shown);
    }

    // What the last window shown reports, as AppKit would.
    pub fn report(&self, event: Event) {
        let last = self.shown.lock().unwrap().last().map(|(id, _, _)| *id);
        let events = last.and_then(|id| self.events.lock().unwrap().get(&id).cloned());
        let _ = events.expect("a window is shown").send(event);
    }

    pub fn last(&self) -> u64 {
        self.shown
            .lock()
            .unwrap()
            .last()
            .map(|(id, _, _)| *id)
            .unwrap()
    }
}

impl Surface for Arc<FakeSurface> {
    fn show_drop(&self, id: u64, files: Vec<String>, at: (u32, u32), events: mpsc::Sender<Event>) {
        self.opened(id, Some(files), at, events);
    }

    fn show_take(&self, id: u64, at: (u32, u32), events: mpsc::Sender<Event>) {
        self.opened(id, None, at, events);
    }

    fn close(&self, id: u64) {
        self.closed.lock().unwrap().push(id);
    }
}

pub const QUICK: Timing = Timing {
    show: Duration::from_millis(500),
    press: Duration::from_millis(300),
    enter: Duration::from_millis(300),
    end: Duration::from_millis(500),
};

fn drags() -> (Arc<Drags>, Arc<FakeSurface>) {
    let surface = Arc::new(FakeSurface::default());
    (
        Arc::new(Drags::new(Arc::new(Arc::clone(&surface)), QUICK)),
        surface,
    )
}

fn file(name: &str, bytes: &[u8]) -> PathBuf {
    let folder = std::env::temp_dir().join(format!("osmates-drags-{}", std::process::id()));
    fs::create_dir_all(&folder).unwrap();
    let path = folder.join(name);
    fs::write(&path, bytes).unwrap();
    path
}

fn drop_params(paths: Vec<String>) -> Params {
    Params {
        paths,
        x: 1440,
        y: 900,
    }
}

// The host sends its press once `ready` answered; the drop answers once the drag that began there ended.
#[test]
fn a_drop_waits_for_the_hosts_press_and_answers_its_effect() {
    let (drags, surface) = drags();
    let path = file("drop.txt", b"drop").to_string_lossy().into_owned();
    let dropping = {
        let (drags, path) = (Arc::clone(&drags), path.clone());
        thread::spawn(move || drags.drop_files(drop_params(vec![path])))
    };
    drags.ready().unwrap();
    let id = surface.last();
    assert_eq!(
        surface.shown.lock().unwrap()[0],
        (id, Some(vec![path]), (1440, 900))
    );
    assert!(
        surface.closed.lock().unwrap().is_empty(),
        "it waits for the press"
    );
    surface.report(Event::Began);
    surface.report(Event::Ended(Effect::Copy));
    assert_eq!(
        dropping.join().unwrap().unwrap(),
        Dropped {
            effect: Effect::Copy
        }
    );
    assert_eq!(*surface.closed.lock().unwrap(), vec![id]);
}

#[test]
fn a_drop_nobody_presses_drops_nothing_and_its_window_goes() {
    let (drags, surface) = drags();
    let path = file("unpressed.txt", b"x").to_string_lossy().into_owned();
    let dropped = drags.drop_files(drop_params(vec![path])).unwrap();
    assert_eq!(dropped.effect, Effect::None);
    assert_eq!(*surface.closed.lock().unwrap(), vec![surface.last()]);
}

#[test]
fn a_drag_that_never_ends_fails() {
    let (drags, surface) = drags();
    let path = file("stuck.txt", b"x").to_string_lossy().into_owned();
    let dropping = {
        let drags = Arc::clone(&drags);
        thread::spawn(move || drags.drop_files(drop_params(vec![path])))
    };
    drags.ready().unwrap();
    surface.report(Event::Began);
    let error = dropping.join().unwrap().unwrap_err();
    assert_eq!(error.code, RpcError::SYSTEM_ERROR);
}

#[test]
fn a_drop_refuses_what_the_user_cannot_see() {
    let (drags, surface) = drags();
    let error = drags
        .drop_files(drop_params(vec!["/nonexistent/osmates/a.txt".into()]))
        .unwrap_err();
    assert_eq!(error.code, RpcError::INVALID_PARAMS);
    assert!(surface.shown.lock().unwrap().is_empty());
}

#[test]
fn a_window_that_does_not_show_fails_the_call() {
    let (drags, surface) = drags();
    *surface.refuses.lock().unwrap() = Some(RpcError::new(
        RpcError::SYSTEM_ERROR,
        "AppKit made no window",
    ));
    let error = drags.take(TakeParams { x: 0, y: 10 }).unwrap_err();
    assert_eq!(error.message, "AppKit made no window");
    assert!(drags.ready().is_err(), "no window waits");
}

// `ready` finds the window of the call in flight, which may show after it asked, answers for each window once, and
// never for one that went.
#[test]
fn ready_answers_once_for_the_window_that_shows() {
    let (drags, surface) = drags();
    let asking = {
        let drags = Arc::clone(&drags);
        thread::spawn(move || drags.ready())
    };
    thread::sleep(Duration::from_millis(50));
    let taking = {
        let drags = Arc::clone(&drags);
        thread::spawn(move || drags.take(TakeParams { x: 2879, y: 700 }))
    };
    asking.join().unwrap().unwrap();
    surface.report(Event::Entered(Vec::new()));
    let (taken, linger) = taking.join().unwrap().unwrap();
    assert!(taken.files.is_empty() && linger.is_none());
    assert!(drags.ready().is_err(), "the window was given, and went");
}

// The files are measured as the clipboard's are, and the window stays until the drag ends on it, as the host lets the
// guest's button go there.
#[test]
fn a_take_reads_the_files_that_enter_and_stays_until_the_drag_ends() {
    let (drags, surface) = drags();
    let one = file("one.txt", b"12345");
    let folder = one.parent().unwrap().join("folder");
    fs::create_dir_all(&folder).unwrap();
    fs::write(folder.join("inside.txt"), b"abc").unwrap();
    let taking = {
        let drags = Arc::clone(&drags);
        thread::spawn(move || drags.take(TakeParams { x: 0, y: 450 }))
    };
    drags.ready().unwrap();
    let paths = vec![
        one.to_string_lossy().into_owned(),
        folder.to_string_lossy().into_owned(),
    ];
    surface.report(Event::Entered(paths.clone()));
    let (taken, linger) = taking.join().unwrap().unwrap();
    assert_eq!(
        taken.files,
        vec![
            Dragged {
                path: paths[0].clone(),
                folder: false,
                count: 1,
                bytes: 5
            },
            Dragged {
                path: paths[1].clone(),
                folder: true,
                count: 2,
                bytes: 3
            },
        ]
    );
    assert!(surface.closed.lock().unwrap().is_empty(), "it stays");
    let id = surface.last();
    let finishing = {
        let drags = Arc::clone(&drags);
        let linger = linger.unwrap();
        thread::spawn(move || drags.finish(linger))
    };
    thread::sleep(Duration::from_millis(50));
    assert!(surface.closed.lock().unwrap().is_empty());
    surface.report(Event::Done);
    finishing.join().unwrap();
    assert_eq!(*surface.closed.lock().unwrap(), vec![id]);
}

// Nothing with file URLs entered: the window goes at once, and the guest's drag goes on.
#[test]
fn a_take_nothing_enters_answers_none_and_goes() {
    let (drags, surface) = drags();
    let (taken, linger) = drags.take(TakeParams { x: 10, y: 0 }).unwrap();
    assert!(taken.files.is_empty() && linger.is_none());
    assert_eq!(*surface.closed.lock().unwrap(), vec![surface.last()]);
}

#[test]
fn begins_an_activity_that_keeps_app_nap_off() {
    crate::library::Library::open(c"/System/Library/Frameworks/Foundation.framework/Foundation")
        .unwrap();
    appkit::stay_awake().unwrap();
}

#[test]
fn names_the_effect_as_appkit_does() {
    assert_eq!(effect(0), Effect::None);
    assert_eq!(effect(1), Effect::Copy);
    assert_eq!(effect(4), Effect::Copy);
    assert_eq!(effect(2), Effect::Link);
    assert_eq!(effect(16), Effect::Move);
    assert_eq!(effect(1 | 16), Effect::Move);
}

// A new macOS machine's display is 2880 x 1800 pixels at 1440 x 900 points.
#[test]
fn windows_sit_under_the_point_and_along_the_edge_left_by() {
    let display = Display {
        points: (1440.0, 900.0),
        pixels: (2880, 1800),
    };
    assert_eq!(
        display.drop_frame((1000, 600)),
        Frame {
            x: 500.25 - 16.0,
            y: 900.0 - 300.25 - 16.0,
            width: 32.0,
            height: 32.0
        }
    );
    let strip = |x, y, width, height| Frame {
        x,
        y,
        width,
        height,
    };
    assert_eq!(display.take_frame((0, 700)), strip(0.0, 0.0, 16.0, 900.0));
    assert_eq!(
        display.take_frame((2879, 700)),
        strip(1424.0, 0.0, 16.0, 900.0)
    );
    assert_eq!(
        display.take_frame((800, 0)),
        strip(0.0, 884.0, 1440.0, 16.0)
    );
    assert_eq!(
        display.take_frame((800, 1799)),
        strip(0.0, 0.0, 1440.0, 16.0)
    );
    let inside = display.take_frame((1000, 600));
    assert_eq!((inside.width, inside.height), (32.0, 32.0));
}
