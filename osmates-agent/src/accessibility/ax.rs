// What AX decides, apart from its calls (ADR-0081): an element's role, name, value, states and actions from one read
// of its attributes; the calls an action makes and the pattern it reports; the lock screen; and boxes in the display's
// pixels. source.rs walks over a System: the frameworks in macos.rs, a fake in the tests.

use std::time::Duration;

use osmates_agent::tree::walk::{
    Content, Expansion, Marks, Pattern, Rect, Refusal, Role, Toggled, in_range,
};

use super::Action;

pub mod source;

pub mod attribute {
    pub const ROLE: &str = "AXRole";
    pub const SUBROLE: &str = "AXSubrole";
    pub const TITLE: &str = "AXTitle";
    pub const DESCRIPTION: &str = "AXDescription";
    pub const IDENTIFIER: &str = "AXIdentifier";
    pub const VALUE: &str = "AXValue";
    pub const ENABLED: &str = "AXEnabled";
    pub const FOCUSED: &str = "AXFocused";
    pub const POSITION: &str = "AXPosition";
    pub const SIZE: &str = "AXSize";
    pub const SELECTED: &str = "AXSelected";
    pub const EXPANDED: &str = "AXExpanded";
    pub const DISCLOSING: &str = "AXDisclosing";
    pub const MIN_VALUE: &str = "AXMinValue";
    pub const MAX_VALUE: &str = "AXMaxValue";
    pub const PLACEHOLDER: &str = "AXPlaceholderValue";
    pub const TITLE_ELEMENT: &str = "AXTitleUIElement";
    pub const MODAL: &str = "AXModal";
    pub const CHILDREN: &str = "AXChildren";
    pub const ROWS: &str = "AXRows";
    pub const VISIBLE_ROWS: &str = "AXVisibleRows";
    pub const HEADER: &str = "AXHeader";
    pub const SELECTED_ROWS: &str = "AXSelectedRows";
    pub const SELECTED_CHILDREN: &str = "AXSelectedChildren";
    pub const PARENT: &str = "AXParent";
    pub const WINDOW: &str = "AXWindow";
    pub const WINDOWS: &str = "AXWindows";
    pub const MAIN: &str = "AXMain";
    pub const MENU_BAR: &str = "AXMenuBar";
    pub const FRONTMOST: &str = "AXFrontmost";
    pub const FOCUSED_ELEMENT: &str = "AXFocusedUIElement";
    pub const FOCUSED_WINDOW: &str = "AXFocusedWindow";
    pub const FOCUSED_APPLICATION: &str = "AXFocusedApplication";
}

pub mod action {
    pub const PRESS: &str = "AXPress";
    pub const PICK: &str = "AXPick";
    pub const CONFIRM: &str = "AXConfirm";
    pub const CANCEL: &str = "AXCancel";
    pub const RAISE: &str = "AXRaise";
    pub const SHOW_MENU: &str = "AXShowMenu";
    // NSAccessibilityScrollToVisibleAction, macOS 26 and later.
    pub const SCROLL_TO_VISIBLE: &str = "AXScrollToVisible";
}

// AXError.h.
pub mod error {
    pub const INVALID_ELEMENT: i32 = -25202;
    pub const CANNOT_COMPLETE: i32 = -25204;
    pub const ATTRIBUTE_UNSUPPORTED: i32 = -25205;
    pub const ACTION_UNSUPPORTED: i32 = -25206;
    pub const NOT_IMPLEMENTED: i32 = -25208;
    pub const API_DISABLED: i32 = -25211;
    pub const NO_VALUE: i32 = -25212;
}

// What one AXUIElementCopyMultipleAttributeValues reads of each element.
pub const ELEMENT: [&str; 18] = [
    attribute::ROLE,
    attribute::SUBROLE,
    attribute::TITLE,
    attribute::DESCRIPTION,
    attribute::IDENTIFIER,
    attribute::VALUE,
    attribute::ENABLED,
    attribute::FOCUSED,
    attribute::POSITION,
    attribute::SIZE,
    attribute::SELECTED,
    attribute::EXPANDED,
    attribute::DISCLOSING,
    attribute::MIN_VALUE,
    attribute::MAX_VALUE,
    attribute::PLACEHOLDER,
    attribute::TITLE_ELEMENT,
    attribute::MODAL,
];

// What AX gives for an attribute.
#[derive(Debug, Clone, PartialEq)]
pub enum Value<E> {
    // The AXError the element gave instead, as for an attribute it does not have.
    Missing(i32),
    Text(String),
    Number(f64),
    Flag(bool),
    Point(f64, f64),
    Size(f64, f64),
    Element(E),
    Elements(Vec<E>),
    Url(String),
    #[cfg_attr(not(target_os = "macos"), expect(dead_code))]
    Other,
}

impl<E> Value<E> {
    pub fn text(&self) -> Option<&str> {
        match self {
            Value::Text(text) => Some(text),
            _ => None,
        }
    }

    pub fn flag(&self) -> Option<bool> {
        match self {
            Value::Flag(flag) => Some(*flag),
            // Some apps give booleans as numbers.
            Value::Number(number) => Some(*number != 0.0),
            _ => None,
        }
    }

    pub fn number(&self) -> Option<f64> {
        match self {
            Value::Number(number) => Some(*number),
            _ => None,
        }
    }

    pub fn into_element(self) -> Option<E> {
        match self {
            Value::Element(element) => Some(element),
            _ => None,
        }
    }

    pub fn into_elements(self) -> Vec<E> {
        match self {
            Value::Elements(elements) => elements,
            _ => Vec::new(),
        }
    }
}

// What an action writes.
#[derive(Debug, Clone, PartialEq)]
pub enum Setting<E> {
    Flag(bool),
    Text(String),
    Number(f64),
    Elements(Vec<E>),
}

// Top-left screen coordinates in points, as AX and CoreGraphics give them.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
pub struct Frame {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

// A window of CGWindowListCopyWindowInfo, front to back.
#[derive(Debug, Clone, PartialEq)]
pub struct CgWindow {
    pub pid: i32,
    pub layer: i32,
    pub frame: Frame,
    pub owner: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Mode {
    pub width: u32,
    pub height: u32,
    pub native: bool,
}

// The main display: its size in points, its modes and the current mode's pixels.
#[derive(Debug, Clone, PartialEq)]
pub struct Screen {
    pub points: (f64, f64),
    pub modes: Vec<Mode>,
    pub current: (u32, u32),
}

// The value as an element's attributes give it, besides its text.
#[derive(Debug, Clone, PartialEq)]
pub enum Plain {
    Text(String),
    Number(f64),
    Url(String),
}

// One read of an element.
#[derive(Debug, Clone, PartialEq)]
pub struct Raw {
    pub role: String,
    pub subrole: String,
    pub title: String,
    pub description: String,
    pub identifier: String,
    pub value: Option<Plain>,
    pub enabled: bool,
    pub focused: bool,
    pub frame: Option<Frame>,
    pub selected: Option<bool>,
    pub expanded: Option<bool>,
    pub disclosing: Option<bool>,
    pub minimum: Option<f64>,
    pub maximum: Option<f64>,
    pub placeholder: String,
    pub modal: bool,
}

impl Default for Raw {
    fn default() -> Raw {
        Raw {
            role: String::new(),
            subrole: String::new(),
            title: String::new(),
            description: String::new(),
            identifier: String::new(),
            value: None,
            enabled: true,
            focused: false,
            frame: None,
            selected: None,
            expanded: None,
            disclosing: None,
            minimum: None,
            maximum: None,
            placeholder: String::new(),
            modal: false,
        }
    }
}

// The element's own read and its title element, whose value names it when nothing else does.
pub fn raw<E>(values: Vec<Value<E>>) -> (Raw, Option<E>) {
    let mut values = values.into_iter();
    let mut next = || values.next().unwrap_or(Value::Missing(error::NO_VALUE));
    let text = |value: Value<E>| value.text().unwrap_or_default().to_string();
    let role = text(next());
    let subrole = text(next());
    let title = text(next());
    let description = text(next());
    let identifier = text(next());
    let value = match next() {
        Value::Text(text) => Some(Plain::Text(text)),
        Value::Number(number) => Some(Plain::Number(number)),
        Value::Flag(flag) => Some(Plain::Number(if flag { 1.0 } else { 0.0 })),
        Value::Url(path) => Some(Plain::Url(path)),
        _ => None,
    };
    let enabled = next().flag().unwrap_or(true);
    let focused = next().flag().unwrap_or(false);
    let position = next();
    let size = next();
    let frame = match (position, size) {
        (Value::Point(x, y), Value::Size(width, height)) => Some(Frame {
            x,
            y,
            width,
            height,
        }),
        _ => None,
    };
    let selected = next().flag();
    let expanded = next().flag();
    let disclosing = next().flag();
    let minimum = next().number();
    let maximum = next().number();
    let placeholder = text(next());
    let title_element = next().into_element();
    let modal = next().flag().unwrap_or(false);
    (
        Raw {
            role,
            subrole,
            title,
            description,
            identifier,
            value,
            enabled,
            focused,
            frame,
            selected,
            expanded,
            disclosing,
            minimum,
            maximum,
            placeholder,
            modal,
        },
        title_element,
    )
}

// What an element's children take from it: their role and focus depend on it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Parent {
    #[default]
    Other,
    Outline,
    Table,
    List,
    TabGroup,
    // A menu-bar item, whose menu is open while it is selected.
    OpenMenu,
    ClosedMenu,
}

pub fn parent_of(raw: &Raw) -> Parent {
    match raw.role.as_str() {
        "AXOutline" => Parent::Outline,
        "AXTable" => Parent::Table,
        "AXList" => Parent::List,
        "AXTabGroup" => Parent::TabGroup,
        "AXMenuBarItem" if raw.selected == Some(true) => Parent::OpenMenu,
        "AXMenuBarItem" => Parent::ClosedMenu,
        _ => Parent::Other,
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Settable {
    pub value: bool,
    pub selected: bool,
    pub disclosing: bool,
    pub expanded: bool,
    pub focused: bool,
}

// What choose() reads besides the walk's terms.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Detail {
    pub role: String,
    pub subrole: String,
    pub actions: Vec<String>,
    pub settable: Settable,
    pub number: bool,
    pub expanded: Option<bool>,
    pub disclosing: Option<bool>,
    pub range: Option<(f64, f64)>,
    pub parent: Parent,
}

impl Detail {
    pub fn lists(&self, action: &str) -> bool {
        self.actions.iter().any(|listed| listed == action)
    }
}

// OSMates' own table, by what each role is in AppKit's controls.
pub fn role(raw: &Raw, parent: Parent) -> Role {
    match (raw.role.as_str(), raw.subrole.as_str()) {
        ("AXWindow", "AXDialog" | "AXSystemDialog") => Role::Dialog,
        ("AXWindow", _) if raw.modal => Role::Dialog,
        ("AXWindow", _) => Role::Window,
        ("AXSheet", _) => Role::Dialog,
        (
            "AXButton" | "AXMenuButton" | "AXDisclosureTriangle" | "AXColorWell" | "AXDockItem",
            _,
        ) => Role::Button,
        ("AXCheckBox", "AXSwitch") => Role::Switch,
        ("AXCheckBox", _) => Role::Checkbox,
        ("AXRadioButton", _) if parent == Parent::TabGroup => Role::Tab,
        ("AXRadioButton", _) => Role::Radio,
        ("AXTabGroup", _) => Role::Tablist,
        ("AXPopUpButton" | "AXComboBox", _) => Role::Combobox,
        ("AXTextField" | "AXTextArea" | "AXDateField" | "AXTimeField", _) => Role::Textbox,
        ("AXStaticText", _) => Role::Text,
        ("AXHeading", _) => Role::Heading,
        ("AXImage", _) => Role::Img,
        ("AXLink", _) => Role::Link,
        ("AXWebArea", _) => Role::Document,
        ("AXList", _) => Role::List,
        ("AXOutline", _) => Role::Tree,
        ("AXRow", "AXOutlineRow") => Role::Treeitem,
        ("AXRow", _) if parent == Parent::Outline => Role::Treeitem,
        ("AXRow", _) => Role::Row,
        ("AXTable", _) => Role::Table,
        ("AXGrid", _) => Role::Grid,
        ("AXMenuBar", _) => Role::Menubar,
        ("AXMenuBarItem" | "AXMenuItem", _) => Role::Menuitem,
        ("AXMenu", _) => Role::Menu,
        ("AXToolbar", _) => Role::Toolbar,
        ("AXSlider", _) => Role::Slider,
        ("AXIncrementor", _) => Role::Spinbutton,
        (
            "AXProgressIndicator" | "AXBusyIndicator" | "AXLevelIndicator" | "AXRelevanceIndicator",
            _,
        ) => Role::Progressbar,
        ("AXScrollBar", _) => Role::Scrollbar,
        ("AXValueIndicator" | "AXHandle", _) => Role::Thumb,
        ("AXSplitter", _) => Role::Separator,
        ("AXHelpTag", _) => Role::Tooltip,
        ("AXGroup" | "AXRadioGroup" | "AXBrowser" | "AXDrawer" | "AXPopover", _) => Role::Group,
        _ => Role::Generic,
    }
}

// The AX role, and its subrole after a colon: AXTextField:AXSearchField.
pub fn native(raw: &Raw) -> String {
    if raw.subrole.is_empty() {
        raw.role.clone()
    } else {
        format!("{}:{}", raw.role, raw.subrole)
    }
}

fn names_by_value(raw: &Raw) -> bool {
    matches!(raw.role.as_str(), "AXStaticText" | "AXHeading")
}

// Whether the title element's value is needed: nothing else names the element.
pub fn needs_title_element(raw: &Raw) -> bool {
    raw.title.is_empty()
        && raw.description.is_empty()
        && !(names_by_value(raw)
            && matches!(&raw.value, Some(Plain::Text(text)) if !text.is_empty()))
}

// AXTitle, else AXDescription, else the title element's value, else the placeholder. Static text and headings are
// named by their value.
pub fn name(raw: &Raw, title_element: Option<&str>) -> String {
    if names_by_value(raw)
        && let Some(Plain::Text(text)) = &raw.value
        && !text.is_empty()
    {
        return text.clone();
    }
    [
        raw.title.as_str(),
        raw.description.as_str(),
        title_element.unwrap_or_default(),
        raw.placeholder.as_str(),
    ]
    .into_iter()
    .find(|name| !name.is_empty())
    .unwrap_or_default()
    .to_string()
}

pub fn is_password(raw: &Raw) -> bool {
    raw.subrole == "AXSecureTextField"
}

fn takes_text(raw: &Raw) -> bool {
    matches!(
        raw.role.as_str(),
        "AXTextField"
            | "AXTextArea"
            | "AXComboBox"
            | "AXPopUpButton"
            | "AXDateField"
            | "AXTimeField"
    )
}

fn takes_number(raw: &Raw) -> bool {
    matches!(raw.role.as_str(), "AXSlider" | "AXIncrementor")
}

fn shows_number(raw: &Raw) -> bool {
    takes_number(raw)
        || matches!(
            raw.role.as_str(),
            "AXProgressIndicator"
                | "AXLevelIndicator"
                | "AXRelevanceIndicator"
                | "AXValueIndicator"
        )
}

fn toggles(raw: &Raw) -> bool {
    matches!(raw.role.as_str(), "AXCheckBox" | "AXRadioButton")
}

// A field's text, never a secure field's; a slider's number; a URL's path. Static text and headings have theirs as
// their name, and a check box, switch or radio its state.
pub fn content(raw: &Raw) -> Content {
    match &raw.value {
        _ if is_password(raw) || names_by_value(raw) || toggles(raw) => Content::None,
        Some(Plain::Text(text)) if takes_text(raw) => Content::Read(text.clone()),
        Some(Plain::Number(number)) if shows_number(raw) => Content::Number(*number),
        Some(Plain::Url(path)) => Content::Read(path.clone()),
        _ => Content::None,
    }
}

pub fn marks(raw: &Raw, settable: &Settable) -> Marks {
    let toggled = match (&raw.value, toggles(raw)) {
        (Some(Plain::Number(state)), true) => Some(match *state as i64 {
            1 => Toggled::On,
            2 => Toggled::Mixed,
            _ => Toggled::Off,
        }),
        _ => None,
    };
    Marks {
        selected: raw.selected,
        toggled,
        expansion: raw.disclosing.or(raw.expanded).map(|open| {
            if open {
                Expansion::Expanded
            } else {
                Expansion::Collapsed
            }
        }),
        read_only: matches!(
            raw.role.as_str(),
            "AXTextField" | "AXTextArea" | "AXComboBox"
        ) && !settable.value,
    }
}

fn takes_focus(raw: &Raw) -> bool {
    matches!(
        raw.role.as_str(),
        "AXTextField"
            | "AXTextArea"
            | "AXComboBox"
            | "AXDateField"
            | "AXTimeField"
            | "AXSlider"
            | "AXIncrementor"
            | "AXList"
            | "AXTable"
            | "AXOutline"
            | "AXBrowser"
            | "AXWebArea"
            | "AXButton"
            | "AXCheckBox"
            | "AXRadioButton"
            | "AXPopUpButton"
            | "AXMenuButton"
            | "AXLink"
            | "AXColorWell"
    )
}

fn selects(raw: &Raw, parent: Parent) -> bool {
    matches!(raw.role.as_str(), "AXRow" | "AXCell")
        || parent == Parent::List
        || (raw.role == "AXRadioButton" && parent == Parent::TabGroup)
}

// The attributes whose settability is read, at most three, by role.
pub fn settable_checks(raw: &Raw, parent: Parent) -> Vec<&'static str> {
    let mut checks = Vec::new();
    if takes_text(raw) || takes_number(raw) {
        checks.push(attribute::VALUE);
    }
    if raw.selected.is_some() && selects(raw, parent) {
        checks.push(attribute::SELECTED);
    }
    if raw.disclosing.is_some() {
        checks.push(attribute::DISCLOSING);
    } else if raw.expanded.is_some() {
        checks.push(attribute::EXPANDED);
    }
    if takes_focus(raw) {
        checks.push(attribute::FOCUSED);
    }
    checks.truncate(3);
    checks
}

pub fn detail(raw: &Raw, parent: Parent, actions: Vec<String>, settable: Settable) -> Detail {
    Detail {
        role: raw.role.clone(),
        subrole: raw.subrole.clone(),
        actions,
        settable,
        number: matches!(raw.value, Some(Plain::Number(_))),
        expanded: raw.expanded,
        disclosing: raw.disclosing,
        range: raw.minimum.zip(raw.maximum),
        parent,
    }
}

// A row, cell or list child its container may select.
fn in_container(detail: &Detail) -> bool {
    match detail.parent {
        Parent::Table | Parent::Outline => detail.role == "AXRow",
        Parent::List => true,
        _ => false,
    }
}

fn is_tab(detail: &Detail) -> bool {
    detail.role == "AXRadioButton" && detail.parent == Parent::TabGroup
}

fn discloses(detail: &Detail) -> bool {
    detail.settable.disclosing || detail.settable.expanded
}

fn shows_a_menu(detail: &Detail) -> bool {
    (matches!(detail.role.as_str(), "AXPopUpButton" | "AXMenuButton")
        && detail.lists(action::SHOW_MENU))
        || (detail.role == "AXMenuBarItem" && detail.lists(action::PRESS))
}

// The actions an element takes, in ADR-0058's order.
pub fn takes(detail: &Detail) -> Vec<Action> {
    let toggle = matches!(detail.role.as_str(), "AXCheckBox" | "AXRadioButton")
        && !is_tab(detail)
        && detail.lists(action::PRESS);
    let select = detail.settable.selected
        || in_container(detail)
        || (is_tab(detail) && detail.lists(action::PRESS));
    let mut actions = Vec::new();
    if detail.lists(action::PRESS)
        || select
        || discloses(detail)
        || detail.lists(action::PICK)
        || detail.lists(action::CONFIRM)
    {
        actions.push(Action::Invoke);
    }
    if toggle {
        actions.push(Action::Toggle);
    }
    if discloses(detail) {
        actions.extend([Action::Expand, Action::Collapse]);
    } else {
        if shows_a_menu(detail) {
            actions.push(Action::Expand);
        }
        if detail.lists(action::CANCEL) && detail.role == "AXMenu" {
            actions.push(Action::Collapse);
        }
    }
    if select {
        actions.push(Action::Select);
    }
    if detail.settable.value
        && (matches!(
            detail.role.as_str(),
            "AXTextField" | "AXTextArea" | "AXComboBox" | "AXSlider" | "AXIncrementor"
        ))
    {
        actions.push(Action::SetValue);
    }
    if detail.settable.focused || (detail.role == "AXWindow" && detail.lists(action::RAISE)) {
        actions.push(Action::Focus);
    }
    if detail.lists(action::SCROLL_TO_VISIBLE) {
        actions.push(Action::ScrollIntoView);
    }
    actions
}

// Whether the element's container takes it as its selection.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Container {
    pub rows: bool,
    pub children: bool,
}

// What an action does to an element.
#[derive(Debug, Clone, PartialEq)]
pub enum Call {
    Perform(&'static str),
    Set(&'static str, bool),
    // AXValue, with AXFocused set first when `focus` and the element is outside menus and popovers.
    SetText { text: String, focus: bool },
    SetNumber { number: f64, focus: bool },
    // The container's AXSelectedRows or AXSelectedChildren, set to the element alone.
    SelectIn(&'static str),
    // AXRaise, AXMain and the app's AXFrontmost.
    Raise,
}

fn select(detail: &Detail, container: impl FnOnce() -> Container) -> Option<Call> {
    if detail.settable.selected {
        return Some(Call::Set(attribute::SELECTED, true));
    }
    if !in_container(detail) {
        return None;
    }
    let container = container();
    match detail.parent {
        Parent::Table | Parent::Outline if container.rows => {
            Some(Call::SelectIn(attribute::SELECTED_ROWS))
        }
        Parent::List if container.children => Some(Call::SelectIn(attribute::SELECTED_CHILDREN)),
        _ => None,
    }
}

fn disclose(detail: &Detail, open: Option<bool>) -> Option<Call> {
    let (attribute, state) = if detail.settable.disclosing {
        (attribute::DISCLOSING, detail.disclosing)
    } else if detail.settable.expanded {
        (attribute::EXPANDED, detail.expanded)
    } else {
        return None;
    };
    Some(Call::Set(attribute, open.unwrap_or(state != Some(true))))
}

// Decision 11 of ADR-0081, in its order, with ADR-0058's pattern for each call.
pub fn choose(
    action: Action,
    detail: &Detail,
    value: Option<&str>,
    container: impl FnOnce() -> Container,
) -> Result<(Call, Pattern), Refusal> {
    let perform = |name: &'static str| detail.lists(name).then_some(Call::Perform(name));
    let chosen = match action {
        Action::Invoke => perform(action::PRESS)
            .map(|call| (call, Pattern::Invoke))
            .or_else(|| select(detail, container).map(|call| (call, Pattern::SelectionItem)))
            .or_else(|| disclose(detail, None).map(|call| (call, Pattern::ExpandCollapse)))
            .or_else(|| perform(action::PICK).map(|call| (call, Pattern::Invoke)))
            .or_else(|| perform(action::CONFIRM).map(|call| (call, Pattern::Invoke))),
        Action::Toggle
            if matches!(detail.role.as_str(), "AXCheckBox" | "AXRadioButton")
                && !is_tab(detail) =>
        {
            perform(action::PRESS).map(|call| (call, Pattern::Toggle))
        }
        Action::Toggle => None,
        Action::Expand => disclose(detail, Some(true))
            .or_else(|| {
                shows_a_menu(detail).then(|| {
                    Call::Perform(if detail.role == "AXMenuBarItem" {
                        action::PRESS
                    } else {
                        action::SHOW_MENU
                    })
                })
            })
            .map(|call| (call, Pattern::ExpandCollapse)),
        Action::Collapse => disclose(detail, Some(false))
            .or_else(|| perform(action::CANCEL))
            .map(|call| (call, Pattern::ExpandCollapse)),
        Action::Select if is_tab(detail) => {
            perform(action::PRESS).map(|call| (call, Pattern::SelectionItem))
        }
        Action::Select => select(detail, container).map(|call| (call, Pattern::SelectionItem)),
        Action::SetValue => {
            let field = matches!(
                detail.role.as_str(),
                "AXTextField" | "AXTextArea" | "AXComboBox"
            );
            if !detail.settable.value {
                return Err(if field {
                    Refusal::ReadOnly
                } else {
                    Refusal::Unsuitable
                });
            }
            let focus = detail.settable.focused;
            if matches!(detail.role.as_str(), "AXSlider" | "AXIncrementor") || detail.number {
                let (minimum, maximum) = detail.range.unwrap_or((f64::MIN, f64::MAX));
                let number = in_range(value, minimum, maximum)?;
                Some((Call::SetNumber { number, focus }, Pattern::RangeValue))
            } else {
                let text = value.unwrap_or_default().to_string();
                Some((Call::SetText { text, focus }, Pattern::Value))
            }
        }
        Action::Focus if detail.role == "AXWindow" && detail.lists(action::RAISE) => {
            Some((Call::Raise, Pattern::SetFocus))
        }
        Action::Focus => detail
            .settable
            .focused
            .then_some((Call::Set(attribute::FOCUSED, true), Pattern::SetFocus)),
        Action::ScrollIntoView => {
            perform(action::SCROLL_TO_VISIBLE).map(|call| (call, Pattern::ScrollItem))
        }
    };
    chosen.ok_or(Refusal::Unsuitable)
}

// Focusing something inside these would close what is open.
pub fn closes_on_focus(raw: &Raw) -> bool {
    matches!(
        raw.role.as_str(),
        "AXMenu" | "AXMenuBar" | "AXMenuBarItem" | "AXPopover" | "AXComboBox"
    )
}

// What an element's frame clips its children to: a window's, a sheet's or a scroll area's.
pub fn clips(raw: &Raw) -> bool {
    matches!(raw.role.as_str(), "AXWindow" | "AXSheet" | "AXScrollArea")
}

pub fn intersect(one: Rect, other: Rect) -> Option<Rect> {
    let rect = Rect {
        left: one.left.max(other.left),
        top: one.top.max(other.top),
        right: one.right.min(other.right),
        bottom: one.bottom.min(other.bottom),
    };
    (!rect.is_empty()).then_some(rect)
}

// Pixels per point, from the native mode's pixel width over the display's width in points, and the display's size
// in those pixels, which is VZ's framebuffer and the screenshot. Without a mode marked native, the current mode's.
pub fn pixels(screen: &Screen) -> (f64, (u32, u32)) {
    let size = screen
        .modes
        .iter()
        .find(|mode| mode.native)
        .map_or(screen.current, |mode| (mode.width, mode.height));
    let scale = if screen.points.0 > 0.0 {
        f64::from(size.0) / screen.points.0
    } else {
        1.0
    };
    (scale, size)
}

// A frame in pixels, rounded outward.
pub fn to_pixels(frame: Frame, scale: f64) -> Rect {
    Rect {
        left: (frame.x * scale).floor() as i32,
        top: (frame.y * scale).floor() as i32,
        right: ((frame.x + frame.width) * scale).ceil() as i32,
        bottom: ((frame.y + frame.height) * scale).ceil() as i32,
    }
}

// Two frames of one window, as AX and the window list give them.
pub fn same_frame(one: Frame, other: Frame) -> bool {
    (one.x - other.x).abs() <= 1.0
        && (one.y - other.y).abs() <= 1.0
        && (one.width - other.width).abs() <= 1.0
        && (one.height - other.height).abs() <= 1.0
}

// The levels of the windows an app shows, below the Dock's; menus, the menu bar and status items are above it.
pub fn shows_windows(layer: i32) -> bool {
    (0..DOCK_LEVEL).contains(&layer)
}

const DOCK_LEVEL: i32 = 20;
pub const POP_UP_MENU_LEVEL: i32 = 101;

// The lock screen: a window of loginwindow at the shielding level or above that covers the display.
pub fn locked(windows: &[CgWindow], points: (f64, f64), shielding: i32) -> bool {
    windows.iter().any(|window| {
        window.owner == "loginwindow"
            && window.layer >= shielding
            && window.frame.x <= 0.5
            && window.frame.y <= 0.5
            && window.frame.x + window.frame.width >= points.0 - 0.5
            && window.frame.y + window.frame.height >= points.1 - 0.5
    })
}

pub const PROBE: Duration = Duration::from_millis(250);
const SHORTEST: Duration = Duration::from_millis(1);
const LONGEST: Duration = Duration::from_secs(2);

// The process's messaging timeout before a call: the time left, from a millisecond to two seconds.
pub fn timeout(left: Duration) -> f32 {
    left.clamp(SHORTEST, LONGEST).as_secs_f32()
}

// The app bundle that holds the executable, without its extension, else the executable's name.
pub fn app_name(path: &str) -> String {
    let parts: Vec<&str> = path.split('/').filter(|part| !part.is_empty()).collect();
    parts
        .iter()
        .rev()
        .find_map(|part| part.strip_suffix(".app"))
        .or_else(|| parts.last().copied())
        .unwrap_or_default()
        .to_string()
}

#[cfg(test)]
mod tests;
