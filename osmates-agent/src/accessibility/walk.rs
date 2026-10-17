// The walk, the listing, refs and actions over a Source, which is UI Automation in Windows and a fake tree in the
// tests (ADR-0058). Everything here is plain Rust, tested on the Mac.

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
const NAME_CHARS: usize = 512;
const VALUE_CHARS: usize = 1024;
const NATIVE_CHARS: usize = 64;
const ID_CHARS: usize = 256;
const APP_CHARS: usize = 256;

// UI Automation's control type identifiers.
pub mod control {
    pub const COMBO_BOX: i32 = 50003;
    pub const MENU: i32 = 50009;
    pub const MENU_BAR: i32 = 50010;
    pub const MENU_ITEM: i32 = 50011;
    pub const CUSTOM: i32 = 50025;
    pub const WINDOW: i32 = 50032;
    #[cfg(test)]
    pub use super::tests::controls::*;
}

// WindowInteractionState.
const BLOCKED_BY_MODAL_WINDOW: i32 = 3;
const NOT_RESPONDING: i32 = 4;
// ExpandCollapseState.
const COLLAPSED: i32 = 0;
const EXPANDED: i32 = 1;
const PARTIALLY_EXPANDED: i32 = 2;
const LEAF_NODE: i32 = 3;
// ToggleState.
const TOGGLE_ON: i32 = 1;
const TOGGLE_INDETERMINATE: i32 = 2;

// WAI-ARIA 1.2 role names by OSMates' own table from UIA control types; text, titlebar and thumb have no ARIA role.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    Button,
    Checkbox,
    Columnheader,
    Combobox,
    Dialog,
    Document,
    Generic,
    Grid,
    Group,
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

// UIA's control type and the name of its identifier; a type Windows adds later is generic.
const CONTROL_TYPES: [(i32, Role, &str); 41] = [
    (50000, Role::Button, "Button"),
    (50001, Role::Grid, "Calendar"),
    (50002, Role::Checkbox, "CheckBox"),
    (50003, Role::Combobox, "ComboBox"),
    (50004, Role::Textbox, "Edit"),
    (50005, Role::Link, "Hyperlink"),
    (50006, Role::Img, "Image"),
    (50007, Role::Listitem, "ListItem"),
    (50008, Role::List, "List"),
    (50009, Role::Menu, "Menu"),
    (50010, Role::Menubar, "MenuBar"),
    (50011, Role::Menuitem, "MenuItem"),
    (50012, Role::Progressbar, "ProgressBar"),
    (50013, Role::Radio, "RadioButton"),
    (50014, Role::Scrollbar, "ScrollBar"),
    (50015, Role::Slider, "Slider"),
    (50016, Role::Spinbutton, "Spinner"),
    (50017, Role::Status, "StatusBar"),
    (50018, Role::Tablist, "Tab"),
    (50019, Role::Tab, "TabItem"),
    (50020, Role::Text, "Text"),
    (50021, Role::Toolbar, "ToolBar"),
    (50022, Role::Tooltip, "ToolTip"),
    (50023, Role::Tree, "Tree"),
    (50024, Role::Treeitem, "TreeItem"),
    (50025, Role::Generic, "Custom"),
    (50026, Role::Group, "Group"),
    (50027, Role::Thumb, "Thumb"),
    (50028, Role::Grid, "DataGrid"),
    (50029, Role::Row, "DataItem"),
    (50030, Role::Document, "Document"),
    (50031, Role::Button, "SplitButton"),
    (50032, Role::Window, "Window"),
    (50033, Role::Generic, "Pane"),
    (50034, Role::Group, "Header"),
    (50035, Role::Columnheader, "HeaderItem"),
    (50036, Role::Table, "Table"),
    (50037, Role::Titlebar, "TitleBar"),
    (50038, Role::Separator, "Separator"),
    (50039, Role::Generic, "SemanticZoom"),
    (50040, Role::Toolbar, "AppBar"),
];

pub fn role(control_type: i32, dialog: bool) -> Role {
    match CONTROL_TYPES.iter().find(|(id, _, _)| *id == control_type) {
        Some((_, Role::Window, _)) if dialog => Role::Dialog,
        Some((_, role, _)) => *role,
        None => Role::Generic,
    }
}

// The control type's own name, the localized one for a custom control.
fn native(control_type: i32, localized: &str) -> String {
    match CONTROL_TYPES.iter().find(|(id, _, _)| *id == control_type) {
        Some((control::CUSTOM, _, _)) | None if !localized.is_empty() => {
            printable(localized, NATIVE_CHARS).0
        }
        Some((_, _, name)) => (*name).to_string(),
        None => "Custom".to_string(),
    }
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
// stops at 128 nested levels.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Tree {
    pub display: DisplaySize,
    pub scope: Scope,
    pub elements: Vec<Element>,
    pub walked: u32,
    pub listed: u32,
    pub truncated: Option<Truncation>,
    pub elapsed_ms: u64,
}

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

// Physical screen pixels, as UI Automation and DWM give them.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Rect {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl Rect {
    fn is_empty(&self) -> bool {
        self.right <= self.left || self.bottom <= self.top
    }
}

// The GPU's monitor: its origin on the desktop and its size, which are display pixels at scale 1 and 2.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Bounds {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Patterns {
    pub invoke: bool,
    pub toggle: bool,
    pub expand_collapse: bool,
    pub selection_item: bool,
    pub value: bool,
    pub range_value: bool,
    pub scroll_item: bool,
    pub text: bool,
    pub window: bool,
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct RangeProps {
    pub value: f64,
    pub minimum: f64,
    pub maximum: f64,
    pub read_only: bool,
}

// What one call with the cache request reads of an element. A pattern's state is read only when the pattern is
// available: UIA gives other elements the property's default, such as ToggleState Indeterminate.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Props {
    pub control_type: i32,
    pub localized_type: String,
    pub name: String,
    pub id: String,
    pub rect: Option<Rect>,
    pub enabled: bool,
    pub offscreen: bool,
    pub focusable: bool,
    // Island panes and CoreWindows report it too, so it only marks the elements compared with the focused one.
    pub has_keyboard_focus: bool,
    pub password: bool,
    pub dialog: bool,
    pub process: u32,
    pub handle: usize,
    pub patterns: Patterns,
    pub toggle: Option<i32>,
    pub expand: Option<i32>,
    pub selected: Option<bool>,
    pub value_read_only: Option<bool>,
    pub range: Option<RangeProps>,
    pub interaction: Option<i32>,
}

// A top-level window of the GetWindow chain.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Window {
    pub handle: usize,
    pub process: u32,
    pub title: String,
    // DWMWA_EXTENDED_FRAME_BOUNDS, without the invisible resize borders.
    pub frame: Rect,
    pub visible: bool,
    pub minimized: bool,
    pub cloaked: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Fault {
    Gone,
    TimedOut,
    Denied,
    NotEnabled,
    Unsupported,
    Other(String),
}

// The window the focus is in: the child of UIA's root that holds the focused element, or, when the foreground window
// does not answer and UIA would wait on it, that window alone.
pub struct Focus<N> {
    pub handle: usize,
    pub top: Option<(N, Props)>,
}

#[derive(Debug, Clone, PartialEq)]
pub enum Call {
    Invoke,
    Toggle,
    Select,
    Expand,
    Collapse,
    SetValue(String),
    SetRange(f64),
    Focus,
    ScrollIntoView,
}

impl Call {
    fn pattern(&self) -> Pattern {
        match self {
            Call::Invoke => Pattern::Invoke,
            Call::Toggle => Pattern::Toggle,
            Call::Select => Pattern::SelectionItem,
            Call::Expand | Call::Collapse => Pattern::ExpandCollapse,
            Call::SetValue(_) => Pattern::Value,
            Call::SetRange(_) => Pattern::RangeValue,
            Call::Focus => Pattern::SetFocus,
            Call::ScrollIntoView => Pattern::ScrollItem,
        }
    }
}

pub trait Source {
    type Node: Clone;

    // The source's clock: UI Automation's timeouts follow the time left until the deadline.
    fn now(&mut self) -> Instant;
    fn set_deadline(&mut self, deadline: Instant);
    fn display(&mut self) -> Result<Bounds, Fault>;
    // Top-level windows front to back.
    fn windows(&mut self) -> Vec<Window>;
    // The children of UIA's root front to back, which the chain lacks while Start or Search shows.
    fn uia_roots(&mut self) -> Result<Vec<(Self::Node, Props)>, Fault>;
    fn foreground(&mut self) -> usize;
    fn focus(&mut self) -> Result<Option<Focus<Self::Node>>, Fault>;
    // The processes of a window's child windows, as SystemSettings.exe's in an ApplicationFrameHost frame.
    fn hosted(&mut self, handle: usize) -> Vec<u32>;
    fn own_integrity(&mut self) -> u32;
    // None when the process or its token cannot be read.
    fn integrity(&mut self, process: u32) -> Option<u32>;
    fn responds(&mut self, handle: usize) -> bool;
    fn apps(&mut self) -> HashMap<u32, String>;
    fn root(&mut self, handle: usize) -> Result<(Self::Node, Props), Fault>;
    fn first_child(&mut self, node: &Self::Node) -> Result<Option<(Self::Node, Props)>, Fault>;
    fn next_sibling(&mut self, node: &Self::Node) -> Result<Option<(Self::Node, Props)>, Fault>;
    // Whether both name the same element, which a root without a window handle is told by.
    fn same(&mut self, one: &Self::Node, other: &Self::Node) -> bool;
    // Whether it is the element focus() found focused in this request.
    fn is_focused(&mut self, node: &Self::Node) -> bool;
    // Whether it is the focused element now.
    fn has_focus(&mut self, node: &Self::Node) -> Result<bool, Fault>;
    // The document's text: all of it, or at least its first `chars` characters.
    fn text(&mut self, node: &Self::Node, chars: usize) -> Result<String, Fault>;
    fn value(&mut self, node: &Self::Node) -> Result<String, Fault>;
    fn refresh(&mut self, node: &Self::Node) -> Result<(Self::Node, Props), Fault>;
    fn perform(
        &mut self,
        node: &Self::Node,
        call: &Call,
        auto_set_focus: bool,
    ) -> Result<(), Fault>;
}

// Control characters become spaces, and the text ends at `limit` characters.
fn printable(text: &str, limit: usize) -> (String, bool) {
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

fn cut(text: String, limit: usize) -> (String, bool) {
    match text.char_indices().nth(limit) {
        Some((end, _)) => (text[..end].to_string(), true),
        None => (text, false),
    }
}

// Visible, not minimized, not cloaked, and its frame on the display.
pub fn kept(window: &Window, display: &Bounds) -> bool {
    window.visible
        && !window.minimized
        && !window.cloaked
        && boxed(Some(window.frame), display).0.is_some()
}

pub struct Root<N> {
    pub window: Window,
    pub node: Option<(N, Props)>,
}

impl<N> Root<N> {
    // A root UIA gave, whose window is what UIA says of it.
    fn of_element(node: N, props: Props) -> Root<N> {
        Root {
            window: Window {
                handle: props.handle,
                process: props.process,
                title: props.name.clone(),
                frame: props.rect.unwrap_or_default(),
                visible: true,
                minimized: false,
                cloaked: false,
            },
            node: Some((node, props)),
        }
    }
}

// UIA's root has children the chain lacks only while the foreground window is one of them, as SearchHost's while Start
// or Search shows. Otherwise UIA is not asked: a window that has just stopped reading its messages holds that call for
// seconds, past UIA's timeouts.
pub fn asks_uia_for_roots(chain: &[Window], foreground: usize) -> bool {
    foreground != 0 && !chain.iter().any(|window| window.handle == foreground)
}

// The chain's windows, and in front of them the root children of UIA that the chain lacks, in UIA's order.
pub fn merge<N>(chain: Vec<Window>, uia: Vec<(N, Props)>, display: &Bounds) -> Vec<Root<N>> {
    let handles: HashSet<usize> = chain.iter().map(|window| window.handle).collect();
    let mut roots: Vec<Root<N>> = uia
        .into_iter()
        .filter(|(_, props)| props.handle == 0 || !handles.contains(&props.handle))
        .filter(|(_, props)| boxed(props.rect, display).0.is_some())
        .map(|(node, props)| Root::of_element(node, props))
        .collect();
    roots.extend(chain.into_iter().map(|window| Root { window, node: None }));
    roots
}

// The roots a scope takes front to back, and the scope it took: the focused root and, in front of it, the windows of
// its process or of its child windows' processes, its menus and popups; every root without one.
pub fn in_scope(
    roots: &[Window],
    focused: Option<usize>,
    hosted: &[u32],
    scope: Scope,
) -> (Vec<usize>, Scope) {
    match (scope, focused) {
        (Scope::Focused, Some(focused)) => {
            let process = roots[focused].process;
            let taken = (0..=focused)
                .filter(|&index| {
                    index == focused
                        || roots[index].process == process
                        || hosted.contains(&roots[index].process)
                })
                .collect();
            (taken, Scope::Focused)
        }
        _ => ((0..roots.len()).collect(), Scope::Screen),
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Check {
    Walk,
    Denied,
    Unresponsive,
}

// Before any UIA call. Only a token that reads above the helper's integrity is denied, and no message goes to it; a
// process that cannot be opened, as dwm.exe's ghost of a hung window, goes on to the probe and UIA's timeouts.
pub fn root_check(integrity: Option<u32>, own: u32, responds: impl FnOnce() -> bool) -> Check {
    match integrity {
        Some(level) if level > own => Check::Denied,
        _ if !responds() => Check::Unresponsive,
        _ => Check::Walk,
    }
}

// The rectangle less the display's origin, clipped to it; true when it is wholly off the display.
pub fn boxed(rect: Option<Rect>, display: &Bounds) -> (Option<[i32; 4]>, bool) {
    let Some(rect) = rect.filter(|rect| !rect.is_empty()) else {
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

// What a person gets by focusing something inside these would close what is open.
fn closes_on_focus(control_type: i32) -> bool {
    matches!(
        control_type,
        control::MENU | control::MENU_BAR | control::MENU_ITEM | control::COMBO_BOX
    )
}

// AutoSetFocus stays on, as a person focuses what they use, but for menus, combo boxes and popups.
pub fn auto_set_focus(in_menu: bool, in_popup: bool) -> bool {
    !in_menu && !in_popup
}

pub fn actions(props: &Props) -> Vec<Action> {
    let patterns = &props.patterns;
    let expands = patterns.expand_collapse && props.expand != Some(LEAF_NODE);
    let range_writable = patterns.range_value && props.range.is_some_and(|range| !range.read_only);
    let mut actions = Vec::new();
    if patterns.invoke || patterns.toggle || patterns.selection_item || expands {
        actions.push(Action::Invoke);
    }
    if patterns.toggle {
        actions.push(Action::Toggle);
    }
    if expands {
        actions.extend([Action::Expand, Action::Collapse]);
    }
    if patterns.selection_item {
        actions.push(Action::Select);
    }
    if (patterns.value && props.value_read_only != Some(true)) || range_writable {
        actions.push(Action::SetValue);
    }
    if props.focusable {
        actions.push(Action::Focus);
    }
    if patterns.scroll_item {
        actions.push(Action::ScrollIntoView);
    }
    actions
}

fn states(props: &Props, focused: bool, offscreen: bool) -> Vec<State> {
    let patterns = &props.patterns;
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
    if patterns.selection_item && props.selected == Some(true) {
        states.push(State::Selected);
    }
    if patterns.toggle {
        match props.toggle {
            Some(TOGGLE_ON) => states.push(State::Checked),
            Some(TOGGLE_INDETERMINATE) => states.push(State::Mixed),
            _ => {}
        }
    }
    if patterns.expand_collapse {
        match props.expand {
            Some(COLLAPSED) => states.push(State::Collapsed),
            Some(EXPANDED | PARTIALLY_EXPANDED) => states.push(State::Expanded),
            _ => {}
        }
    }
    let read_only = if patterns.value {
        props.value_read_only == Some(true)
    } else {
        patterns.range_value && props.range.is_some_and(|range| range.read_only)
    };
    if read_only {
        states.push(State::ReadOnly);
    }
    if props.password {
        states.push(State::Password);
    }
    states
}

fn has_value(props: &Props) -> bool {
    !props.password && (props.patterns.text || props.patterns.value || props.patterns.range_value)
}

// A container with nothing to read or do is walked but not listed; its children move up a depth.
fn listable(props: &Props) -> bool {
    let container = matches!(
        role(props.control_type, props.dialog),
        Role::Generic | Role::Group
    );
    !container || !props.name.trim().is_empty() || has_value(props) || !actions(props).is_empty()
}

fn number(value: f64) -> String {
    format!("{value}")
}

#[derive(Debug, PartialEq)]
pub enum Refusal {
    Unsuitable,
    ReadOnly,
    OutOfRange(f64, f64),
    NotANumber,
}

// Invoke runs the element's main action: Invoke, else Toggle, else SelectionItem, else ExpandCollapse.
pub fn choose(action: Action, props: &Props, value: Option<&str>) -> Result<Call, Refusal> {
    let patterns = &props.patterns;
    let expandable = patterns.expand_collapse && props.expand != Some(LEAF_NODE);
    let call = match action {
        Action::Invoke if patterns.invoke => Call::Invoke,
        Action::Invoke if patterns.toggle => Call::Toggle,
        Action::Invoke if patterns.selection_item => Call::Select,
        Action::Invoke if expandable => match props.expand {
            Some(EXPANDED) => Call::Collapse,
            _ => Call::Expand,
        },
        Action::Toggle if patterns.toggle => Call::Toggle,
        Action::Expand if expandable => Call::Expand,
        Action::Collapse if expandable => Call::Collapse,
        Action::Select if patterns.selection_item => Call::Select,
        Action::SetValue if patterns.value => {
            if props.value_read_only == Some(true) {
                return Err(Refusal::ReadOnly);
            }
            Call::SetValue(value.unwrap_or_default().to_string())
        }
        Action::SetValue if patterns.range_value => {
            let range = props.range.unwrap_or_default();
            if range.read_only {
                return Err(Refusal::ReadOnly);
            }
            let number: f64 = value
                .unwrap_or_default()
                .trim()
                .parse()
                .map_err(|_| Refusal::NotANumber)?;
            if !number.is_finite() || number < range.minimum || number > range.maximum {
                return Err(Refusal::OutOfRange(range.minimum, range.maximum));
            }
            Call::SetRange(number)
        }
        Action::Focus if props.focusable => Call::Focus,
        Action::ScrollIntoView if patterns.scroll_item => Call::ScrollIntoView,
        _ => return Err(Refusal::Unsuitable),
    };
    Ok(call)
}

// What an action's effect is read from, before and after it.
#[derive(Debug, Clone, PartialEq)]
pub enum Observed {
    Toggle(Option<i32>),
    Expand(Option<i32>),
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

fn describe(props: &Props) -> String {
    let role = serde_json::to_value(role(props.control_type, props.dialog))
        .ok()
        .and_then(|role| role.as_str().map(str::to_string))
        .unwrap_or_default();
    format!("{role} {:?}", printable(&props.name, 80).0)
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

fn failed(message: String) -> RpcError {
    RpcError::new(RpcError::SYSTEM_ERROR, message)
}

fn fault_message(fault: &Fault) -> String {
    match fault {
        Fault::Gone => "it is gone".to_string(),
        Fault::TimedOut => "its program did not answer in time".to_string(),
        Fault::Denied => "Windows denies access to it".to_string(),
        Fault::NotEnabled => "it is disabled".to_string(),
        Fault::Unsupported => "it does not support that".to_string(),
        Fault::Other(message) => message.clone(),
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

struct Walker<'a, S: Source> {
    source: &'a mut S,
    refs: &'a mut Refs<S::Node>,
    params: &'a TreeParams,
    deadline: Instant,
    display: Bounds,
    apps: HashMap<u32, String>,
    elements: Vec<Element>,
    listing: Vec<(u32, Entry<S::Node>)>,
    walked: u32,
    size: usize,
    truncated: Option<Truncation>,
    stopped: bool,
    // The window handles of the roots this request walks.
    roots: HashSet<usize>,
}

impl<S: Source> Walker<'_, S> {
    fn stop(&mut self, truncation: Truncation) {
        self.truncated = Some(truncation);
        self.stopped = true;
    }

    // Before each call to the source.
    fn in_time(&mut self) -> bool {
        if self.source.now() >= self.deadline {
            self.stop(Truncation::Time);
        }
        !self.stopped
    }

    fn list(&mut self, element: Element, entry: Entry<S::Node>, number: u32) -> Option<usize> {
        let size = serde_json::to_vec(&element).map_or(usize::MAX, |json| json.len() + 1);
        if self.size + size > MAX_ANSWER {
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
            let size = serde_json::to_vec(&element).map_or(0, |json| json.len() + 1);
            self.size = self.size.saturating_sub(size);
        }
    }

    fn mark(&mut self, listed: Option<usize>, state: Option<State>) {
        if let Some(element) = listed.and_then(|index| self.elements.get_mut(index)) {
            element.cut = true;
            if let Some(state) = state
                && !element.states.contains(&state)
            {
                element.states.push(state);
            }
        }
    }

    fn app(&self, process: u32) -> Option<String> {
        self.apps
            .get(&process)
            .map(|name| printable(name, APP_CHARS).0)
    }

    // A window that is listed as Windows shows it, without its controls.
    fn window(&mut self, window: &Window, state: State) {
        self.walked += 1;
        let (number, reference) = self.refs.allocate();
        let element = Element {
            reference,
            depth: 0,
            role: Role::Window,
            native: "Window".to_string(),
            name: printable(&window.title, NAME_CHARS).0,
            id: String::new(),
            value: None,
            value_cut: false,
            bounds: boxed(Some(window.frame), &self.display).0,
            states: vec![state],
            actions: Vec::new(),
            app: self.app(window.process),
            cut: true,
        };
        let entry = Entry {
            node: None,
            control_type: control::WINDOW,
            name: element.name.clone(),
            auto_set_focus: true,
        };
        self.list(element, entry, number);
    }

    fn read_value(&mut self, node: &S::Node, props: &Props) -> (Option<String>, bool) {
        if !props.password && !self.in_time() {
            return (None, false);
        }
        read_once(self.source, node, props)
    }

    // Visits one element and lists it when it is worth listing; the frame to walk its children with, if any.
    #[expect(clippy::too_many_arguments)]
    fn visit(
        &mut self,
        node: S::Node,
        props: Props,
        depth: u32,
        parent_process: Option<u32>,
        in_menu: bool,
        in_popup: bool,
        extra: Option<State>,
    ) -> Option<Frame<S::Node>> {
        self.walked += 1;
        let is_root = parent_process.is_none();
        let (bounds, off_display) = boxed(props.rect, &self.display);
        let offscreen = props.offscreen || off_display;
        // A XAML popup says it is offscreen and has no rectangle while its menu shows, so only an element with a box
        // there is judged by it.
        let left_out = off_display || (props.offscreen && bounds.is_some());
        if !is_root && left_out && !self.params.offscreen {
            return None;
        }
        let in_menu = in_menu || closes_on_focus(props.control_type);
        let unresponsive = props.interaction == Some(NOT_RESPONDING);
        let mut listed = None;
        let mut process = parent_process.unwrap_or(props.process);
        if is_root || listable(&props) {
            let focused = props.has_keyboard_focus && self.source.is_focused(&node);
            let (value, value_cut) = self.read_value(&node, &props);
            let mut states = states(&props, focused, offscreen);
            if unresponsive {
                states.push(State::Unresponsive);
            } else if props.interaction == Some(BLOCKED_BY_MODAL_WINDOW) {
                states.push(State::Blocked);
            }
            states.extend(extra);
            let (number, reference) = self.refs.allocate();
            let name = printable(&props.name, NAME_CHARS).0;
            let element = Element {
                reference,
                depth,
                role: role(props.control_type, props.dialog),
                native: native(props.control_type, &props.localized_type),
                name: name.clone(),
                id: printable(&props.id, ID_CHARS).0,
                value,
                value_cut,
                bounds,
                states,
                actions: actions(&props),
                app: (is_root || parent_process != Some(props.process))
                    .then(|| self.app(props.process))
                    .flatten(),
                cut: unresponsive,
            };
            let entry = Entry {
                node: Some(node.clone()),
                control_type: props.control_type,
                name,
                auto_set_focus: auto_set_focus(in_menu, in_popup),
            };
            listed = Some(self.list(element, entry, number)?);
            process = props.process;
        }
        if unresponsive || self.stopped {
            return None;
        }
        let children = if listed.is_some() { depth + 1 } else { depth };
        if children > self.params.max_depth {
            if self.in_time() && matches!(self.source.first_child(&node), Ok(Some(_))) {
                self.mark(listed, None);
                self.truncated.get_or_insert(Truncation::Depth);
            }
            return None;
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
                    stack.pop();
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
                    let (depth, process, in_menu) = (top.depth, top.process, top.in_menu);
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
                    stack.pop();
                    self.failed(listed, first, fault);
                }
            }
        }
    }

    // An element whose children could not be walked keeps what was cached, without the rest of them.
    fn failed(&mut self, listed: Option<usize>, first: bool, fault: Fault) {
        match fault {
            Fault::Gone
                if first && listed.is_some_and(|index| index + 1 == self.elements.len()) =>
            {
                self.unlist();
            }
            // UI Automation's timeout ended with the request's time, which says nothing of the program.
            Fault::TimedOut if self.source.now() >= self.deadline => self.stop(Truncation::Time),
            Fault::TimedOut => self.mark(listed, Some(State::Unresponsive)),
            Fault::Denied => self.mark(listed, Some(State::Denied)),
            _ => self.mark(listed, None),
        }
    }

    fn root(&mut self, root: Root<S::Node>, own: u32, in_popup: bool) {
        if self.walked >= self.params.max_elements {
            self.stop(Truncation::Elements);
            return;
        }
        if !self.in_time() {
            return;
        }
        let window = root.window;
        let integrity = self.source.integrity(window.process);
        let source = &mut *self.source;
        match root_check(integrity, own, || source.responds(window.handle)) {
            Check::Denied => return self.window(&window, State::Denied),
            Check::Unresponsive => return self.window(&window, State::Unresponsive),
            Check::Walk => {}
        }
        let found = match root.node {
            Some(found) => Ok(found),
            None if self.in_time() => self.source.root(window.handle),
            None => return,
        };
        let (node, props) = match found {
            Ok(found) => found,
            Err(Fault::Gone) => return,
            Err(Fault::Denied) => return self.window(&window, State::Denied),
            Err(Fault::TimedOut) if self.source.now() >= self.deadline => {
                return self.stop(Truncation::Time);
            }
            Err(_) => return self.window(&window, State::Unresponsive),
        };
        if let Some(frame) = self.visit(node, props, 0, None, false, in_popup, None) {
            self.subtree(frame, window.handle, in_popup);
        }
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
    refs.begin(epoch, arrived, params.max_elements + 1);
    let display = source.display().map_err(|fault| {
        failed(format!(
            "cannot read the display: {}",
            fault_message(&fault)
        ))
    })?;
    let apps = source.apps();
    let own = source.own_integrity();
    let mut walker = Walker {
        source,
        refs,
        params,
        deadline,
        display,
        apps,
        elements: Vec::new(),
        listing: Vec::new(),
        walked: 0,
        size: 0,
        truncated: None,
        stopped: false,
        roots: HashSet::new(),
    };
    let scope = match params.scope {
        Scope::Element => {
            let reference = params.reference.as_deref().unwrap_or_default();
            // Only for is_focused, which marks the focused element in the subtree.
            let _ = walker.source.focus();
            let (node, props, auto) = find(walker.source, walker.refs, reference)?;
            if let Some(frame) = walker.visit(node, props, 0, None, !auto, !auto, None) {
                walker.subtree(frame, 0, !auto);
            }
            Scope::Element
        }
        Scope::Focused | Scope::Screen => {
            let all = walker.source.windows();
            let foreground = walker.source.foreground();
            let uia = if asks_uia_for_roots(&all, foreground) {
                walker.source.uia_roots().unwrap_or_default()
            } else {
                Vec::new()
            };
            let chain: Vec<Window> = all
                .into_iter()
                .filter(|window| kept(window, &display))
                .collect();
            let mut roots = merge(chain, uia, &display);
            let focus = walker.source.focus().ok().flatten();
            let mut focused = None;
            if let Some(focus) = focus {
                focused = roots
                    .iter()
                    .position(|root| focus.handle != 0 && root.window.handle == focus.handle);
                if focused.is_none()
                    && let Some((node, props)) = focus.top
                {
                    focused = roots.iter().position(|root| {
                        root.window.handle == 0
                            && root
                                .node
                                .as_ref()
                                .is_some_and(|(other, _)| walker.source.same(other, &node))
                    });
                    if focused.is_none() && boxed(props.rect, &display).0.is_some() {
                        roots.insert(0, Root::of_element(node, props));
                        focused = Some(0);
                    }
                }
            }
            let hosted = focused
                .map(|index| walker.source.hosted(roots[index].window.handle))
                .unwrap_or_default();
            let windows: Vec<Window> = roots.iter().map(|root| root.window.clone()).collect();
            let (taken, scope) = in_scope(&windows, focused, &hosted, params.scope);
            let popups: Vec<bool> = (0..roots.len())
                .map(|index| {
                    focused.is_some_and(|focused| {
                        index < focused
                            && (windows[index].process == windows[focused].process
                                || hosted.contains(&windows[index].process))
                    })
                })
                .collect();
            walker.roots = taken
                .iter()
                .map(|&index| windows[index].handle)
                .filter(|&handle| handle != 0)
                .collect();
            let mut roots: Vec<Option<Root<S::Node>>> = roots.into_iter().map(Some).collect();
            for index in taken {
                if walker.stopped {
                    break;
                }
                if let Some(root) = roots[index].take() {
                    walker.root(root, own, popups[index]);
                }
            }
            scope
        }
    };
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
        display: DisplaySize {
            width: display.width,
            height: display.height,
        },
        scope,
        listed: elements.len() as u32,
        elements,
        walked,
        truncated,
        elapsed_ms: elapsed.as_millis() as u64,
    })
}

// The element a ref names, read again: gone, or of another type or name than it was listed with, is stale.
fn find<S: Source>(
    source: &mut S,
    refs: &Refs<S::Node>,
    reference: &str,
) -> Result<(S::Node, Props, bool), RpcError> {
    let (_, entry) = refs
        .find(reference)
        .map_err(|reason| RpcError::stale(reference, reason))?;
    let Some(node) = entry.node.clone() else {
        return Err(failed(format!(
            "element {reference} is a window that was listed without its controls; read the elements again"
        )));
    };
    let (fresh, props) = match source.refresh(&node) {
        Ok(found) => found,
        Err(Fault::Gone) => return Err(RpcError::stale(reference, "it is gone")),
        Err(fault) => {
            return Err(failed(format!(
                "element {reference} cannot be read: {}",
                fault_message(&fault)
            )));
        }
    };
    if props.control_type != entry.control_type
        || printable(&props.name, NAME_CHARS).0 != entry.name
    {
        return Err(RpcError::stale(
            reference,
            "it has another name or type than it was listed with",
        ));
    }
    Ok((fresh, props, entry.auto_set_focus))
}

fn observe<S: Source>(source: &mut S, node: &S::Node, props: &Props, call: &Call) -> Observed {
    match call {
        Call::Invoke => Observed::Nothing,
        Call::Toggle => Observed::Toggle(props.toggle),
        Call::Expand | Call::Collapse => Observed::Expand(props.expand),
        Call::Select => Observed::Selected(props.selected),
        Call::SetValue(_) => Observed::Value(if props.patterns.text {
            source.text(node, VALUE_CHARS + 1).ok()
        } else {
            source.value(node).ok()
        }),
        Call::SetRange(_) => Observed::Value(props.range.map(|range| number(range.value))),
        Call::Focus => source
            .has_focus(node)
            .map_or(Observed::Nothing, Observed::Focus),
        Call::ScrollIntoView => Observed::Place(props.rect),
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
    let reference = params.reference.as_str();
    let (node, props, auto) = find(source, refs, reference)?;
    let available = actions(&props);
    if !props.enabled {
        return Err(failed(format!(
            "{} is disabled; it takes {}",
            describe(&props),
            listed_actions(&available)
        )));
    }
    let call = choose(params.action, &props, params.value.as_deref()).map_err(|refusal| {
        let element = describe(&props);
        match refusal {
            Refusal::Unsuitable => failed(format!(
                "{element} does not take that action; it takes {}",
                listed_actions(&available)
            )),
            Refusal::ReadOnly => failed(format!("{element} is read-only")),
            Refusal::NotANumber => RpcError::invalid_params(format!("{element} takes a number")),
            Refusal::OutOfRange(minimum, maximum) => RpcError::invalid_params(format!(
                "{element} takes a number from {} to {}",
                number(minimum),
                number(maximum)
            )),
        }
    })?;
    let pattern = call.pattern();
    let before = observe(source, &node, &props, &call);
    match source.perform(&node, &call, auto) {
        Ok(()) => {}
        Err(Fault::TimedOut) => {
            return Ok(ActResult {
                pattern,
                answered: false,
                effect: Effect::Unknown,
                element: None,
            });
        }
        Err(Fault::Gone) => {
            return Ok(ActResult {
                pattern,
                answered: true,
                effect: Effect::Gone,
                element: None,
            });
        }
        Err(Fault::NotEnabled) => {
            return Err(failed(format!("{} is disabled", describe(&props))));
        }
        Err(fault) => {
            return Err(failed(format!(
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
                pattern,
                answered: true,
                effect: if fault == Fault::Gone {
                    Effect::Gone
                } else {
                    Effect::Unknown
                },
                element: None,
            });
        }
    };
    let observed = observe(source, &after, &props_after, &call);
    let effect = effect(&before, &observed);
    let name = printable(&props_after.name, NAME_CHARS).0;
    // The ref stays while the element is what it was listed as.
    let reference = match refs.find(reference) {
        Ok((_, entry)) if entry.control_type == props_after.control_type && entry.name == name => {
            reference.to_string()
        }
        _ => {
            let (number, reference) = refs.allocate();
            let entry = Entry {
                node: Some(after.clone()),
                control_type: props_after.control_type,
                name: name.clone(),
                auto_set_focus: auto,
            };
            refs.keep(vec![(number, entry)]);
            reference
        }
    };
    let display = source.display().ok();
    let focused = props_after.has_keyboard_focus && source.has_focus(&after).unwrap_or(false);
    let (bounds, off_display) =
        display.map_or((None, false), |display| boxed(props_after.rect, &display));
    let (value, value_cut) = read_once(source, &after, &props_after);
    let app = source
        .apps()
        .get(&props_after.process)
        .map(|app| printable(app, APP_CHARS).0);
    let element = Element {
        reference,
        depth: 0,
        role: role(props_after.control_type, props_after.dialog),
        native: native(props_after.control_type, &props_after.localized_type),
        name,
        id: printable(&props_after.id, ID_CHARS).0,
        value,
        value_cut,
        bounds,
        states: states(&props_after, focused, props_after.offscreen || off_display),
        actions: actions(&props_after),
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

fn read_once<S: Source>(source: &mut S, node: &S::Node, props: &Props) -> (Option<String>, bool) {
    if props.password {
        return (None, false);
    }
    let read = if props.patterns.text {
        source.text(node, VALUE_CHARS + 1)
    } else if props.patterns.value {
        source.value(node)
    } else if let Some(range) = props.range.filter(|_| props.patterns.range_value) {
        Ok(number(range.value))
    } else {
        return (None, false);
    };
    read.map_or((None, false), |value| {
        let (value, was_cut) = cut(value, VALUE_CHARS);
        (Some(value), was_cut)
    })
}

pub enum Job {
    Tree(TreeParams),
    Act(ActParams),
}

// The UIA thread's side of the helper: the refs it gave and its source. The refs come first, so their elements are
// released before the source, which leaves COM's apartment when it drops.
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
        }
    }
}

#[cfg(test)]
pub mod tests;
