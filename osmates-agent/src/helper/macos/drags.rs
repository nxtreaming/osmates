// macOS begins a drag only at a press, which the helper cannot make without Device Control, so the host sends it.

pub mod appkit;

use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, mpsc};
use std::time::{Duration, Instant};

use crate::dragdrop::{Dragged, Dropped, Effect, Params, TakeParams, Taken};
use crate::protocol::RpcError;

// What the windows on AppKit's main thread report, in order.
#[derive(Debug, Clone, PartialEq)]
pub enum Event {
    Shown,
    Failed(RpcError),
    // A drop's drag began at the host's press.
    Began,
    Ended(Effect),
    // A drag entered the take's window, with the paths of its file URLs.
    Entered(Vec<String>),
    // The drag that entered left or ended there.
    Done,
}

// The helper's windows on AppKit's main thread, which the tests fake. Each call returns at once and reports through
// `events`; `close` takes a window down, and does nothing for one already gone.
pub trait Surface: Send + Sync {
    fn show_drop(&self, id: u64, files: Vec<String>, at: (u32, u32), events: mpsc::Sender<Event>);
    fn show_take(&self, id: u64, at: (u32, u32), events: mpsc::Sender<Event>);
    fn close(&self, id: u64);
}

#[derive(Debug, Clone, Copy)]
pub struct Timing {
    // For the window to show, and for the host's `ready` to find one.
    pub show: Duration,
    // From the window's showing to the host's press, and to the drag entering the take's window.
    pub press: Duration,
    pub enter: Duration,
    // For a drop's drag to end once it began, and for a take's to end on its window once its files went to the host.
    pub end: Duration,
}

// Within the daemon's wait for the helper, which is within the host's 20 seconds.
pub const TIMING: Timing = Timing {
    show: Duration::from_secs(2),
    press: Duration::from_secs(3),
    enter: Duration::from_secs(2),
    end: Duration::from_secs(8),
};

// The window the host's input is for: shown and not yet given to a `ready`.
#[derive(Default)]
struct Waiting {
    id: u64,
    open: bool,
    readied: bool,
}

pub struct Drags {
    surface: Arc<dyn Surface>,
    timing: Timing,
    next: AtomicU64,
    waiting: Mutex<Waiting>,
    changed: Condvar,
}

// A take whose files went to the host: its window stays until the drag ends there.
#[derive(Debug)]
pub struct Linger {
    id: u64,
    events: mpsc::Receiver<Event>,
    until: Instant,
}

impl Drags {
    pub fn new(surface: Arc<dyn Surface>, timing: Timing) -> Drags {
        Drags {
            surface,
            timing,
            next: AtomicU64::new(1),
            waiting: Mutex::new(Waiting::default()),
            changed: Condvar::new(),
        }
    }

    fn waiting(&self) -> std::sync::MutexGuard<'_, Waiting> {
        self.waiting
            .lock()
            .expect("the drags' lock is never poisoned")
    }

    fn shown(&self, id: u64) {
        *self.waiting() = Waiting {
            id,
            open: true,
            readied: false,
        };
        self.changed.notify_all();
    }

    fn closed(&self, id: u64) {
        let mut waiting = self.waiting();
        if waiting.id == id {
            waiting.open = false;
        }
        drop(waiting);
        self.surface.close(id);
    }

    // Once a window for the host's input is up, which the call that showed it may not have reached yet.
    pub fn ready(&self) -> Result<(), RpcError> {
        let deadline = Instant::now() + self.timing.show;
        let mut waiting = self.waiting();
        loop {
            if waiting.open && !waiting.readied {
                waiting.readied = true;
                return Ok(());
            }
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err(failed(
                    "no window of the helper waits for the host's pointer",
                ));
            }
            waiting = self
                .changed
                .wait_timeout(waiting, left)
                .expect("the drags' lock is never poisoned")
                .0;
        }
    }

    fn show(
        &self,
        show: impl FnOnce(u64, mpsc::Sender<Event>),
    ) -> Result<(u64, mpsc::Receiver<Event>), RpcError> {
        let id = self.next.fetch_add(1, Ordering::SeqCst);
        let (events, received) = mpsc::channel();
        show(id, events);
        match received.recv_timeout(self.timing.show) {
            Ok(Event::Shown) => {
                self.shown(id);
                Ok((id, received))
            }
            Ok(Event::Failed(error)) => {
                self.surface.close(id);
                Err(error)
            }
            _ => {
                self.surface.close(id);
                Err(failed("the helper's window did not show"))
            }
        }
    }

    // The files are the user's: a path the user cannot see is no drop.
    pub fn drop_files(&self, params: Params) -> Result<Dropped, RpcError> {
        if let Some(path) = params
            .paths
            .iter()
            .find(|path| Path::new(path).symlink_metadata().is_err())
        {
            return Err(RpcError::invalid_params(format!(
                "{path:?} does not exist in the guest"
            )));
        }
        let surface = Arc::clone(&self.surface);
        let (id, events) = self
            .show(|id, events| surface.show_drop(id, params.paths, (params.x, params.y), events))?;
        let outcome = self.drop_outcome(&events);
        self.closed(id);
        outcome
    }

    fn drop_outcome(&self, events: &mpsc::Receiver<Event>) -> Result<Dropped, RpcError> {
        let none = Dropped {
            effect: Effect::None,
        };
        match next(events, self.timing.press) {
            Some(Event::Began) => {}
            Some(Event::Ended(effect)) => return Ok(Dropped { effect }),
            Some(Event::Failed(error)) => return Err(error),
            // No press came: the window goes, and nothing dropped.
            _ => return Ok(none),
        }
        let until = Instant::now() + self.timing.end;
        loop {
            match next(events, until.saturating_duration_since(Instant::now())) {
                Some(Event::Ended(effect)) => return Ok(Dropped { effect }),
                Some(Event::Failed(error)) => return Err(error),
                Some(_) => {}
                None => return Err(failed("the drag in the guest did not end")),
            }
        }
    }

    // None when nothing with files entered the window in time, or the drag that entered has no files: the window then
    // goes at once, and the drag goes on beneath.
    pub fn take(&self, params: TakeParams) -> Result<(Taken, Option<Linger>), RpcError> {
        let surface = Arc::clone(&self.surface);
        let (id, events) =
            self.show(|id, events| surface.show_take(id, (params.x, params.y), events))?;
        let paths = loop {
            match next(&events, self.timing.enter) {
                Some(Event::Entered(paths)) => break paths,
                Some(Event::Failed(error)) => {
                    self.closed(id);
                    return Err(error);
                }
                Some(_) => {}
                None => break Vec::new(),
            }
        };
        if paths.is_empty() {
            self.closed(id);
            return Ok((Taken { files: Vec::new() }, None));
        }
        let files = paths
            .into_iter()
            .map(|path| {
                let (folder, count, bytes) = crate::clipboard::macos::measure(Path::new(&path));
                Dragged {
                    path,
                    folder,
                    count,
                    bytes,
                }
            })
            .collect();
        let linger = Linger {
            id,
            events,
            until: Instant::now() + self.timing.end,
        };
        Ok((Taken { files }, Some(linger)))
    }

    // After the files went to the host, which lets the guest's button go on the window.
    pub fn finish(&self, linger: Linger) {
        while let Some(event) = next(
            &linger.events,
            linger.until.saturating_duration_since(Instant::now()),
        ) {
            if matches!(event, Event::Done | Event::Failed(_)) {
                break;
            }
        }
        self.closed(linger.id);
    }
}

fn next(events: &mpsc::Receiver<Event>, wait: Duration) -> Option<Event> {
    events.recv_timeout(wait).ok()
}

fn failed(message: &str) -> RpcError {
    RpcError::new(RpcError::SYSTEM_ERROR, message)
}

// What a drag's operation did, as NSDragOperation names it: copy 1, link 2, generic 4, move 16.
pub fn effect(operation: usize) -> Effect {
    if operation & 16 != 0 {
        Effect::Move
    } else if operation & (1 | 4) != 0 {
        Effect::Copy
    } else if operation & 2 != 0 {
        Effect::Link
    } else {
        Effect::None
    }
}

// The main display as the helper's windows place themselves on it: its size in points and in the pixels the host's
// points are, from the native mode as the accessibility tree reads it (ADR-0081).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Display {
    pub points: (f64, f64),
    pub pixels: (u32, u32),
}

// A window's frame in AppKit's screen coordinates: points from the bottom left of the main display.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

// Room around the point for the host's press, and the depth of the take's strip, in points.
const DROP_SIDE: f64 = 32.0;
const STRIP: f64 = 16.0;

impl Display {
    fn scale(&self) -> f64 {
        if self.points.0 > 0.0 {
            f64::from(self.pixels.0) / self.points.0
        } else {
            1.0
        }
    }

    // The middle of the pixel, from the top left, in points.
    fn point(&self, at: (u32, u32)) -> (f64, f64) {
        let scale = self.scale();
        (
            (f64::from(at.0) + 0.5) / scale,
            (f64::from(at.1) + 0.5) / scale,
        )
    }

    pub fn drop_frame(&self, at: (u32, u32)) -> Frame {
        let (x, y) = self.point(at);
        Frame {
            x: x - DROP_SIDE / 2.0,
            y: self.points.1 - y - DROP_SIDE / 2.0,
            width: DROP_SIDE,
            height: DROP_SIDE,
        }
    }

    // A strip along the edge the drag left by, its whole length, so that the guest's pointer is over it wherever it
    // stays along that edge; a square around a point off the edges.
    pub fn take_frame(&self, at: (u32, u32)) -> Frame {
        let (width, height) = self.points;
        let (last_x, last_y) = (
            self.pixels.0.saturating_sub(1),
            self.pixels.1.saturating_sub(1),
        );
        if at.0 == 0 {
            Frame {
                x: 0.0,
                y: 0.0,
                width: STRIP,
                height,
            }
        } else if at.0 >= last_x {
            Frame {
                x: width - STRIP,
                y: 0.0,
                width: STRIP,
                height,
            }
        } else if at.1 == 0 {
            Frame {
                x: 0.0,
                y: height - STRIP,
                width,
                height: STRIP,
            }
        } else if at.1 >= last_y {
            Frame {
                x: 0.0,
                y: 0.0,
                width,
                height: STRIP,
            }
        } else {
            let (x, y) = self.point(at);
            Frame {
                x: x - STRIP,
                y: height - y - STRIP,
                width: 2.0 * STRIP,
                height: 2.0 * STRIP,
            }
        }
    }
}

#[cfg(test)]
pub mod tests;
