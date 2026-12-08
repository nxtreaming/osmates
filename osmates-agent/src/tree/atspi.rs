// What AT-SPI decides, apart from its calls (ADR-0146): an element's role, name, value, states and actions from one
// read, the calls an action makes and the pattern it reports, and where its box comes from. replies.rs decodes the
// replies, places.rs reads where the desktop shows each window, and source.rs walks over a Bus: zbus in the
// executable's accessibility/linux.rs, fakes in the tests.

use super::Action;
use super::walk::{Content, Expansion, Marks, Pattern, Rect, Refusal, Role, Toggled, in_range};

#[cfg(any(test, fuzzing))]
pub mod fake;
pub mod places;
pub mod replies;
pub mod source;

#[cfg(test)]
mod tests;

// atspi-constants.h's AtspiRole; 130 is ATSPI_ROLE_SWITCH (at-spi2-core 2.56).
pub mod role {
    pub const ACCELERATOR_LABEL: u32 = 1;
    pub const ALERT: u32 = 2;
    pub const ANIMATION: u32 = 3;
    pub const CALENDAR: u32 = 5;
    pub const CHECK_BOX: u32 = 7;
    pub const CHECK_MENU_ITEM: u32 = 8;
    pub const COLOR_CHOOSER: u32 = 9;
    pub const COLUMN_HEADER: u32 = 10;
    pub const COMBO_BOX: u32 = 11;
    pub const DESKTOP_ICON: u32 = 13;
    pub const DESKTOP_FRAME: u32 = 14;
    pub const DIAL: u32 = 15;
    pub const DIALOG: u32 = 16;
    pub const FILE_CHOOSER: u32 = 19;
    pub const FILLER: u32 = 20;
    pub const FONT_CHOOSER: u32 = 22;
    pub const FRAME: u32 = 23;
    pub const ICON: u32 = 26;
    pub const IMAGE: u32 = 27;
    pub const LABEL: u32 = 29;
    pub const LAYERED_PANE: u32 = 30;
    pub const LIST: u32 = 31;
    pub const LIST_ITEM: u32 = 32;
    pub const MENU: u32 = 33;
    pub const MENU_BAR: u32 = 34;
    pub const MENU_ITEM: u32 = 35;
    pub const PAGE_TAB: u32 = 37;
    pub const PAGE_TAB_LIST: u32 = 38;
    pub const PANEL: u32 = 39;
    pub const PASSWORD_TEXT: u32 = 40;
    pub const POPUP_MENU: u32 = 41;
    pub const PROGRESS_BAR: u32 = 42;
    pub const PUSH_BUTTON: u32 = 43;
    pub const RADIO_BUTTON: u32 = 44;
    pub const RADIO_MENU_ITEM: u32 = 45;
    pub const SCROLL_BAR: u32 = 48;
    pub const SCROLL_PANE: u32 = 49;
    pub const SEPARATOR: u32 = 50;
    pub const SLIDER: u32 = 51;
    pub const SPIN_BUTTON: u32 = 52;
    pub const SPLIT_PANE: u32 = 53;
    pub const STATUS_BAR: u32 = 54;
    pub const TABLE: u32 = 55;
    pub const TABLE_CELL: u32 = 56;
    pub const TABLE_COLUMN_HEADER: u32 = 57;
    pub const TEAROFF_MENU_ITEM: u32 = 59;
    pub const TERMINAL: u32 = 60;
    pub const TEXT: u32 = 61;
    pub const TOGGLE_BUTTON: u32 = 62;
    pub const TOOL_BAR: u32 = 63;
    pub const TOOL_TIP: u32 = 64;
    pub const TREE: u32 = 65;
    pub const TREE_TABLE: u32 = 66;
    pub const VIEWPORT: u32 = 68;
    pub const WINDOW: u32 = 69;
    pub const PARAGRAPH: u32 = 73;
    pub const APPLICATION: u32 = 75;
    pub const EDITBAR: u32 = 77;
    pub const ENTRY: u32 = 79;
    pub const CAPTION: u32 = 81;
    pub const DOCUMENT_FRAME: u32 = 82;
    pub const HEADING: u32 = 83;
    pub const FORM: u32 = 87;
    pub const LINK: u32 = 88;
    pub const TABLE_ROW: u32 = 90;
    pub const TREE_ITEM: u32 = 91;
    pub const DOCUMENT_SPREADSHEET: u32 = 92;
    pub const DOCUMENT_PRESENTATION: u32 = 93;
    pub const DOCUMENT_TEXT: u32 = 94;
    pub const DOCUMENT_WEB: u32 = 95;
    pub const DOCUMENT_EMAIL: u32 = 96;
    pub const LIST_BOX: u32 = 98;
    pub const GROUPING: u32 = 99;
    pub const NOTIFICATION: u32 = 101;
    pub const LEVEL_BAR: u32 = 103;
    pub const TITLE_BAR: u32 = 104;
    pub const BLOCK_QUOTE: u32 = 105;
    pub const LANDMARK: u32 = 110;
    pub const STATIC: u32 = 116;
    pub const DESCRIPTION_TERM: u32 = 122;
    pub const DESCRIPTION_VALUE: u32 = 123;
    pub const PUSH_BUTTON_MENU: u32 = 129;
    pub const SWITCH: u32 = 130;
}

// atspi-constants.h's AtspiStateType: bits of the two words GetState gives.
pub mod state {
    pub const ACTIVE: u32 = 1;
    pub const CHECKED: u32 = 4;
    pub const DEFUNCT: u32 = 6;
    pub const EDITABLE: u32 = 7;
    pub const ENABLED: u32 = 8;
    pub const EXPANDABLE: u32 = 9;
    pub const EXPANDED: u32 = 10;
    pub const FOCUSABLE: u32 = 11;
    pub const FOCUSED: u32 = 12;
    pub const ICONIFIED: u32 = 15;
    pub const MODAL: u32 = 16;
    pub const PRESSED: u32 = 20;
    pub const SELECTABLE: u32 = 22;
    pub const SELECTED: u32 = 23;
    pub const SENSITIVE: u32 = 24;
    pub const SHOWING: u32 = 25;
    pub const MANAGES_DESCENDANTS: u32 = 31;
    pub const INDETERMINATE: u32 = 32;
    pub const CHECKABLE: u32 = 41;
    pub const READ_ONLY: u32 = 43;
}

pub mod interface {
    pub const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
    pub const ACTION: &str = "org.a11y.atspi.Action";
    pub const APPLICATION: &str = "org.a11y.atspi.Application";
    pub const COMPONENT: &str = "org.a11y.atspi.Component";
    pub const EDITABLE_TEXT: &str = "org.a11y.atspi.EditableText";
    pub const SELECTION: &str = "org.a11y.atspi.Selection";
    pub const TABLE: &str = "org.a11y.atspi.Table";
    pub const TEXT: &str = "org.a11y.atspi.Text";
    pub const VALUE: &str = "org.a11y.atspi.Value";
}

// at-spi2-core's role names, by AtspiRole up to ATSPI_ROLE_PUSH_BUTTON_MENU.
const NAMES: [&str; 130] = [
    "invalid",
    "accelerator label",
    "alert",
    "animation",
    "arrow",
    "calendar",
    "canvas",
    "check box",
    "check menu item",
    "color chooser",
    "column header",
    "combo box",
    "date editor",
    "desktop icon",
    "desktop frame",
    "dial",
    "dialog",
    "directory pane",
    "drawing area",
    "file chooser",
    "filler",
    "focus traversable",
    "font chooser",
    "frame",
    "glass pane",
    "html container",
    "icon",
    "image",
    "internal frame",
    "label",
    "layered pane",
    "list",
    "list item",
    "menu",
    "menu bar",
    "menu item",
    "option pane",
    "page tab",
    "page tab list",
    "panel",
    "password text",
    "popup menu",
    "progress bar",
    "push button",
    "radio button",
    "radio menu item",
    "root pane",
    "row header",
    "scroll bar",
    "scroll pane",
    "separator",
    "slider",
    "spin button",
    "split pane",
    "status bar",
    "table",
    "table cell",
    "table column header",
    "table row header",
    "tearoff menu item",
    "terminal",
    "text",
    "toggle button",
    "tool bar",
    "tool tip",
    "tree",
    "tree table",
    "unknown",
    "viewport",
    "window",
    "extended",
    "header",
    "footer",
    "paragraph",
    "ruler",
    "application",
    "autocomplete",
    "editbar",
    "embedded",
    "entry",
    "chart",
    "caption",
    "document frame",
    "heading",
    "page",
    "section",
    "redundant object",
    "form",
    "link",
    "input method window",
    "table row",
    "tree item",
    "document spreadsheet",
    "document presentation",
    "document text",
    "document web",
    "document email",
    "comment",
    "list box",
    "grouping",
    "image map",
    "notification",
    "info bar",
    "level bar",
    "title bar",
    "block quote",
    "audio",
    "video",
    "definition",
    "article",
    "landmark",
    "log",
    "marquee",
    "math",
    "rating",
    "timer",
    "static",
    "math fraction",
    "math root",
    "subscript",
    "superscript",
    "description list",
    "description term",
    "description value",
    "footnote",
    "content deletion",
    "content insertion",
    "mark",
    "suggestion",
    "push button menu",
];

// AT-SPI's name of a role, which an element gives as its native type.
pub fn native(role: u32) -> String {
    match NAMES.get(role as usize) {
        Some(name) => name.to_string(),
        None if role == role::SWITCH => "switch".to_string(),
        None => format!("role {role}"),
    }
}

// GetState's two words; bits nobody has defined yet are kept and never asked for.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct States(pub [u32; 2]);

impl States {
    pub fn has(&self, state: u32) -> bool {
        state < 64 && self.0[(state / 32) as usize] & (1 << (state % 32)) != 0
    }

    pub fn with(mut self, state: u32) -> States {
        if state < 64 {
            self.0[(state / 32) as usize] |= 1 << (state % 32);
        }
        self
    }

    // Shown, and not a window turned into an icon.
    pub fn shows(&self) -> bool {
        self.has(state::SHOWING) && !self.has(state::ICONIFIED)
    }
}

// The interfaces GetInterfaces names that the rules read; other names are left out.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Interfaces {
    pub action: bool,
    pub component: bool,
    pub editable_text: bool,
    pub selection: bool,
    pub table: bool,
    pub text: bool,
    pub value: bool,
}

impl Interfaces {
    pub fn named(names: &[String]) -> Interfaces {
        let has = |name: &str| names.iter().any(|named| named == name);
        Interfaces {
            action: has(interface::ACTION),
            component: has(interface::COMPONENT),
            editable_text: has(interface::EDITABLE_TEXT),
            selection: has(interface::SELECTION),
            table: has(interface::TABLE),
            text: has(interface::TEXT),
            value: has(interface::VALUE),
        }
    }
}

// The toolkits whose answers the rules know apart: GTK 4 gives no screen positions and refuses GrabFocus and ScrollTo,
// Qt focuses only with its SetFocus action, and only Gecko's ScrollTo is known to work.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Toolkit {
    Gtk,
    Gtk4,
    Qt,
    Gecko,
    #[default]
    Other,
}

impl Toolkit {
    // The Application interface's ToolkitName and Version: GTK 3's 'gtk' 3.24, GTK 4's 'GTK' 4, Qt's 'Qt', 'Gecko'.
    pub fn named(name: &str, version: &str) -> Toolkit {
        let name = name.trim();
        if name.eq_ignore_ascii_case("gtk") {
            if version.trim().split('.').next() == Some("4") {
                Toolkit::Gtk4
            } else {
                Toolkit::Gtk
            }
        } else if name.eq_ignore_ascii_case("qt") {
            Toolkit::Qt
        } else if name.eq_ignore_ascii_case("gecko") {
            Toolkit::Gecko
        } else {
            Toolkit::Other
        }
    }
}

// What a parent tells its children: their role, focus and actions depend on it.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Place {
    pub parent: u32,
    pub parent_focused: bool,
    pub parent_selection: bool,
    pub parent_table: bool,
    // Inside a scroll pane, a viewport or a document, which ScrollTo can move.
    pub scrolls: bool,
    // Inside the active window or its app's popups, where the focused element is.
    pub focus_root: bool,
}

impl Place {
    // The place an element gives its children.
    pub fn inner(&self, raw: &Raw) -> Place {
        Place {
            parent: raw.role,
            parent_focused: raw.states.has(state::FOCUSED),
            parent_selection: raw.interfaces.selection,
            parent_table: raw.interfaces.table,
            scrolls: self.scrolls
                || matches!(raw.role, role::SCROLL_PANE | role::VIEWPORT)
                || is_document(raw.role),
            focus_root: self.focus_root,
        }
    }
}

// One read of an element in AT-SPI's terms.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Raw {
    pub role: u32,
    pub name: String,
    pub description: String,
    pub id: String,
    pub child_count: i32,
    pub states: States,
    pub interfaces: Interfaces,
    // The box on the display, already checked: none for a size below zero, or on Wayland where the desktop does not say
    // where the element's window is.
    pub extents: Option<Rect>,
    // Each action's GetName, the toolkit's own and not translated, of the first ACTIONS.
    pub actions: Vec<String>,
    pub value: Option<f64>,
    pub range: Option<(f64, f64)>,
    pub text: Option<String>,
}

// The actions a read takes names of.
pub const ACTIONS: usize = 16;

// What the rules keep of a read to choose a call.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Detail {
    pub role: u32,
    pub states: States,
    pub interfaces: Interfaces,
    pub actions: Vec<String>,
    pub range: Option<(f64, f64)>,
    pub place: Place,
    pub toolkit: Toolkit,
}

impl Detail {
    pub fn new(raw: &Raw, place: Place, toolkit: Toolkit) -> Detail {
        Detail {
            role: raw.role,
            states: raw.states,
            interfaces: raw.interfaces,
            actions: raw.actions.clone(),
            range: raw.range,
            place,
            toolkit,
        }
    }

    // The index of the first action named one of `names`, in that order of names.
    fn first(&self, names: &[&str]) -> Option<i32> {
        names.iter().find_map(|name| {
            self.actions
                .iter()
                .position(|action| action.eq_ignore_ascii_case(name))
                .map(|index| index as i32)
        })
    }

    fn lists(&self, names: &[&str]) -> bool {
        self.first(names).is_some()
    }
}

// Action names, compared ignoring ASCII case.
pub const PRESS: [&str; 5] = ["click", "press", "activate", "jump", "open"];
pub const TOGGLE: [&str; 3] = ["toggle", "check", "uncheck"];
pub const EXPAND_OR_CONTRACT: &str = "expand or contract";
pub const EXPAND: [&str; 3] = [EXPAND_OR_CONTRACT, "expand", "collapse"];
pub const SHOW_MENU: &str = "showmenu";
pub const SELECT: [&str; 2] = ["select", "switch"];
// Qt's QAccessibleActionInterface::setFocusAction.
pub const SET_FOCUS: &str = "setfocus";

pub fn is_document(role: u32) -> bool {
    matches!(
        role,
        role::DOCUMENT_FRAME
            | role::DOCUMENT_WEB
            | role::DOCUMENT_TEXT
            | role::DOCUMENT_EMAIL
            | role::DOCUMENT_SPREADSHEET
            | role::DOCUMENT_PRESENTATION
    )
}

// A field, terminal or document, whose text is its value.
pub fn reads_text(role: u32) -> bool {
    matches!(
        role,
        role::ENTRY | role::TEXT | role::TERMINAL | role::EDITBAR
    ) || is_document(role)
}

// A container whose items count as focused only while it is focused too.
pub fn holds_items(role: u32) -> bool {
    matches!(
        role,
        role::LIST
            | role::LIST_BOX
            | role::LAYERED_PANE
            | role::TABLE
            | role::TREE
            | role::TREE_TABLE
    )
}

// GTK 3's row cell: a table cell holding a cell per renderer, listed as one element.
pub fn holds_cells(raw: &Raw) -> bool {
    raw.role == role::TABLE_CELL && raw.child_count > 0
}

// Decision 6 of ADR-0146.
pub fn role(raw: &Raw, place: &Place) -> Role {
    let editable = raw.states.has(state::EDITABLE);
    match raw.role {
        role::PUSH_BUTTON | role::PUSH_BUTTON_MENU | role::TOGGLE_BUTTON => Role::Button,
        role::CHECK_BOX => Role::Checkbox,
        role::SWITCH => Role::Switch,
        role::RADIO_BUTTON => Role::Radio,
        role::MENU_ITEM
        | role::CHECK_MENU_ITEM
        | role::RADIO_MENU_ITEM
        | role::TEAROFF_MENU_ITEM => Role::Menuitem,
        role::MENU | role::POPUP_MENU => Role::Menu,
        role::MENU_BAR => Role::Menubar,
        role::COMBO_BOX => Role::Combobox,
        role::ENTRY | role::PASSWORD_TEXT => Role::Textbox,
        role::TEXT | role::TERMINAL | role::EDITBAR if editable => Role::Textbox,
        role::TEXT | role::TERMINAL | role::EDITBAR => Role::Text,
        role::LABEL
        | role::STATIC
        | role::CAPTION
        | role::ACCELERATOR_LABEL
        | role::PARAGRAPH
        | role::DESCRIPTION_TERM
        | role::DESCRIPTION_VALUE
        | role::BLOCK_QUOTE => Role::Text,
        role::HEADING => Role::Heading,
        role::IMAGE | role::ANIMATION => Role::Img,
        role::ICON if place.parent == role::LAYERED_PANE => Role::Listitem,
        role::ICON => Role::Img,
        role::DESKTOP_ICON | role::LIST_ITEM => Role::Listitem,
        role::LINK => Role::Link,
        role::LIST | role::LIST_BOX | role::LAYERED_PANE => Role::List,
        role::TREE | role::TREE_TABLE => Role::Tree,
        role::TREE_ITEM => Role::Treeitem,
        role::TABLE_CELL if place.parent == role::TREE_TABLE => Role::Treeitem,
        role::TABLE => Role::Table,
        role::TABLE_ROW => Role::Row,
        role::COLUMN_HEADER | role::TABLE_COLUMN_HEADER => Role::Columnheader,
        role::PAGE_TAB => Role::Tab,
        role::PAGE_TAB_LIST => Role::Tablist,
        role::TOOL_BAR => Role::Toolbar,
        role::TOOL_TIP => Role::Tooltip,
        role::STATUS_BAR | role::NOTIFICATION => Role::Status,
        role::SLIDER | role::DIAL => Role::Slider,
        role::SPIN_BUTTON => Role::Spinbutton,
        role::SCROLL_BAR => Role::Scrollbar,
        role::PROGRESS_BAR | role::LEVEL_BAR => Role::Progressbar,
        role::SEPARATOR => Role::Separator,
        role::FRAME | role::WINDOW | role::DESKTOP_FRAME if raw.states.has(state::MODAL) => {
            Role::Dialog
        }
        role::FRAME | role::WINDOW | role::DESKTOP_FRAME => Role::Window,
        role::DIALOG
        | role::ALERT
        | role::FILE_CHOOSER
        | role::COLOR_CHOOSER
        | role::FONT_CHOOSER => Role::Dialog,
        role if is_document(role) => Role::Document,
        role::TITLE_BAR => Role::Titlebar,
        role::CALENDAR => Role::Grid,
        role::GROUPING | role::FORM | role::LANDMARK => Role::Group,
        _ => Role::Generic,
    }
}

// The Name, else the Description.
pub fn name(raw: &Raw) -> String {
    if raw.name.trim().is_empty() {
        raw.description.clone()
    } else {
        raw.name.clone()
    }
}

pub fn is_password(raw: &Raw) -> bool {
    raw.role == role::PASSWORD_TEXT
}

pub fn enabled(states: &States) -> bool {
    states.has(state::ENABLED) || states.has(state::SENSITIVE)
}

// A role that toggles, a CHECKABLE element, or one with a toggle action, as GTK 3's toggle cells are; such an element
// reads checked or not.
pub fn toggles(detail: &Detail) -> bool {
    matches!(
        detail.role,
        role::CHECK_BOX
            | role::SWITCH
            | role::RADIO_BUTTON
            | role::TOGGLE_BUTTON
            | role::CHECK_MENU_ITEM
            | role::RADIO_MENU_ITEM
    ) || detail.states.has(state::CHECKABLE)
        || detail.lists(&TOGGLE)
}

pub fn marks(detail: &Detail) -> Marks {
    let states = &detail.states;
    let toggled = toggles(detail).then(|| {
        if states.has(state::INDETERMINATE) {
            Toggled::Mixed
        } else if states.has(state::CHECKED)
            || (detail.role == role::TOGGLE_BUTTON && states.has(state::PRESSED))
        {
            Toggled::On
        } else {
            Toggled::Off
        }
    });
    let expansion = states.has(state::EXPANDABLE).then(|| {
        if states.has(state::EXPANDED) {
            Expansion::Expanded
        } else {
            Expansion::Collapsed
        }
    });
    Marks {
        selected: states
            .has(state::SELECTABLE)
            .then(|| states.has(state::SELECTED)),
        toggled,
        expansion,
        read_only: states.has(state::READ_ONLY)
            || (matches!(detail.role, role::ENTRY | role::PASSWORD_TEXT)
                && !states.has(state::EDITABLE)),
    }
}

// A field's, terminal's or document's text, else a Value element's number; a password has none.
pub fn content(raw: &Raw) -> Content {
    if is_password(raw) {
        return Content::None;
    }
    if reads_text(raw.role)
        && let Some(text) = &raw.text
    {
        return Content::Read(text.clone());
    }
    match raw.value {
        Some(value) if raw.interfaces.value => Content::Number(value),
        _ => Content::None,
    }
}

// Focusing inside these would close what is open.
pub fn closes_on_focus(role: u32) -> bool {
    matches!(
        role,
        role::MENU | role::POPUP_MENU | role::MENU_BAR | role::COMBO_BOX
    )
}

// FOCUSED counts inside the active window or its app's popups, and for an item of a list, layered pane, table or tree
// only while that container is focused too: exo's cursor item says FOCUSED whatever has the keyboard focus.
pub fn counts_focused(states: &States, place: &Place) -> bool {
    states.has(state::FOCUSED) && (!holds_items(place.parent) || place.parent_focused)
}

// GTK 4 answers (0, 0) for a screen position, and adds up its containers' corners for one within its window, leaving
// out the border and padding inside each (gtk_at_spi_translate_coordinates_from_accessible): its elements have no box.
pub fn has_boxes(toolkit: Toolkit) -> bool {
    toolkit != Toolkit::Gtk4
}

// On Wayland GTK 3 counts within its window's whole surface, the invisible margins it draws a shadow in included; Qt
// and Gecko from the window's own corner.
pub fn from_surface(toolkit: Toolkit) -> bool {
    toolkit == Toolkit::Gtk
}

// GetExtents' screen coordinates, atspi-constants.h's ATSPI_COORD_TYPE_SCREEN. On Wayland a toolkit puts its toplevel
// at a made-up (0, 0) and its popups where they show from it; GTK 3's window coordinates start a popup at its own
// corner.
pub const SCREEN: u32 = 0;

// GetExtents' x, y, width and height: no box for a size below zero, and a sum that would pass i32 is cut at it.
pub fn extents(x: i32, y: i32, width: i32, height: i32) -> Option<Rect> {
    if width < 0 || height < 0 {
        return None;
    }
    Some(Rect {
        left: x,
        top: y,
        right: x.saturating_add(width),
        bottom: y.saturating_add(height),
    })
}

fn expands(detail: &Detail) -> bool {
    detail.states.has(state::EXPANDABLE) && detail.lists(&EXPAND)
}

// GTK 3's tree view cell (gtkcellaccessible.c): its 'activate' emits the view's row-activated for its row and leaves
// the cursor and the selection where they are, and a boolean cell's 'toggle' runs that 'activate', never the
// renderer's toggled. Its GrabFocus sets the view's cursor on it, which selects its row alone, as a click does.
fn is_gtk_tree_cell(detail: &Detail) -> bool {
    detail.toolkit == Toolkit::Gtk && detail.role == role::TABLE_CELL && detail.place.parent_table
}

// No AT-SPI call toggles GTK 3's toggle cell: its checked state is read, and the view's Space at its cursor toggles it.
fn takes_toggle(detail: &Detail) -> bool {
    toggles(detail) && !is_gtk_tree_cell(detail)
}

// A combo box or menu button opens with its press action or showmenu.
fn opens_a_menu(detail: &Detail) -> bool {
    matches!(detail.role, role::COMBO_BOX | role::PUSH_BUTTON_MENU)
        && (detail.lists(&PRESS) || detail.lists(&[SHOW_MENU]))
}

fn selects(detail: &Detail) -> bool {
    (detail.states.has(state::SELECTABLE)
        && (detail.place.parent_selection || detail.place.parent_table))
        || detail.lists(&SELECT)
}

fn sets_text(detail: &Detail) -> bool {
    detail.interfaces.editable_text && detail.states.has(state::EDITABLE)
}

fn sets_number(detail: &Detail) -> bool {
    detail.interfaces.value
        && detail
            .range
            .is_some_and(|(minimum, maximum)| minimum < maximum)
}

fn focuses(detail: &Detail) -> bool {
    detail.states.has(state::FOCUSABLE)
        && detail.interfaces.component
        && match detail.toolkit {
            Toolkit::Gtk4 => false,
            Toolkit::Qt => detail.lists(&[SET_FOCUS]),
            _ => true,
        }
}

fn scrolls(detail: &Detail) -> bool {
    detail.interfaces.component && detail.place.scrolls && detail.toolkit == Toolkit::Gecko
}

// The actions an element takes, in ADR-0058's order.
pub fn takes(detail: &Detail) -> Vec<Action> {
    let toggle = takes_toggle(detail) && (detail.lists(&TOGGLE) || detail.lists(&PRESS));
    let mut actions = Vec::new();
    if detail.lists(&PRESS)
        || detail.lists(&TOGGLE)
        || selects(detail)
        || expands(detail)
        || opens_a_menu(detail)
    {
        actions.push(Action::Invoke);
    }
    if toggle {
        actions.push(Action::Toggle);
    }
    if expands(detail) {
        actions.extend([Action::Expand, Action::Collapse]);
    } else if opens_a_menu(detail) {
        actions.push(Action::Expand);
    }
    if selects(detail) {
        actions.push(Action::Select);
    }
    if sets_text(detail) || sets_number(detail) {
        actions.push(Action::SetValue);
    }
    if focuses(detail) {
        actions.push(Action::Focus);
    }
    if scrolls(detail) {
        actions.push(Action::ScrollIntoView);
    }
    actions
}

// What an action does to an element.
#[derive(Debug, Clone, PartialEq)]
pub enum Call {
    // Action.DoAction of the action at this index.
    Do(i32),
    // GrabFocus outside menus and popups, then DoAction of the action at this index: a GTK 3 tree cell's 'activate'
    // acts on its row once the row is the cursor's and the only one selected.
    Activate(i32),
    // The parent's Table.AddRowSelection of the element's row.
    SelectRow,
    // The parent's Selection.SelectChild of the element.
    SelectChild,
    // EditableText.SetTextContents, with GrabFocus first when `focus` and outside menus and popups.
    SetText { text: String, focus: bool },
    // Value's CurrentValue.
    SetNumber { number: f64, focus: bool },
    GrabFocus,
    // Component.ScrollTo anywhere.
    ScrollTo,
    // The element is already as asked.
    Nothing,
}

fn select(detail: &Detail) -> Option<Call> {
    if !selects(detail) {
        return None;
    }
    if detail.states.has(state::SELECTED) {
        return Some(Call::Nothing);
    }
    if detail.states.has(state::SELECTABLE) && detail.place.parent_table {
        return Some(Call::SelectRow);
    }
    if detail.states.has(state::SELECTABLE) && detail.place.parent_selection {
        return Some(Call::SelectChild);
    }
    detail.first(&SELECT).map(Call::Do)
}

// Opening or closing: Gecko's expand and collapse, else 'expand or contract' only when the state differs.
fn expansion(detail: &Detail, open: bool) -> Option<Call> {
    if !expands(detail) {
        return None;
    }
    if detail.states.has(state::EXPANDED) == open {
        return Some(Call::Nothing);
    }
    let named = if open { "expand" } else { "collapse" };
    detail.first(&[named, EXPAND_OR_CONTRACT]).map(Call::Do)
}

// Decision 10 of ADR-0146, with ADR-0058's pattern for each call.
pub fn choose(
    action: Action,
    detail: &Detail,
    value: Option<&str>,
) -> Result<(Call, Pattern), Refusal> {
    let chosen = match action {
        Action::Invoke => {
            let pressed = if takes_toggle(detail) {
                Pattern::Toggle
            } else {
                Pattern::Invoke
            };
            let press = if is_gtk_tree_cell(detail) {
                Call::Activate
            } else {
                Call::Do
            };
            detail
                .first(&PRESS)
                .map(|index| (press(index), pressed))
                .or_else(|| {
                    detail
                        .first(&TOGGLE)
                        .filter(|_| takes_toggle(detail))
                        .map(|index| (Call::Do(index), Pattern::Toggle))
                })
                .or_else(|| select(detail).map(|call| (call, Pattern::SelectionItem)))
                .or_else(|| {
                    expansion(detail, !detail.states.has(state::EXPANDED))
                        .map(|call| (call, Pattern::ExpandCollapse))
                })
                .or_else(|| {
                    opens_a_menu(detail)
                        .then(|| detail.first(&[SHOW_MENU]).map(Call::Do))
                        .flatten()
                        .map(|call| (call, Pattern::ExpandCollapse))
                })
        }
        Action::Toggle if takes_toggle(detail) => detail
            .first(&TOGGLE)
            .or_else(|| detail.first(&PRESS))
            .map(|index| (Call::Do(index), Pattern::Toggle)),
        Action::Toggle => None,
        Action::Expand => expansion(detail, true)
            .or_else(|| {
                opens_a_menu(detail).then(|| {
                    if detail.states.has(state::EXPANDED) {
                        Some(Call::Nothing)
                    } else {
                        detail
                            .first(&[SHOW_MENU])
                            .or_else(|| detail.first(&PRESS))
                            .map(Call::Do)
                    }
                })?
            })
            .map(|call| (call, Pattern::ExpandCollapse)),
        Action::Collapse => expansion(detail, false).map(|call| (call, Pattern::ExpandCollapse)),
        Action::Select => select(detail).map(|call| (call, Pattern::SelectionItem)),
        Action::SetValue => {
            let focus = focuses(detail);
            if sets_text(detail) {
                let text = value.unwrap_or_default().to_string();
                Some((Call::SetText { text, focus }, Pattern::Value))
            } else if sets_number(detail) {
                let (minimum, maximum) = detail.range.unwrap_or_default();
                let number = in_range(value, minimum, maximum)?;
                Some((Call::SetNumber { number, focus }, Pattern::RangeValue))
            } else if detail.interfaces.text
                || detail.interfaces.editable_text
                || matches!(detail.role, role::ENTRY | role::PASSWORD_TEXT)
            {
                return Err(Refusal::ReadOnly);
            } else {
                None
            }
        }
        Action::Focus => focuses(detail).then_some((Call::GrabFocus, Pattern::SetFocus)),
        Action::ScrollIntoView => scrolls(detail).then_some((Call::ScrollTo, Pattern::ScrollItem)),
    };
    chosen.ok_or(Refusal::Unsuitable)
}
