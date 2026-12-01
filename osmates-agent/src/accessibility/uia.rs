// What UI Automation decides, apart from its calls (ADR-0058): roles by control type, actions by pattern, focus in menus,
// and the roots, from the GetWindow chain merged with UIA's root children, checked for integrity and with WM_NULL.
// windows.rs and the tests' fake desktop give it what Windows reads.

use std::collections::HashSet;

use osmates_agent::tree::walk::{
    Bounds, Check, Content, Expansion, Fault, Found, Marks, Pattern, Props, Rect, Refusal, Role,
    Root, State, Toggled, boxed, in_range, printable,
};

use super::{Action, Scope};

// UI Automation's control type identifiers.
pub mod control {
    pub const COMBO_BOX: i32 = 50003;
    pub const MENU: i32 = 50009;
    pub const MENU_BAR: i32 = 50010;
    pub const MENU_ITEM: i32 = 50011;
    pub const CUSTOM: i32 = 50025;
    #[cfg(test)]
    pub const WINDOW: i32 = 50032;
    #[cfg(test)]
    pub const BUTTON: i32 = 50000;
    #[cfg(test)]
    pub const EDIT: i32 = 50004;
    #[cfg(test)]
    pub const LIST_ITEM: i32 = 50007;
    #[cfg(test)]
    pub const LIST: i32 = 50008;
    #[cfg(test)]
    pub const DOCUMENT: i32 = 50030;
    #[cfg(test)]
    pub const PANE: i32 = 50033;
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
pub fn native(control_type: i32, localized: &str) -> String {
    match CONTROL_TYPES.iter().find(|(id, _, _)| *id == control_type) {
        Some((control::CUSTOM, _, _)) | None if !localized.is_empty() => {
            printable(localized, osmates_agent::tree::walk::NATIVE_CHARS).0
        }
        Some((_, _, name)) => (*name).to_string(),
        None => "Custom".to_string(),
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct RangeProps {
    pub value: f64,
    pub minimum: f64,
    pub maximum: f64,
    pub read_only: bool,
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

// What one call with the cache request reads of an element. A pattern's state is read only when the pattern is
// available: UIA gives other elements the property's default, such as ToggleState Indeterminate.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Raw {
    pub control_type: i32,
    pub localized_type: String,
    pub name: String,
    pub id: String,
    pub rect: Option<Rect>,
    pub enabled: bool,
    pub offscreen: bool,
    pub focusable: bool,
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

// What choose() reads besides the walk's terms.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Detail {
    pub patterns: Patterns,
    pub expand: Option<i32>,
    pub value_read_only: Option<bool>,
    pub range: Option<RangeProps>,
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
    pub fn pattern(&self) -> Pattern {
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

fn expandable(patterns: &Patterns, expand: Option<i32>) -> bool {
    patterns.expand_collapse && expand != Some(LEAF_NODE)
}

pub fn actions(raw: &Raw) -> Vec<Action> {
    let patterns = &raw.patterns;
    let expands = expandable(patterns, raw.expand);
    let range_writable = patterns.range_value && raw.range.is_some_and(|range| !range.read_only);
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
    if (patterns.value && raw.value_read_only != Some(true)) || range_writable {
        actions.push(Action::SetValue);
    }
    if raw.focusable {
        actions.push(Action::Focus);
    }
    if patterns.scroll_item {
        actions.push(Action::ScrollIntoView);
    }
    actions
}

fn marks(raw: &Raw) -> Marks {
    let patterns = &raw.patterns;
    Marks {
        selected: raw.selected.filter(|_| patterns.selection_item),
        toggled: raw
            .toggle
            .filter(|_| patterns.toggle)
            .map(|state| match state {
                TOGGLE_ON => Toggled::On,
                TOGGLE_INDETERMINATE => Toggled::Mixed,
                _ => Toggled::Off,
            }),
        expansion: raw
            .expand
            .filter(|_| patterns.expand_collapse)
            .and_then(|state| match state {
                COLLAPSED => Some(Expansion::Collapsed),
                EXPANDED => Some(Expansion::Expanded),
                PARTIALLY_EXPANDED => Some(Expansion::Partly),
                _ => None,
            }),
        read_only: if patterns.value {
            raw.value_read_only == Some(true)
        } else {
            patterns.range_value && raw.range.is_some_and(|range| range.read_only)
        },
    }
}

// What a person gets by focusing something inside these would close what is open.
pub fn closes_on_focus(control_type: i32) -> bool {
    matches!(
        control_type,
        control::MENU | control::MENU_BAR | control::MENU_ITEM | control::COMBO_BOX
    )
}

pub fn props(raw: &Raw) -> Props<Detail> {
    let patterns = &raw.patterns;
    let content = if patterns.text {
        Content::Text
    } else if patterns.value {
        Content::Value
    } else if let Some(range) = raw.range.filter(|_| patterns.range_value) {
        Content::Number(range.value)
    } else {
        Content::None
    };
    Props {
        role: role(raw.control_type, raw.dialog),
        native: native(raw.control_type, &raw.localized_type),
        name: raw.name.clone(),
        id: raw.id.clone(),
        rect: raw.rect,
        enabled: raw.enabled,
        offscreen: raw.offscreen,
        hidden: false,
        focusable: raw.focusable,
        has_keyboard_focus: raw.has_keyboard_focus,
        password: raw.password,
        process: raw.process,
        handle: raw.handle,
        marks: marks(raw),
        takes: actions(raw),
        content,
        closes_on_focus: closes_on_focus(raw.control_type),
        condition: match raw.interaction {
            Some(NOT_RESPONDING) => Some(State::Unresponsive),
            Some(BLOCKED_BY_MODAL_WINDOW) => Some(State::Blocked),
            _ => None,
        },
        blocks_parent: false,
        detail: Detail {
            patterns: raw.patterns,
            expand: raw.expand,
            value_read_only: raw.value_read_only,
            range: raw.range,
        },
    }
}

// Invoke runs the element's main action: Invoke, else Toggle, else SelectionItem, else ExpandCollapse.
pub fn choose(
    action: Action,
    props: &Props<Detail>,
    value: Option<&str>,
) -> Result<(Call, Pattern), Refusal> {
    let detail = &props.detail;
    let patterns = &detail.patterns;
    let expandable = expandable(patterns, detail.expand);
    let call = match action {
        Action::Invoke if patterns.invoke => Call::Invoke,
        Action::Invoke if patterns.toggle => Call::Toggle,
        Action::Invoke if patterns.selection_item => Call::Select,
        Action::Invoke if expandable => match detail.expand {
            Some(EXPANDED) => Call::Collapse,
            _ => Call::Expand,
        },
        Action::Toggle if patterns.toggle => Call::Toggle,
        Action::Expand if expandable => Call::Expand,
        Action::Collapse if expandable => Call::Collapse,
        Action::Select if patterns.selection_item => Call::Select,
        Action::SetValue if patterns.value => {
            if detail.value_read_only == Some(true) {
                return Err(Refusal::ReadOnly);
            }
            Call::SetValue(value.unwrap_or_default().to_string())
        }
        Action::SetValue if patterns.range_value => {
            let range = detail.range.unwrap_or_default();
            if range.read_only {
                return Err(Refusal::ReadOnly);
            }
            Call::SetRange(in_range(value, range.minimum, range.maximum)?)
        }
        Action::Focus if props.focusable => Call::Focus,
        Action::ScrollIntoView if patterns.scroll_item => Call::ScrollIntoView,
        _ => return Err(Refusal::Unsuitable),
    };
    let pattern = call.pattern();
    Ok((call, pattern))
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

// Visible, not minimized, not cloaked, and its frame on the display.
pub fn kept(window: &Window, display: &Bounds) -> bool {
    window.visible
        && !window.minimized
        && !window.cloaked
        && boxed(Some(window.frame), Some(display)).0.is_some()
}

// The window the focus is in: the child of UIA's root that holds the focused element, or, when the foreground window
// does not answer and UIA would wait on it, that window alone.
pub struct Focus<N> {
    pub handle: usize,
    pub top: Option<(N, Props<Detail>)>,
}

// What the roots are read from: Windows' windows and processes, and UI Automation's root and focus.
pub trait Desktop {
    type Element: Clone;

    // Top-level windows front to back.
    fn windows(&mut self) -> Vec<Window>;
    // The children of UIA's root front to back, which the chain lacks while Start or Search shows.
    fn uia_roots(&mut self) -> Result<Vec<Found<Self::Element, Detail>>, Fault>;
    fn foreground(&mut self) -> usize;
    fn focus(&mut self) -> Result<Option<Focus<Self::Element>>, Fault>;
    // The processes of a window's child windows, as SystemSettings.exe's in an ApplicationFrameHost frame.
    fn hosted(&mut self, handle: usize) -> Vec<u32>;
    fn own_integrity(&mut self) -> u32;
    // None when the process or its token cannot be read.
    fn integrity(&mut self, process: u32) -> Option<u32>;
    fn responds(&mut self, handle: usize) -> bool;
    // Whether both name the same element, which a root without a window handle is told by.
    fn same(&mut self, one: &Self::Element, other: &Self::Element) -> bool;
}

// A window of the chain, or a root UIA gave, whose window is what UIA says of it.
pub struct Candidate<N> {
    pub window: Window,
    pub node: Option<(N, Props<Detail>)>,
}

impl<N> Candidate<N> {
    fn of_element(node: N, props: Props<Detail>) -> Candidate<N> {
        Candidate {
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
pub fn merge<N>(
    chain: Vec<Window>,
    uia: Vec<(N, Props<Detail>)>,
    display: &Bounds,
) -> Vec<Candidate<N>> {
    let handles: HashSet<usize> = chain.iter().map(|window| window.handle).collect();
    let mut roots: Vec<Candidate<N>> = uia
        .into_iter()
        .filter(|(_, props)| props.handle == 0 || !handles.contains(&props.handle))
        .filter(|(_, props)| boxed(props.rect, Some(display)).0.is_some())
        .map(|(node, props)| Candidate::of_element(node, props))
        .collect();
    roots.extend(
        chain
            .into_iter()
            .map(|window| Candidate { window, node: None }),
    );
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

// Before any UIA call. Only a token that reads above the helper's integrity is denied, and no message goes to it; a
// process that cannot be opened, as dwm.exe's ghost of a hung window, goes on to the probe and UIA's timeouts.
pub fn root_check(integrity: Option<u32>, own: u32, responds: impl FnOnce() -> bool) -> Check {
    match integrity {
        Some(level) if level > own => Check::Denied,
        _ if !responds() => Check::Unresponsive,
        _ => Check::Walk,
    }
}

pub fn check<D: Desktop>(desktop: &mut D, process: u32, handle: usize) -> Check {
    let integrity = desktop.integrity(process);
    let own = desktop.own_integrity();
    root_check(integrity, own, || desktop.responds(handle))
}

pub fn roots<D: Desktop>(
    desktop: &mut D,
    scope: Scope,
    display: &Bounds,
) -> (Vec<Root<D::Element, Detail>>, Scope) {
    let all = desktop.windows();
    let foreground = desktop.foreground();
    let uia = if asks_uia_for_roots(&all, foreground) {
        desktop.uia_roots().unwrap_or_default()
    } else {
        Vec::new()
    };
    let chain: Vec<Window> = all
        .into_iter()
        .filter(|window| kept(window, display))
        .collect();
    let mut roots = merge(chain, uia, display);
    let focus = desktop.focus().ok().flatten();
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
                        .is_some_and(|(other, _)| desktop.same(other, &node))
            });
            if focused.is_none() && boxed(props.rect, Some(display)).0.is_some() {
                roots.insert(0, Candidate::of_element(node, props));
                focused = Some(0);
            }
        }
    }
    let hosted = focused
        .map(|index| desktop.hosted(roots[index].window.handle))
        .unwrap_or_default();
    let windows: Vec<Window> = roots.iter().map(|root| root.window.clone()).collect();
    let (taken, scope) = in_scope(&windows, focused, &hosted, scope);
    let mut roots: Vec<Option<Candidate<D::Element>>> = roots.into_iter().map(Some).collect();
    let taken = taken
        .into_iter()
        .filter_map(|index| {
            let candidate = roots[index].take()?;
            let popup = focused.is_some_and(|focused| {
                index < focused
                    && (windows[index].process == windows[focused].process
                        || hosted.contains(&windows[index].process))
            });
            Some(Root {
                handle: candidate.window.handle,
                process: candidate.window.process,
                title: candidate.window.title,
                frame: candidate.window.frame,
                native: "Window",
                node: candidate.node,
                popup,
                check: None,
            })
        })
        .collect();
    (taken, scope)
}

#[cfg(test)]
mod tests;
