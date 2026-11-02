use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use super::source::{AxSource, Node, System};
use super::*;
use crate::accessibility::refs::Refs;
use crate::accessibility::walk::{self, ActResult, Effect, Element, State, Tree, Truncation};
use crate::accessibility::{ActParams, Scope, TreeParams};
use crate::protocol::RpcError;

const EPOCH: &str = "00000000000000aa";
const USER: u32 = 501;
const SHIELDING: i32 = 2_147_483_628;

#[derive(Debug, Clone, Default)]
struct FakeElement {
    pid: i32,
    values: HashMap<&'static str, Value<usize>>,
    actions: Vec<String>,
    settable: HashSet<&'static str>,
    children: Vec<usize>,
    parent: Option<usize>,
}

// macOS as AX and CoreGraphics give it: elements by index, apps by pid, the window list front to back, and a clock
// that moves with every call.
struct Fake {
    elements: Vec<FakeElement>,
    apps: HashMap<i32, usize>,
    system_wide: usize,
    windows: Vec<CgWindow>,
    screen: Screen,
    users: HashMap<i32, u32>,
    paths: HashMap<i32, String>,
    clock: Instant,
    per_call: Duration,
    timeout: f32,
    timeouts: Vec<f32>,
    // Apps whose messages time out, as an app that does not answer AX.
    hung: HashSet<i32>,
    // Elements whose next read fails with this error, once.
    failing: HashMap<usize, i32>,
    gone: HashSet<usize>,
    // Elements whose children do not come: their app stops answering once the element is read.
    busy_children: HashSet<usize>,
    // An element whose action runs and does not answer in time.
    press_fails: Option<usize>,
    disabled: bool,
    messaged: Vec<i32>,
    performed: Vec<(usize, String)>,
    set: Vec<(usize, &'static str, Setting<usize>)>,
    chunks: Vec<(usize, usize, usize)>,
}

impl Fake {
    fn new() -> Fake {
        let mut fake = Fake {
            elements: Vec::new(),
            apps: HashMap::new(),
            system_wide: 0,
            windows: Vec::new(),
            screen: Screen {
                points: (1440.0, 900.0),
                modes: vec![
                    Mode {
                        width: 2880,
                        height: 1800,
                        native: true,
                    },
                    Mode {
                        width: 1440,
                        height: 900,
                        native: false,
                    },
                ],
                current: (2880, 1800),
            },
            users: HashMap::new(),
            paths: HashMap::new(),
            clock: Instant::now(),
            per_call: Duration::from_millis(1),
            timeout: 0.0,
            timeouts: Vec::new(),
            hung: HashSet::new(),
            failing: HashMap::new(),
            gone: HashSet::new(),
            busy_children: HashSet::new(),
            press_fails: None,
            disabled: false,
            messaged: Vec::new(),
            performed: Vec::new(),
            set: Vec::new(),
            chunks: Vec::new(),
        };
        fake.system_wide = fake.add(None, 0, "AXSystemWide", &[]);
        fake
    }

    fn add(
        &mut self,
        parent: Option<usize>,
        pid: i32,
        role: &str,
        values: &[(&'static str, Value<usize>)],
    ) -> usize {
        let index = self.elements.len();
        let mut element = FakeElement {
            pid,
            parent,
            ..Default::default()
        };
        element
            .values
            .insert(attribute::ROLE, Value::Text(role.to_string()));
        for (name, value) in values {
            element.values.insert(name, value.clone());
        }
        self.elements.push(element);
        if let Some(parent) = parent {
            self.elements[parent].children.push(index);
        }
        index
    }

    fn app(&mut self, pid: i32, name: &str) -> usize {
        let app = self.add(None, pid, "AXApplication", &[]);
        self.apps.insert(pid, app);
        self.users.insert(pid, USER);
        self.paths.insert(
            pid,
            format!("/Applications/{name}.app/Contents/MacOS/{name}"),
        );
        app
    }

    fn set_value(&mut self, element: usize, name: &'static str, value: Value<usize>) {
        self.elements[element].values.insert(name, value);
    }

    fn list(&mut self, element: usize, name: &'static str, items: Vec<usize>) {
        self.set_value(element, name, Value::Elements(items));
    }

    // A window of the app, in AX and at the back of the window list.
    fn window(&mut self, app: usize, title: &str, frame: Frame) -> usize {
        let pid = self.elements[app].pid;
        let window = self.add(
            Some(app),
            pid,
            "AXWindow",
            &[
                (attribute::SUBROLE, Value::Text("AXStandardWindow".into())),
                (attribute::TITLE, Value::Text(title.into())),
                (attribute::POSITION, Value::Point(frame.x, frame.y)),
                (attribute::SIZE, Value::Size(frame.width, frame.height)),
            ],
        );
        self.elements[window].actions = vec![action::RAISE.into()];
        let mut windows = self.elements[app]
            .values
            .get(attribute::WINDOWS)
            .cloned()
            .map(Value::into_elements)
            .unwrap_or_default();
        windows.push(window);
        self.list(app, attribute::WINDOWS, windows);
        self.windows.push(CgWindow {
            pid,
            layer: 0,
            frame,
            owner: self.owner(pid),
        });
        window
    }

    fn owner(&self, pid: i32) -> String {
        self.paths
            .get(&pid)
            .map(|path| app_name(path))
            .unwrap_or_default()
    }

    fn control(&mut self, parent: usize, role: &str, title: &str, frame: Frame) -> usize {
        let pid = self.elements[parent].pid;
        self.add(
            Some(parent),
            pid,
            role,
            &[
                (attribute::TITLE, Value::Text(title.into())),
                (attribute::POSITION, Value::Point(frame.x, frame.y)),
                (attribute::SIZE, Value::Size(frame.width, frame.height)),
            ],
        )
    }

    fn focus(&mut self, app: Option<usize>, element: Option<usize>) {
        match app {
            Some(app) => self.set_value(
                self.system_wide,
                attribute::FOCUSED_APPLICATION,
                Value::Element(app),
            ),
            None => {
                self.elements[self.system_wide]
                    .values
                    .remove(attribute::FOCUSED_APPLICATION);
            }
        }
        if let (Some(app), Some(element)) = (app, element) {
            self.set_value(app, attribute::FOCUSED_ELEMENT, Value::Element(element));
            self.set_value(element, attribute::FOCUSED, Value::Flag(true));
        }
    }

    fn tick(&mut self) {
        self.clock += self.per_call;
    }

    fn message(&mut self, element: usize) -> Result<(), i32> {
        self.tick();
        let pid = self.elements[element].pid;
        self.messaged.push(pid);
        if self.disabled {
            return Err(error::API_DISABLED);
        }
        if self.gone.contains(&element) {
            return Err(error::INVALID_ELEMENT);
        }
        if let Some(code) = self.failing.remove(&element) {
            return Err(code);
        }
        if self.hung.contains(&pid) {
            self.clock += Duration::from_secs_f32(self.timeout);
            return Err(error::CANNOT_COMPLETE);
        }
        Ok(())
    }
}

pub fn frame(x: f64, y: f64, width: f64, height: f64) -> Frame {
    Frame {
        x,
        y,
        width,
        height,
    }
}

impl System for Fake {
    type Element = usize;

    fn now(&mut self) -> Instant {
        self.clock
    }

    fn set_timeout(&mut self, seconds: f32) {
        self.timeout = seconds;
        self.timeouts.push(seconds);
    }

    fn system_wide(&mut self) -> usize {
        self.system_wide
    }

    fn application(&mut self, pid: i32) -> usize {
        self.apps[&pid]
    }

    fn read(
        &mut self,
        element: &usize,
        attributes: &[&'static str],
    ) -> Result<Vec<Value<usize>>, i32> {
        self.message(*element)?;
        let fake = &self.elements[*element];
        Ok(attributes
            .iter()
            .map(|name| match *name {
                attribute::CHILDREN => Value::Elements(fake.children.clone()),
                attribute::PARENT => fake
                    .parent
                    .map_or(Value::Missing(error::NO_VALUE), Value::Element),
                name => fake
                    .values
                    .get(name)
                    .cloned()
                    .unwrap_or(Value::Missing(error::NO_VALUE)),
            })
            .collect())
    }

    fn actions(&mut self, element: &usize) -> Result<Vec<String>, i32> {
        self.message(*element)?;
        Ok(self.elements[*element].actions.clone())
    }

    fn settable(&mut self, element: &usize, name: &'static str) -> Result<bool, i32> {
        self.message(*element)?;
        Ok(self.elements[*element].settable.contains(name))
    }

    fn children(
        &mut self,
        element: &usize,
        name: &'static str,
        start: usize,
        most: usize,
    ) -> Result<Vec<usize>, i32> {
        self.message(*element)?;
        if self.busy_children.contains(element) {
            self.clock += Duration::from_secs_f32(self.timeout);
            return Err(error::CANNOT_COMPLETE);
        }
        self.chunks.push((*element, start, most));
        let all = match name {
            attribute::CHILDREN => self.elements[*element].children.clone(),
            name => self.elements[*element]
                .values
                .get(name)
                .cloned()
                .map(Value::into_elements)
                .ok_or(error::ATTRIBUTE_UNSUPPORTED)?,
        };
        Ok(all.into_iter().skip(start).take(most).collect())
    }

    fn perform(&mut self, element: &usize, name: &'static str) -> Result<(), i32> {
        self.message(*element)?;
        if !self.elements[*element]
            .actions
            .iter()
            .any(|listed| listed == name)
        {
            return Err(error::ACTION_UNSUPPORTED);
        }
        self.performed.push((*element, name.to_string()));
        if self.press_fails == Some(*element) {
            return Err(error::CANNOT_COMPLETE);
        }
        Ok(())
    }

    fn set(
        &mut self,
        element: &usize,
        name: &'static str,
        value: Setting<usize>,
    ) -> Result<(), i32> {
        self.message(*element)?;
        self.set.push((*element, name, value.clone()));
        let stored = match value {
            Setting::Flag(flag) => Value::Flag(flag),
            Setting::Text(text) => Value::Text(text),
            Setting::Number(number) => Value::Number(number),
            Setting::Elements(elements) => Value::Elements(elements),
        };
        self.elements[*element].values.insert(name, stored);
        Ok(())
    }

    fn pid(&mut self, element: &usize) -> Option<i32> {
        Some(self.elements[*element].pid)
    }

    fn same(&mut self, one: &usize, other: &usize) -> bool {
        one == other
    }

    fn windows(&mut self) -> Vec<CgWindow> {
        self.windows.clone()
    }

    fn screen(&mut self) -> Option<Screen> {
        Some(self.screen.clone())
    }

    fn shielding_level(&mut self) -> i32 {
        SHIELDING
    }

    fn user_of(&mut self, pid: i32) -> Option<u32> {
        self.users.get(&pid).copied()
    }

    fn path_of(&mut self, pid: i32) -> Option<String> {
        self.paths.get(&pid).cloned()
    }
}

fn params(scope: Scope) -> TreeParams {
    TreeParams {
        scope,
        reference: None,
        max_depth: 30,
        max_elements: 500,
        offscreen: false,
        timeout_ms: 5000,
        epoch: EPOCH.into(),
    }
}

struct Ax {
    source: AxSource<Fake>,
    refs: Refs<Node<usize>>,
}

impl Ax {
    fn new(fake: Fake) -> Ax {
        Ax {
            source: AxSource::new(fake, USER, "osmates".into()),
            refs: Refs::new(1),
        }
    }

    fn fake(&mut self) -> &mut Fake {
        self.source.system()
    }

    fn tree(&mut self, params: &TreeParams) -> Result<Tree, RpcError> {
        let arrived = self.fake().clock;
        walk::tree(&mut self.source, &mut self.refs, params, 0xaa, arrived)
    }

    fn read(&mut self, scope: Scope) -> Tree {
        self.tree(&params(scope)).unwrap()
    }

    fn act(
        &mut self,
        reference: &str,
        action: Action,
        value: Option<&str>,
    ) -> Result<ActResult, RpcError> {
        let arrived = self.fake().clock;
        let params = ActParams {
            reference: reference.into(),
            action,
            value: value.map(str::to_string),
            timeout_ms: 5000,
            epoch: EPOCH.into(),
        };
        walk::act(&mut self.source, &mut self.refs, &params, 0xaa, arrived)
    }
}

fn named<'a>(tree: &'a Tree, name: &str) -> &'a Element {
    tree.elements
        .iter()
        .find(|element| element.name == name)
        .unwrap_or_else(|| panic!("no element named {name}: {tree:#?}"))
}

fn roots(tree: &Tree) -> Vec<(&str, &str)> {
    tree.elements
        .iter()
        .filter(|element| element.depth == 0)
        .map(|element| (element.native.as_str(), element.name.as_str()))
        .collect()
}

fn raw_of(role: &str, subrole: &str) -> Raw {
    Raw {
        role: role.into(),
        subrole: subrole.into(),
        ..Default::default()
    }
}

// Finder with one window holding a button, focused.
fn finder() -> (Fake, usize, usize) {
    let mut fake = Fake::new();
    let app = fake.app(100, "Finder");
    let window = fake.window(app, "MG04", frame(100.0, 100.0, 800.0, 500.0));
    let button = fake.control(window, "AXButton", "Share", frame(120.0, 120.0, 40.0, 20.0));
    fake.elements[button].actions = vec![action::PRESS.into()];
    fake.focus(Some(app), Some(button));
    (fake, app, window)
}

#[test]
fn ax_roles_follow_the_table() {
    let cases = [
        ("AXWindow", "AXStandardWindow", Parent::Other, Role::Window),
        ("AXWindow", "AXDialog", Parent::Other, Role::Dialog),
        ("AXWindow", "AXSystemDialog", Parent::Other, Role::Dialog),
        ("AXSheet", "", Parent::Other, Role::Dialog),
        ("AXButton", "AXCloseButton", Parent::Other, Role::Button),
        ("AXMenuButton", "", Parent::Other, Role::Button),
        ("AXDisclosureTriangle", "", Parent::Other, Role::Button),
        ("AXColorWell", "", Parent::Other, Role::Button),
        (
            "AXDockItem",
            "AXApplicationDockItem",
            Parent::Other,
            Role::Button,
        ),
        ("AXCheckBox", "", Parent::Other, Role::Checkbox),
        ("AXCheckBox", "AXToggle", Parent::Other, Role::Checkbox),
        ("AXCheckBox", "AXSwitch", Parent::Other, Role::Switch),
        ("AXRadioButton", "", Parent::Other, Role::Radio),
        ("AXRadioButton", "", Parent::TabGroup, Role::Tab),
        ("AXTabGroup", "", Parent::Other, Role::Tablist),
        ("AXPopUpButton", "", Parent::Other, Role::Combobox),
        ("AXComboBox", "", Parent::Other, Role::Combobox),
        ("AXTextField", "AXSearchField", Parent::Other, Role::Textbox),
        ("AXTextArea", "", Parent::Other, Role::Textbox),
        ("AXDateField", "", Parent::Other, Role::Textbox),
        ("AXTimeField", "", Parent::Other, Role::Textbox),
        ("AXStaticText", "", Parent::Other, Role::Text),
        ("AXHeading", "", Parent::Other, Role::Heading),
        ("AXImage", "", Parent::Other, Role::Img),
        ("AXLink", "", Parent::Other, Role::Link),
        ("AXWebArea", "", Parent::Other, Role::Document),
        ("AXList", "", Parent::Other, Role::List),
        ("AXOutline", "", Parent::Other, Role::Tree),
        ("AXRow", "", Parent::Outline, Role::Treeitem),
        ("AXRow", "AXOutlineRow", Parent::Other, Role::Treeitem),
        ("AXRow", "AXTableRow", Parent::Table, Role::Row),
        ("AXTable", "", Parent::Other, Role::Table),
        ("AXGrid", "", Parent::Other, Role::Grid),
        ("AXMenuBar", "", Parent::Other, Role::Menubar),
        ("AXMenuBarItem", "", Parent::Other, Role::Menuitem),
        ("AXMenuItem", "", Parent::Other, Role::Menuitem),
        ("AXMenu", "", Parent::Other, Role::Menu),
        ("AXToolbar", "", Parent::Other, Role::Toolbar),
        ("AXSlider", "", Parent::Other, Role::Slider),
        ("AXIncrementor", "", Parent::Other, Role::Spinbutton),
        ("AXProgressIndicator", "", Parent::Other, Role::Progressbar),
        ("AXBusyIndicator", "", Parent::Other, Role::Progressbar),
        ("AXLevelIndicator", "", Parent::Other, Role::Progressbar),
        ("AXRelevanceIndicator", "", Parent::Other, Role::Progressbar),
        ("AXScrollBar", "", Parent::Other, Role::Scrollbar),
        ("AXValueIndicator", "", Parent::Other, Role::Thumb),
        ("AXHandle", "", Parent::Other, Role::Thumb),
        ("AXSplitter", "", Parent::Other, Role::Separator),
        ("AXHelpTag", "", Parent::Other, Role::Tooltip),
        ("AXGroup", "", Parent::Other, Role::Group),
        ("AXRadioGroup", "", Parent::Other, Role::Group),
        ("AXBrowser", "", Parent::Other, Role::Group),
        ("AXDrawer", "", Parent::Other, Role::Group),
        ("AXPopover", "", Parent::Other, Role::Group),
        ("AXCell", "", Parent::Table, Role::Generic),
        ("AXScrollArea", "", Parent::Other, Role::Generic),
        ("AXSplitGroup", "", Parent::Other, Role::Generic),
        ("AXLayoutArea", "", Parent::Other, Role::Generic),
        ("AXLayoutItem", "", Parent::Other, Role::Generic),
        ("AXUnknown", "", Parent::Other, Role::Generic),
        ("AXSomethingNew", "", Parent::Other, Role::Generic),
    ];
    for (ax, subrole, parent, expected) in cases {
        assert_eq!(
            role(&raw_of(ax, subrole), parent),
            expected,
            "{ax}:{subrole}"
        );
    }
    let modal = Raw {
        modal: true,
        ..raw_of("AXWindow", "AXStandardWindow")
    };
    assert_eq!(role(&modal, Parent::Other), Role::Dialog);
    let json = serde_json::to_value([Role::Heading, Role::Switch]).unwrap();
    assert_eq!(json, serde_json::json!(["heading", "switch"]));
}

#[test]
fn native_is_the_role_and_its_subrole() {
    assert_eq!(
        native(&raw_of("AXTextField", "AXSearchField")),
        "AXTextField:AXSearchField"
    );
    assert_eq!(native(&raw_of("AXGroup", "")), "AXGroup");
    let long = raw_of("AXGroup", &"S".repeat(100));
    let mut fake = Fake::new();
    let app = fake.app(100, "Finder");
    let window = fake.window(app, "MG04", frame(0.0, 0.0, 400.0, 400.0));
    let group = fake.control(window, "AXGroup", "long", frame(10.0, 10.0, 10.0, 10.0));
    fake.set_value(group, attribute::SUBROLE, Value::Text(long.subrole));
    fake.focus(Some(app), None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    assert_eq!(named(&tree, "long").native.chars().count(), 64);
}

#[test]
fn static_text_and_headings_are_named_by_their_value() {
    for role_name in ["AXStaticText", "AXHeading"] {
        let text = Raw {
            title: "ignored".into(),
            value: Some(Plain::Text("Appearance".into())),
            ..raw_of(role_name, "")
        };
        assert_eq!(name(&text, None), "Appearance");
        assert_eq!(content(&text), Content::None, "no value beside its name");
        assert!(!needs_title_element(&text));
    }
    let empty = Raw {
        title: "Title".into(),
        value: Some(Plain::Text(String::new())),
        ..raw_of("AXHeading", "")
    };
    assert_eq!(name(&empty, None), "Title");
}

#[test]
fn names_fall_back_from_title_to_description_to_label_to_placeholder() {
    let all = Raw {
        title: "title".into(),
        description: "description".into(),
        placeholder: "placeholder".into(),
        ..raw_of("AXTextField", "")
    };
    assert_eq!(name(&all, Some("label")), "title");
    let no_title = Raw {
        title: String::new(),
        ..all.clone()
    };
    assert_eq!(name(&no_title, Some("label")), "description");
    let no_description = Raw {
        description: String::new(),
        ..no_title.clone()
    };
    assert!(needs_title_element(&no_description));
    assert_eq!(name(&no_description, Some("label")), "label");
    assert_eq!(name(&no_description, None), "placeholder");
    assert!(
        !needs_title_element(&all),
        "one more call only when nothing else names it"
    );
}

#[test]
fn an_unnamed_row_takes_the_name_of_its_first_text() {
    let mut fake = Fake::new();
    let app = fake.app(100, "System Settings");
    let window = fake.window(app, "Appearance", frame(0.0, 0.0, 800.0, 600.0));
    let outline = fake.control(
        window,
        "AXOutline",
        "Sidebar",
        frame(0.0, 50.0, 200.0, 500.0),
    );
    let mut rows = Vec::new();
    for (index, label) in ["Wi-Fi", "Appearance"].iter().enumerate() {
        let y = 60.0 + 30.0 * index as f64;
        let row = fake.control(outline, "AXRow", "", frame(0.0, y, 200.0, 30.0));
        fake.set_value(row, attribute::SUBROLE, Value::Text("AXOutlineRow".into()));
        let cell = fake.control(row, "AXCell", "", frame(0.0, y, 200.0, 30.0));
        let text = fake.control(cell, "AXStaticText", "", frame(30.0, y, 100.0, 30.0));
        fake.set_value(text, attribute::VALUE, Value::Text(label.to_string()));
        rows.push(row);
    }
    fake.list(outline, attribute::VISIBLE_ROWS, rows.clone());
    fake.focus(Some(app), None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let row = tree
        .elements
        .iter()
        .find(|element| element.role == Role::Treeitem && element.name == "Appearance")
        .unwrap_or_else(|| panic!("{tree:#?}"));
    assert_eq!(row.native, "AXRow:AXOutlineRow");
    let reference = row.reference.clone();
    assert_eq!(
        ax.refs.find(&reference).unwrap().1.name,
        "",
        "the ref keeps the row's own name"
    );
}

fn sidebar(title: &str) -> (Fake, usize) {
    let mut fake = Fake::new();
    let app = fake.app(100, "System Settings");
    let window = fake.window(app, title, frame(350.0, 112.0, 740.0, 625.0));
    let outline = fake.control(
        window,
        "AXOutline",
        "Sidebar",
        frame(350.0, 210.0, 232.0, 527.0),
    );
    fake.focus(Some(app), None);
    (fake, outline)
}

fn outline_row(fake: &mut Fake, outline: usize, frame: Frame) -> usize {
    let row = fake.control(outline, "AXRow", "", frame);
    fake.set_value(row, attribute::SUBROLE, Value::Text("AXOutlineRow".into()));
    let mut rows = fake.elements[outline]
        .values
        .get(attribute::VISIBLE_ROWS)
        .cloned()
        .map(Value::into_elements)
        .unwrap_or_default();
    rows.push(row);
    fake.list(outline, attribute::VISIBLE_ROWS, rows);
    row
}

fn static_text(fake: &mut Fake, parent: usize, text: &str, frame: Frame) {
    let element = fake.control(parent, "AXStaticText", "", frame);
    fake.set_value(element, attribute::VALUE, Value::Text(text.into()));
}

// System Settings' sidebar on macOS 27.2 (26B123) as group run 8 read it, in points. Whether a cell holds the button
// does not show in a listing, so General's row holds it directly and Appearance's through a cell.
#[test]
fn an_unnamed_row_without_text_takes_its_first_named_buttons_name() {
    let (mut fake, outline) = sidebar("");
    fake.elements[outline]
        .settable
        .insert(attribute::SELECTED_ROWS);
    let general = outline_row(&mut fake, outline, frame(350.0, 442.0, 232.0, 32.0));
    fake.set_value(general, attribute::SELECTED, Value::Flag(true));
    let general_button = fake.control(
        general,
        "AXButton",
        "General",
        frame(367.0, 446.0, 78.5, 24.0),
    );
    fake.set_value(
        general_button,
        attribute::IDENTIFIER,
        Value::Text("com.apple.settings.general".into()),
    );
    fake.elements[general_button].actions = vec![action::PRESS.into()];
    let appearance = outline_row(&mut fake, outline, frame(350.0, 506.0, 232.0, 32.0));
    fake.set_value(appearance, attribute::SELECTED, Value::Flag(false));
    let cell = fake.control(appearance, "AXCell", "", frame(350.0, 506.0, 232.0, 32.0));
    let appearance_button = fake.control(
        cell,
        "AXButton",
        "Appearance",
        frame(367.0, 510.0, 102.0, 24.0),
    );
    fake.set_value(
        appearance_button,
        attribute::IDENTIFIER,
        Value::Text("com.apple.settings.appearance".into()),
    );
    fake.elements[appearance_button].actions = vec![action::PRESS.into()];
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let at = tree
        .elements
        .iter()
        .position(|element| element.role == Role::Treeitem && element.name == "Appearance")
        .unwrap_or_else(|| panic!("{tree:#?}"));
    let row = &tree.elements[at];
    assert_eq!(
        (row.native.as_str(), row.depth, row.bounds),
        ("AXRow:AXOutlineRow", 2, Some([700, 1012, 464, 64]))
    );
    assert_eq!(row.actions, [Action::Invoke, Action::Select]);
    let button = &tree.elements[at + 1];
    assert_eq!(
        (
            button.role,
            button.name.as_str(),
            button.depth,
            button.id.as_str()
        ),
        (
            Role::Button,
            "Appearance",
            3,
            "com.apple.settings.appearance"
        )
    );
    let general_row = tree
        .elements
        .iter()
        .find(|element| element.role == Role::Treeitem && element.name == "General")
        .unwrap_or_else(|| panic!("{tree:#?}"));
    assert!(general_row.states.contains(&State::Selected));
    let reference = row.reference.clone();
    assert_eq!(
        ax.refs.find(&reference).unwrap().1.name,
        "",
        "the ref keeps the row's own name"
    );
    let result = ax.act(&reference, Action::Invoke, None).unwrap();
    assert_eq!(result.pattern, Pattern::SelectionItem);
    let read_again = result.element.unwrap();
    assert_eq!(
        (read_again.reference.as_str(), read_again.name.as_str()),
        (reference.as_str(), ""),
        "not stale, and read again without the derived name"
    );
    assert_eq!(
        ax.fake().set,
        [(
            outline,
            attribute::SELECTED_ROWS,
            Setting::Elements(vec![appearance])
        )]
    );
}

#[test]
fn a_text_below_a_row_names_it_before_a_button() {
    let (mut fake, outline) = sidebar("Music");
    let song = outline_row(&mut fake, outline, frame(350.0, 220.0, 232.0, 32.0));
    let cell = fake.control(song, "AXCell", "", frame(350.0, 220.0, 232.0, 32.0));
    fake.control(cell, "AXButton", "Play", frame(355.0, 224.0, 24.0, 24.0));
    static_text(&mut fake, cell, "Song", frame(385.0, 224.0, 150.0, 24.0));
    let network = outline_row(&mut fake, outline, frame(350.0, 252.0, 232.0, 32.0));
    static_text(
        &mut fake,
        network,
        "Wi-Fi",
        frame(367.0, 256.0, 100.0, 24.0),
    );
    fake.control(
        network,
        "AXButton",
        "Details",
        frame(520.0, 256.0, 50.0, 24.0),
    );
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let rows: Vec<_> = tree
        .elements
        .iter()
        .filter(|element| element.depth >= 2)
        .map(|element| (element.depth, element.role, element.name.as_str()))
        .collect();
    assert_eq!(
        rows,
        [
            (2, Role::Treeitem, "Song"),
            (3, Role::Button, "Play"),
            (3, Role::Text, "Song"),
            (2, Role::Treeitem, "Wi-Fi"),
            (3, Role::Text, "Wi-Fi"),
            (3, Role::Button, "Details"),
        ]
    );
}

#[test]
fn a_button_names_no_row_past_the_naming_depth_or_without_a_name() {
    let (mut fake, outline) = sidebar("Rows");
    let mut parent = outline_row(&mut fake, outline, frame(350.0, 220.0, 232.0, 32.0));
    for name in ["a", "b", "c"] {
        parent = fake.control(parent, "AXGroup", name, frame(350.0, 220.0, 232.0, 32.0));
    }
    fake.control(parent, "AXButton", "Deep", frame(360.0, 224.0, 40.0, 24.0));
    let untitled = outline_row(&mut fake, outline, frame(350.0, 252.0, 232.0, 32.0));
    fake.control(untitled, "AXButton", "", frame(360.0, 256.0, 24.0, 24.0));
    fake.control(untitled, "AXImage", "", frame(390.0, 256.0, 24.0, 24.0));
    let docs = outline_row(&mut fake, outline, frame(350.0, 284.0, 232.0, 32.0));
    fake.control(docs, "AXLink", "Docs", frame(360.0, 288.0, 60.0, 24.0));
    let network = outline_row(&mut fake, outline, frame(350.0, 316.0, 232.0, 32.0));
    fake.control(
        network,
        "AXDisclosureTriangle",
        "",
        frame(352.0, 320.0, 12.0, 24.0),
    );
    for (name, x) in [("Wi-Fi", 367.0), ("Details", 520.0)] {
        fake.control(network, "AXButton", name, frame(x, 320.0, 50.0, 24.0));
    }
    let mut parent = outline_row(&mut fake, outline, frame(350.0, 348.0, 232.0, 32.0));
    for name in ["d", "e"] {
        parent = fake.control(parent, "AXGroup", name, frame(350.0, 348.0, 232.0, 32.0));
    }
    fake.control(parent, "AXButton", "Three", frame(360.0, 352.0, 40.0, 24.0));
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let rows: Vec<_> = tree
        .elements
        .iter()
        .filter(|element| element.role == Role::Treeitem)
        .map(|element| element.name.as_str())
        .collect();
    assert_eq!(rows, ["", "", "Docs", "Wi-Fi", "Three"], "{tree:#?}");
    assert_eq!(
        named(&tree, "Deep").depth,
        6,
        "four listed levels below its row"
    );
    assert_eq!(named(&tree, "Docs").depth, 2);
    let three = tree
        .elements
        .iter()
        .find(|element| element.role == Role::Button && element.name == "Three")
        .unwrap_or_else(|| panic!("{tree:#?}"));
    assert_eq!(three.depth, 5, "three listed levels below its row");
}

#[test]
fn a_row_the_walk_does_not_finish_takes_no_buttons_name() {
    let build = || {
        let (mut fake, outline) = sidebar("Settings");
        let row = outline_row(&mut fake, outline, frame(350.0, 220.0, 232.0, 32.0));
        fake.control(
            row,
            "AXButton",
            "Appearance",
            frame(367.0, 224.0, 102.0, 24.0),
        );
        let image = fake.control(row, "AXImage", "x", frame(480.0, 224.0, 24.0, 24.0));
        (fake, image)
    };
    let row = |tree: &Tree| {
        tree.elements
            .iter()
            .find(|element| element.role == Role::Treeitem)
            .cloned()
            .unwrap_or_else(|| panic!("{tree:#?}"))
    };

    let (fake, _) = build();
    let mut ax = Ax::new(fake);
    let whole = ax.read(Scope::Screen);
    assert_eq!(row(&whole).name, "Appearance");
    assert_eq!(
        whole.elements.last().map(|element| element.name.as_str()),
        Some("x"),
        "the image is walked last"
    );
    let mut fewer = params(Scope::Screen);
    fewer.max_elements = whole.walked - 1;
    let stopped = ax.tree(&fewer).unwrap();
    assert_eq!(stopped.truncated, Some(Truncation::Elements));
    assert_eq!(row(&stopped).name, "", "the walk stopped inside the row");
    assert_eq!(named(&stopped, "Appearance").role, Role::Button);

    let (mut fake, image) = build();
    fake.failing.insert(image, error::CANNOT_COMPLETE);
    let mut ax = Ax::new(fake);
    let faulted = ax.read(Scope::Screen);
    let cut = row(&faulted);
    assert_eq!(cut.name, "", "a child's read failed");
    assert!(
        cut.states.contains(&State::Unresponsive) && cut.cut,
        "{cut:?}"
    );
    assert_eq!(named(&faulted, "Appearance").role, Role::Button);
    assert_eq!(faulted.truncated, None);

    let (mut fake, outline) = sidebar("Settings");
    let wrapped = outline_row(&mut fake, outline, frame(350.0, 220.0, 232.0, 32.0));
    let cell = fake.control(wrapped, "AXCell", "", frame(350.0, 220.0, 232.0, 32.0));
    fake.control(
        cell,
        "AXButton",
        "Appearance",
        frame(367.0, 224.0, 102.0, 24.0),
    );
    let image = fake.control(cell, "AXImage", "x", frame(480.0, 224.0, 24.0, 24.0));
    fake.failing.insert(image, error::CANNOT_COMPLETE);
    let mut ax = Ax::new(fake);
    let in_cell = ax.read(Scope::Screen);
    assert_eq!(
        row(&in_cell).name,
        "",
        "a read failed in the row's unlisted cell"
    );
    assert_eq!(named(&in_cell, "Appearance").depth, 3);

    let (mut fake, outline) = sidebar("Music");
    let song = outline_row(&mut fake, outline, frame(350.0, 220.0, 232.0, 32.0));
    fake.control(song, "AXButton", "Play", frame(355.0, 224.0, 24.0, 24.0));
    let track = fake.control(song, "AXGroup", "Track", frame(385.0, 224.0, 150.0, 24.0));
    static_text(&mut fake, track, "Song", frame(385.0, 224.0, 150.0, 24.0));
    let mut ax = Ax::new(fake);
    assert_eq!(row(&ax.read(Scope::Screen)).name, "Song");
    let mut shallow = params(Scope::Screen);
    shallow.max_depth = 3;
    let deep_cut = ax.tree(&shallow).unwrap();
    assert_eq!(deep_cut.truncated, Some(Truncation::Depth));
    assert_eq!(
        row(&deep_cut).name,
        "",
        "the text below the group was past the depth"
    );
    assert!(named(&deep_cut, "Track").cut);
}

#[test]
fn windows_take_the_order_of_the_window_list() {
    let mut fake = Fake::new();
    let finder = fake.app(100, "Finder");
    let settings = fake.app(200, "System Settings");
    fake.window(finder, "Back", frame(0.0, 0.0, 300.0, 300.0));
    fake.window(settings, "Middle", frame(50.0, 50.0, 300.0, 300.0));
    fake.window(finder, "Front", frame(100.0, 100.0, 300.0, 300.0));
    // The list front to back: Front, Middle, Back.
    fake.windows.reverse();
    fake.focus(Some(finder), None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let windows: Vec<_> = roots(&tree)
        .into_iter()
        .filter(|(native, _)| native.starts_with("AXWindow"))
        .map(|(_, name)| name)
        .collect();
    assert_eq!(windows, ["Front", "Middle", "Back"]);
    assert_eq!(named(&tree, "Front").app.as_deref(), Some("Finder"));
    assert_eq!(
        named(&tree, "Middle").app.as_deref(),
        Some("System Settings")
    );
}

#[test]
fn a_window_the_list_does_not_show_is_left_out_unless_offscreen() {
    let (mut fake, app, _) = finder();
    let minimized = fake.window(app, "Minimized", frame(10.0, 10.0, 300.0, 300.0));
    fake.windows.pop();
    fake.control(
        minimized,
        "AXButton",
        "Inside",
        frame(20.0, 20.0, 40.0, 20.0),
    );
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "Minimized")
    );
    let mut offscreen = params(Scope::Screen);
    offscreen.offscreen = true;
    let tree = ax.tree(&offscreen).unwrap();
    let window = named(&tree, "Minimized");
    assert_eq!((window.depth, window.bounds), (0, None));
    assert!(window.states.contains(&State::Offscreen));
    let names: Vec<_> = roots(&tree).into_iter().map(|(_, name)| name).collect();
    assert!(
        names.iter().position(|name| *name == "Minimized")
            > names.iter().position(|name| *name == "MG04"),
        "after the windows on the screen: {names:?}"
    );
}

#[test]
fn two_windows_of_one_frame_match_in_order() {
    let mut fake = Fake::new();
    let app = fake.app(100, "TextEdit");
    let same = frame(100.0, 100.0, 500.0, 400.0);
    fake.window(app, "First", same);
    fake.window(app, "Second", frame(100.4, 100.0, 500.0, 400.6));
    fake.focus(Some(app), None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let windows: Vec<_> = roots(&tree)
        .into_iter()
        .filter(|(native, _)| native.starts_with("AXWindow"))
        .map(|(_, name)| name)
        .collect();
    assert_eq!(
        windows,
        ["First", "Second"],
        "each AX window takes the first unmatched one"
    );
}

#[test]
fn an_open_menu_is_a_root_in_front_of_its_apps_windows() {
    let (mut fake, app, _) = finder();
    menu_bar(&mut fake, app);
    let menu = fake.control(app, "AXMenu", "", frame(300.0, 300.0, 200.0, 100.0));
    let item = fake.control(
        menu,
        "AXMenuItem",
        "Get Info",
        frame(300.0, 300.0, 200.0, 20.0),
    );
    fake.elements[item].actions = vec![action::PRESS.into(), action::CANCEL.into()];
    fake.windows.insert(
        0,
        CgWindow {
            pid: 100,
            layer: POP_UP_MENU_LEVEL,
            frame: frame(300.0, 300.0, 200.0, 100.0),
            owner: "Finder".into(),
        },
    );
    let mut ax = Ax::new(fake);
    for scope in [Scope::Focused, Scope::Screen] {
        let tree = ax.read(scope);
        assert_eq!(roots(&tree)[0].0, "AXMenu", "{scope:?}");
        assert_eq!(tree.elements[1].name, "Get Info");
        assert_eq!(roots(&tree)[1], ("AXWindow:AXStandardWindow", "MG04"));
        assert_eq!(
            roots(&tree).last().unwrap().0,
            "AXMenuBar",
            "an open context menu is no menu-bar menu"
        );
    }
}

fn menu_bar(fake: &mut Fake, app: usize) -> usize {
    let bar = fake.control(app, "AXMenuBar", "", frame(0.0, 0.0, 1440.0, 24.0));
    fake.set_value(app, attribute::MENU_BAR, Value::Element(bar));
    let file = fake.control(bar, "AXMenuBarItem", "File", frame(60.0, 0.0, 40.0, 24.0));
    fake.set_value(file, attribute::SELECTED, Value::Flag(false));
    fake.elements[file].actions = vec![action::PRESS.into()];
    let menu = fake.control(file, "AXMenu", "", frame(60.0, 24.0, 200.0, 300.0));
    fake.control(
        menu,
        "AXMenuItem",
        "New Window",
        frame(60.0, 24.0, 200.0, 20.0),
    );
    bar
}

#[test]
fn focused_takes_the_focused_window_the_apps_windows_in_front_and_its_menu_bar() {
    let mut fake = Fake::new();
    let app = fake.app(100, "Finder");
    let other = fake.app(200, "Notes");
    let front = fake.window(app, "Front", frame(0.0, 0.0, 300.0, 300.0));
    fake.window(other, "Notes", frame(10.0, 10.0, 300.0, 300.0));
    let focused = fake.window(app, "Focused", frame(20.0, 20.0, 300.0, 300.0));
    fake.window(app, "Behind", frame(30.0, 30.0, 300.0, 300.0));
    let field = fake.control(
        focused,
        "AXTextField",
        "Search",
        frame(30.0, 30.0, 100.0, 20.0),
    );
    fake.set_value(field, attribute::WINDOW, Value::Element(focused));
    fake.elements[field].settable.insert(attribute::VALUE);
    fake.elements[field].settable.insert(attribute::FOCUSED);
    let find = fake.control(front, "AXTextField", "Find", frame(10.0, 10.0, 100.0, 20.0));
    fake.elements[find]
        .settable
        .extend([attribute::VALUE, attribute::FOCUSED]);
    menu_bar(&mut fake, app);
    fake.focus(Some(app), Some(field));
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Focused);
    assert_eq!(tree.scope, Scope::Focused);
    let names: Vec<_> = roots(&tree).into_iter().map(|(_, name)| name).collect();
    assert_eq!(names, ["Front", "Focused", ""], "{names:?}");
    assert_eq!(roots(&tree)[2].0, "AXMenuBar");
    assert!(named(&tree, "Search").states.contains(&State::Focused));
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "New Window"),
        "a closed menu"
    );

    // A window in front of the focused one is a popup, where setValue does not focus first.
    let in_front = named(&tree, "Find").reference.clone();
    ax.act(&in_front, Action::SetValue, Some("mg04")).unwrap();
    assert_eq!(
        ax.fake().set,
        [(find, attribute::VALUE, Setting::Text("mg04".into()))]
    );
    ax.fake().set.clear();
    let focused = named(&tree, "Search").reference.clone();
    ax.act(&focused, Action::SetValue, Some("mg04")).unwrap();
    assert_eq!(
        ax.fake().set,
        [
            (field, attribute::FOCUSED, Setting::Flag(true)),
            (field, attribute::VALUE, Setting::Text("mg04".into()))
        ]
    );
}

#[test]
fn the_menu_bar_comes_first_while_its_menu_is_open() {
    let (mut fake, app, _) = finder();
    let bar = menu_bar(&mut fake, app);
    let file = fake.elements[bar].children[0];
    fake.set_value(file, attribute::SELECTED, Value::Flag(true));
    fake.windows.insert(
        0,
        CgWindow {
            pid: 100,
            layer: POP_UP_MENU_LEVEL,
            frame: frame(60.0, 24.0, 200.0, 300.0),
            owner: "Finder".into(),
        },
    );
    let mut ax = Ax::new(fake);
    for scope in [Scope::Focused, Scope::Screen] {
        let tree = ax.read(scope);
        assert_eq!(roots(&tree)[0].0, "AXMenuBar", "{scope:?}");
        named(&tree, "New Window");
    }
}

#[test]
fn screen_ends_with_the_menu_bar_and_the_dock() {
    let (mut fake, app, _) = finder();
    menu_bar(&mut fake, app);
    let dock = fake.app(300, "Dock");
    let list = fake.control(dock, "AXList", "Dock", frame(400.0, 850.0, 600.0, 50.0));
    let item = fake.control(
        list,
        "AXDockItem",
        "Safari",
        frame(410.0, 850.0, 40.0, 40.0),
    );
    fake.set_value(
        item,
        attribute::SUBROLE,
        Value::Text("AXApplicationDockItem".into()),
    );
    fake.windows.push(CgWindow {
        pid: 300,
        layer: 20,
        frame: frame(400.0, 850.0, 600.0, 50.0),
        owner: "Dock".into(),
    });
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let natives: Vec<_> = roots(&tree).into_iter().map(|(native, _)| native).collect();
    assert_eq!(
        natives,
        ["AXWindow:AXStandardWindow", "AXMenuBar", "AXList"]
    );
    assert_eq!(named(&tree, "Safari").role, Role::Button);
}

#[test]
fn no_focused_app_takes_the_screen() {
    let (mut fake, _, _) = finder();
    fake.focus(None, None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Focused);
    assert_eq!(tree.scope, Scope::Screen);
    named(&tree, "MG04");
}

#[test]
fn a_focused_app_that_does_not_answer_is_the_front_windows_owner() {
    let (mut fake, _, _) = finder();
    fake.hung.insert(0);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Focused);
    assert_eq!(tree.scope, Scope::Focused);
    assert_eq!(tree.elements.len(), 1);
    let window = &tree.elements[0];
    assert_eq!(window.states, [State::Unresponsive]);
    assert_eq!(window.app.as_deref(), Some("Finder"));
    assert_eq!(window.bounds, Some([200, 200, 1600, 1000]));
    assert!(window.cut);
}

#[test]
fn an_app_that_does_not_answer_is_unresponsive_with_its_windows() {
    let (mut fake, _, _) = finder();
    let hung = fake.app(200, "Hang");
    fake.window(hung, "Hung", frame(500.0, 100.0, 300.0, 200.0));
    fake.hung.insert(200);
    let mut ax = Ax::new(fake);
    let started = ax.fake().clock;
    let tree = ax.read(Scope::Screen);
    let window = tree
        .elements
        .iter()
        .find(|element| element.app.as_deref() == Some("Hang"))
        .unwrap();
    assert_eq!(
        (window.name.as_str(), window.states.as_slice()),
        ("", &[State::Unresponsive][..])
    );
    assert_eq!(window.bounds, Some([1000, 200, 600, 400]));
    named(&tree, "Share");
    let elapsed = ax.fake().clock - started;
    assert!(
        elapsed < Duration::from_millis(400),
        "the probe's quarter of a second: {elapsed:?}"
    );
}

#[test]
fn windows_of_another_user_are_denied_and_never_messaged() {
    let (mut fake, _, _) = finder();
    let other = fake.app(400, "Installer");
    let window = fake.window(other, "Installer", frame(200.0, 200.0, 400.0, 300.0));
    let field = fake.control(
        window,
        "AXTextField",
        "Password",
        frame(220.0, 220.0, 100.0, 20.0),
    );
    fake.focus(Some(other), Some(field));
    fake.users.insert(400, 0);
    fake.windows.rotate_right(1);
    let mut ax = Ax::new(fake);
    for scope in [Scope::Screen, Scope::Focused] {
        let tree = ax.read(scope);
        let window = &tree.elements[0];
        assert_eq!(window.states, [State::Denied], "{scope:?}");
        assert_eq!(window.app.as_deref(), Some("Installer"));
        assert_eq!(window.bounds, Some([400, 400, 800, 600]));
        assert!(!ax.fake().messaged.contains(&400), "{scope:?}");
    }
    assert_eq!(ax.read(Scope::Focused).elements.len(), 1, "only its window");

    // A subtree read while it has the focus does not ask it what is focused.
    let mut ax = Ax::new(finder().0);
    let tree = ax.read(Scope::Focused);
    let share = named(&tree, "Share").reference.clone();
    let other = ax.fake().app(400, "Installer");
    ax.fake().users.insert(400, 0);
    ax.fake().focus(Some(other), None);
    let mut subtree = params(Scope::Element);
    subtree.reference = Some(share);
    let tree = ax.tree(&subtree).unwrap();
    assert_eq!(tree.elements[0].name, "Share");
    assert!(!ax.fake().messaged.contains(&400));
}

#[test]
fn the_lock_screen_answers_locked() {
    let mut ax = Ax::new(finder().0);
    let lock = CgWindow {
        pid: 90,
        layer: SHIELDING,
        frame: frame(0.0, 0.0, 1440.0, 900.0),
        owner: "loginwindow".into(),
    };
    let share = named(&ax.read(Scope::Screen), "Share").reference.clone();
    ax.fake().windows.insert(0, lock);
    ax.fake().messaged.clear();
    let mut subtree = params(Scope::Element);
    subtree.reference = Some(share.clone());
    for asked in [params(Scope::Focused), params(Scope::Screen), subtree] {
        let locked = ax.tree(&asked).unwrap_err();
        assert_eq!(locked.code, RpcError::NOT_SIGNED_IN, "{:?}", asked.scope);
        assert_eq!(locked.message, "osmates's screen is locked");
        assert_eq!(
            locked.data,
            Some(serde_json::json!({ "user": "osmates", "locked": true }))
        );
    }
    for (action, value) in [(Action::Invoke, None), (Action::SetValue, Some("x"))] {
        let locked = ax.act(&share, action, value).unwrap_err();
        assert_eq!(locked.code, RpcError::NOT_SIGNED_IN, "{action:?}");
    }
    assert!(ax.fake().messaged.is_empty(), "nothing behind the lock");
    assert!(ax.fake().performed.is_empty());

    // A smaller loginwindow window, as its own alerts, is no lock.
    ax.fake().windows[0].frame = frame(500.0, 300.0, 400.0, 200.0);
    named(&ax.read(Scope::Focused), "MG04");
    assert!(ax.act(&share, Action::Invoke, None).is_ok());
    assert!(!locked_screen(&[], (1440.0, 900.0)));
}

fn locked_screen(windows: &[CgWindow], points: (f64, f64)) -> bool {
    locked(windows, points, SHIELDING)
}

#[test]
fn a_window_with_a_sheet_is_blocked_and_walked() {
    let mut fake = Fake::new();
    let app = fake.app(100, "TextEdit");
    let behind = fake.window(app, "Behind", frame(300.0, 300.0, 300.0, 300.0));
    let window = fake.window(app, "Untitled", frame(0.0, 0.0, 600.0, 400.0));
    fake.windows.reverse();
    let sheet = fake.control(window, "AXSheet", "Save", frame(100.0, 30.0, 400.0, 200.0));
    fake.control(sheet, "AXButton", "Cancel", frame(110.0, 40.0, 60.0, 20.0));
    fake.control(
        window,
        "AXTextArea",
        "Document",
        frame(0.0, 30.0, 600.0, 370.0),
    );
    let modal = fake.window(app, "Modal", frame(800.0, 100.0, 200.0, 100.0));
    fake.set_value(modal, attribute::MODAL, Value::Flag(true));
    fake.windows.rotate_right(1);
    fake.focus(Some(app), None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    assert_eq!(named(&tree, "Modal").role, Role::Dialog);
    let untitled = named(&tree, "Untitled");
    assert!(untitled.states.contains(&State::Blocked), "{untitled:?}");
    named(&tree, "Document");
    assert_eq!(named(&tree, "Save").role, Role::Dialog);
    named(&tree, "Cancel");
    assert!(
        named(&tree, "Behind").states.contains(&State::Blocked),
        "behind a modal window"
    );
    let _ = behind;
}

// A Finder list in a scroll area: rows above and below its frame are clipped.
fn scrolled() -> (Fake, usize) {
    let mut fake = Fake::new();
    let app = fake.app(100, "Finder");
    let window = fake.window(app, "MG04", frame(0.0, 0.0, 800.0, 600.0));
    let scroll = fake.control(window, "AXScrollArea", "", frame(0.0, 100.0, 800.0, 200.0));
    let table = fake.control(scroll, "AXTable", "files", frame(0.0, 0.0, 800.0, 2000.0));
    let mut rows = Vec::new();
    for index in 0..20 {
        let row = fake.control(
            table,
            "AXRow",
            "",
            frame(0.0, 20.0 * index as f64, 800.0, 20.0),
        );
        let text = fake.control(
            row,
            "AXStaticText",
            "",
            frame(20.0, 20.0 * index as f64, 300.0, 20.0),
        );
        fake.set_value(
            text,
            attribute::VALUE,
            Value::Text(format!("mg04 {index:02}.txt")),
        );
        rows.push(row);
    }
    let column = fake.control(table, "AXColumn", "Name", frame(0.0, 0.0, 300.0, 2000.0));
    fake.control(
        column,
        "AXStaticText",
        "column text",
        frame(0.0, 0.0, 10.0, 10.0),
    );
    fake.list(table, attribute::ROWS, rows.clone());
    fake.focus(Some(app), None);
    (fake, table)
}

#[test]
fn rows_outside_their_scroll_area_are_left_out_unless_asked() {
    let (mut fake, table) = scrolled();
    let rows = fake.elements[table].children[..20].to_vec();
    fake.list(table, attribute::VISIBLE_ROWS, rows);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let names: Vec<_> = tree
        .elements
        .iter()
        .filter(|element| element.role == Role::Row)
        .map(|element| element.name.as_str())
        .collect();
    // Rows 5 to 14 lie in the scroll area's 100 to 300 points.
    assert_eq!(names.first(), Some(&"mg04 05.txt"), "{names:?}");
    assert_eq!(names.last(), Some(&"mg04 14.txt"));
    let mut offscreen = params(Scope::Screen);
    offscreen.offscreen = true;
    let tree = ax.tree(&offscreen).unwrap();
    let first = named(&tree, "mg04 00.txt");
    assert!(first.states.contains(&State::Offscreen));
}

#[test]
fn a_table_walks_its_visible_rows_and_no_columns() {
    let (mut fake, table) = scrolled();
    let rows = fake.elements[table].children[5..15].to_vec();
    fake.list(table, attribute::VISIBLE_ROWS, rows);
    let header = fake.add(Some(table), 100, "AXGroup", &[]);
    fake.control(header, "AXButton", "Name", frame(0.0, 100.0, 300.0, 20.0));
    fake.set_value(table, attribute::HEADER, Value::Element(header));
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let rows = tree
        .elements
        .iter()
        .filter(|element| element.role == Role::Row)
        .count();
    assert_eq!(rows, 10);
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "column text")
    );
    assert_eq!(
        named(&tree, "Name").role,
        Role::Button,
        "the header is walked"
    );
    let mut offscreen = params(Scope::Screen);
    offscreen.offscreen = true;
    let tree = ax.tree(&offscreen).unwrap();
    assert_eq!(
        tree.elements
            .iter()
            .filter(|element| element.role == Role::Row)
            .count(),
        20,
        "AXRows with offscreen"
    );
}

#[test]
fn a_closed_menu_is_offscreen() {
    let (mut fake, app, _) = finder();
    menu_bar(&mut fake, app);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    named(&tree, "File");
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "New Window")
    );
    let mut offscreen = params(Scope::Screen);
    offscreen.offscreen = true;
    let tree = ax.tree(&offscreen).unwrap();
    assert!(
        named(&tree, "New Window")
            .states
            .contains(&State::Offscreen)
    );
}

#[test]
fn children_come_in_chunks_within_the_budget() {
    let mut fake = Fake::new();
    let app = fake.app(100, "Finder");
    let window = fake.window(app, "Many", frame(0.0, 0.0, 800.0, 600.0));
    for index in 0..150 {
        fake.control(
            window,
            "AXButton",
            &format!("button {index}"),
            frame(1.0, 1.0, 10.0, 10.0),
        );
    }
    fake.focus(Some(app), None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    assert_eq!(tree.listed, 151);
    let window_chunks: Vec<_> = ax
        .fake()
        .chunks
        .iter()
        .filter(|(element, _, _)| *element == window)
        .map(|(_, start, most)| (*start, *most))
        .collect();
    assert_eq!(window_chunks, [(0, 64), (64, 64), (128, 64)]);
    ax.fake().chunks.clear();
    let mut small = params(Scope::Screen);
    small.max_elements = 10;
    let tree = ax.tree(&small).unwrap();
    assert_eq!(tree.truncated, Some(Truncation::Elements));
    assert!(
        ax.fake().chunks.iter().all(|(_, _, most)| *most <= 10),
        "{:?}",
        ax.fake().chunks
    );
}

#[test]
fn a_cannot_complete_marks_the_element_unresponsive_and_walks_on() {
    let (mut fake, _, window) = finder();
    let group = fake.control(window, "AXGroup", "Busy", frame(200.0, 200.0, 100.0, 100.0));
    fake.control(group, "AXButton", "Inside", frame(210.0, 210.0, 20.0, 20.0));
    fake.control(window, "AXButton", "After", frame(300.0, 300.0, 20.0, 20.0));
    fake.busy_children.insert(group);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let busy = named(&tree, "Busy");
    assert!(
        busy.states.contains(&State::Unresponsive) && busy.cut,
        "{busy:?}"
    );
    assert!(!tree.elements.iter().any(|element| element.name == "Inside"));
    named(&tree, "After");
    assert_eq!(tree.truncated, None);
}

#[test]
fn a_timeout_at_the_deadline_cuts_without_blaming_the_app() {
    let (mut fake, _, window) = finder();
    let group = fake.control(window, "AXGroup", "Slow", frame(200.0, 200.0, 100.0, 100.0));
    fake.control(group, "AXButton", "Inside", frame(210.0, 210.0, 20.0, 20.0));
    fake.busy_children.insert(group);
    fake.per_call = Duration::from_millis(100);
    let mut ax = Ax::new(fake);
    let mut short = params(Scope::Screen);
    short.timeout_ms = 2000;
    let tree = ax.tree(&short).unwrap();
    assert_eq!(tree.truncated, Some(Truncation::Time));
    assert!(
        tree.elements
            .iter()
            .all(|element| !element.states.contains(&State::Unresponsive)),
        "{tree:#?}"
    );
}

#[test]
fn api_disabled_mid_walk_answers_32011() {
    let (mut fake, _, window) = finder();
    fake.failing.insert(window, error::API_DISABLED);
    let mut ax = Ax::new(fake);
    let refused = ax.tree(&params(Scope::Screen)).unwrap_err();
    assert_eq!(refused.code, -32011);
    assert_eq!(
        refused.data,
        Some(serde_json::json!({ "permission": "accessibility" }))
    );
    ax.fake().disabled = true;
    assert_eq!(ax.tree(&params(Scope::Focused)).unwrap_err().code, -32011);
}

#[test]
fn only_the_global_timeout_is_set() {
    let (fake, _, _) = finder();
    let mut ax = Ax::new(fake);
    ax.read(Scope::Screen);
    let timeouts = ax.fake().timeouts.clone();
    assert_eq!(
        timeouts[0], 0.25,
        "the focused app is asked with the probe's time"
    );
    assert!(timeouts.contains(&0.25));
    assert!(
        timeouts.contains(&2.0),
        "then the time left, at most two seconds"
    );
    assert!(
        timeouts
            .iter()
            .all(|seconds| (0.001..=2.0).contains(seconds))
    );
}

#[test]
fn the_time_left_is_clamped_to_a_millisecond_and_two_seconds() {
    assert_eq!(timeout(Duration::ZERO), 0.001);
    assert_eq!(timeout(Duration::from_micros(10)), 0.001);
    assert_eq!(timeout(Duration::from_millis(300)), 0.3);
    assert_eq!(timeout(Duration::from_secs(5)), 2.0);
}

#[test]
fn boxes_use_the_native_modes_pixels_per_point() {
    let native = |width, height| Mode {
        width,
        height,
        native: true,
    };
    let scaled = |width, height| Mode {
        width,
        height,
        native: false,
    };
    let default = Screen {
        points: (1440.0, 900.0),
        modes: vec![native(2880, 1800), scaled(1440, 900)],
        current: (2880, 1800),
    };
    assert_eq!(pixels(&default), (2.0, (2880, 1800)));
    // A scaled mode draws 1680 x 1050 points on the same panel, which VZ shows and the screenshot takes.
    let more_space = Screen {
        points: (1680.0, 1050.0),
        modes: vec![scaled(3360, 2100), native(2880, 1800)],
        current: (3360, 2100),
    };
    let (scale, size) = pixels(&more_space);
    assert_eq!(size, (2880, 1800));
    assert!((scale - 2880.0 / 1680.0).abs() < 1e-9);
    let resized = Screen {
        points: (800.0, 500.0),
        modes: vec![native(1600, 1000)],
        current: (1600, 1000),
    };
    assert_eq!(pixels(&resized), (2.0, (1600, 1000)));
    assert_eq!(
        to_pixels(frame(10.25, 20.5, 100.0, 30.3), 2.0),
        Rect {
            left: 20,
            top: 41,
            right: 221,
            bottom: 102
        },
        "rounded outward"
    );

    let (mut fake, _, _) = finder();
    fake.screen = more_space;
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let display = tree.display.unwrap();
    assert_eq!((display.width, display.height), (2880, 1800));
    let [x, y, width, height] = named(&tree, "MG04").bounds.unwrap();
    assert_eq!((x, y), (171, 171));
    assert_eq!((width, height), (1372, 858));
}

#[test]
fn without_a_native_mode_the_current_mode_counts() {
    let screen = Screen {
        points: (1600.0, 1000.0),
        modes: vec![Mode {
            width: 1600,
            height: 1000,
            native: false,
        }],
        current: (1600, 1000),
    };
    assert_eq!(pixels(&screen), (1.0, (1600, 1000)));
}

#[test]
fn values_and_states_follow_the_ax_types() {
    let (mut fake, _, window) = finder();
    let field = fake.control(
        window,
        "AXTextField",
        "Name",
        frame(110.0, 110.0, 100.0, 20.0),
    );
    fake.set_value(
        field,
        attribute::VALUE,
        Value::Text("mg04 alpha.txt".into()),
    );
    fake.elements[field]
        .settable
        .extend([attribute::VALUE, attribute::FOCUSED]);
    let label = fake.control(
        window,
        "AXTextField",
        "Label",
        frame(110.0, 140.0, 100.0, 20.0),
    );
    fake.set_value(label, attribute::VALUE, Value::Text("read only".into()));
    let slider = fake.control(
        window,
        "AXSlider",
        "Volume",
        frame(110.0, 170.0, 100.0, 20.0),
    );
    for (name, value) in [
        (attribute::VALUE, 40.0),
        (attribute::MIN_VALUE, 0.0),
        (attribute::MAX_VALUE, 100.0),
    ] {
        fake.set_value(slider, name, Value::Number(value));
    }
    fake.elements[slider].settable.insert(attribute::VALUE);
    let check = fake.control(
        window,
        "AXCheckBox",
        "Show all",
        frame(110.0, 200.0, 100.0, 20.0),
    );
    fake.set_value(check, attribute::VALUE, Value::Number(1.0));
    let mixed = fake.control(
        window,
        "AXCheckBox",
        "Some",
        frame(110.0, 230.0, 100.0, 20.0),
    );
    fake.set_value(mixed, attribute::VALUE, Value::Number(2.0));
    let switch = fake.control(
        window,
        "AXCheckBox",
        "Wi-Fi",
        frame(110.0, 260.0, 100.0, 20.0),
    );
    fake.set_value(switch, attribute::SUBROLE, Value::Text("AXSwitch".into()));
    fake.set_value(switch, attribute::VALUE, Value::Number(0.0));
    let triangle = fake.control(
        window,
        "AXDisclosureTriangle",
        "More",
        frame(110.0, 290.0, 20.0, 20.0),
    );
    fake.set_value(triangle, attribute::EXPANDED, Value::Flag(false));
    let link = fake.control(window, "AXLink", "Docs", frame(110.0, 320.0, 100.0, 20.0));
    fake.set_value(
        link,
        attribute::VALUE,
        Value::Url("/Users/osmates/docs".into()),
    );
    let off = fake.control(
        window,
        "AXButton",
        "Apply",
        frame(110.0, 350.0, 100.0, 20.0),
    );
    fake.set_value(off, attribute::ENABLED, Value::Flag(false));
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let name_field = named(&tree, "Name");
    assert_eq!(name_field.value.as_deref(), Some("mg04 alpha.txt"));
    assert!(name_field.actions.contains(&Action::SetValue));
    assert!(name_field.states.contains(&State::Focusable));
    let read_only = named(&tree, "Label");
    assert!(read_only.states.contains(&State::ReadOnly));
    assert!(!read_only.actions.contains(&Action::SetValue));
    let volume = named(&tree, "Volume");
    assert_eq!(
        (volume.role, volume.value.as_deref()),
        (Role::Slider, Some("40"))
    );
    assert!(volume.actions.contains(&Action::SetValue));
    let show_all = named(&tree, "Show all");
    assert_eq!(show_all.value, None);
    assert!(show_all.states.contains(&State::Checked));
    assert!(named(&tree, "Some").states.contains(&State::Mixed));
    let wifi = named(&tree, "Wi-Fi");
    assert_eq!(wifi.role, Role::Switch);
    assert!(!wifi.states.contains(&State::Checked));
    assert!(named(&tree, "More").states.contains(&State::Collapsed));
    assert_eq!(
        named(&tree, "Docs").value.as_deref(),
        Some("/Users/osmates/docs")
    );
    assert!(named(&tree, "Apply").states.contains(&State::Disabled));
}

#[test]
fn a_secure_field_never_has_a_value() {
    let (mut fake, _, window) = finder();
    let secret = fake.control(
        window,
        "AXTextField",
        "Password",
        frame(110.0, 110.0, 100.0, 20.0),
    );
    fake.set_value(
        secret,
        attribute::SUBROLE,
        Value::Text("AXSecureTextField".into()),
    );
    fake.set_value(secret, attribute::VALUE, Value::Text("hunter2".into()));
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let password = named(&tree, "Password");
    assert_eq!(password.value, None);
    assert!(password.states.contains(&State::Password));
    assert_eq!(password.native, "AXTextField:AXSecureTextField");
}

// The value comes with the element's one read, cut as ADR-0058 cuts.
#[test]
fn a_long_text_is_cut_as_adr_0058_cuts() {
    let (mut fake, _, window) = finder();
    let area = fake.control(
        window,
        "AXTextArea",
        "Notes",
        frame(110.0, 110.0, 300.0, 200.0),
    );
    fake.set_value(area, attribute::VALUE, Value::Text("é".repeat(3000)));
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let notes = named(&tree, "Notes");
    assert_eq!(
        notes.value.as_ref().map(|value| value.chars().count()),
        Some(1024)
    );
    assert!(notes.value_cut);
}

#[test]
fn app_names_come_from_the_bundle_folder() {
    assert_eq!(
        app_name("/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder"),
        "Finder"
    );
    assert_eq!(
        app_name("/System/Applications/System Settings.app/Contents/MacOS/System Settings"),
        "System Settings"
    );
    assert_eq!(
        app_name(
            "/Applications/Tool.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper (GPU)"
        ),
        "Helper"
    );
    assert_eq!(app_name("/usr/libexec/sharingd"), "sharingd");
}

// An element of each kind in Finder's window, read once, with its ref.
fn acting(build: impl FnOnce(&mut Fake, usize) -> usize) -> (Ax, String, usize) {
    let (mut fake, _, window) = finder();
    let element = build(&mut fake, window);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let found = tree
        .elements
        .iter()
        .find(|listed| listed.name == "target")
        .unwrap_or_else(|| panic!("{tree:#?}"));
    (ax, found.reference.clone(), element)
}

fn target(fake: &mut Fake, parent: usize, role_name: &str) -> usize {
    fake.control(
        parent,
        role_name,
        "target",
        frame(110.0, 110.0, 100.0, 20.0),
    )
}

#[test]
fn invoke_presses_else_selects_else_discloses_else_picks() {
    let detail = |actions: &[&str], settable: Settable| Detail {
        role: "AXRow".into(),
        actions: actions.iter().map(|name| name.to_string()).collect(),
        settable,
        disclosing: Some(false),
        ..Default::default()
    };
    let none = Container::default();
    let every = Settable {
        selected: true,
        disclosing: true,
        ..Default::default()
    };
    let call = |detail: &Detail| choose(Action::Invoke, detail, None, || none);
    assert_eq!(
        call(&detail(&[action::PRESS, action::PICK], every)),
        Ok((Call::Perform(action::PRESS), Pattern::Invoke))
    );
    assert_eq!(
        call(&detail(&[action::PICK], every)),
        Ok((Call::Set(attribute::SELECTED, true), Pattern::SelectionItem))
    );
    let disclose = Settable {
        disclosing: true,
        ..Default::default()
    };
    assert_eq!(
        call(&detail(&[action::PICK], disclose)),
        Ok((
            Call::Set(attribute::DISCLOSING, true),
            Pattern::ExpandCollapse
        ))
    );
    let open = Detail {
        disclosing: Some(true),
        ..detail(&[], disclose)
    };
    assert_eq!(
        call(&open),
        Ok((
            Call::Set(attribute::DISCLOSING, false),
            Pattern::ExpandCollapse
        )),
        "what is expanded collapses"
    );
    assert_eq!(
        call(&detail(
            &[action::PICK, action::CONFIRM],
            Settable::default()
        )),
        Ok((Call::Perform(action::PICK), Pattern::Invoke))
    );
    assert_eq!(
        call(&detail(&[action::CONFIRM], Settable::default())),
        Ok((Call::Perform(action::CONFIRM), Pattern::Invoke))
    );
    assert_eq!(
        call(&detail(&[], Settable::default())),
        Err(Refusal::Unsuitable)
    );

    let (mut ax, reference, element) = acting(|fake, window| {
        let button = target(fake, window, "AXButton");
        fake.elements[button].actions = vec![action::PRESS.into()];
        button
    });
    let result = ax.act(&reference, Action::Invoke, None).unwrap();
    assert_eq!(
        (result.pattern, result.answered, result.effect),
        (Pattern::Invoke, true, Effect::Unknown)
    );
    assert_eq!(ax.fake().performed, [(element, action::PRESS.to_string())]);
}

#[test]
fn toggle_presses_only_checkboxes_switches_and_radios() {
    let detail = |role: &str, parent| Detail {
        role: role.into(),
        actions: vec![action::PRESS.into()],
        parent,
        ..Default::default()
    };
    for role_name in ["AXCheckBox", "AXRadioButton"] {
        assert_eq!(
            choose(
                Action::Toggle,
                &detail(role_name, Parent::Other),
                None,
                Container::default
            ),
            Ok((Call::Perform(action::PRESS), Pattern::Toggle))
        );
    }
    for (role_name, parent) in [
        ("AXButton", Parent::Other),
        ("AXRadioButton", Parent::TabGroup),
    ] {
        assert_eq!(
            choose(
                Action::Toggle,
                &detail(role_name, parent),
                None,
                Container::default
            ),
            Err(Refusal::Unsuitable),
            "{role_name}"
        );
    }
    let (mut ax, reference, element) = acting(|fake, window| {
        let switch = target(fake, window, "AXCheckBox");
        fake.set_value(switch, attribute::SUBROLE, Value::Text("AXSwitch".into()));
        fake.set_value(switch, attribute::VALUE, Value::Number(0.0));
        fake.elements[switch].actions = vec![action::PRESS.into()];
        switch
    });
    let toggled = ax.act(&reference, Action::Toggle, None).unwrap();
    assert_eq!(toggled.pattern, Pattern::Toggle);
    assert_eq!(ax.fake().performed, [(element, action::PRESS.to_string())]);
    assert_eq!(toggled.element.unwrap().role, Role::Switch);
}

#[test]
fn select_sets_selected_else_the_containers_selection() {
    let row = |parent, settable| Detail {
        role: "AXRow".into(),
        parent,
        settable,
        ..Default::default()
    };
    let selectable = Settable {
        selected: true,
        ..Default::default()
    };
    let rows = Container {
        rows: true,
        children: false,
    };
    let children = Container {
        rows: false,
        children: true,
    };
    assert_eq!(
        choose(
            Action::Select,
            &row(Parent::Outline, selectable),
            None,
            || rows
        ),
        Ok((Call::Set(attribute::SELECTED, true), Pattern::SelectionItem))
    );
    assert_eq!(
        choose(
            Action::Select,
            &row(Parent::Outline, Settable::default()),
            None,
            || rows
        ),
        Ok((
            Call::SelectIn(attribute::SELECTED_ROWS),
            Pattern::SelectionItem
        ))
    );
    let item = Detail {
        role: "AXGroup".into(),
        ..row(Parent::List, Settable::default())
    };
    assert_eq!(
        choose(Action::Select, &item, None, || children),
        Ok((
            Call::SelectIn(attribute::SELECTED_CHILDREN),
            Pattern::SelectionItem
        ))
    );
    assert_eq!(
        choose(
            Action::Select,
            &row(Parent::Table, Settable::default()),
            None,
            Container::default
        ),
        Err(Refusal::Unsuitable)
    );
    let tab = Detail {
        role: "AXRadioButton".into(),
        parent: Parent::TabGroup,
        actions: vec![action::PRESS.into()],
        ..Default::default()
    };
    assert_eq!(
        choose(Action::Select, &tab, None, Container::default),
        Ok((Call::Perform(action::PRESS), Pattern::SelectionItem))
    );

    // System Settings' sidebar: the outline takes the row as its selection.
    let mut fake = Fake::new();
    let app = fake.app(100, "System Settings");
    let window = fake.window(app, "Settings", frame(0.0, 0.0, 800.0, 600.0));
    let outline = fake.control(
        window,
        "AXOutline",
        "Sidebar",
        frame(0.0, 50.0, 200.0, 500.0),
    );
    fake.elements[outline]
        .settable
        .insert(attribute::SELECTED_ROWS);
    let row = fake.control(
        outline,
        "AXRow",
        "Appearance",
        frame(0.0, 60.0, 200.0, 30.0),
    );
    fake.set_value(row, attribute::SELECTED, Value::Flag(false));
    fake.list(outline, attribute::VISIBLE_ROWS, vec![row]);
    fake.focus(Some(app), None);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let listed = named(&tree, "Appearance");
    assert_eq!(listed.role, Role::Treeitem);
    assert!(listed.actions.contains(&Action::Invoke) && listed.actions.contains(&Action::Select));
    let reference = listed.reference.clone();
    let result = ax.act(&reference, Action::Invoke, None).unwrap();
    assert_eq!(result.pattern, Pattern::SelectionItem);
    assert_eq!(
        ax.fake().set,
        [(
            outline,
            attribute::SELECTED_ROWS,
            Setting::Elements(vec![row])
        )]
    );
}

#[test]
fn expand_shows_a_pop_up_menu_and_collapse_cancels_an_open_one() {
    let popup = Detail {
        role: "AXPopUpButton".into(),
        actions: vec![action::PRESS.into(), action::SHOW_MENU.into()],
        ..Default::default()
    };
    assert_eq!(
        choose(Action::Expand, &popup, None, Container::default),
        Ok((Call::Perform(action::SHOW_MENU), Pattern::ExpandCollapse))
    );
    let item = Detail {
        role: "AXMenuBarItem".into(),
        actions: vec![action::PRESS.into(), action::CANCEL.into()],
        ..Default::default()
    };
    assert_eq!(
        choose(Action::Expand, &item, None, Container::default),
        Ok((Call::Perform(action::PRESS), Pattern::ExpandCollapse))
    );
    let menu = Detail {
        role: "AXMenu".into(),
        actions: vec![action::CANCEL.into()],
        ..Default::default()
    };
    assert_eq!(
        choose(Action::Collapse, &menu, None, Container::default),
        Ok((Call::Perform(action::CANCEL), Pattern::ExpandCollapse))
    );
    assert_eq!(takes(&menu), [Action::Collapse]);
    let row = Detail {
        role: "AXRow".into(),
        settable: Settable {
            disclosing: true,
            ..Default::default()
        },
        disclosing: Some(false),
        ..Default::default()
    };
    assert_eq!(
        choose(Action::Expand, &row, None, Container::default),
        Ok((
            Call::Set(attribute::DISCLOSING, true),
            Pattern::ExpandCollapse
        ))
    );
    assert_eq!(
        choose(Action::Collapse, &row, None, Container::default),
        Ok((
            Call::Set(attribute::DISCLOSING, false),
            Pattern::ExpandCollapse
        ))
    );
}

#[test]
fn set_value_focuses_a_text_field_first_and_not_in_a_menu() {
    let (mut ax, reference, field) = acting(|fake, window| {
        let field = target(fake, window, "AXTextField");
        fake.set_value(
            field,
            attribute::SUBROLE,
            Value::Text("AXSearchField".into()),
        );
        fake.set_value(field, attribute::VALUE, Value::Text(String::new()));
        fake.elements[field]
            .settable
            .extend([attribute::VALUE, attribute::FOCUSED]);
        field
    });
    let result = ax
        .act(&reference, Action::SetValue, Some("Displays"))
        .unwrap();
    assert_eq!(
        (result.pattern, result.effect),
        (Pattern::Value, Effect::Changed)
    );
    assert_eq!(result.element.unwrap().value.as_deref(), Some("Displays"));
    assert_eq!(
        ax.fake().set,
        [
            (field, attribute::FOCUSED, Setting::Flag(true)),
            (field, attribute::VALUE, Setting::Text("Displays".into()))
        ]
    );

    let (mut fake, app, _) = finder();
    let menu = fake.control(app, "AXMenu", "", frame(300.0, 300.0, 200.0, 100.0));
    let field = target(&mut fake, menu, "AXTextField");
    fake.set_value(field, attribute::VALUE, Value::Text(String::new()));
    fake.elements[field]
        .settable
        .extend([attribute::VALUE, attribute::FOCUSED]);
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let reference = named(&tree, "target").reference.clone();
    ax.act(&reference, Action::SetValue, Some("x")).unwrap();
    assert_eq!(
        ax.fake().set,
        [(field, attribute::VALUE, Setting::Text("x".into()))],
        "focus would close the menu"
    );
}

#[test]
fn a_slider_takes_numbers_inside_its_range() {
    let (mut ax, reference, slider) = acting(|fake, window| {
        let slider = target(fake, window, "AXSlider");
        for (name, value) in [
            (attribute::VALUE, 40.0),
            (attribute::MIN_VALUE, 0.0),
            (attribute::MAX_VALUE, 100.0),
        ] {
            fake.set_value(slider, name, Value::Number(value));
        }
        fake.elements[slider].settable.insert(attribute::VALUE);
        slider
    });
    let set = ax.act(&reference, Action::SetValue, Some("75")).unwrap();
    assert_eq!(
        (set.pattern, set.effect),
        (Pattern::RangeValue, Effect::Changed)
    );
    assert_eq!(
        ax.fake().set,
        [(slider, attribute::VALUE, Setting::Number(75.0))]
    );
    let wrong = ax
        .act(&reference, Action::SetValue, Some("101"))
        .unwrap_err();
    assert_eq!(wrong.code, RpcError::INVALID_PARAMS);
    assert_eq!(
        wrong.message,
        "slider \"target\" takes a number from 0 to 100"
    );
    let wrong = ax
        .act(&reference, Action::SetValue, Some("loud"))
        .unwrap_err();
    assert_eq!(wrong.code, RpcError::INVALID_PARAMS);
}

#[test]
fn focus_raises_a_window_and_activates_its_app() {
    let (fake, app, window) = finder();
    let mut ax = Ax::new(fake);
    let tree = ax.read(Scope::Screen);
    let listed = named(&tree, "MG04");
    assert!(listed.actions.contains(&Action::Focus));
    let reference = listed.reference.clone();
    let result = ax.act(&reference, Action::Focus, None).unwrap();
    assert_eq!(result.pattern, Pattern::SetFocus);
    assert_eq!(ax.fake().performed, [(window, action::RAISE.to_string())]);
    assert_eq!(
        ax.fake().set,
        [
            (window, attribute::MAIN, Setting::Flag(true)),
            (app, attribute::FRONTMOST, Setting::Flag(true))
        ]
    );
}

#[test]
fn scroll_into_view_and_focus_make_their_ax_calls_and_a_fixed_field_is_read_only() {
    let (mut ax, reference, button) = acting(|fake, window| {
        let button = target(fake, window, "AXButton");
        fake.elements[button].actions = vec![action::SCROLL_TO_VISIBLE.into()];
        fake.elements[button].settable.insert(attribute::FOCUSED);
        button
    });
    let scrolled = ax.act(&reference, Action::ScrollIntoView, None).unwrap();
    assert_eq!(scrolled.pattern, Pattern::ScrollItem);
    assert_eq!(
        ax.fake().performed,
        [(button, action::SCROLL_TO_VISIBLE.to_string())]
    );
    let focused = ax.act(&reference, Action::Focus, None).unwrap();
    assert_eq!(focused.pattern, Pattern::SetFocus);
    assert_eq!(
        ax.fake().set,
        [(button, attribute::FOCUSED, Setting::Flag(true))]
    );

    let (mut ax, reference, _) = acting(|fake, window| {
        let button = target(fake, window, "AXButton");
        fake.elements[button].actions = vec![action::PRESS.into()];
        button
    });
    let refused = ax
        .act(&reference, Action::ScrollIntoView, None)
        .unwrap_err();
    assert_eq!(
        refused.message,
        "button \"target\" does not take that action; it takes invoke"
    );
    assert!(ax.fake().performed.is_empty());

    let (mut ax, reference, _) = acting(|fake, window| {
        let field = target(fake, window, "AXTextField");
        fake.set_value(field, attribute::VALUE, Value::Text("fixed".into()));
        field
    });
    let refused = ax.act(&reference, Action::SetValue, Some("x")).unwrap_err();
    assert_eq!(refused.message, "textbox \"target\" is read-only");
    assert!(ax.fake().set.is_empty());
}

#[test]
fn actions_report_adr_0058s_patterns() {
    let allowed = |action: Action| -> &'static [Pattern] {
        match action {
            Action::Invoke => &[
                Pattern::Invoke,
                Pattern::Toggle,
                Pattern::SelectionItem,
                Pattern::ExpandCollapse,
            ],
            Action::Toggle => &[Pattern::Toggle],
            Action::Expand | Action::Collapse => &[Pattern::ExpandCollapse],
            Action::Select => &[Pattern::SelectionItem],
            Action::SetValue => &[Pattern::Value, Pattern::RangeValue],
            Action::Focus => &[Pattern::SetFocus],
            Action::ScrollIntoView => &[Pattern::ScrollItem],
        }
    };
    let everything = Settable {
        value: true,
        selected: true,
        disclosing: true,
        expanded: true,
        focused: true,
    };
    let all_actions: Vec<String> = [
        action::PRESS,
        action::PICK,
        action::CONFIRM,
        action::CANCEL,
        action::RAISE,
        action::SHOW_MENU,
        action::SCROLL_TO_VISIBLE,
    ]
    .iter()
    .map(|name| name.to_string())
    .collect();
    for role_name in [
        "AXButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXPopUpButton",
        "AXMenuBarItem",
        "AXMenu",
        "AXRow",
        "AXTextField",
        "AXSlider",
        "AXWindow",
    ] {
        for parent in [
            Parent::Other,
            Parent::Outline,
            Parent::TabGroup,
            Parent::List,
        ] {
            for settable in [Settable::default(), everything] {
                for listed in [Vec::new(), all_actions.clone()] {
                    let detail = Detail {
                        role: role_name.into(),
                        actions: listed,
                        settable,
                        parent,
                        range: Some((0.0, 10.0)),
                        ..Default::default()
                    };
                    for action in [
                        Action::Invoke,
                        Action::Toggle,
                        Action::Expand,
                        Action::Collapse,
                        Action::Select,
                        Action::SetValue,
                        Action::Focus,
                        Action::ScrollIntoView,
                    ] {
                        if let Ok((call, pattern)) =
                            choose(action, &detail, Some("5"), || Container {
                                rows: true,
                                children: true,
                            })
                        {
                            assert!(
                                allowed(action).contains(&pattern),
                                "{role_name} {action:?} ran {call:?} as {pattern:?}"
                            );
                        }
                    }
                }
            }
        }
    }
}

#[test]
fn an_action_that_cannot_complete_is_not_answered() {
    let (mut ax, reference, element) = acting(|fake, window| {
        let button = target(fake, window, "AXButton");
        fake.elements[button].actions = vec![action::PRESS.into()];
        button
    });
    ax.fake().press_fails = Some(element);
    let result = ax.act(&reference, Action::Invoke, None).unwrap();
    assert_eq!((result.answered, result.effect), (false, Effect::Unknown));
}

#[test]
fn a_changed_role_or_name_is_stale() {
    let (mut ax, reference, element) = acting(|fake, window| {
        let button = target(fake, window, "AXButton");
        fake.elements[button].actions = vec![action::PRESS.into()];
        button
    });
    ax.fake()
        .set_value(element, attribute::TITLE, Value::Text("renamed".into()));
    let stale = ax.act(&reference, Action::Invoke, None).unwrap_err();
    assert_eq!(stale.code, RpcError::STALE);
    let (mut ax, reference, element) = acting(|fake, window| {
        let button = target(fake, window, "AXButton");
        fake.elements[button].actions = vec![action::PRESS.into()];
        button
    });
    ax.fake().set_value(
        element,
        attribute::SUBROLE,
        Value::Text("AXCloseButton".into()),
    );
    assert_eq!(
        ax.act(&reference, Action::Invoke, None).unwrap_err().code,
        RpcError::STALE
    );
}

#[test]
fn an_element_that_is_gone_is_stale() {
    let (mut ax, reference, element) = acting(|fake, window| target(fake, window, "AXButton"));
    ax.fake().gone.insert(element);
    let stale = ax.act(&reference, Action::Focus, None).unwrap_err();
    assert_eq!(stale.code, RpcError::STALE);
    assert_eq!(
        stale.message,
        format!("element {reference} is stale: it is gone")
    );
}

#[test]
fn a_disabled_element_names_what_it_takes() {
    let (mut ax, reference, _) = acting(|fake, window| {
        let button = target(fake, window, "AXButton");
        fake.elements[button].actions = vec![action::PRESS.into()];
        fake.set_value(button, attribute::ENABLED, Value::Flag(false));
        button
    });
    let refused = ax.act(&reference, Action::Invoke, None).unwrap_err();
    assert_eq!(refused.code, RpcError::SYSTEM_ERROR);
    assert_eq!(
        refused.message,
        "button \"target\" is disabled; it takes invoke"
    );
    let (mut ax, reference, _) = acting(|fake, window| target(fake, window, "AXStaticText"));
    let refused = ax.act(&reference, Action::Invoke, None).unwrap_err();
    assert_eq!(
        refused.message,
        "text \"target\" does not take that action; it takes no action"
    );
}
