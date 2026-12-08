// A desktop on a fake accessibility bus, for the tests and the fuzz target's seeds: apps whose objects answer as GTK 3,
// GTK 4, Qt and Gecko do, with every reply a D-Bus body, and the desktop's places of their windows; and a bus that
// answers from a script, as the fuzz target does.

use std::collections::{BTreeMap, HashMap};
use std::time::{Duration, Instant};

#[cfg(not(target_os = "linux"))]
use ::zvariant as variant;
use serde::Serialize;
use variant::{ObjectPath, Value};
#[cfg(target_os = "linux")]
use zbus::zvariant as variant;

use super::places::Places;
use super::replies::{Body, NULL_PATH, REGISTRY, signature};
use super::source::{
    Act, Acted, Answer, Args, Ask, Bus, DBUS, DISCONNECTED, Failure, PROPERTIES, ROOT_PATH,
};
use super::{SCREEN, States, interface, state};

// The error names a script picks from, by index.
pub const ERRORS: [&str; 8] = [
    "org.freedesktop.DBus.Error.ServiceUnknown",
    "org.freedesktop.DBus.Error.NameHasNoOwner",
    "org.freedesktop.DBus.Error.NoReply",
    "org.freedesktop.DBus.Error.UnknownObject",
    "org.freedesktop.DBus.Error.UnknownMethod",
    "org.freedesktop.DBus.Error.InvalidArgs",
    "org.freedesktop.DBus.Error.Failed",
    "org.freedesktop.DBus.Error.NotSupported",
];

pub fn body<T: Serialize + variant::DynamicType>(signature: &str, value: &T) -> Body {
    let context = variant::serialized::Context::new_dbus(variant::LE, 0);
    let data = variant::to_bytes(context, value).expect("a fake's reply encodes");
    Body {
        signature: signature.to_string(),
        bytes: data.bytes().to_vec(),
        big_endian: false,
    }
}

pub fn path(text: &str) -> ObjectPath<'static> {
    ObjectPath::try_from(text.to_string()).expect("a fake's path is valid")
}

#[derive(Debug, Clone, Default)]
pub struct Object {
    pub app: usize,
    pub role: u32,
    pub name: String,
    pub description: String,
    pub id: String,
    pub states: States,
    pub interfaces: Vec<&'static str>,
    // Where it is on the screen; on Wayland each toolkit answers from its toplevel's corner.
    pub extents: (i32, i32, i32, i32),
    // GetName's names, the toolkit's own.
    pub actions: Vec<String>,
    pub children: Vec<usize>,
    pub parent: Option<usize>,
    pub text: Option<String>,
    pub value: Option<(f64, f64, f64)>,
    // A child count other than its children's, as a list that manages its descendants gives.
    pub child_count: Option<i32>,
    // GetChildren answers InvalidArgs, as past ATSPI_MAX_CHILDREN.
    pub too_many: bool,
    // A GTK 3 tree view's columns: its SelectChild answers false with more than one.
    pub columns: i32,
}

// An element as the tests make it: showing, enabled, with a box.
pub fn object(role: u32, name: &str) -> Object {
    Object {
        role,
        name: name.to_string(),
        states: States::default()
            .with(state::SHOWING)
            .with(state::ENABLED)
            .with(state::SENSITIVE),
        interfaces: vec![interface::COMPONENT],
        extents: (10, 10, 100, 20),
        columns: 1,
        ..Object::default()
    }
}

#[derive(Debug, Clone, Default)]
pub struct App {
    pub name: String,
    pub pid: u32,
    pub executable: String,
    pub toolkit: (String, String),
    // Qt answers Properties.GetAll with an error.
    pub get_all: bool,
    pub hung: bool,
    pub gone: bool,
    pub root: usize,
}

pub struct FakeBus {
    pub objects: Vec<Object>,
    pub apps: Vec<App>,
    pub clock: Instant,
    pub per_round: Duration,
    pub screen: Result<(u32, u32), String>,
    // Every toolkit counts from its toplevel's corner, as on Wayland.
    pub wayland: bool,
    // How many times the source asked where the windows are.
    pub places_asked: usize,
    pub places: Result<Places, String>,
    // How many calls each round sent before any reply.
    pub rounds: Vec<usize>,
    pub asked: Vec<Ask>,
    pub acts: Vec<(usize, Act)>,
    // An answer every act takes instead of the toolkit's.
    pub act_answer: Option<Result<Acted, Failure>>,
    // An object's answer to a method in place of the toolkit's: an error name, or a body of any bytes.
    pub answers: HashMap<(usize, &'static str), Answer>,
    // GrabFocus answers false, as Qt's without a SetFocus action.
    pub refuses_focus: bool,
    // The app that leaves the bus once this many calls were asked.
    pub leaves: Option<(usize, usize)>,
    // The connection closes once this many calls were asked, and every call after fails.
    pub closes: Option<usize>,
    // The answers in call order, as the fuzz target reads them.
    pub script: Option<Vec<u8>>,
}

impl FakeBus {
    pub fn new(start: Instant) -> FakeBus {
        FakeBus {
            objects: Vec::new(),
            apps: Vec::new(),
            clock: start,
            per_round: Duration::from_millis(1),
            screen: Ok((1280, 800)),
            wayland: false,
            places_asked: 0,
            places: Err("the fake desktop does not say where its windows are".to_string()),
            rounds: Vec::new(),
            asked: Vec::new(),
            acts: Vec::new(),
            act_answer: None,
            answers: HashMap::new(),
            refuses_focus: false,
            leaves: None,
            closes: None,
            script: None,
        }
    }

    // An app with its root object; GTK 3 unless the toolkit says otherwise.
    pub fn app(&mut self, executable: &str, pid: u32, toolkit: &str, version: &str) -> usize {
        let index = self.apps.len();
        let root = self.objects.len();
        self.objects.push(Object {
            app: index,
            role: super::role::APPLICATION,
            name: executable.to_string(),
            ..Object::default()
        });
        self.apps.push(App {
            name: format!(":1.{}", 100 + index),
            pid,
            executable: executable.to_string(),
            toolkit: (toolkit.to_string(), version.to_string()),
            get_all: !toolkit.eq_ignore_ascii_case("qt"),
            hung: false,
            gone: false,
            root,
        });
        index
    }

    pub fn add(&mut self, parent: usize, mut object: Object) -> usize {
        let index = self.objects.len();
        object.app = self.objects[parent].app;
        object.parent = Some(parent);
        self.objects.push(object);
        self.objects[parent].children.push(index);
        index
    }

    // A child that another app's connection serves, as an ATK socket's plug or a panel's external plugin.
    pub fn add_to(&mut self, parent: usize, app: usize, mut object: Object) -> usize {
        let index = self.add(parent, Object::default());
        object.app = app;
        object.parent = Some(parent);
        self.objects[index] = object;
        index
    }

    // A frame of the app, showing, with a box.
    pub fn window(&mut self, app: usize, name: &str, extents: (i32, i32, i32, i32)) -> usize {
        let root = self.apps[app].root;
        let mut frame = object(super::role::FRAME, name);
        frame.extents = extents;
        self.add(root, frame)
    }

    pub fn path_of(&self, index: usize) -> String {
        if self.apps[self.objects[index].app].root == index {
            ROOT_PATH.to_string()
        } else {
            format!("/org/a11y/atspi/accessible/{index}")
        }
    }

    pub fn reference(&self, index: usize) -> (String, ObjectPath<'static>) {
        let app = &self.apps[self.objects[index].app];
        (app.name.clone(), path(&self.path_of(index)))
    }

    fn find(&self, to: &str, at: &str) -> Option<usize> {
        let app = self.apps.iter().position(|app| app.name == to)?;
        if at == ROOT_PATH {
            return Some(self.apps[app].root);
        }
        let index: usize = at
            .strip_prefix("/org/a11y/atspi/accessible/")?
            .parse()
            .ok()?;
        (self.objects.get(index)?.app == app).then_some(index)
    }

    fn error(name: &str) -> Answer {
        Err(Failure::Named(name.to_string()))
    }

    fn property(&self, index: usize, of: &str, name: &str) -> Option<Value<'static>> {
        let object = &self.objects[index];
        let app = &self.apps[object.app];
        let count = object.child_count.unwrap_or(object.children.len() as i32);
        Some(match (of, name) {
            (interface::ACCESSIBLE, "Name") => Value::from(object.name.clone()),
            (interface::ACCESSIBLE, "Description") => Value::from(object.description.clone()),
            (interface::ACCESSIBLE, "ChildCount") => Value::from(count),
            (interface::ACCESSIBLE, "AccessibleId") => Value::from(object.id.clone()),
            (interface::APPLICATION, "ToolkitName") => Value::from(app.toolkit.0.clone()),
            (interface::APPLICATION, "Version") => Value::from(app.toolkit.1.clone()),
            (interface::ACTION, "NActions") => Value::from(object.actions.len() as i32),
            (interface::VALUE, "CurrentValue") => Value::from(object.value?.0),
            (interface::VALUE, "MinimumValue") => Value::from(object.value?.1),
            (interface::VALUE, "MaximumValue") => Value::from(object.value?.2),
            _ => return None,
        })
    }

    fn answer(&self, asked: &Ask) -> Answer {
        if asked.interface == DBUS {
            let Args::Name(name) = &asked.args else {
                return Self::error(ERRORS[5]);
            };
            return match self.apps.iter().find(|app| app.name == **name && !app.gone) {
                Some(app) => Ok(body(signature::UINT, &app.pid)),
                None => Self::error(ERRORS[1]),
            };
        }
        if &*asked.to == REGISTRY {
            let apps: Vec<(String, ObjectPath<'static>)> = self
                .apps
                .iter()
                .filter(|app| !app.gone)
                .map(|app| (app.name.clone(), path(ROOT_PATH)))
                .collect();
            return Ok(body(signature::CHILDREN, &apps));
        }
        let Some(app) = self.apps.iter().find(|app| app.name == *asked.to) else {
            return Self::error(ERRORS[0]);
        };
        if app.gone {
            return Self::error(ERRORS[0]);
        }
        if app.hung {
            return Err(Failure::TimedOut);
        }
        let Some(index) = self.find(&asked.to, &asked.path) else {
            return Self::error(ERRORS[3]);
        };
        if let Some(answer) = self.answers.get(&(index, asked.method)) {
            return answer.clone();
        }
        let object = &self.objects[index];
        match (asked.interface, asked.method, &asked.args) {
            (interface::ACCESSIBLE, "GetChildren", _) if object.too_many => Self::error(ERRORS[5]),
            (interface::ACCESSIBLE, "GetChildren", _) => {
                let children: Vec<_> = object
                    .children
                    .iter()
                    .map(|&child| self.reference(child))
                    .collect();
                Ok(body(signature::CHILDREN, &children))
            }
            (interface::ACCESSIBLE, "GetChildAtIndex", Args::Index(at)) => {
                let child = usize::try_from(*at)
                    .ok()
                    .and_then(|at| object.children.get(at))
                    .map_or((app.name.clone(), path(NULL_PATH)), |&child| {
                        self.reference(child)
                    });
                Ok(body(signature::CHILD, &child))
            }
            (interface::ACCESSIBLE, "GetRole", _) => Ok(body(signature::ROLE, &object.role)),
            (interface::ACCESSIBLE, "GetState", _) => {
                Ok(body(signature::STATES, &object.states.0.to_vec()))
            }
            (interface::ACCESSIBLE, "GetInterfaces", _) => {
                let mut names = vec![interface::ACCESSIBLE.to_string()];
                names.extend(object.interfaces.iter().map(|name| name.to_string()));
                Ok(body(signature::INTERFACES, &names))
            }
            (interface::ACCESSIBLE, "GetIndexInParent", _) => {
                let at = object.parent.map_or(-1, |parent| {
                    self.objects[parent]
                        .children
                        .iter()
                        .position(|&child| child == index)
                        .map_or(-1, |at| at as i32)
                });
                Ok(body(signature::INT, &at))
            }
            (PROPERTIES, "GetAll", Args::Text(of)) => {
                if *of == interface::APPLICATION || !app.get_all {
                    return Self::error(ERRORS[4]);
                }
                let names: &[&str] = match *of {
                    interface::ACCESSIBLE => &["Name", "Description", "ChildCount", "AccessibleId"],
                    interface::VALUE => &["CurrentValue", "MinimumValue", "MaximumValue"],
                    _ => &[],
                };
                // In one order, so that a seed is the same at each write.
                let all: BTreeMap<String, Value<'static>> = names
                    .iter()
                    .filter_map(|name| Some((name.to_string(), self.property(index, of, name)?)))
                    .collect();
                Ok(body(signature::PROPERTIES, &all))
            }
            (PROPERTIES, "Get", Args::Texts(of, name)) => match self.property(index, of, name) {
                Some(value) => Ok(body(signature::PROPERTY, &value)),
                None => Self::error("org.freedesktop.DBus.Error.UnknownProperty"),
            },
            (interface::COMPONENT, "GetExtents", Args::Coords(kind)) => {
                Ok(body(signature::EXTENTS, &self.extents_of(index, *kind)))
            }
            (interface::ACTION, "GetName", Args::Index(at)) => {
                let name = usize::try_from(*at)
                    .ok()
                    .and_then(|at| object.actions.get(at))
                    .cloned()
                    .unwrap_or_default();
                Ok(body(signature::TEXT, &name))
            }
            (interface::TEXT, "GetText", Args::Span(start, end)) => {
                let text: String = object
                    .text
                    .clone()
                    .unwrap_or_default()
                    .chars()
                    .skip((*start).max(0) as usize)
                    .take((*end - *start).max(0) as usize)
                    .collect();
                Ok(body(signature::TEXT, &text))
            }
            _ => Self::error(ERRORS[4]),
        }
    }

    fn record(&mut self, answer: &Answer, expected: &str) {
        let Some(script) = &mut self.script else {
            return;
        };
        match answer {
            Ok(body) if body.signature == expected => {
                script.push(if body.big_endian { 0x80 } else { 0 });
                script.extend_from_slice(&(body.bytes.len() as u32).to_be_bytes());
                script.extend_from_slice(&body.bytes);
            }
            Ok(body) => {
                script.push(3);
                script.push(body.signature.len().min(255) as u8);
                script
                    .extend_from_slice(&body.signature.as_bytes()[..body.signature.len().min(255)]);
                script.extend_from_slice(&(body.bytes.len() as u32).to_be_bytes());
                script.extend_from_slice(&body.bytes);
            }
            Err(Failure::Named(name)) => {
                script.push(1);
                script.push(ERRORS.iter().position(|known| known == name).unwrap_or(6) as u8);
            }
            Err(Failure::TimedOut) => script.push(2),
        }
    }

    fn record_act(&mut self, answer: &Result<Acted, Failure>) {
        let Some(script) = &mut self.script else {
            return;
        };
        match answer {
            Ok(Acted::Yes(yes)) => script.extend_from_slice(&[0, u8::from(*yes)]),
            Ok(Acted::Row(row)) => {
                script.push(1);
                script.extend_from_slice(&row.to_be_bytes());
            }
            Ok(Acted::Done) => script.push(2),
            Err(Failure::Named(name)) => {
                script.push(3);
                script.push(ERRORS.iter().position(|known| known == name).unwrap_or(6) as u8);
            }
            Err(Failure::TimedOut) => script.push(4),
        }
    }

    // GTK 4 answers (0, 0) for a screen position. On Wayland every toolkit counts a screen position from its toplevel's
    // corner, and GTK 3 a window position in a menu from the menu's own, which shows in a popup surface of its own.
    fn extents_of(&self, index: usize, kind: u32) -> (i32, i32, i32, i32) {
        let (x, y, width, height) = self.objects[index].extents;
        if kind == SCREEN && self.toolkit(index) == super::Toolkit::Gtk4 {
            return (0, 0, width, height);
        }
        if !self.wayland {
            return (x, y, width, height);
        }
        let popups = kind != SCREEN && self.toolkit(index) == super::Toolkit::Gtk;
        let mut window = index;
        while !(popups
            && matches!(
                self.objects[window].role,
                super::role::MENU | super::role::POPUP_MENU
            ))
            && let Some(parent) = self.objects[window].parent
            && self.objects[parent].role != super::role::APPLICATION
        {
            window = parent;
        }
        let (left, top, _, _) = self.objects[window].extents;
        (x - left, y - top, width, height)
    }

    fn toolkit(&self, index: usize) -> super::Toolkit {
        let app = &self.apps[self.objects[index].app];
        super::Toolkit::named(&app.toolkit.0, &app.toolkit.1)
    }

    // A GTK 3 tree view's cell, whose 'toggle' and 'activate' emit the view's row-activated and change no state.
    fn gtk_tree_cell(&self, index: usize) -> Option<usize> {
        let parent = self.objects[index].parent?;
        (self.toolkit(index) == super::Toolkit::Gtk
            && self.objects[index].role == super::role::TABLE_CELL
            && self.objects[parent].interfaces.contains(&interface::TABLE))
        .then_some(parent)
    }

    fn flip(&mut self, index: usize, bit: u32) {
        let states = &mut self.objects[index].states;
        let word = &mut states.0[(bit / 32) as usize];
        *word ^= 1 << (bit % 32);
    }

    // gtk_tree_view_set_cursor: the cell's row becomes the only one selected, its cells by RowAt's count.
    fn select_row_alone(&mut self, view: usize, cell: usize) {
        let columns = self.objects[view].columns.max(1) as usize;
        let cells = self.objects[view].children.clone();
        let row = cells.iter().position(|&child| child == cell).unwrap_or(0) / columns;
        for (at, child) in cells.into_iter().enumerate() {
            let states = &mut self.objects[child].states;
            states.0[0] &= !(1 << state::SELECTED);
            if at / columns == row {
                *states = states.with(state::SELECTED);
            }
        }
    }

    // What the toolkit does with an act, and its answer.
    fn act_on(&mut self, index: usize, act: &Act) -> Result<Acted, Failure> {
        let toolkit = self.toolkit(index);
        match act {
            Act::Do(at) => {
                let name = self.objects[index]
                    .actions
                    .get(*at as usize)
                    .cloned()
                    .unwrap_or_default()
                    .to_ascii_lowercase();
                let toggles = self.objects[index].states.has(state::CHECKABLE)
                    || self.objects[index]
                        .actions
                        .iter()
                        .any(|action| action == "toggle")
                    || matches!(
                        self.objects[index].role,
                        super::role::CHECK_BOX | super::role::TOGGLE_BUTTON
                    );
                match name.as_str() {
                    "toggle" | "activate" if self.gtk_tree_cell(index).is_some() => {}
                    "toggle" | "click" | "press" if toggles => self.flip(index, state::CHECKED),
                    "expand or contract" => self.flip(index, state::EXPANDED),
                    _ => {}
                }
                // at-spi2-atk answers before it runs the action.
                Ok(Acted::Yes(true))
            }
            Act::GrabFocus if toolkit == super::Toolkit::Gtk4 => {
                Err(Failure::Named(ERRORS[7].into()))
            }
            Act::GrabFocus if self.refuses_focus => Ok(Acted::Yes(false)),
            Act::GrabFocus => {
                let app = self.objects[index].app;
                for object in self.objects.iter_mut().filter(|object| object.app == app) {
                    object.states.0[0] &= !(1 << state::FOCUSED);
                }
                self.objects[index].states = self.objects[index].states.with(state::FOCUSED);
                if let Some(view) = self.gtk_tree_cell(index) {
                    self.select_row_alone(view, index);
                }
                Ok(Acted::Yes(true))
            }
            Act::ScrollTo if toolkit == super::Toolkit::Gecko => {
                let object = &mut self.objects[index];
                object.states = object.states.with(state::SHOWING);
                object.extents.1 = 700;
                Ok(Acted::Yes(true))
            }
            Act::ScrollTo => Ok(Acted::Yes(false)),
            Act::SetText(text) => {
                let editable = self.objects[index].states.has(state::EDITABLE);
                if editable {
                    self.objects[index].text = Some(text.clone());
                }
                Ok(Acted::Yes(editable))
            }
            Act::SetNumber(number) => {
                if let Some(value) = &mut self.objects[index].value {
                    value.0 = *number;
                }
                Ok(Acted::Done)
            }
            Act::SelectChild(at) => {
                let columns = self.objects[index].columns;
                let child = self.objects[index].children.get(*at as usize).copied();
                match child {
                    Some(child) if columns <= 1 => {
                        self.objects[child].states =
                            self.objects[child].states.with(state::SELECTED);
                        Ok(Acted::Yes(true))
                    }
                    _ => Ok(Acted::Yes(false)),
                }
            }
            Act::RowAt(at) => Ok(Acted::Row(at / self.objects[index].columns.max(1))),
            Act::AddRowSelection(row) => {
                let columns = self.objects[index].columns.max(1) as usize;
                let cells: Vec<usize> = self.objects[index]
                    .children
                    .iter()
                    .copied()
                    .skip(*row as usize * columns)
                    .take(columns)
                    .collect();
                if cells.is_empty()
                    || cells
                        .iter()
                        .any(|&cell| self.objects[cell].states.has(state::SELECTED))
                {
                    return Ok(Acted::Yes(false));
                }
                for cell in cells {
                    self.objects[cell].states = self.objects[cell].states.with(state::SELECTED);
                }
                Ok(Acted::Yes(true))
            }
        }
    }
}

impl Bus for FakeBus {
    fn now(&mut self) -> Instant {
        self.clock
    }

    fn ask(&mut self, asks: &[Ask], wait: Duration) -> Vec<Answer> {
        self.rounds.push(asks.len());
        if let Some((app, after)) = self.leaves
            && self.asked.len() >= after
        {
            self.apps[app].gone = true;
        }
        let closed = self.closed();
        self.asked.extend(asks.iter().cloned());
        let answers: Vec<Answer> = asks
            .iter()
            .map(|asked| {
                if closed {
                    Self::error(DISCONNECTED)
                } else {
                    self.answer(asked)
                }
            })
            .collect();
        for (answer, asked) in answers.iter().zip(asks) {
            self.record(answer, asked.reply);
        }
        self.clock += if answers
            .iter()
            .any(|answer| matches!(answer, Err(Failure::TimedOut)))
        {
            wait
        } else {
            self.per_round
        };
        answers
    }

    fn act(&mut self, to: &str, at: &str, act: &Act, wait: Duration) -> Result<Acted, Failure> {
        let answer = match self.find(to, at) {
            _ if self.closed() => Err(Failure::Named(DISCONNECTED.into())),
            _ if self.apps.iter().any(|app| app.name == to && app.gone) => {
                Err(Failure::Named(ERRORS[0].into()))
            }
            None => Err(Failure::Named(ERRORS[3].into())),
            Some(index) => {
                self.acts.push((index, act.clone()));
                match self.act_answer.clone() {
                    Some(answer) => answer,
                    None => self.act_on(index, act),
                }
            }
        };
        self.record_act(&answer);
        self.clock += if answer == Err(Failure::TimedOut) {
            wait
        } else {
            self.per_round
        };
        answer
    }

    fn executable(&mut self, pid: u32) -> Option<String> {
        self.apps
            .iter()
            .find(|app| app.pid == pid)
            .map(|app| app.executable.clone())
    }

    fn screen(&mut self) -> Result<(u32, u32), String> {
        self.screen.clone()
    }

    fn places(&mut self) -> Result<Places, String> {
        self.places_asked += 1;
        self.places.clone()
    }

    fn closed(&mut self) -> bool {
        self.closes.is_some_and(|after| self.asked.len() >= after)
    }
}

// Answers in call order from a script; once it ends every name has left the bus.
pub struct ScriptBus<'a> {
    script: &'a [u8],
    clock: Instant,
    screen: (u32, u32),
}

impl<'a> ScriptBus<'a> {
    pub fn new(script: &'a [u8], start: Instant, screen: (u32, u32)) -> ScriptBus<'a> {
        ScriptBus {
            script,
            clock: start,
            screen,
        }
    }

    fn take(&mut self, count: usize) -> Option<&'a [u8]> {
        if self.script.len() < count {
            self.script = &[];
            return None;
        }
        let (taken, rest) = self.script.split_at(count);
        self.script = rest;
        Some(taken)
    }

    fn byte(&mut self) -> Option<u8> {
        self.take(1).map(|bytes| bytes[0])
    }

    fn length(&mut self) -> Option<usize> {
        self.take(4)
            .map(|bytes| u32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]]) as usize)
    }

    fn named(&mut self) -> Failure {
        let at = self.byte().unwrap_or(0) as usize;
        Failure::Named(ERRORS[at % ERRORS.len()].to_string())
    }

    fn answer(&mut self, reply: &'static str) -> Answer {
        let Some(tag) = self.byte() else {
            return Err(Failure::Named(ERRORS[0].to_string()));
        };
        match tag % 4 {
            0 => {
                let length = self.length().unwrap_or(0);
                let bytes = self.take(length).unwrap_or_default().to_vec();
                Ok(Body {
                    signature: reply.to_string(),
                    bytes,
                    big_endian: tag & 0x80 != 0,
                })
            }
            1 => Err(self.named()),
            2 => Err(Failure::TimedOut),
            _ => {
                let length = usize::from(self.byte().unwrap_or(0));
                let signature = String::from_utf8_lossy(self.take(length).unwrap_or_default());
                let signature = signature.into_owned();
                let length = self.length().unwrap_or(0);
                let bytes = self.take(length).unwrap_or_default().to_vec();
                Ok(Body {
                    signature,
                    bytes,
                    big_endian: false,
                })
            }
        }
    }
}

impl Bus for ScriptBus<'_> {
    fn now(&mut self) -> Instant {
        self.clock
    }

    fn ask(&mut self, asks: &[Ask], wait: Duration) -> Vec<Answer> {
        let answers: Vec<Answer> = asks.iter().map(|asked| self.answer(asked.reply)).collect();
        self.clock += if answers
            .iter()
            .any(|answer| matches!(answer, Err(Failure::TimedOut)))
        {
            wait
        } else {
            Duration::from_millis(1)
        };
        answers
    }

    fn act(&mut self, _: &str, _: &str, _: &Act, wait: Duration) -> Result<Acted, Failure> {
        self.clock += Duration::from_millis(1);
        let Some(tag) = self.byte() else {
            return Err(Failure::Named(ERRORS[0].to_string()));
        };
        match tag % 5 {
            0 => Ok(Acted::Yes(self.byte().unwrap_or(0) & 1 != 0)),
            1 => Ok(Acted::Row(self.take(4).map_or(0, |bytes| {
                i32::from_be_bytes([bytes[0], bytes[1], bytes[2], bytes[3]])
            }))),
            2 => Ok(Acted::Done),
            3 => Err(self.named()),
            _ => {
                self.clock += wait;
                Err(Failure::TimedOut)
            }
        }
    }

    fn executable(&mut self, pid: u32) -> Option<String> {
        Some(format!("program-{pid}"))
    }

    fn screen(&mut self) -> Result<(u32, u32), String> {
        Ok(self.screen)
    }

    fn places(&mut self) -> Result<Places, String> {
        Err("a script names no windows".to_string())
    }

    fn closed(&mut self) -> bool {
        false
    }
}
