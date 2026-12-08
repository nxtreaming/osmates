// AT-SPI's source for the walk (ADR-0146): the registry's apps and their windows as roots, each element from one batch
// of calls, its children in chunks of up to 64 within the element budget, every call of a chunk sent before any reply
// is awaited, and the calls of its actions, over a Bus whose replies are D-Bus bodies or error names. On Wayland a box
// within its window is put on the display where the desktop says that window is, read once a request.

use std::collections::HashMap;
use std::rc::Rc;
use std::time::{Duration, Instant};

use super::places::{Offset, Places};
use super::replies::{self, Body, Ref, signature};
use super::{
    ACTIONS, Call, Detail, Interfaces, Place, Raw, SCREEN, States, Toolkit, WINDOW, choose,
    closes_on_focus, content, counts_focused, enabled, from_surface, has_boxes, holds_cells,
    holds_items, interface, is_password, marks, name, native, reads_text, role, state, takes,
};
use serde_json::Value;

use crate::protocol::RpcError;
use crate::tree::walk::{
    Accessibility, Bounds, Check, Fault, Job, Next, Pattern, Props, Rect, Refusal, Root, Source,
};
use crate::tree::{Action, Scope};

pub const CHUNK: usize = 64;
// A first call to an app waits a quarter of a second at most, as on Windows and macOS; any call two seconds.
pub const PROBE: Duration = Duration::from_millis(250);
pub const LONGEST: Duration = Duration::from_secs(2);
pub const ROOT_PATH: &str = "/org/a11y/atspi/accessible/root";
pub const DBUS: &str = "org.freedesktop.DBus";
pub const DBUS_PATH: &str = "/org/freedesktop/DBus";
pub const PROPERTIES: &str = "org.freedesktop.DBus.Properties";
// The bus daemon's answers about a name that left, and its answer to a call whose peer left without replying.
const GONE: [&str; 3] = [
    "org.freedesktop.DBus.Error.ServiceUnknown",
    "org.freedesktop.DBus.Error.NameHasNoOwner",
    "org.freedesktop.DBus.Error.NoReply",
];
const UNKNOWN_OBJECT: &str = "org.freedesktop.DBus.Error.UnknownObject";
// What the Bus answers once its connection closed.
pub const DISCONNECTED: &str = "org.freedesktop.DBus.Error.Disconnected";
// GetChildren past ATSPI_MAX_CHILDREN.
const INVALID_ARGS: &str = "org.freedesktop.DBus.Error.InvalidArgs";
const UNSUPPORTED: [&str; 5] = [
    "org.freedesktop.DBus.Error.UnknownMethod",
    "org.freedesktop.DBus.Error.UnknownInterface",
    "org.freedesktop.DBus.Error.UnknownProperty",
    "org.freedesktop.DBus.Error.NotSupported",
    INVALID_ARGS,
];
// Apps a helper remembers the toolkit and process of; unique names never come back, so the oldest are dropped.
const APPS: usize = 1024;

// A call's arguments.
#[derive(Debug, Clone, PartialEq)]
pub enum Args {
    None,
    Text(&'static str),
    Texts(&'static str, &'static str),
    Name(Rc<str>),
    Index(i32),
    Span(i32, i32),
    Coords(u32),
}

// One call to read something: its destination, path, interface, method, arguments and the reply's signature.
#[derive(Debug, Clone, PartialEq)]
pub struct Ask {
    pub to: Rc<str>,
    pub path: Rc<str>,
    pub interface: &'static str,
    pub method: &'static str,
    pub args: Args,
    pub reply: &'static str,
}

// Why a call has no reply body: the error name the bus or the app answered, or no answer in time.
#[derive(Debug, Clone, PartialEq)]
pub enum Failure {
    Named(String),
    TimedOut,
}

pub type Answer = Result<Body, Failure>;

// A call that acts; atspi's proxies carry these in the executable.
#[derive(Debug, Clone, PartialEq)]
pub enum Act {
    Do(i32),
    GrabFocus,
    ScrollTo,
    SetText(String),
    SetNumber(f64),
    SelectChild(i32),
    RowAt(i32),
    AddRowSelection(i32),
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Acted {
    Yes(bool),
    Row(i32),
    Done,
}

// What the source needs of the session: the accessibility bus, processes, and the X screen.
pub trait Bus {
    fn now(&mut self) -> Instant;
    // Every call is sent before any reply is awaited; each waits `wait` at most.
    fn ask(&mut self, asks: &[Ask], wait: Duration) -> Vec<Answer>;
    fn act(&mut self, to: &str, path: &str, act: &Act, wait: Duration) -> Result<Acted, Failure>;
    // The file name of the process's executable.
    fn executable(&mut self, pid: u32) -> Option<String>;
    // The X screen's size in pixels.
    fn screen(&mut self) -> Result<(u32, u32), String>;
    // Where a Wayland desktop shows its windows, and display 0; an error where it does not say.
    fn places(&mut self) -> Result<Places, String>;
    // The connection to the accessibility bus closed, as when at-spi-bus-launcher ended.
    fn closed(&mut self) -> bool;
}

// The helper's reads: the accessibility bus is connected at the first job and again at the job after its connection
// closed, the old connection's refs gone with it.
pub struct Reads<B: Bus, C: FnMut() -> Result<B, RpcError>> {
    connect: C,
    wayland: bool,
    seed: u64,
    // Each connection's refs take a tag of their own, so a ref from before a reconnection names nothing.
    connections: u64,
    current: Option<Accessibility<AtspiSource<B>>>,
}

impl<B: Bus, C: FnMut() -> Result<B, RpcError>> Reads<B, C> {
    pub fn new(connect: C, wayland: bool, seed: u64) -> Reads<B, C> {
        Reads {
            connect,
            wayland,
            seed,
            connections: 0,
            current: None,
        }
    }

    pub fn serve(&mut self, job: Job, arrived: Instant) -> Result<Value, RpcError> {
        let current = match &mut self.current {
            Some(current) => current,
            None => {
                let bus = (self.connect)()?;
                self.connections += 1;
                self.current.insert(Accessibility::new(
                    AtspiSource::new(bus, self.wayland),
                    self.seed.wrapping_add(self.connections),
                ))
            }
        };
        let outcome = current.serve(job, arrived);
        if current.source.bus().closed() {
            self.current = None;
        }
        outcome
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct App {
    pid: u32,
    toolkit: Toolkit,
    // Qt has no Properties.GetAll: such an app is read a property at a time.
    by_get: bool,
}

// What an element gives its children.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct Inner {
    place: Place,
    child_count: i32,
    // MANAGES_DESCENDANTS, as GTK 3's tree views: read by index, and only what shows.
    indexed: bool,
    // GTK 3's row cell, whose cells are folded into it.
    row_cell: bool,
}

#[derive(Debug)]
enum Listing {
    Refs(Vec<Ref>),
    Indexed(i32),
}

impl Listing {
    fn len(&self) -> usize {
        match self {
            Listing::Refs(refs) => refs.len(),
            Listing::Indexed(count) => (*count).max(0) as usize,
        }
    }
}

// A parent's children, and one chunk of them read.
struct Chunk {
    parent: Rc<Ref>,
    window: Rc<Ref>,
    inner: Inner,
    listing: Rc<Listing>,
    found: Vec<Result<(Node, Props<Detail>), Fault>>,
    // The position after the last child this chunk read.
    end: usize,
    // A child that shows was read in this chunk or one before it.
    shown: bool,
}

#[derive(Clone)]
pub struct Node {
    pub to: Rc<str>,
    pub path: Rc<str>,
    place: Place,
    inner: Inner,
    parent: Option<Rc<Ref>>,
    // The window it is in, none for a window.
    window: Option<Rc<Ref>>,
    at: Option<(Rc<Chunk>, usize)>,
}

impl Node {
    fn of(&self) -> Ref {
        Ref {
            to: self.to.to_string(),
            path: self.path.to_string(),
        }
    }

    // The window its children are in.
    fn home(&self) -> Rc<Ref> {
        self.window.clone().unwrap_or_else(|| Rc::new(self.of()))
    }
}

// An element to read and what its parent tells it.
struct Wanted {
    found: Ref,
    place: Place,
    parent: Option<Rc<Ref>>,
    window: Option<Rc<Ref>>,
}

type Read = Result<Option<(Node, Props<Detail>, Raw)>, Fault>;
type Roots = (Vec<Root<Node, Detail>>, Scope);
// A row cell's name and whether one of its cells is focused.
type Cells = Option<(String, bool)>;
// An app's name and its windows, none when it did not answer its probe.
type Apps = Vec<(Rc<str>, Option<Vec<Ref>>)>;

fn failure(answer: &Answer) -> Option<&str> {
    match answer {
        Err(Failure::Named(name)) => Some(name),
        _ => None,
    }
}

fn gone(answer: &Answer) -> bool {
    failure(answer).is_some_and(|name| GONE.contains(&name))
}

fn timed_out(answer: &Answer) -> bool {
    matches!(answer, Err(Failure::TimedOut))
}

fn decoded<T>(answer: &Answer, decode: impl FnOnce(&Body) -> Result<T, String>) -> Option<T> {
    answer.as_ref().ok().and_then(|body| decode(body).ok())
}

fn fault_of(failure: &Failure) -> Fault {
    match failure {
        Failure::TimedOut => Fault::TimedOut,
        Failure::Named(name) if GONE.contains(&name.as_str()) || name == UNKNOWN_OBJECT => {
            Fault::Gone
        }
        Failure::Named(name) if UNSUPPORTED.contains(&name.as_str()) => Fault::Unsupported,
        Failure::Named(name) if name == DISCONNECTED => Fault::Other(
            "the helper's connection to the accessibility bus closed; the next request connects again"
                .to_string(),
        ),
        Failure::Named(name) => {
            Fault::Other(format!("its program answered {}", replies::cut(name, 128)))
        }
    }
}

fn call(to: &Rc<str>, path: &Rc<str>, interface: &'static str, method: &'static str) -> Ask {
    Ask {
        to: Rc::clone(to),
        path: Rc::clone(path),
        interface,
        method,
        args: Args::None,
        reply: "",
    }
}

fn with(mut asked: Ask, args: Args, reply: &'static str) -> Ask {
    asked.args = args;
    asked.reply = reply;
    asked
}

fn get(to: &Rc<str>, path: &Rc<str>, of: &'static str, property: &'static str) -> Ask {
    with(
        call(to, path, PROPERTIES, "Get"),
        Args::Texts(of, property),
        signature::PROPERTY,
    )
}

fn get_all(to: &Rc<str>, path: &Rc<str>, of: &'static str) -> Ask {
    with(
        call(to, path, PROPERTIES, "GetAll"),
        Args::Text(of),
        signature::PROPERTIES,
    )
}

fn accessible(to: &Rc<str>, path: &Rc<str>, method: &'static str, reply: &'static str) -> Ask {
    with(
        call(to, path, interface::ACCESSIBLE, method),
        Args::None,
        reply,
    )
}

pub struct AtspiSource<B: Bus> {
    bus: B,
    wayland: bool,
    // Where the desktop shows its windows, read at the request's first need: none when it does not say.
    places: Option<Option<Rc<Places>>>,
    // Each window's offset in this request.
    offsets: HashMap<Ref, Option<Offset>>,
    deadline: Instant,
    // The elements this request may still read.
    left: u32,
    offscreen: bool,
    apps: HashMap<Rc<str>, App>,
    // In a subtree read by ref, the app whose window is active.
    focus_app: Option<Rc<str>>,
}

impl<B: Bus> AtspiSource<B> {
    pub fn new(bus: B, wayland: bool) -> AtspiSource<B> {
        let mut bus = bus;
        let deadline = bus.now();
        AtspiSource {
            bus,
            wayland,
            places: None,
            offsets: HashMap::new(),
            deadline,
            left: u32::MAX,
            offscreen: false,
            apps: HashMap::new(),
            focus_app: None,
        }
    }

    pub fn bus(&mut self) -> &mut B {
        &mut self.bus
    }

    // The time a call may wait: what is left, at most `longest`.
    fn wait(&mut self, longest: Duration) -> Result<Duration, Fault> {
        let left = self.deadline.saturating_duration_since(self.bus.now());
        if left.is_zero() {
            return Err(Fault::TimedOut);
        }
        Ok(left.min(longest))
    }

    fn ask(&mut self, asks: &[Ask], longest: Duration) -> Result<Vec<Answer>, Fault> {
        if asks.is_empty() {
            return Ok(Vec::new());
        }
        let wait = self.wait(longest)?;
        let mut answers = self.bus.ask(asks, wait);
        answers.resize(asks.len(), Err(Failure::TimedOut));
        Ok(answers)
    }

    fn app_of(&self, to: &str) -> App {
        self.apps.get(to).copied().unwrap_or_default()
    }

    fn read_places(&mut self) -> Option<Rc<Places>> {
        if self.places.is_none() {
            self.places = Some(self.bus.places().ok().map(Rc::new));
        }
        self.places.clone().flatten()
    }

    // Whether a position within a window can become a box in this request: the desktop says where its windows are and
    // where display 0 is.
    fn places_known(&mut self) -> bool {
        self.read_places()
            .is_some_and(|places| places.display.is_some())
    }

    fn offset_of(&mut self, app: App, title: &str, own: Option<Rect>) -> Option<Offset> {
        let places = self.read_places()?;
        places.offset(app.pid, title, own?, from_surface(app.toolkit))
    }

    fn remember(&mut self, to: Rc<str>, app: App) {
        if self.apps.len() >= APPS && !self.apps.contains_key(&to) {
            self.apps.clear();
        }
        self.apps.insert(to, app);
    }

    // The process and toolkit of names not met yet, as a child of another app's connection (an ATK socket's plug).
    fn learn_apps(&mut self, wanted: &[Wanted]) -> Result<(), Fault> {
        let mut unknown: Vec<Rc<str>> = Vec::new();
        for item in wanted {
            let to: Rc<str> = item.found.to.as_str().into();
            if !self.apps.contains_key(&to) && !unknown.contains(&to) {
                unknown.push(to);
            }
        }
        if unknown.is_empty() {
            return Ok(());
        }
        let root: Rc<str> = ROOT_PATH.into();
        let (dbus, dbus_path): (Rc<str>, Rc<str>) = (DBUS.into(), DBUS_PATH.into());
        let mut asks = Vec::new();
        for to in &unknown {
            asks.push(with(
                call(&dbus, &dbus_path, DBUS, "GetConnectionUnixProcessID"),
                Args::Name(Rc::clone(to)),
                signature::UINT,
            ));
            asks.push(get(to, &root, interface::APPLICATION, "ToolkitName"));
            asks.push(get(to, &root, interface::APPLICATION, "Version"));
        }
        let answers = self.ask(&asks, LONGEST)?;
        for (to, answers) in unknown.into_iter().zip(answers.chunks(3)) {
            let text = |answer: &Answer| {
                decoded(answer, |body| replies::text_property(body, 64)).unwrap_or_default()
            };
            let app = App {
                pid: decoded(&answers[0], replies::uint).unwrap_or(0),
                toolkit: Toolkit::named(&text(&answers[1]), &text(&answers[2])),
                by_get: false,
            };
            self.remember(to, app);
        }
        Ok(())
    }

    fn accessible_gets(to: &Rc<str>, path: &Rc<str>) -> [Ask; 4] {
        replies::ACCESSIBLE.map(|property| get(to, path, interface::ACCESSIBLE, property))
    }

    // Name, description, child count and id from GetAll, or four Gets.
    fn properties(answers: &[Answer], by_get: bool) -> Option<replies::Accessible> {
        if !by_get {
            return decoded(&answers[0], replies::accessible);
        }
        let text = |answer: &Answer, chars| {
            decoded(answer, |body| replies::text_property(body, chars)).unwrap_or_default()
        };
        Some(replies::Accessible {
            name: text(&answers[0], replies::NAME_CHARS),
            description: text(&answers[1], replies::NAME_CHARS),
            child_count: decoded(&answers[2], replies::count_property).unwrap_or(0),
            id: text(&answers[3], replies::ID_CHARS),
        })
    }

    // Elements in one batch for their properties, role, states and interfaces, a second by their interfaces for their
    // box, actions, value and text, and a third for their actions' names; a GTK 3 row cell also reads its cells.
    fn read_many(&mut self, wanted: Vec<Wanted>) -> Result<Vec<Read>, Fault> {
        self.learn_apps(&wanted)?;
        let names: Vec<(Rc<str>, Rc<str>)> = wanted
            .iter()
            .map(|item| {
                (
                    item.found.to.as_str().into(),
                    item.found.path.as_str().into(),
                )
            })
            .collect();
        let mut first = Vec::new();
        for (to, path) in &names {
            if self.app_of(to).by_get {
                first.extend(Self::accessible_gets(to, path));
            } else {
                first.push(get_all(to, path, interface::ACCESSIBLE));
            }
            first.push(accessible(to, path, "GetRole", signature::ROLE));
            first.push(accessible(to, path, "GetState", signature::STATES));
            first.push(accessible(to, path, "GetInterfaces", signature::INTERFACES));
        }
        let answers = self.ask(&first, LONGEST)?;
        let mut at = 0;
        let mut firsts: Vec<(bool, Vec<Answer>)> = Vec::new();
        for (to, _) in &names {
            let by_get = self.app_of(to).by_get;
            let count = if by_get { 7 } else { 4 };
            firsts.push((by_get, answers[at..at + count].to_vec()));
            at += count;
        }
        // Qt answers GetAll with an error and its role and states: its app reads by Get from now on, which is never a
        // reason to call it gone. An element that went away answers all three with errors and leaves its app on GetAll.
        let mut again = Vec::new();
        for (index, (to, _)) in names.iter().enumerate() {
            let (by_get, answers) = &firsts[index];
            if !by_get
                && answers[0].is_err()
                && !gone(&answers[0])
                && !timed_out(&answers[0])
                && answers[1].is_ok()
                && answers[2].is_ok()
            {
                let mut app = self.app_of(to);
                app.by_get = true;
                self.remember(Rc::clone(to), app);
                again.push(index);
            }
        }
        if !again.is_empty() {
            let asks: Vec<Ask> = again
                .iter()
                .flat_map(|&index| {
                    let (to, path) = &names[index];
                    Self::accessible_gets(to, path)
                })
                .collect();
            let answers = self.ask(&asks, LONGEST)?;
            for (&index, gets) in again.iter().zip(answers.chunks(4)) {
                let rest = firsts[index].1[1..].to_vec();
                firsts[index] = (true, [gets.to_vec(), rest].concat());
            }
        }
        let mut raws: Vec<Result<Option<Raw>, Fault>> = Vec::new();
        for (by_get, answers) in &firsts {
            let props = if *by_get {
                &answers[..4]
            } else {
                &answers[..1]
            };
            let rest = if *by_get {
                &answers[4..]
            } else {
                &answers[1..]
            };
            let (role_answer, states_answer, interfaces_answer) = (&rest[0], &rest[1], &rest[2]);
            if answers.iter().any(gone)
                || [role_answer, states_answer]
                    .into_iter()
                    .any(|answer| failure(answer) == Some(UNKNOWN_OBJECT))
            {
                raws.push(Ok(None));
                continue;
            }
            if timed_out(role_answer) || timed_out(states_answer) {
                raws.push(Err(Fault::TimedOut));
                continue;
            }
            let states = States(decoded(states_answer, replies::states).unwrap_or([0, 0]));
            if states.has(state::DEFUNCT) {
                raws.push(Ok(None));
                continue;
            }
            let properties = Self::properties(props, *by_get).unwrap_or_default();
            let interfaces = decoded(interfaces_answer, replies::interfaces)
                .map(|names| Interfaces::named(&names))
                .unwrap_or_default();
            raws.push(Ok(Some(Raw {
                role: decoded(role_answer, replies::role).unwrap_or(0),
                name: properties.name,
                description: properties.description,
                id: properties.id,
                child_count: properties.child_count,
                states,
                interfaces,
                ..Raw::default()
            })));
        }
        let cells = self.read_cells(&names, &raws)?;
        self.read_second(&names, &mut raws)?;
        let homes: Vec<Option<Rc<Ref>>> = wanted.iter().map(|item| item.window.clone()).collect();
        self.place(&names, &homes, &mut raws)?;
        Ok(wanted
            .into_iter()
            .zip(names)
            .zip(raws)
            .zip(cells)
            .map(|(((item, (to, path)), raw), cells)| {
                let raw = match raw {
                    Ok(Some(raw)) => raw,
                    Ok(None) => return Ok(None),
                    Err(fault) => return Err(fault),
                };
                let (node, props) = self.build((to, path), item, &raw, cells);
                Ok(Some((node, props, raw)))
            })
            .collect())
    }

    // A row cell's name and focus from its cells: the first named one's name, and focused when any cell is.
    fn read_cells(
        &mut self,
        names: &[(Rc<str>, Rc<str>)],
        raws: &[Result<Option<Raw>, Fault>],
    ) -> Result<Vec<Cells>, Fault> {
        let holders: Vec<usize> = (0..raws.len())
            .filter(|&index| matches!(&raws[index], Ok(Some(raw)) if holds_cells(raw)))
            .collect();
        let mut cells = vec![None; raws.len()];
        if holders.is_empty() {
            return Ok(cells);
        }
        let asks: Vec<Ask> = holders
            .iter()
            .map(|&index| {
                let (to, path) = &names[index];
                accessible(to, path, "GetChildren", signature::CHILDREN)
            })
            .collect();
        let answers = self.ask(&asks, LONGEST)?;
        let mut lists: Vec<(usize, Vec<Ref>)> = Vec::new();
        for (&index, answer) in holders.iter().zip(&answers) {
            if let Some((children, _)) = decoded(answer, replies::children) {
                let children: Vec<Ref> = children.into_iter().take(CHUNK).collect();
                self.left = self.left.saturating_sub(children.len() as u32);
                lists.push((index, children));
            }
        }
        let mut asks = Vec::new();
        for (_, children) in &lists {
            for child in children {
                let (to, path): (Rc<str>, Rc<str>) =
                    (child.to.as_str().into(), child.path.as_str().into());
                asks.push(get(&to, &path, interface::ACCESSIBLE, "Name"));
                asks.push(accessible(&to, &path, "GetRole", signature::ROLE));
                asks.push(accessible(&to, &path, "GetState", signature::STATES));
            }
        }
        let answers = self.ask(&asks, LONGEST)?;
        let mut answers = answers.chunks(3);
        for (index, children) in lists {
            let mut named = None;
            let mut focused = false;
            let mut all_cells = !children.is_empty();
            for _ in &children {
                let Some(answer) = answers.next() else { break };
                let role = decoded(&answer[1], replies::role).unwrap_or(0);
                all_cells &= role == role::TABLE_CELL;
                let states = States(decoded(&answer[2], replies::states).unwrap_or([0, 0]));
                focused |= states.has(state::FOCUSED);
                let name = decoded(&answer[0], |body| {
                    replies::text_property(body, replies::NAME_CHARS)
                })
                .unwrap_or_default();
                if named.is_none() && !name.trim().is_empty() {
                    named = Some(name);
                }
            }
            if all_cells {
                cells[index] = Some((named.unwrap_or_default(), focused));
            }
        }
        Ok(cells)
    }

    // Positions within a window onto the display, on Wayland: each window's offset from its own read in this batch,
    // else from its name and its extents within itself, read in one batch.
    fn place(
        &mut self,
        names: &[(Rc<str>, Rc<str>)],
        homes: &[Option<Rc<Ref>>],
        raws: &mut [Result<Option<Raw>, Fault>],
    ) -> Result<(), Fault> {
        if !self.wayland {
            return Ok(());
        }
        for (index, (to, path)) in names.iter().enumerate() {
            let Ok(Some(raw)) = &raws[index] else {
                continue;
            };
            if homes[index].is_some() || raw.extents.is_none() {
                continue;
            }
            let app = self.app_of(to);
            let (title, own) = (raw.name.clone(), raw.extents);
            let offset = self.offset_of(app, &title, own);
            self.offsets.insert(
                Ref {
                    to: to.to_string(),
                    path: path.to_string(),
                },
                offset,
            );
        }
        let mut missing: Vec<Rc<Ref>> = Vec::new();
        for index in 0..names.len() {
            if let (Ok(Some(raw)), Some(home)) = (&raws[index], &homes[index])
                && raw.extents.is_some()
                && !self.offsets.contains_key(home.as_ref())
                && !missing.contains(home)
            {
                missing.push(Rc::clone(home));
            }
        }
        if !missing.is_empty() {
            let mut asks = Vec::new();
            for window in &missing {
                let (to, path): (Rc<str>, Rc<str>) =
                    (window.to.as_str().into(), window.path.as_str().into());
                asks.push(get(&to, &path, interface::ACCESSIBLE, "Name"));
                asks.push(with(
                    call(&to, &path, interface::COMPONENT, "GetExtents"),
                    Args::Coords(WINDOW),
                    signature::EXTENTS,
                ));
            }
            let answers = self.ask(&asks, LONGEST)?;
            for (window, answers) in missing.iter().zip(answers.chunks(2)) {
                let title = decoded(&answers[0], |body| {
                    replies::text_property(body, replies::NAME_CHARS)
                })
                .unwrap_or_default();
                let own = decoded(&answers[1], replies::extents).flatten();
                let app = self.app_of(&window.to);
                let offset = self.offset_of(app, &title, own);
                self.offsets.insert(window.as_ref().clone(), offset);
            }
        }
        for (index, (to, path)) in names.iter().enumerate() {
            let key = match &homes[index] {
                Some(home) => home.as_ref().clone(),
                None => Ref {
                    to: to.to_string(),
                    path: path.to_string(),
                },
            };
            let offset = self.offsets.get(&key).copied().flatten();
            if let Ok(Some(raw)) = &mut raws[index] {
                raw.extents =
                    offset.and_then(|offset| raw.extents.and_then(|rect| offset.apply(rect)));
            }
        }
        Ok(())
    }

    // The box, the number of actions, the value and the text, then the names of the first actions.
    fn read_second(
        &mut self,
        names: &[(Rc<str>, Rc<str>)],
        raws: &mut [Result<Option<Raw>, Fault>],
    ) -> Result<(), Fault> {
        #[derive(Clone, Copy)]
        enum Part {
            Extents,
            Actions,
            Values,
            Value(usize),
            Text,
        }
        let mut asks = Vec::new();
        let mut parts = Vec::new();
        for (index, (to, path)) in names.iter().enumerate() {
            let Ok(Some(raw)) = &raws[index] else {
                continue;
            };
            let app = self.app_of(to);
            if raw.interfaces.component
                && raw.role != role::APPLICATION
                && has_boxes(app.toolkit)
                && (!self.wayland || self.places_known())
            {
                asks.push(with(
                    call(to, path, interface::COMPONENT, "GetExtents"),
                    Args::Coords(if self.wayland { WINDOW } else { SCREEN }),
                    signature::EXTENTS,
                ));
                parts.push((index, Part::Extents));
            }
            if raw.interfaces.action {
                asks.push(get(to, path, interface::ACTION, "NActions"));
                parts.push((index, Part::Actions));
            }
            if raw.interfaces.value {
                if app.by_get {
                    for (at, property) in replies::VALUE.into_iter().enumerate() {
                        asks.push(get(to, path, interface::VALUE, property));
                        parts.push((index, Part::Value(at)));
                    }
                } else {
                    asks.push(get_all(to, path, interface::VALUE));
                    parts.push((index, Part::Values));
                }
            }
            if raw.interfaces.text && reads_text(raw.role) && !is_password(raw) {
                asks.push(with(
                    call(to, path, interface::TEXT, "GetText"),
                    Args::Span(0, replies::TEXT_CHARS as i32),
                    signature::TEXT,
                ));
                parts.push((index, Part::Text));
            }
        }
        let answers = self.ask(&asks, LONGEST)?;
        let mut counts = vec![0usize; raws.len()];
        let mut values: HashMap<usize, [Option<f64>; 3]> = HashMap::new();
        for ((index, part), answer) in parts.into_iter().zip(&answers) {
            let Ok(Some(raw)) = &mut raws[index] else {
                continue;
            };
            match part {
                Part::Extents => raw.extents = decoded(answer, replies::extents).flatten(),
                Part::Actions => {
                    counts[index] = decoded(answer, replies::count_property).unwrap_or(0) as usize;
                }
                Part::Values => {
                    if let Some(numbers) = decoded(answer, replies::numbers) {
                        values.insert(index, numbers);
                    }
                }
                Part::Value(at) => {
                    values.entry(index).or_insert([None; 3])[at] =
                        decoded(answer, replies::number_property);
                }
                Part::Text => {
                    raw.text = decoded(answer, |body| replies::text(body, replies::TEXT_CHARS));
                }
            }
        }
        for (index, [current, minimum, maximum]) in values {
            if let Ok(Some(raw)) = &mut raws[index] {
                raw.value = current;
                raw.range = minimum.zip(maximum);
            }
        }
        let mut asks = Vec::new();
        let mut owners = Vec::new();
        for (index, (to, path)) in names.iter().enumerate() {
            for action in 0..counts[index].min(ACTIONS) {
                asks.push(with(
                    call(to, path, interface::ACTION, "GetName"),
                    Args::Index(action as i32),
                    signature::TEXT,
                ));
                owners.push(index);
            }
        }
        let answers = self.ask(&asks, LONGEST)?;
        for (index, answer) in owners.into_iter().zip(&answers) {
            if let Ok(Some(raw)) = &mut raws[index] {
                raw.actions.push(
                    decoded(answer, |body| replies::text(body, replies::ACTION_CHARS))
                        .unwrap_or_default(),
                );
            }
        }
        Ok(())
    }

    fn build(
        &self,
        (to, path): (Rc<str>, Rc<str>),
        wanted: Wanted,
        raw: &Raw,
        cells: Cells,
    ) -> (Node, Props<Detail>) {
        let (place, parent, window) = (wanted.place, wanted.parent, wanted.window);
        let app = self.app_of(&to);
        let detail = Detail::new(raw, place, app.toolkit);
        let row_cell = cells.is_some();
        let (cell_name, cell_focused) = cells.unwrap_or_default();
        let states = if cell_focused {
            raw.states.with(state::FOCUSED)
        } else {
            raw.states
        };
        let shows = raw.states.shows();
        let props = Props {
            role: super::role(raw, &place),
            native: native(raw.role),
            name: if cell_name.trim().is_empty() {
                name(raw)
            } else {
                cell_name
            },
            id: raw.id.clone(),
            rect: raw.extents,
            enabled: enabled(&raw.states),
            offscreen: !shows,
            hidden: !shows,
            focusable: raw.states.has(state::FOCUSABLE),
            has_keyboard_focus: counts_focused(&states, &place),
            password: is_password(raw),
            process: app.pid,
            handle: 0,
            marks: marks(&detail),
            takes: takes(&detail),
            content: content(raw),
            closes_on_focus: closes_on_focus(raw.role),
            condition: None,
            blocks_parent: false,
            detail,
        };
        let node = Node {
            to,
            path,
            place,
            inner: Inner {
                place: place.inner(raw),
                child_count: raw.child_count,
                indexed: raw.states.has(state::MANAGES_DESCENDANTS),
                row_cell,
            },
            parent,
            window,
            at: None,
        };
        (node, props)
    }

    // The children at the listing's positions from `start`, a chunk within the element budget at a time, until one
    // holds a child to walk.
    fn chunk(
        &mut self,
        parent: Rc<Ref>,
        window: Rc<Ref>,
        inner: Inner,
        listing: Rc<Listing>,
        mut start: usize,
        mut shown: bool,
    ) -> Result<Option<Rc<Chunk>>, Fault> {
        loop {
            let length = listing.len();
            if start >= length {
                return Ok(None);
            }
            if self.left == 0 {
                return Err(Fault::Other("the element budget ended".to_string()));
            }
            let count = CHUNK.min(self.left as usize).min(length - start);
            let end = start + count;
            let refs: Vec<Ref> = match listing.as_ref() {
                Listing::Refs(refs) => refs[start..end].to_vec(),
                Listing::Indexed(_) => self.by_index(&parent, start, end)?,
            };
            self.left = self.left.saturating_sub(count as u32);
            let wanted = refs
                .into_iter()
                .map(|found| Wanted {
                    found,
                    place: inner.place,
                    parent: Some(Rc::clone(&parent)),
                    window: Some(Rc::clone(&window)),
                })
                .collect();
            let reads = self.read_many(wanted)?;
            let indexed = matches!(listing.as_ref(), Listing::Indexed(_));
            let mut found = Vec::new();
            let mut shows_here = false;
            for read in reads {
                match read {
                    Ok(Some((node, props, raw))) => {
                        let shows = raw.states.shows();
                        shows_here |= shows;
                        if indexed && !shows && !self.offscreen {
                            continue;
                        }
                        found.push(Ok((node, props)));
                    }
                    Ok(None) => {}
                    Err(fault) => found.push(Err(fault)),
                }
            }
            // A managed list scrolled away from its rows: once a chunk after a shown row shows none, the rest are cut.
            if indexed && !self.offscreen && shown && !shows_here && found.is_empty() {
                return Err(Fault::Other(
                    "the rest of its list does not show".to_string(),
                ));
            }
            shown |= shows_here;
            if found.is_empty() {
                start = end;
                continue;
            }
            return Ok(Some(Rc::new(Chunk {
                parent,
                window,
                inner,
                listing,
                found,
                end,
                shown,
            })));
        }
    }

    fn by_index(&mut self, parent: &Ref, start: usize, end: usize) -> Result<Vec<Ref>, Fault> {
        let (to, path): (Rc<str>, Rc<str>) =
            (parent.to.as_str().into(), parent.path.as_str().into());
        let asks: Vec<Ask> = (start..end)
            .map(|index| {
                with(
                    accessible(&to, &path, "GetChildAtIndex", signature::CHILD),
                    Args::Index(index as i32),
                    signature::CHILD,
                )
            })
            .collect();
        let answers = self.ask(&asks, LONGEST)?;
        if answers.iter().all(gone) {
            return Err(Fault::Gone);
        }
        Ok(answers
            .iter()
            .filter_map(|answer| decoded(answer, replies::child).flatten())
            .collect())
    }

    fn child(&mut self, chunk: Rc<Chunk>, index: usize) -> Next<Node, Detail> {
        if let Some(found) = chunk.found.get(index) {
            return match found {
                Ok((node, props)) => {
                    let mut node = node.clone();
                    node.at = Some((Rc::clone(&chunk), index));
                    Ok(Some((node, props.clone())))
                }
                Err(fault) => Err(fault.clone()),
            };
        }
        match self.chunk(
            Rc::clone(&chunk.parent),
            Rc::clone(&chunk.window),
            chunk.inner,
            Rc::clone(&chunk.listing),
            chunk.end,
            chunk.shown,
        )? {
            Some(next) => self.child(next, 0),
            None => Ok(None),
        }
    }

    // The registry's apps in its order: each one's windows, toolkit and process from one probe of a quarter second.
    fn discover(&mut self) -> Result<Apps, Fault> {
        let (registry, root): (Rc<str>, Rc<str>) = (replies::REGISTRY.into(), ROOT_PATH.into());
        let answers = self.ask(
            &[accessible(
                &registry,
                &root,
                "GetChildren",
                signature::CHILDREN,
            )],
            LONGEST,
        )?;
        if gone(&answers[0]) {
            return Err(Fault::Other(
                "the accessibility registry is not running".to_string(),
            ));
        }
        let (apps, _) = match &answers[0] {
            Ok(body) => replies::children(body).map_err(Fault::Other)?,
            Err(failure) => return Err(fault_of(failure)),
        };
        let (dbus, dbus_path): (Rc<str>, Rc<str>) = (DBUS.into(), DBUS_PATH.into());
        let mut asks = Vec::new();
        let named: Vec<(Rc<str>, Rc<str>)> = apps
            .iter()
            .map(|app| (app.to.as_str().into(), app.path.as_str().into()))
            .collect();
        for (to, path) in &named {
            asks.push(accessible(to, path, "GetChildren", signature::CHILDREN));
            asks.push(get(to, path, interface::APPLICATION, "ToolkitName"));
            asks.push(get(to, path, interface::APPLICATION, "Version"));
            asks.push(with(
                call(&dbus, &dbus_path, DBUS, "GetConnectionUnixProcessID"),
                Args::Name(Rc::clone(to)),
                signature::UINT,
            ));
        }
        let answers = self.ask(&asks, PROBE)?;
        let late = self.bus.now() >= self.deadline;
        let mut found = Vec::new();
        for ((to, _), answers) in named.into_iter().zip(answers.chunks(4)) {
            if gone(&answers[0]) {
                continue;
            }
            if timed_out(&answers[0]) && late {
                return Err(Fault::TimedOut);
            }
            let text = |answer: &Answer| {
                decoded(answer, |body| replies::text_property(body, 64)).unwrap_or_default()
            };
            let known = self.app_of(&to);
            let app = App {
                pid: decoded(&answers[3], replies::uint).unwrap_or(known.pid),
                toolkit: if answers[1].is_ok() {
                    Toolkit::named(&text(&answers[1]), &text(&answers[2]))
                } else {
                    known.toolkit
                },
                by_get: known.by_get,
            };
            self.remember(Rc::clone(&to), app);
            let windows = if timed_out(&answers[0]) {
                None
            } else {
                Some(
                    decoded(&answers[0], replies::children)
                        .map(|(windows, _)| windows)
                        .unwrap_or_default(),
                )
            };
            found.push((to, windows));
        }
        Ok(found)
    }

    // Windows that hold a menu: GTK puts an open menu in a window of its own.
    fn hold_menus(&mut self, windows: &[&Node]) -> Result<Vec<bool>, Fault> {
        if windows.is_empty() {
            return Ok(Vec::new());
        }
        let asks: Vec<Ask> = windows
            .iter()
            .map(|node| accessible(&node.to, &node.path, "GetChildren", signature::CHILDREN))
            .collect();
        let answers = self.ask(&asks, LONGEST)?;
        let lists: Vec<Vec<Ref>> = answers
            .iter()
            .map(|answer| {
                decoded(answer, replies::children)
                    .map(|(children, _)| children.into_iter().take(4).collect())
                    .unwrap_or_default()
            })
            .collect();
        let asks: Vec<Ask> = lists
            .iter()
            .flatten()
            .map(|child| {
                let (to, path): (Rc<str>, Rc<str>) =
                    (child.to.as_str().into(), child.path.as_str().into());
                accessible(&to, &path, "GetRole", signature::ROLE)
            })
            .collect();
        let answers = self.ask(&asks, LONGEST)?;
        let mut answers = answers.iter();
        Ok(lists
            .iter()
            .map(|children| {
                children
                    .iter()
                    .filter_map(|_| answers.next())
                    .filter_map(|answer| decoded(answer, replies::role))
                    .any(|role| matches!(role, role::MENU | role::POPUP_MENU))
            })
            .collect())
    }

    // An app that did not answer its probe, listed as one root by its program.
    fn unresponsive(&mut self, to: &str) -> Root<Node, Detail> {
        let pid = self.app_of(to).pid;
        let title = self
            .bus
            .executable(pid)
            .unwrap_or_else(|| replies::cut(to, 64));
        Root {
            handle: 0,
            process: pid,
            title,
            frame: Default::default(),
            native: "application",
            node: None,
            popup: false,
            check: Some(Check::Unresponsive),
        }
    }

    // The roots front to back as decision 4 orders them, and the scope taken.
    fn windows(&mut self, scope: Scope) -> Result<Roots, Fault> {
        let apps = self.discover()?;
        let mut wanted = Vec::new();
        let mut owners = Vec::new();
        for (index, (to, windows)) in apps.iter().enumerate() {
            let app_ref = Rc::new(Ref {
                to: to.to_string(),
                path: ROOT_PATH.to_string(),
            });
            for window in windows.iter().flatten() {
                wanted.push(Wanted {
                    found: window.clone(),
                    place: Place {
                        parent: role::APPLICATION,
                        ..Place::default()
                    },
                    parent: Some(Rc::clone(&app_ref)),
                    window: None,
                });
                owners.push(index);
            }
        }
        let mut read = Vec::new();
        let mut rest = wanted;
        while !rest.is_empty() {
            let tail = rest.split_off(rest.len().min(CHUNK));
            read.extend(self.read_many(rest)?);
            rest = tail;
        }
        let mut windows: Vec<(usize, Node, Props<Detail>, Raw)> = Vec::new();
        for (owner, read) in owners.into_iter().zip(read) {
            if let Ok(Some((node, props, raw))) = read {
                windows.push((owner, node, props, raw));
            }
        }
        let active = windows.iter().position(|(_, _, _, raw)| {
            raw.states.has(state::ACTIVE) && raw.states.shows() && raw.child_count > 0
        });
        let active_app = active.map(|at| windows[at].0);
        let candidates: Vec<usize> = (0..windows.len())
            .filter(|&at| {
                Some(at) != active
                    && Some(windows[at].0) == active_app
                    && windows[at].3.states.shows()
            })
            .collect();
        let held: Vec<usize> = candidates
            .iter()
            .copied()
            .filter(|&at| windows[at].3.role == role::WINDOW)
            .collect();
        let holds = {
            let nodes: Vec<&Node> = held.iter().map(|&at| &windows[at].1).collect();
            self.hold_menus(&nodes)?
        };
        let popups: Vec<usize> = candidates
            .into_iter()
            .filter(|&at| {
                matches!(
                    windows[at].3.role,
                    role::POPUP_MENU | role::MENU | role::TOOL_TIP
                ) || held
                    .iter()
                    .position(|&window| window == at)
                    .is_some_and(|position| holds[position])
            })
            .collect();
        for &at in popups.iter().chain(active.iter()) {
            windows[at].1.place.focus_root = true;
            windows[at].1.inner.place.focus_root = true;
        }
        let modal: Vec<usize> = windows
            .iter()
            .filter(|(_, _, _, raw)| raw.states.has(state::MODAL) && raw.states.shows())
            .map(|(owner, _, _, _)| *owner)
            .collect();
        let mut order: Vec<usize> = popups.clone();
        order.extend(active);
        let scope = match (scope, active) {
            (Scope::Focused, Some(_)) => Scope::Focused,
            _ => {
                let shown = |at: &usize| windows[*at].3.states.shows();
                let desktop = |at: &usize| windows[*at].3.role == role::DESKTOP_FRAME;
                let others: Vec<usize> = (0..windows.len())
                    .filter(|at| !order.contains(at))
                    .collect();
                let fronts: Vec<usize> = others
                    .iter()
                    .copied()
                    .filter(|at| shown(at) && !desktop(at))
                    .collect();
                let desktops: Vec<usize> = others
                    .iter()
                    .copied()
                    .filter(|at| shown(at) && desktop(at))
                    .collect();
                order.extend(fronts);
                order.extend(desktops);
                if self.offscreen {
                    order.extend(others.into_iter().filter(|at| !shown(at)));
                }
                Scope::Screen
            }
        };
        let mut roots: Vec<Root<Node, Detail>> = Vec::new();
        for at in order {
            let (owner, node, props, raw) = windows[at].clone();
            let blocked = modal.contains(&owner) && !raw.states.has(state::MODAL);
            roots.push(Root {
                handle: 0,
                process: props.process,
                title: props.name.clone(),
                frame: props.rect.unwrap_or_default(),
                native: "window",
                node: Some((node, props)),
                popup: popups.contains(&at),
                check: Some(if blocked { Check::Blocked } else { Check::Walk }),
            });
        }
        if scope == Scope::Screen {
            for (to, windows) in &apps {
                if windows.is_none() {
                    let root = self.unresponsive(to);
                    roots.push(root);
                }
            }
        }
        Ok((roots, scope))
    }

    fn index_in_parent(&mut self, node: &Node) -> Result<i32, Fault> {
        let answers = self.ask(
            &[accessible(
                &node.to,
                &node.path,
                "GetIndexInParent",
                signature::INT,
            )],
            LONGEST,
        )?;
        match &answers[0] {
            Ok(body) => replies::int(body)
                .ok()
                .filter(|index| *index >= 0)
                .ok_or_else(|| Fault::Other("it names no place in its parent".to_string())),
            Err(failure) => Err(fault_of(failure)),
        }
    }

    fn act(&mut self, to: &str, path: &str, act: &Act) -> Result<Acted, Fault> {
        let wait = self.wait(LONGEST)?;
        self.bus
            .act(to, path, act, wait)
            .map_err(|failure| fault_of(&failure))
    }

    // A call answered false did not take the action; at-spi2-atk answers DoAction true before it runs, so the read after
    // the call gives the effect.
    fn act_yes(&mut self, to: &str, path: &str, act: &Act) -> Result<(), Fault> {
        match self.act(to, path, act)? {
            Acted::Yes(false) => Err(Fault::Other("AT-SPI answered false".to_string())),
            _ => Ok(()),
        }
    }

    fn parent(node: &Node) -> Result<Rc<Ref>, Fault> {
        node.parent
            .clone()
            .ok_or_else(|| Fault::Other("it has no parent to select it in".to_string()))
    }

    fn read_one(&mut self, node: &Node) -> Result<(Node, Props<Detail>, Raw), Fault> {
        let wanted = vec![Wanted {
            found: node.of(),
            place: node.place,
            parent: node.parent.clone(),
            window: node.window.clone(),
        }];
        match self.read_many(wanted)?.pop() {
            Some(Ok(Some(read))) => Ok(read),
            Some(Err(fault)) => Err(fault),
            _ => Err(Fault::Gone),
        }
    }
}

impl<B: Bus> Source for AtspiSource<B> {
    type Node = Node;
    type Detail = Detail;
    type Call = Call;

    fn now(&mut self) -> Instant {
        self.bus.now()
    }

    fn set_deadline(&mut self, deadline: Instant) {
        self.deadline = deadline;
        self.left = u32::MAX;
        self.focus_app = None;
        self.places = None;
        self.offsets.clear();
    }

    fn set_budget(&mut self, elements: u32) {
        self.left = elements;
    }

    // X11's screen, which is the screenshot; on Wayland display 0 where the desktop says where its windows are.
    fn display(&mut self) -> Result<Option<Bounds>, Fault> {
        if self.wayland {
            return Ok(self.read_places().and_then(|places| places.display));
        }
        let (width, height) = self
            .bus
            .screen()
            .map_err(|error| Fault::Other(format!("cannot read the X screen's size: {error}")))?;
        Ok(Some(Bounds {
            x: 0,
            y: 0,
            width,
            height,
        }))
    }

    fn roots(&mut self, scope: Scope, _: Option<&Bounds>, offscreen: bool) -> Result<Roots, Fault> {
        self.offscreen = offscreen;
        self.windows(scope)
    }

    fn read_focus(&mut self) {
        if let Ok((roots, Scope::Focused)) = self.windows(Scope::Focused) {
            self.focus_app = roots
                .iter()
                .find(|root| !root.popup)
                .and_then(|root| root.node.as_ref())
                .map(|(node, _)| Rc::clone(&node.to));
        }
    }

    fn app(&mut self, process: u32) -> Option<String> {
        (process != 0)
            .then(|| self.bus.executable(process))
            .flatten()
    }

    fn first_child(&mut self, node: &Node) -> Next<Node, Detail> {
        if node.inner.row_cell || node.inner.child_count <= 0 {
            return Ok(None);
        }
        let parent = Rc::new(node.of());
        let listing = if node.inner.indexed {
            Listing::Indexed(node.inner.child_count)
        } else {
            let answers = self.ask(
                &[accessible(
                    &node.to,
                    &node.path,
                    "GetChildren",
                    signature::CHILDREN,
                )],
                LONGEST,
            )?;
            match &answers[0] {
                Ok(body) => Listing::Refs(replies::children(body).map_err(Fault::Other)?.0),
                Err(Failure::Named(name)) if name == INVALID_ARGS => {
                    Listing::Indexed(node.inner.child_count)
                }
                Err(failure) => return Err(fault_of(failure)),
            }
        };
        match self.chunk(parent, node.home(), node.inner, Rc::new(listing), 0, false)? {
            Some(chunk) => self.child(chunk, 0),
            None => Ok(None),
        }
    }

    fn next_sibling(&mut self, node: &Node) -> Next<Node, Detail> {
        match &node.at {
            Some((chunk, index)) => self.child(Rc::clone(chunk), index + 1),
            None => Ok(None),
        }
    }

    fn is_focused(&mut self, node: &Node) -> bool {
        node.place.focus_root || self.focus_app.as_deref() == Some(&*node.to)
    }

    // Its own focus, or a cell's in a row cell, read now; an item's container is read now too.
    fn has_focus(&mut self, node: &Node) -> Result<bool, Fault> {
        let own = Node {
            place: Place {
                parent_focused: true,
                ..node.place
            },
            ..node.clone()
        };
        let (_, props, _) = self.read_one(&own)?;
        if !props.has_keyboard_focus {
            return Ok(false);
        }
        let Some(parent) = node
            .parent
            .as_ref()
            .filter(|_| holds_items(node.place.parent))
        else {
            return Ok(true);
        };
        let (to, path): (Rc<str>, Rc<str>) =
            (parent.to.as_str().into(), parent.path.as_str().into());
        let answers = self.ask(
            &[accessible(&to, &path, "GetState", signature::STATES)],
            LONGEST,
        )?;
        Ok(decoded(&answers[0], replies::states)
            .is_some_and(|words| States(words).has(state::FOCUSED)))
    }

    // Read with the element's other properties.
    fn text(&mut self, _: &Node, _: usize) -> Result<String, Fault> {
        Err(Fault::Unsupported)
    }

    fn value(&mut self, _: &Node) -> Result<String, Fault> {
        Err(Fault::Unsupported)
    }

    fn refresh(&mut self, node: &Node) -> Result<(Node, Props<Detail>), Fault> {
        let (fresh, props, _) = self.read_one(node)?;
        Ok((
            Node {
                at: node.at.clone(),
                ..fresh
            },
            props,
        ))
    }

    fn choose(
        &mut self,
        _: &Node,
        props: &Props<Detail>,
        action: Action,
        value: Option<&str>,
    ) -> Result<(Call, Pattern), Refusal> {
        choose(action, &props.detail, value)
    }

    fn perform(&mut self, node: &Node, call: &Call, focus_first: bool) -> Result<(), Fault> {
        let (to, path) = (node.to.to_string(), node.path.to_string());
        match call {
            Call::Do(index) => self.act_yes(&to, &path, &Act::Do(*index)),
            // A row that did not take the cursor would leave the app acting on the rows selected before.
            Call::Activate(index) => {
                if focus_first {
                    self.act_yes(&to, &path, &Act::GrabFocus)?;
                }
                self.act_yes(&to, &path, &Act::Do(*index))
            }
            Call::SelectRow => {
                let parent = Self::parent(node)?;
                let index = self.index_in_parent(node)?;
                let row = match self.act(&parent.to, &parent.path, &Act::RowAt(index))? {
                    Acted::Row(row) if row >= 0 => row,
                    _ => return Err(Fault::Other("its table names no row for it".to_string())),
                };
                self.act_yes(&parent.to, &parent.path, &Act::AddRowSelection(row))
            }
            Call::SelectChild => {
                let parent = Self::parent(node)?;
                let index = self.index_in_parent(node)?;
                self.act_yes(&parent.to, &parent.path, &Act::SelectChild(index))
            }
            Call::SetText { text, focus } => {
                if *focus && focus_first {
                    let _ = self.act_yes(&to, &path, &Act::GrabFocus);
                }
                self.act_yes(&to, &path, &Act::SetText(text.clone()))
            }
            Call::SetNumber { number, focus } => {
                if *focus && focus_first {
                    let _ = self.act_yes(&to, &path, &Act::GrabFocus);
                }
                self.act_yes(&to, &path, &Act::SetNumber(*number))
            }
            Call::GrabFocus => self.act_yes(&to, &path, &Act::GrabFocus),
            Call::ScrollTo => self.act_yes(&to, &path, &Act::ScrollTo),
            Call::Nothing => Ok(()),
        }
    }
}
