// The walk, the listing, refs and actions over a Source: UI Automation in Windows, AX in macOS, AT-SPI on a Linux
// desktop, and fake trees in the tests (ADR-0058, ADR-0081, ADR-0146). Each source turns what it reads into the walk's
// terms with its own rules, in uia.rs, ax.rs and atspi.rs. Everything here is plain Rust, tested on the Mac.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::Value;

pub use super::refs::KEEP;
use super::refs::{Entry, Refs};
use super::{ActParams, Action, Scope, TreeParams};
use crate::protocol::RpcError;

// Below the agent's frame of 1 MiB, with room for the answer's envelope and a state added after an element is counted.
pub const MAX_ANSWER: usize = 900 * 1024 - 8 * 1024;
pub const NAME_CHARS: usize = 512;
pub const VALUE_CHARS: usize = 1024;
pub const NATIVE_CHARS: usize = 64;
pub const ID_CHARS: usize = 256;
pub const APP_CHARS: usize = 256;
// A row without a name takes the name of the first text listed this many levels below it at most, else, once
// its children end, of the first named button or link there.
const NAMING_DEPTH: u32 = 3;

// WAI-ARIA 1.2 role names; text, titlebar and thumb have no ARIA role.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    Button,
    Checkbox,
    Columnheader,
    Combobox,
    Dialog,
    Document,
    #[default]
    Generic,
    Grid,
    Group,
    Heading,
    Img,
    Link,
    List,
    Listitem,
    Menu,
    Menubar,
    Menuitem,
    Progressbar,
    Radio,
    Row,
    Scrollbar,
    Separator,
    Slider,
    Spinbutton,
    Status,
    Switch,
    Tab,
    Table,
    Tablist,
    Text,
    Textbox,
    Thumb,
    Titlebar,
    Toolbar,
    Tooltip,
    Tree,
    Treeitem,
    Window,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum State {
    Focused,
    Focusable,
    Disabled,
    Offscreen,
    Selected,
    Checked,
    Mixed,
    Expanded,
    Collapsed,
    ReadOnly,
    Password,
    Unresponsive,
    Denied,
    Blocked,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Truncation {
    Depth,
    Elements,
    Time,
    Size,
}

fn is_false(value: &bool) -> bool {
    !*value
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Element {
    #[serde(rename = "ref")]
    pub reference: String,
    pub depth: u32,
    pub role: Role,
    pub native: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default, skip_serializing_if = "is_false")]
    pub value_cut: bool,
    // x, y, width and height in display pixels.
    #[serde(rename = "box", default, skip_serializing_if = "Option::is_none")]
    pub bounds: Option<[i32; 4]>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub states: Vec<State>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub actions: Vec<Action>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub app: Option<String>,
    // Its children were not walked.
    #[serde(default, skip_serializing_if = "is_false")]
    pub cut: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DisplaySize {
    pub width: u32,
    pub height: u32,
}

// One flat array in preorder with each element's depth: the agent parses the helper's answer with serde_json, which
// stops at 128 nested levels. A source without screen positions gives no display and no box.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Tree {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display: Option<DisplaySize>,
    pub scope: Scope,
    pub elements: Vec<Element>,
    pub walked: u32,
    pub listed: u32,
    pub truncated: Option<Truncation>,
    pub elapsed_ms: u64,
}

// ADR-0058's names for what an action ran, which AX's calls report too.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum Pattern {
    Invoke,
    Toggle,
    SelectionItem,
    ExpandCollapse,
    Value,
    RangeValue,
    SetFocus,
    ScrollItem,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Effect {
    Changed,
    Unchanged,
    Gone,
    Unknown,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ActResult {
    pub pattern: Pattern,
    // False when the call did not return in time: the action may have happened.
    pub answered: bool,
    pub effect: Effect,
    pub element: Option<Element>,
}

// Pixels on the source's desktop: UI Automation's physical pixels, AX's points times the display's pixels per point.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Rect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl Rect {
    pub fn is_empty(&self) -> bool {
        self.right <= self.left || self.bottom <= self.top
    }
}

// The display the boxes are of: its origin on the desktop and its size, which are the screenshot's pixels.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Bounds {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Toggled {
    Off,
    On,
    Mixed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Expansion {
    Collapsed,
    Expanded,
    Partly,
}

// Each is None for an element that does not have that state at all.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Marks {
    pub selected: Option<bool>,
    pub toggled: Option<Toggled>,
    pub expansion: Option<Expansion>,
    pub read_only: bool,
}

// How an element's value is read.
#[derive(Debug, Clone, Default, PartialEq)]
pub enum Content {
    #[default]
    None,
    // The source's text(), as much as asked for.
    Text,
    // The source's value().
    Value,
    // A range's number.
    Number(f64),
    // Read with the element's other properties.
    Read(String),
}

// What one read of an element gives, in the walk's terms, and in the source's own for its choice of a call.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Props<D> {
    pub role: Role,
    pub native: String,
    pub name: String,
    pub id: String,
    pub rect: Option<Rect>,
    pub enabled: bool,
    // The source says it is offscreen; with a box it is left out unless asked.
    pub offscreen: bool,
    // Left out with its subtree unless asked, with or without a box: what AX's window or scroll area clips, and a
    // closed menu.
    pub hidden: bool,
    pub focusable: bool,
    // UIA's island panes and CoreWindows report it too, so it only marks the elements compared with the focused one.
    pub has_keyboard_focus: bool,
    pub password: bool,
    pub process: u32,
    // UIA's window handle, which another root may own; 0 for none.
    pub handle: usize,
    pub marks: Marks,
    // The actions it takes, in the order listed.
    pub takes: Vec<Action>,
    pub content: Content,
    // Focusing something inside it would close what is open: a menu, a combo box or a popover.
    pub closes_on_focus: bool,
    // Unresponsive or blocked, as UI Automation's window pattern says of a window.
    pub condition: Option<State>,
    // An AX sheet, which blocks the window it is attached to.
    pub blocks_parent: bool,
    pub detail: D,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Fault {
    Gone,
    TimedOut,
    Denied,
    NotEnabled,
    Unsupported,
    Other(String),
    // Ends the request with this error: AX disabled for the helper, or the screen locked.
    Refused(RpcError),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Check {
    Walk,
    Denied,
    Unresponsive,
    // Walked, behind a modal window or under a sheet.
    Blocked,
}

// A top-level window, front to back, as the source lists it.
pub struct Root<N, D> {
    // A window handle that another root's element may give as its own, which is that root's to list; 0 for none.
    pub handle: usize,
    pub process: u32,
    pub title: String,
    pub frame: Rect,
    // The native type of a root listed without its controls.
    pub native: &'static str,
    pub node: Option<(N, Props<D>)>,
    // In front of the focused window of its process, as a menu or a popup, where focus would close what is open.
    pub popup: bool,
    // What the source decided already; None leaves it to check(), which runs only once the walk reaches the root.
    pub check: Option<Check>,
}

#[derive(Debug, PartialEq)]
pub enum Refusal {
    Unsuitable,
    ReadOnly,
    OutOfRange(f64, f64),
    NotANumber,
}

// An element and one read of it.
pub type Found<N, D> = (N, Props<D>);
// The next element of a walk, none, or why it could not be read.
pub type Next<N, D> = Result<Option<Found<N, D>>, Fault>;

pub trait Source {
    type Node: Clone;
    // What the source's own rules read of an element for its choice of a call.
    type Detail;
    type Call;

    // The source's clock: the timeouts follow the time left until the deadline.
    fn now(&mut self) -> Instant;
    fn set_deadline(&mut self, deadline: Instant);
    // The elements a request walks at most; AX reads children in chunks within it.
    fn set_budget(&mut self, _elements: u32) {}
    // AX names an unnamed row, tree item, list item or tab by the first text listed below it, else by the first named
    // button or link.
    fn names_rows(&self) -> bool {
        false
    }
    // None for a desktop that gives no screen positions, as a Wayland one that does not say where its windows are: then
    // no element has a box.
    fn display(&mut self) -> Result<Option<Bounds>, Fault>;
    // Before every read and action. Windows' agent answers a locked screen before it asks its helper; AX sees the lock
    // screen itself.
    fn require_unlocked(&mut self) -> Result<(), Fault> {
        Ok(())
    }
    // The roots a scope takes front to back and the scope taken, which is `screen` when nothing has the focus. It
    // reads the focused element, which is_focused() then compares with.
    #[expect(clippy::type_complexity)]
    fn roots(
        &mut self,
        scope: Scope,
        display: Option<&Bounds>,
        offscreen: bool,
    ) -> Result<(Vec<Root<Self::Node, Self::Detail>>, Scope), Fault>;
    // The focused element, for is_focused() in a subtree read by ref.
    fn read_focus(&mut self);
    // Before any call on a root the source left unchecked.
    fn check(&mut self, _root: &Root<Self::Node, Self::Detail>) -> Check {
        Check::Walk
    }
    // The element of a root given without it.
    fn open(
        &mut self,
        _root: &Root<Self::Node, Self::Detail>,
    ) -> Result<Found<Self::Node, Self::Detail>, Fault> {
        Err(Fault::Gone)
    }
    // The program a process runs, for people.
    fn app(&mut self, process: u32) -> Option<String>;
    fn first_child(&mut self, node: &Self::Node) -> Next<Self::Node, Self::Detail>;
    fn next_sibling(&mut self, node: &Self::Node) -> Next<Self::Node, Self::Detail>;
    // Whether it is the element roots() or read_focus() found focused in this request.
    fn is_focused(&mut self, node: &Self::Node) -> bool;
    // Whether it is the focused element now.
    fn has_focus(&mut self, node: &Self::Node) -> Result<bool, Fault>;
    // The text: all of it, or at least its first `chars` characters.
    fn text(&mut self, node: &Self::Node, chars: usize) -> Result<String, Fault>;
    fn value(&mut self, node: &Self::Node) -> Result<String, Fault>;
    fn refresh(&mut self, node: &Self::Node) -> Result<Found<Self::Node, Self::Detail>, Fault>;
    // The call an action makes on the element, and the pattern it reports.
    fn choose(
        &mut self,
        node: &Self::Node,
        props: &Props<Self::Detail>,
        action: Action,
        value: Option<&str>,
    ) -> Result<(Self::Call, Pattern), Refusal>;
    // Focusing the element first, as a person would, unless it sits in a menu or a popup.
    fn perform(
        &mut self,
        node: &Self::Node,
        call: &Self::Call,
        focus_first: bool,
    ) -> Result<(), Fault>;
}

// Control characters become spaces, and the text ends at `limit` characters.
pub fn printable(text: &str, limit: usize) -> (String, bool) {
    let mut chars = text.chars();
    let kept: String = chars
        .by_ref()
        .take(limit)
        .map(|character| {
            if character.is_control() {
                ' '
            } else {
                character
            }
        })
        .collect();
    (kept, chars.next().is_some())
}

// UTF-16 units of a text that may have been cut after `asked` of them: one cut inside a surrogate pair ends with the
// pair's first half, which is dropped rather than read as U+FFFD.
pub fn decode_units(units: &[u16], asked: usize) -> String {
    let units = match units.split_last() {
        Some((last, rest)) if units.len() >= asked && (0xD800..0xDC00).contains(last) => rest,
        _ => units,
    };
    String::from_utf16_lossy(units)
}

pub fn cut(text: String, limit: usize) -> (String, bool) {
    match text.char_indices().nth(limit) {
        Some((end, _)) => (text[..end].to_string(), true),
        None => (text, false),
    }
}

// The rectangle less the display's origin, clipped to it; true when it is wholly off the display. Without a display
// nothing has a box.
pub fn boxed(rect: Option<Rect>, display: Option<&Bounds>) -> (Option<[i32; 4]>, bool) {
    let (Some(rect), Some(display)) = (rect.filter(|rect| !rect.is_empty()), display) else {
        return (None, false);
    };
    let left = (rect.left - display.x).max(0);
    let top = (rect.top - display.y).max(0);
    let right = (rect.right - display.x).min(display.width as i32);
    let bottom = (rect.bottom - display.y).min(display.height as i32);
    if right <= left || bottom <= top {
        return (None, true);
    }
    (Some([left, top, right - left, bottom - top]), false)
}

// A number inside a range, as setValue takes one.
pub fn in_range(value: Option<&str>, minimum: f64, maximum: f64) -> Result<f64, Refusal> {
    let number: f64 = value
        .unwrap_or_default()
        .trim()
        .parse()
        .map_err(|_| Refusal::NotANumber)?;
    if !number.is_finite() || number < minimum || number > maximum {
        return Err(Refusal::OutOfRange(minimum, maximum));
    }
    Ok(number)
}

// What a person gets is focus where they act, but not inside menus, combo boxes and popups, where it would close them.
pub fn focus_first(in_menu: bool, in_popup: bool) -> bool {
    !in_menu && !in_popup
}

fn states<D>(props: &Props<D>, focused: bool, offscreen: bool) -> Vec<State> {
    let marks = &props.marks;
    let mut states = Vec::new();
    if focused {
        states.push(State::Focused);
    }
    if props.focusable {
        states.push(State::Focusable);
    }
    if !props.enabled {
        states.push(State::Disabled);
    }
    if offscreen {
        states.push(State::Offscreen);
    }
    if marks.selected == Some(true) {
        states.push(State::Selected);
    }
    match marks.toggled {
        Some(Toggled::On) => states.push(State::Checked),
        Some(Toggled::Mixed) => states.push(State::Mixed),
        _ => {}
    }
    match marks.expansion {
        Some(Expansion::Collapsed) => states.push(State::Collapsed),
        Some(Expansion::Expanded | Expansion::Partly) => states.push(State::Expanded),
        None => {}
    }
    if marks.read_only {
        states.push(State::ReadOnly);
    }
    if props.password {
        states.push(State::Password);
    }
    states
}

fn has_value<D>(props: &Props<D>) -> bool {
    !props.password && props.content != Content::None
}

// A container with nothing to read or do is walked but not listed; its children move up a depth.
fn listable<D>(props: &Props<D>) -> bool {
    let container = matches!(props.role, Role::Generic | Role::Group);
    !container || !props.name.trim().is_empty() || has_value(props) || !props.takes.is_empty()
}

pub fn number(value: f64) -> String {
    format!("{value}")
}

// What an action's effect is read from, before and after it.
#[derive(Debug, Clone, PartialEq)]
pub enum Observed {
    Toggled(Option<Toggled>),
    Expansion(Option<Expansion>),
    Selected(Option<bool>),
    Value(Option<String>),
    Focus(bool),
    Place(Option<Rect>),
    Nothing,
}

pub fn effect(before: &Observed, after: &Observed) -> Effect {
    match (before, after) {
        (Observed::Nothing, _) | (_, Observed::Nothing) => Effect::Unknown,
        (before, after) if before == after => Effect::Unchanged,
        _ => Effect::Changed,
    }
}

fn role_name(role: Role) -> String {
    serde_json::to_value(role)
        .ok()
        .and_then(|role| role.as_str().map(str::to_string))
        .unwrap_or_default()
}

fn describe<D>(props: &Props<D>) -> String {
    format!(
        "{} {:?}",
        role_name(props.role),
        printable(&props.name, 80).0
    )
}

fn listed_actions(actions: &[Action]) -> String {
    if actions.is_empty() {
        return "no action".to_string();
    }
    actions
        .iter()
        .filter_map(|action| serde_json::to_value(action).ok())
        .filter_map(|action| action.as_str().map(str::to_string))
        .collect::<Vec<_>>()
        .join(", ")
}

fn fault_message(fault: &Fault) -> String {
    match fault {
        Fault::Gone => "it is gone".to_string(),
        Fault::TimedOut => "its program did not answer in time".to_string(),
        Fault::Denied => "Windows denies access to it".to_string(),
        Fault::NotEnabled => "it is disabled".to_string(),
        Fault::Unsupported => "it does not support that".to_string(),
        Fault::Other(message) => message.clone(),
        Fault::Refused(error) => error.message.clone(),
    }
}

struct Frame<N> {
    node: N,
    // The child walked last, whose next sibling comes next, and the one before it.
    cursor: Option<N>,
    before: Option<N>,
    // The children walked, and the count at which the walk last went on from `before`, as it does once there when
    // `cursor` has gone away.
    children: u32,
    resumed: Option<u32>,
    // The depth its listed children take.
    depth: u32,
    // The process of the nearest listed element, which a child names as its app only when its own differs.
    process: u32,
    in_menu: bool,
    listed: Option<usize>,
}

// A listed row without a name: the first text below it names it at once, the first named button or link once its
// children end without one.
struct Unnamed {
    index: usize,
    depth: u32,
    control: Option<String>,
    // The walk gave up on elements within NAMING_DEPTH levels below it, where a text may have been.
    unfinished: bool,
}

struct Walker<'a, S: Source> {
    source: &'a mut S,
    refs: &'a mut Refs<S::Node>,
    params: &'a TreeParams,
    deadline: Instant,
    display: Option<Bounds>,
    apps: HashMap<u32, Option<String>>,
    elements: Vec<Element>,
    listing: Vec<(u32, Entry<S::Node>)>,
    walked: u32,
    size: usize,
    truncated: Option<Truncation>,
    stopped: bool,
    // The window handles of the roots this request walks.
    roots: HashSet<usize>,
    // Listed rows without a name, waiting for one from below them.
    unnamed: Vec<Unnamed>,
    // The error that ends the request, as a lock or a permission taken away during it.
    refused: Option<RpcError>,
    // The element listed focused and its depth: at most one a read, the deepest, the first in preorder among equals,
    // since GTK 3 marks a tree view and its cursor cell focused together.
    focused: Option<(usize, u32)>,
}

impl<S: Source> Walker<'_, S> {
    fn stop(&mut self, truncation: Truncation) {
        self.truncated = Some(truncation);
        self.stopped = true;
    }

    fn refuse(&mut self, error: RpcError) {
        self.refused.get_or_insert(error);
        self.stopped = true;
    }

    // Before each call to the source.
    fn in_time(&mut self) -> bool {
        if self.source.now() >= self.deadline {
            self.stop(Truncation::Time);
        }
        !self.stopped
    }

    fn size_of(element: &Element) -> usize {
        serde_json::to_vec(element).map_or(usize::MAX, |json| json.len() + 1)
    }

    fn list(&mut self, element: Element, entry: Entry<S::Node>, number: u32) -> Option<usize> {
        let size = Self::size_of(&element);
        if self.size.saturating_add(size) > MAX_ANSWER {
            self.stop(Truncation::Size);
            return None;
        }
        self.size += size;
        self.elements.push(element);
        self.listing.push((number, entry));
        Some(self.elements.len() - 1)
    }

    // The element listed last, which went away before anything under it was listed.
    fn unlist(&mut self) {
        if let Some(element) = self.elements.pop() {
            self.listing.pop();
            self.size = self.size.saturating_sub(Self::size_of(&element));
            let index = self.elements.len();
            self.unnamed.retain(|row| row.index != index);
            if self.focused.is_some_and(|(focused, _)| focused == index) {
                self.focused = None;
            }
        }
    }

    // A deeper focused element takes the mark from the one listed before it.
    fn takes_focus(&self, depth: u32) -> bool {
        self.focused.is_none_or(|(_, focused)| depth > focused)
    }

    fn unfocus(&mut self, index: usize) {
        let Some(element) = self.elements.get_mut(index) else {
            return;
        };
        let before = serde_json::to_vec(&*element).map_or(0, |json| json.len());
        element.states.retain(|state| *state != State::Focused);
        let after = serde_json::to_vec(&*element).map_or(0, |json| json.len());
        self.size = self.size.saturating_sub(before.saturating_sub(after));
    }

    fn mark(&mut self, listed: Option<usize>, state: Option<State>, cut: bool) {
        if let Some(element) = listed.and_then(|index| self.elements.get_mut(index)) {
            element.cut |= cut;
            if let Some(state) = state
                && !element.states.contains(&state)
            {
                element.states.push(state);
            }
        }
    }

    fn app(&mut self, process: u32) -> Option<String> {
        if !self.apps.contains_key(&process) {
            let app = self.source.app(process);
            self.apps.insert(process, app);
        }
        self.apps[&process]
            .as_deref()
            .map(|name| printable(name, APP_CHARS).0)
    }

    // A window that is listed as the system shows it, without its controls.
    fn window(&mut self, root: &Root<S::Node, S::Detail>, state: State) {
        self.walked += 1;
        let (number, reference) = self.refs.allocate();
        let name = printable(&root.title, NAME_CHARS).0;
        let element = Element {
            reference,
            depth: 0,
            role: Role::Window,
            native: root.native.to_string(),
            name: name.clone(),
            id: String::new(),
            value: None,
            value_cut: false,
            bounds: boxed(Some(root.frame), self.display.as_ref()).0,
            states: vec![state],
            actions: Vec::new(),
            app: self.app(root.process),
            cut: true,
        };
        let entry = Entry {
            node: None,
            role: Role::Window,
            native: root.native.to_string(),
            name,
            focus_first: true,
        };
        self.list(element, entry, number);
    }

    fn read_value(&mut self, node: &S::Node, props: &Props<S::Detail>) -> (Option<String>, bool) {
        if !props.password && !self.in_time() {
            return (None, false);
        }
        read_once(self.source, node, props)
    }

    // The first text listed within NAMING_DEPTH levels below an unnamed row names it, its bytes counted; a named button
    // or link there is kept for when the row's children end.
    fn name_rows(&mut self, listed: usize) {
        let element = &self.elements[listed];
        let (depth, name, text) = (
            element.depth,
            element.name.clone(),
            element.role == Role::Text,
        );
        let mut named = Vec::new();
        for row in &mut self.unnamed {
            if depth <= row.depth || depth > row.depth + NAMING_DEPTH {
                continue;
            }
            if text {
                named.push(row.index);
            } else if row.control.is_none() {
                row.control = Some(name.clone());
            }
        }
        for index in named {
            self.unnamed.retain(|row| row.index != index);
            if !self.rename(index, name.clone()) {
                return;
            }
        }
    }

    // The walk gave up on elements from `depth` down; every row still waiting is above them.
    fn unfinished(&mut self, depth: u32) {
        for row in &mut self.unnamed {
            if depth <= row.depth + NAMING_DEPTH {
                row.unfinished = true;
            }
        }
    }

    fn rename(&mut self, index: usize, name: String) -> bool {
        let before = Self::size_of(&self.elements[index]);
        let mut named = self.elements[index].clone();
        named.name = name;
        let grows = Self::size_of(&named).saturating_sub(before);
        if self.size.saturating_add(grows) > MAX_ANSWER {
            self.stop(Truncation::Size);
            return false;
        }
        self.size += grows;
        self.elements[index] = named;
        true
    }

    // Visits one element and lists it when it is worth listing; the frame to walk its children with, if any.
    #[expect(clippy::too_many_arguments)]
    fn visit(
        &mut self,
        node: S::Node,
        props: Props<S::Detail>,
        depth: u32,
        parent_process: Option<u32>,
        in_menu: bool,
        in_popup: bool,
        extra: Option<State>,
    ) -> Option<Frame<S::Node>> {
        self.walked += 1;
        let is_root = parent_process.is_none();
        let (bounds, off_display) = boxed(props.rect, self.display.as_ref());
        let offscreen = props.offscreen || props.hidden || off_display;
        // A XAML popup says it is offscreen and has no rectangle while its menu shows, so only an element with a box
        // there is judged by it.
        let left_out = off_display || props.hidden || (props.offscreen && bounds.is_some());
        if !is_root && left_out && !self.params.offscreen {
            return None;
        }
        let in_menu = in_menu || props.closes_on_focus;
        let unresponsive = props.condition == Some(State::Unresponsive);
        let mut listed = None;
        let mut process = parent_process.unwrap_or(props.process);
        if is_root || listable(&props) {
            let focused = props.has_keyboard_focus
                && self.takes_focus(depth)
                && self.source.is_focused(&node);
            let (value, value_cut) = self.read_value(&node, &props);
            let mut states = states(&props, focused, offscreen);
            states.extend(props.condition);
            states.extend(extra);
            let (number, reference) = self.refs.allocate();
            let name = printable(&props.name, NAME_CHARS).0;
            let native = printable(&props.native, NATIVE_CHARS).0;
            let element = Element {
                reference,
                depth,
                role: props.role,
                native: native.clone(),
                name: name.clone(),
                id: printable(&props.id, ID_CHARS).0,
                value,
                value_cut,
                bounds,
                states,
                actions: props.takes.clone(),
                app: if is_root || parent_process != Some(props.process) {
                    self.app(props.process)
                } else {
                    None
                },
                cut: unresponsive,
            };
            let entry = Entry {
                node: Some(node.clone()),
                role: props.role,
                native,
                name: name.clone(),
                focus_first: focus_first(in_menu, in_popup),
            };
            let index = self.list(element, entry, number)?;
            listed = Some(index);
            if focused && let Some((before, _)) = self.focused.replace((index, depth)) {
                self.unfocus(before);
            }
            process = props.process;
            if self.source.names_rows()
                && matches!(props.role, Role::Text | Role::Button | Role::Link)
                && !name.trim().is_empty()
            {
                self.name_rows(index);
            }
            if self.stopped {
                return None;
            }
        }
        if unresponsive || self.stopped {
            return None;
        }
        let children = if listed.is_some() { depth + 1 } else { depth };
        if children > self.params.max_depth {
            if self.in_time() && matches!(self.source.first_child(&node), Ok(Some(_))) {
                self.mark(listed, None, true);
                self.truncated.get_or_insert(Truncation::Depth);
                self.unfinished(children);
            }
            return None;
        }
        if let Some(index) = listed
            && self.source.names_rows()
            && props.name.trim().is_empty()
            && matches!(
                props.role,
                Role::Row | Role::Treeitem | Role::Listitem | Role::Tab
            )
        {
            self.unnamed.push(Unnamed {
                index,
                depth,
                control: None,
                unfinished: false,
            });
        }
        Some(Frame {
            node,
            cursor: None,
            before: None,
            children: 0,
            resumed: None,
            depth: children,
            process,
            in_menu,
            listed,
        })
    }

    fn close(&mut self, frame: &Frame<S::Node>) {
        let Some(index) = frame.listed else { return };
        let Some(at) = self.unnamed.iter().position(|row| row.index == index) else {
            return;
        };
        let row = self.unnamed.remove(at);
        if let Some(name) = row.control
            && !row.unfinished
        {
            self.rename(index, name);
        }
    }

    // Preorder, one call per element, within the element budget and the deadline. An element of another root's window,
    // as an owned popup that UIA also gives under its owner, is that root's to list.
    fn subtree(&mut self, first: Frame<S::Node>, handle: usize, in_popup: bool) {
        let mut stack = vec![first];
        while let Some(top) = stack.last_mut() {
            if self.stopped || !self.in_time() {
                break;
            }
            let found = match &top.cursor {
                None => self.source.first_child(&top.node),
                Some(previous) => self.source.next_sibling(previous),
            };
            match found {
                Ok(None) => {
                    if let Some(frame) = stack.pop() {
                        self.close(&frame);
                    }
                }
                Ok(Some((child, props))) => {
                    if self.walked >= self.params.max_elements {
                        self.stop(Truncation::Elements);
                        break;
                    }
                    top.before = top.cursor.replace(child.clone());
                    top.children += 1;
                    if props.handle != 0
                        && props.handle != handle
                        && self.roots.contains(&props.handle)
                    {
                        continue;
                    }
                    let (depth, process, in_menu, parent) =
                        (top.depth, top.process, top.in_menu, top.listed);
                    if props.blocks_parent {
                        self.mark(parent, Some(State::Blocked), false);
                    }
                    if let Some(frame) =
                        self.visit(child, props, depth, Some(process), in_menu, in_popup, None)
                    {
                        stack.push(frame);
                    }
                }
                // The child walked last went away, so its next sibling is asked of the one before it.
                Err(Fault::Gone)
                    if top.cursor.is_some()
                        && top.resumed != Some(top.children)
                        && (top.before.is_some() || top.children == 1) =>
                {
                    top.resumed = Some(top.children);
                    top.children -= 1;
                    top.cursor = top.before.take();
                }
                Err(fault) => {
                    let (listed, first) = (top.listed, top.cursor.is_none());
                    if let Some(frame) = stack.pop() {
                        self.unfinished(frame.depth);
                        self.close(&frame);
                    }
                    self.failed(listed, first, fault);
                }
            }
        }
    }

    // An element whose children could not be walked keeps what was read, without the rest of them.
    fn failed(&mut self, listed: Option<usize>, first: bool, fault: Fault) {
        match fault {
            Fault::Gone
                if first && listed.is_some_and(|index| index + 1 == self.elements.len()) =>
            {
                self.unlist();
            }
            // The timeout ended with the request's time, which says nothing of the program.
            Fault::TimedOut if self.source.now() >= self.deadline => self.stop(Truncation::Time),
            Fault::TimedOut => self.mark(listed, Some(State::Unresponsive), true),
            Fault::Denied => self.mark(listed, Some(State::Denied), true),
            Fault::Refused(error) => self.refuse(error),
            _ => self.mark(listed, None, true),
        }
    }

    fn root(&mut self, mut root: Root<S::Node, S::Detail>) {
        if self.walked >= self.params.max_elements {
            self.stop(Truncation::Elements);
            return;
        }
        if !self.in_time() {
            return;
        }
        let check = match root.check {
            Some(check) => check,
            None => self.source.check(&root),
        };
        match check {
            Check::Denied => return self.window(&root, State::Denied),
            Check::Unresponsive => return self.window(&root, State::Unresponsive),
            Check::Walk | Check::Blocked => {}
        }
        let found = match root.node.take() {
            Some(found) => Ok(found),
            None if self.in_time() => self.source.open(&root),
            None => return,
        };
        let (node, props) = match found {
            Ok(found) => found,
            Err(Fault::Gone) => return,
            Err(Fault::Denied) => return self.window(&root, State::Denied),
            Err(Fault::TimedOut) if self.source.now() >= self.deadline => {
                return self.stop(Truncation::Time);
            }
            Err(Fault::Refused(error)) => return self.refuse(error),
            Err(_) => return self.window(&root, State::Unresponsive),
        };
        let extra = (check == Check::Blocked && props.condition != Some(State::Blocked))
            .then_some(State::Blocked);
        if let Some(frame) = self.visit(node, props, 0, None, false, root.popup, extra) {
            self.subtree(frame, root.handle, root.popup);
        }
    }
}

fn fault_error(context: &str, fault: Fault) -> RpcError {
    match fault {
        Fault::Refused(error) => error,
        fault => RpcError::failed(format!("cannot read {context}: {}", fault_message(&fault))),
    }
}

pub fn tree<S: Source>(
    source: &mut S,
    refs: &mut Refs<S::Node>,
    params: &TreeParams,
    epoch: u64,
    arrived: Instant,
) -> Result<Tree, RpcError> {
    let deadline = arrived + Duration::from_millis(params.timeout_ms);
    source.set_deadline(deadline);
    source.set_budget(params.max_elements);
    refs.begin(epoch, arrived, params.max_elements + 1);
    let display = source
        .display()
        .map_err(|fault| fault_error("the display", fault))?;
    source
        .require_unlocked()
        .map_err(|fault| fault_error("the screen", fault))?;
    let mut walker = Walker {
        source,
        refs,
        params,
        deadline,
        display,
        apps: HashMap::new(),
        elements: Vec::new(),
        listing: Vec::new(),
        walked: 0,
        size: 0,
        truncated: None,
        stopped: false,
        roots: HashSet::new(),
        unnamed: Vec::new(),
        refused: None,
        focused: None,
    };
    let scope = match params.scope {
        Scope::Element => {
            let reference = params.reference.as_deref().unwrap_or_default();
            // Only for is_focused, which marks the focused element in the subtree.
            walker.source.read_focus();
            let (node, props, focus) = find(walker.source, walker.refs, reference)?;
            if let Some(frame) = walker.visit(node, props, 0, None, !focus, !focus, None) {
                walker.subtree(frame, 0, !focus);
            }
            Scope::Element
        }
        Scope::Focused | Scope::Screen => {
            let (roots, scope) = walker
                .source
                .roots(params.scope, display.as_ref(), params.offscreen)
                .map_err(|fault| fault_error("the windows", fault))?;
            walker.roots = roots
                .iter()
                .map(|root| root.handle)
                .filter(|&handle| handle != 0)
                .collect();
            for root in roots {
                if walker.stopped {
                    break;
                }
                walker.root(root);
            }
            scope
        }
    };
    if let Some(error) = walker.refused.take() {
        return Err(error);
    }
    let elapsed = walker.source.now().saturating_duration_since(arrived);
    let Walker {
        elements,
        listing,
        walked,
        truncated,
        ..
    } = walker;
    refs.keep(listing);
    Ok(Tree {
        display: display.map(|display| DisplaySize {
            width: display.width,
            height: display.height,
        }),
        scope,
        listed: elements.len() as u32,
        elements,
        walked,
        truncated,
        elapsed_ms: elapsed.as_millis() as u64,
    })
}

// The element a ref names, read again: gone, or of another role, type or name than it was listed with, is stale.
#[expect(clippy::type_complexity)]
fn find<S: Source>(
    source: &mut S,
    refs: &Refs<S::Node>,
    reference: &str,
) -> Result<(S::Node, Props<S::Detail>, bool), RpcError> {
    let (_, entry) = refs
        .find(reference)
        .map_err(|reason| RpcError::stale(reference, reason))?;
    let Some(node) = entry.node.clone() else {
        return Err(RpcError::failed(format!(
            "element {reference} is a window that was listed without its controls; read the elements again"
        )));
    };
    let (fresh, props) = match source.refresh(&node) {
        Ok(found) => found,
        Err(Fault::Gone) => return Err(RpcError::stale(reference, "it is gone")),
        Err(Fault::Refused(error)) => return Err(error),
        Err(fault) => {
            return Err(RpcError::failed(format!(
                "element {reference} cannot be read: {}",
                fault_message(&fault)
            )));
        }
    };
    if !entry.lists(&props) {
        return Err(RpcError::stale(
            reference,
            "it has another name or type than it was listed with",
        ));
    }
    Ok((fresh, props, entry.focus_first))
}

impl<N> Entry<N> {
    // Whether the element is still what this entry listed.
    fn lists<D>(&self, props: &Props<D>) -> bool {
        props.role == self.role
            && printable(&props.native, NATIVE_CHARS).0 == self.native
            && printable(&props.name, NAME_CHARS).0 == self.name
    }
}

fn read_content<S: Source>(
    source: &mut S,
    node: &S::Node,
    content: &Content,
) -> Option<Result<String, Fault>> {
    Some(match content {
        Content::None => return None,
        Content::Text => source.text(node, VALUE_CHARS + 1),
        Content::Value => source.value(node),
        Content::Number(value) => Ok(number(*value)),
        Content::Read(text) => Ok(text.clone()),
    })
}

fn observe<S: Source>(
    source: &mut S,
    node: &S::Node,
    props: &Props<S::Detail>,
    pattern: Pattern,
) -> Observed {
    match pattern {
        Pattern::Invoke => Observed::Nothing,
        Pattern::Toggle => Observed::Toggled(props.marks.toggled),
        Pattern::ExpandCollapse => Observed::Expansion(props.marks.expansion),
        Pattern::SelectionItem => Observed::Selected(props.marks.selected),
        Pattern::Value | Pattern::RangeValue => {
            Observed::Value(read_content(source, node, &props.content).and_then(Result::ok))
        }
        Pattern::SetFocus => source
            .has_focus(node)
            .map_or(Observed::Nothing, Observed::Focus),
        Pattern::ScrollItem => Observed::Place(props.rect),
    }
}

pub fn act<S: Source>(
    source: &mut S,
    refs: &mut Refs<S::Node>,
    params: &ActParams,
    epoch: u64,
    arrived: Instant,
) -> Result<ActResult, RpcError> {
    source.set_deadline(arrived + Duration::from_millis(params.timeout_ms));
    refs.begin(epoch, arrived, 1);
    source
        .require_unlocked()
        .map_err(|fault| fault_error("the screen", fault))?;
    let reference = params.reference.as_str();
    let (node, props, focus) = find(source, refs, reference)?;
    if !props.enabled {
        return Err(RpcError::failed(format!(
            "{} is disabled; it takes {}",
            describe(&props),
            listed_actions(&props.takes)
        )));
    }
    let (call, pattern) = source
        .choose(&node, &props, params.action, params.value.as_deref())
        .map_err(|refusal| {
            let element = describe(&props);
            match refusal {
                Refusal::Unsuitable => RpcError::failed(format!(
                    "{element} does not take that action; it takes {}",
                    listed_actions(&props.takes)
                )),
                Refusal::ReadOnly => RpcError::failed(format!("{element} is read-only")),
                Refusal::NotANumber => {
                    RpcError::invalid_params(format!("{element} takes a number"))
                }
                Refusal::OutOfRange(minimum, maximum) => RpcError::invalid_params(format!(
                    "{element} takes a number from {} to {}",
                    number(minimum),
                    number(maximum)
                )),
            }
        })?;
    let before = observe(source, &node, &props, pattern);
    let unanswered = |effect| ActResult {
        pattern,
        answered: false,
        effect,
        element: None,
    };
    match source.perform(&node, &call, focus) {
        Ok(()) => {}
        Err(Fault::TimedOut) => return Ok(unanswered(Effect::Unknown)),
        Err(Fault::Gone) => {
            return Ok(ActResult {
                answered: true,
                ..unanswered(Effect::Gone)
            });
        }
        Err(Fault::NotEnabled) => {
            return Err(RpcError::failed(format!(
                "{} is disabled",
                describe(&props)
            )));
        }
        Err(Fault::Refused(error)) => return Err(error),
        Err(fault) => {
            return Err(RpcError::failed(format!(
                "{} did not take the action: {}",
                describe(&props),
                fault_message(&fault)
            )));
        }
    }
    let (after, props_after) = match source.refresh(&node) {
        Ok(found) => found,
        Err(fault) => {
            return Ok(ActResult {
                answered: true,
                ..unanswered(if fault == Fault::Gone {
                    Effect::Gone
                } else {
                    Effect::Unknown
                })
            });
        }
    };
    let observed = observe(source, &after, &props_after, pattern);
    let effect = effect(&before, &observed);
    let name = printable(&props_after.name, NAME_CHARS).0;
    let native = printable(&props_after.native, NATIVE_CHARS).0;
    // The ref stays while the element is what it was listed as.
    let reference = match refs.find(reference) {
        Ok((_, entry)) if entry.lists(&props_after) => reference.to_string(),
        _ => {
            let (number, reference) = refs.allocate();
            let entry = Entry {
                node: Some(after.clone()),
                role: props_after.role,
                native: native.clone(),
                name: name.clone(),
                focus_first: focus,
            };
            refs.keep(vec![(number, entry)]);
            reference
        }
    };
    let display = source.display().ok().flatten();
    let focused = props_after.has_keyboard_focus && source.has_focus(&after).unwrap_or(false);
    let (bounds, off_display) = boxed(props_after.rect, display.as_ref());
    let offscreen = props_after.offscreen || props_after.hidden || off_display;
    let (value, value_cut) = read_once(source, &after, &props_after);
    let app = source
        .app(props_after.process)
        .map(|app| printable(&app, APP_CHARS).0);
    let element = Element {
        reference,
        depth: 0,
        role: props_after.role,
        native,
        name,
        id: printable(&props_after.id, ID_CHARS).0,
        value,
        value_cut,
        bounds,
        states: states(&props_after, focused, offscreen),
        actions: props_after.takes.clone(),
        app,
        cut: false,
    };
    Ok(ActResult {
        pattern,
        answered: true,
        effect,
        element: Some(element),
    })
}

fn read_once<S: Source>(
    source: &mut S,
    node: &S::Node,
    props: &Props<S::Detail>,
) -> (Option<String>, bool) {
    if props.password {
        return (None, false);
    }
    match read_content(source, node, &props.content) {
        Some(Ok(value)) => {
            let (value, was_cut) = cut(value, VALUE_CHARS);
            (Some(value), was_cut)
        }
        _ => (None, false),
    }
}

pub enum Job {
    Tree(TreeParams),
    Act(ActParams),
    // Drops refs KEEP after the last accessibility request, for a helper that does not end when idle.
    Forget,
}

// The accessibility thread's side of the helper: the refs it gave and its source. The refs come first, so their
// elements are released before the source, which leaves COM's apartment when it drops.
pub struct Accessibility<S: Source> {
    pub refs: Refs<S::Node>,
    pub source: S,
}

impl<S: Source> Accessibility<S> {
    pub fn new(source: S, seed: u64) -> Accessibility<S> {
        Accessibility {
            source,
            refs: Refs::new(seed),
        }
    }

    pub fn serve(&mut self, job: Job, arrived: Instant) -> Result<Value, RpcError> {
        match job {
            Job::Tree(params) => {
                let epoch = params.check()?;
                let tree = tree(&mut self.source, &mut self.refs, &params, epoch, arrived)?;
                Ok(serde_json::to_value(tree)?)
            }
            Job::Act(params) => {
                let epoch = params.check()?;
                let result = act(&mut self.source, &mut self.refs, &params, epoch, arrived)?;
                Ok(serde_json::to_value(result)?)
            }
            Job::Forget => {
                self.refs.expire(arrived);
                Ok(Value::Null)
            }
        }
    }
}

#[cfg(test)]
mod tests;
