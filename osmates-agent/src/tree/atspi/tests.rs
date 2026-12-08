use std::time::{Duration, Instant};

use super::fake::{FakeBus, Object, body, object, path};
use super::replies::{self, Body, signature};
use super::source::{Act, Acted, AtspiSource, Failure};
use super::*;
use crate::protocol::RpcError;
use crate::tree::refs::Refs;
use crate::tree::walk::{self, ActResult, Effect, Element, State, Tree, Truncation};
use crate::tree::{ActParams, Scope, TreeParams};

const EPOCH: &str = "00000000000000aa";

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

fn read(
    source: &mut AtspiSource<FakeBus>,
    refs: &mut Refs<source::Node>,
    params: &TreeParams,
) -> Tree {
    let arrived = source.bus().clock;
    walk::tree(source, refs, params, 0xaa, arrived).unwrap()
}

fn act(
    source: &mut AtspiSource<FakeBus>,
    refs: &mut Refs<source::Node>,
    reference: &str,
    action: Action,
    value: Option<&str>,
) -> Result<ActResult, RpcError> {
    let arrived = source.bus().clock;
    let params = ActParams {
        reference: reference.into(),
        action,
        value: value.map(str::to_string),
        timeout_ms: 5000,
        epoch: EPOCH.into(),
    };
    walk::act(source, refs, &params, 0xaa, arrived)
}

fn named<'a>(tree: &'a Tree, name: &str) -> &'a Element {
    tree.elements
        .iter()
        .find(|element| element.name == name)
        .unwrap_or_else(|| panic!("no element named {name}: {tree:#?}"))
}

fn focused(tree: &Tree) -> Vec<&str> {
    tree.elements
        .iter()
        .filter(|element| element.states.contains(&State::Focused))
        .map(|element| element.name.as_str())
        .collect()
}

fn with(mut object: Object, states: &[u32]) -> Object {
    for state in states {
        object.states = object.states.with(*state);
    }
    object
}

fn cell(name: &str, actions: &[&str]) -> Object {
    let mut cell = with(object(role::TABLE_CELL, name), &[state::SELECTABLE]);
    cell.interfaces.push(interface::ACTION);
    cell.actions = actions.iter().map(|name| name.to_string()).collect();
    cell
}

fn button(name: &str) -> Object {
    let mut button = with(object(role::PUSH_BUTTON, name), &[state::FOCUSABLE]);
    button.interfaces.push(interface::ACTION);
    button.actions = vec!["click".into()];
    button
}

// xfwm4's childless ACTIVE window, registered first, as on Xfce.
fn xfwm(bus: &mut FakeBus) -> usize {
    let app = bus.app("xfwm4", 900, "gtk", "3.24.49");
    let root = bus.apps[app].root;
    bus.add(root, with(object(role::WINDOW, ""), &[state::ACTIVE]));
    app
}

struct Thunar {
    app: usize,
    window: usize,
    table: usize,
    alpha: usize,
    beta: usize,
}

// Thunar's Detailed List: a GTK 3 tree view of two columns whose name column holds an icon and a text renderer.
fn thunar(bus: &mut FakeBus) -> Thunar {
    let app = bus.app("thunar", 1200, "gtk", "3.24.49");
    let window = bus.window(app, "work - Thunar", (0, 27, 650, 514));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut table = with(
        object(role::TABLE, ""),
        &[state::FOCUSABLE, state::MANAGES_DESCENDANTS],
    );
    table
        .interfaces
        .extend([interface::SELECTION, interface::TABLE]);
    table.extents = (0, 80, 650, 400);
    table.columns = 2;
    let table = bus.add(window, table);
    bus.add(table, object(role::TABLE_COLUMN_HEADER, "Name"));
    bus.add(table, object(role::TABLE_COLUMN_HEADER, "Size"));
    let mut rows = Vec::new();
    for (at, name) in ["alpha", "beta"].into_iter().enumerate() {
        let y = 100 + 25 * at as i32;
        let mut row = cell("", &["expand or contract", "edit", "activate"]);
        row.extents = (7, y, 166, 24);
        let row = bus.add(table, row);
        let mut icon = cell("", &[]);
        icon.extents = (7, y, 0, 24);
        bus.add(row, icon);
        let mut hidden = cell(name, &[]);
        hidden.extents = (7, y, 0, 24);
        bus.add(row, hidden);
        let mut text = cell(name, &[]);
        text.extents = (47, y, 130, 24);
        bus.add(row, text);
        let mut size = cell("4.0 KiB", &["expand or contract", "edit", "activate"]);
        size.extents = (180, y, 80, 24);
        bus.add(table, size);
        rows.push(row);
    }
    Thunar {
        app,
        window,
        table,
        alpha: rows[0],
        beta: rows[1],
    }
}

fn x11(bus: FakeBus) -> AtspiSource<FakeBus> {
    AtspiSource::new(bus, false)
}

fn raw(role: u32, states: &[u32]) -> Raw {
    Raw {
        role,
        states: states
            .iter()
            .fold(States::default(), |all, state| all.with(*state)),
        ..Raw::default()
    }
}

fn detail(raw: &Raw, actions: &[&str], toolkit: Toolkit) -> Detail {
    let mut detail = Detail::new(raw, Place::default(), toolkit);
    detail.actions = actions.iter().map(|name| name.to_string()).collect();
    detail
}

// Decision 6's table by AT-SPI's numbers (atspi-constants.h), so a wrong constant fails too; any value not listed is
// generic.
#[test]
fn roles_follow_the_table() {
    let place = Place::default();
    let role_of = |role: u32| super::role(&raw(role, &[]), &place);
    let table: [(Role, &[u32]); 37] = [
        (Role::Button, &[43, 62, 129]),
        (Role::Checkbox, &[7]),
        (Role::Switch, &[130]),
        (Role::Radio, &[44]),
        (Role::Menuitem, &[8, 35, 45, 59]),
        (Role::Menu, &[33, 41]),
        (Role::Menubar, &[34]),
        (Role::Combobox, &[11]),
        (Role::Textbox, &[40, 79]),
        (Role::Text, &[1, 29, 60, 61, 73, 77, 81, 105, 116, 122, 123]),
        (Role::Heading, &[83]),
        (Role::Img, &[3, 26, 27]),
        (Role::Listitem, &[13, 32]),
        (Role::Link, &[88]),
        (Role::List, &[30, 31, 98]),
        (Role::Tree, &[65, 66]),
        (Role::Treeitem, &[91]),
        (Role::Table, &[55]),
        (Role::Row, &[90]),
        (Role::Columnheader, &[10, 57]),
        (Role::Tab, &[37]),
        (Role::Tablist, &[38]),
        (Role::Toolbar, &[63]),
        (Role::Tooltip, &[64]),
        (Role::Status, &[54, 101]),
        (Role::Slider, &[15, 51]),
        (Role::Spinbutton, &[52]),
        (Role::Scrollbar, &[48]),
        (Role::Progressbar, &[42, 103]),
        (Role::Separator, &[50]),
        (Role::Window, &[14, 23, 69]),
        (Role::Dialog, &[2, 9, 16, 19, 22]),
        (Role::Document, &[82, 92, 93, 94, 95, 96]),
        (Role::Titlebar, &[104]),
        (Role::Grid, &[5]),
        (Role::Group, &[87, 99, 110]),
        (Role::Generic, &[20, 39, 49, 53, 56, 68, 75, 85]),
    ];
    for value in (0..=131).chain([u32::MAX]) {
        let expected = table
            .iter()
            .find(|(_, values)| values.contains(&value))
            .map_or(Role::Generic, |(role, _)| *role);
        assert_eq!(role_of(value), expected, "role {value}");
    }
    for editable in [role::TEXT, role::TERMINAL, role::EDITBAR] {
        assert_eq!(
            super::role(&raw(editable, &[state::EDITABLE]), &place),
            Role::Textbox,
            "{editable}"
        );
    }
    let layered = Place {
        parent: role::LAYERED_PANE,
        ..place
    };
    assert_eq!(super::role(&raw(role::ICON, &[]), &layered), Role::Listitem);
    let tree_table = Place {
        parent: role::TREE_TABLE,
        ..place
    };
    assert_eq!(
        super::role(&raw(role::TABLE_CELL, &[]), &tree_table),
        Role::Treeitem
    );
    let table = Place {
        parent: role::TABLE,
        ..place
    };
    assert_eq!(
        super::role(&raw(role::TABLE_CELL, &[]), &table),
        Role::Generic
    );
    for window in [role::FRAME, role::WINDOW, role::DESKTOP_FRAME] {
        assert_eq!(
            super::role(&raw(window, &[state::MODAL]), &place),
            Role::Dialog,
            "{window}"
        );
    }
    let entry = raw(role::ENTRY, &[]);
    assert!(
        marks(&detail(&entry, &[], Toolkit::Gtk)).read_only,
        "an entry without EDITABLE"
    );
}

#[test]
fn native_names_the_role_and_values_past_atspis() {
    assert_eq!(native(role::PUSH_BUTTON), "push button");
    assert_eq!(native(role::LAYERED_PANE), "layered pane");
    assert_eq!(native(role::PUSH_BUTTON_MENU), "push button menu");
    assert_eq!(native(role::SWITCH), "switch");
    assert_eq!(native(131), "role 131");
    assert_eq!(native(u32::MAX), format!("role {}", u32::MAX));
}

#[test]
fn states_become_marks() {
    let check = |raw: &Raw| marks(&detail(raw, &[], Toolkit::Gtk));
    let checked = check(&raw(role::CHECK_BOX, &[state::CHECKED]));
    assert_eq!(checked.toggled, Some(walk::Toggled::On));
    assert_eq!(
        check(&raw(role::CHECK_BOX, &[])).toggled,
        Some(walk::Toggled::Off)
    );
    assert_eq!(
        check(&raw(role::CHECK_BOX, &[state::INDETERMINATE])).toggled,
        Some(walk::Toggled::Mixed)
    );
    assert_eq!(
        check(&raw(role::TOGGLE_BUTTON, &[state::PRESSED])).toggled,
        Some(walk::Toggled::On)
    );
    assert_eq!(
        check(&raw(role::PUSH_BUTTON, &[state::PRESSED])).toggled,
        None
    );
    assert_eq!(
        check(&raw(role::TREE_ITEM, &[state::EXPANDABLE])).expansion,
        Some(walk::Expansion::Collapsed)
    );
    assert_eq!(
        check(&raw(role::TREE_ITEM, &[state::EXPANDABLE, state::EXPANDED])).expansion,
        Some(walk::Expansion::Expanded)
    );
    assert_eq!(
        check(&raw(role::TREE_ITEM, &[state::EXPANDED])).expansion,
        None
    );
    assert_eq!(
        check(&raw(role::LIST_ITEM, &[state::SELECTABLE, state::SELECTED])).selected,
        Some(true)
    );
    assert_eq!(
        check(&raw(role::LIST_ITEM, &[state::SELECTED])).selected,
        None
    );
    assert!(check(&raw(role::TEXT, &[state::READ_ONLY])).read_only);
    assert!(!enabled(&raw(role::PUSH_BUTTON, &[]).states));
    assert!(enabled(&raw(role::PUSH_BUTTON, &[state::SENSITIVE]).states));
    let mut password = raw(role::PASSWORD_TEXT, &[state::EDITABLE]);
    password.text = Some("secret".into());
    assert!(is_password(&password));
    assert_eq!(content(&password), walk::Content::None);
}

// gtkbooleancellaccessible.c runs 'toggle' as the cell's 'activate', the tree view's row-activated, so the renderer's
// toggled never fires; the cell reads checked or not all the same.
#[test]
fn a_gtk_3_toggle_cell_reads_checked_and_lists_no_toggle() {
    let mut toggle_cell = detail(
        &raw(role::TABLE_CELL, &[]),
        &["toggle", "expand or contract", "edit", "activate"],
        Toolkit::Gtk,
    );
    toggle_cell.place.parent_table = true;
    assert!(toggles(&toggle_cell));
    assert_eq!(marks(&toggle_cell).toggled, Some(walk::Toggled::Off));
    assert_eq!(takes(&toggle_cell), [Action::Invoke]);
    assert_eq!(
        choose(Action::Toggle, &toggle_cell, None),
        Err(Refusal::Unsuitable)
    );
    assert_eq!(
        choose(Action::Invoke, &toggle_cell, None).unwrap(),
        (Call::Activate(3), Pattern::Invoke),
        "the row's activate, not a toggle"
    );
    let mut on = detail(
        &raw(role::TABLE_CELL, &[state::CHECKED]),
        &["toggle"],
        Toolkit::Gtk,
    );
    on.place.parent_table = true;
    assert_eq!(marks(&on).toggled, Some(walk::Toggled::On));
    let qt = Detail {
        toolkit: Toolkit::Qt,
        ..toggle_cell
    };
    assert_eq!(takes(&qt), [Action::Invoke, Action::Toggle]);
}

#[test]
fn toggle_on_a_gtk_3_toggle_cell_is_refused_without_a_call() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("xfce4-session-settings", 1500, "gtk", "3.24.49");
    let window = bus.window(app, "Session and Startup", (0, 0, 600, 500));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut table = with(object(role::TABLE, ""), &[state::FOCUSABLE]);
    table
        .interfaces
        .extend([interface::SELECTION, interface::TABLE]);
    table.columns = 2;
    let table = bus.add(window, table);
    bus.add(
        table,
        with(
            cell("", &["toggle", "expand or contract", "edit", "activate"]),
            &[state::FOCUSABLE, state::CHECKED],
        ),
    );
    bus.add(
        table,
        cell(
            "Xfce Notification Daemon",
            &["expand or contract", "edit", "activate"],
        ),
    );
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let toggle = tree
        .elements
        .iter()
        .find(|element| element.states.contains(&State::Checked))
        .expect("the checked cell");
    assert!(!toggle.actions.contains(&Action::Toggle), "{toggle:?}");
    let reference = toggle.reference.clone();
    let refused = act(&mut source, &mut refs, &reference, Action::Toggle, None).unwrap_err();
    assert!(
        refused.message.contains("it takes invoke, select, focus"),
        "{refused:?}"
    );
    assert!(source.bus().acts.is_empty());
}

#[test]
fn a_row_cell_is_one_element_named_by_its_first_named_cell() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let alpha: Vec<&Element> = tree
        .elements
        .iter()
        .filter(|element| element.name == "alpha")
        .collect();
    assert_eq!(alpha.len(), 1, "{tree:#?}");
    assert_eq!(
        alpha[0].bounds,
        Some([7, 100, 166, 24]),
        "the row cell's own box"
    );
    assert_eq!(alpha[0].role, Role::Generic);
    assert!(
        tree.elements
            .iter()
            .all(|element| element.bounds != Some([7, 100, 0, 24]))
    );
    assert_eq!(named(&tree, "beta").depth, alpha[0].depth);
    let _ = thunar;
}

// A cell holding anything but cells is no row cell: its children are walked as they are.
#[test]
fn a_table_cell_holding_a_link_keeps_the_link() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("firefox-esr", 2100, "Gecko", "153.6.0");
    let window = bus.window(app, "Accounts", (0, 0, 1280, 800));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let document = bus.add(window, object(role::DOCUMENT_WEB, "Accounts"));
    let table = bus.add(document, object(role::TABLE, ""));
    let row = bus.add(table, object(role::TABLE_ROW, ""));
    bus.add(row, object(role::TABLE_CELL, "me"));
    let holder = bus.add(row, object(role::TABLE_CELL, ""));
    let mut link = with(object(role::LINK, "Edit"), &[state::FOCUSABLE]);
    link.interfaces.push(interface::ACTION);
    link.actions = vec!["jump".into()];
    bus.add(holder, link);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    let edits: Vec<&Element> = tree
        .elements
        .iter()
        .filter(|element| element.name == "Edit")
        .collect();
    assert_eq!(edits.len(), 1, "{tree:#?}");
    assert_eq!(edits[0].role, Role::Link);
    assert!(edits[0].actions.contains(&Action::Invoke));
    let at = tree
        .elements
        .iter()
        .position(|element| element.name == "Edit")
        .unwrap();
    let holder = &tree.elements[at - 1];
    assert_eq!(
        (holder.role, holder.name.as_str(), holder.depth + 1),
        (Role::Generic, "", edits[0].depth)
    );
}

#[test]
fn action_names_come_from_get_name_not_the_localized_list() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("xfce4-settings-manager", 1300, "gtk", "3.24.49");
    let window = bus.window(app, "Settings", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut help = button("Help");
    help.actions = vec!["Click".into()];
    bus.add(window, help);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(
        named(&tree, "Help").actions,
        [Action::Invoke, Action::Focus]
    );
    let asked = &source.bus().asked;
    assert!(asked.iter().any(|asked| asked.method == "GetName"));
    assert!(asked.iter().all(|asked| asked.method != "GetActions"));
    let localized = detail(&raw(role::PUSH_BUTTON, &[]), &["Klicken"], Toolkit::Gtk);
    assert!(
        takes(&localized).is_empty(),
        "a label in another language names nothing"
    );
}

#[test]
fn actions_follow_names_interfaces_and_states() {
    let gtk_cell = detail(
        &raw(role::TABLE_CELL, &[]),
        &["expand or contract", "edit", "activate"],
        Toolkit::Gtk,
    );
    assert_eq!(takes(&gtk_cell), [Action::Invoke]);
    assert_eq!(
        choose(Action::Invoke, &gtk_cell, None).unwrap(),
        (Call::Do(2), Pattern::Invoke),
        "activate, not the default expand or contract"
    );
    let mut tree_cell = gtk_cell.clone();
    tree_cell.place.parent_table = true;
    assert_eq!(
        choose(Action::Invoke, &tree_cell, None).unwrap(),
        (Call::Activate(2), Pattern::Invoke),
        "in a tree view, the cell takes the cursor before its activate"
    );
    let expandable = detail(
        &raw(role::TABLE_CELL, &[state::EXPANDABLE]),
        &["expand or contract", "edit", "activate"],
        Toolkit::Gtk,
    );
    assert_eq!(
        takes(&expandable),
        [Action::Invoke, Action::Expand, Action::Collapse]
    );
    let mut icon = detail(
        &raw(role::ICON, &[state::SELECTABLE, state::FOCUSABLE]),
        &["activate"],
        Toolkit::Gtk,
    );
    icon.place.parent_selection = true;
    icon.interfaces.component = true;
    assert_eq!(
        takes(&icon),
        [Action::Invoke, Action::Select, Action::Focus]
    );
    let check = detail(&raw(role::CHECK_BOX, &[]), &["click"], Toolkit::Gtk);
    assert_eq!(takes(&check), [Action::Invoke, Action::Toggle]);
    let switch = detail(&raw(role::SWITCH, &[]), &["toggle"], Toolkit::Gtk);
    assert_eq!(takes(&switch), [Action::Invoke, Action::Toggle]);
    let combo = detail(&raw(role::COMBO_BOX, &[]), &["press"], Toolkit::Gtk);
    assert_eq!(takes(&combo), [Action::Invoke, Action::Expand]);
    let mut gtk4 = detail(
        &raw(role::PUSH_BUTTON, &[state::FOCUSABLE]),
        &["click"],
        Toolkit::Gtk4,
    );
    gtk4.interfaces.component = true;
    assert_eq!(takes(&gtk4), [Action::Invoke]);
    let mut qt = detail(
        &raw(role::PUSH_BUTTON, &[state::FOCUSABLE]),
        &["Press"],
        Toolkit::Qt,
    );
    qt.interfaces.component = true;
    assert_eq!(takes(&qt), [Action::Invoke]);
    qt.actions.push("SetFocus".into());
    assert_eq!(takes(&qt), [Action::Invoke, Action::Focus]);
    let unknown = detail(
        &raw(role::PUSH_BUTTON, &[]),
        &["edit", "", "frobnicate"],
        Toolkit::Gtk,
    );
    assert!(takes(&unknown).is_empty());
}

#[test]
fn scroll_into_view_is_listed_only_for_gecko() {
    let mut far = detail(&raw(role::PUSH_BUTTON, &[]), &["press"], Toolkit::Gecko);
    far.interfaces.component = true;
    far.place.scrolls = true;
    assert!(takes(&far).contains(&Action::ScrollIntoView));
    assert_eq!(
        choose(Action::ScrollIntoView, &far, None).unwrap(),
        (Call::ScrollTo, Pattern::ScrollItem)
    );
    for toolkit in [Toolkit::Gtk, Toolkit::Gtk4, Toolkit::Qt, Toolkit::Other] {
        let other = Detail {
            toolkit,
            ..far.clone()
        };
        assert!(
            !takes(&other).contains(&Action::ScrollIntoView),
            "{toolkit:?}"
        );
    }
    let outside = Detail {
        place: Place::default(),
        ..far
    };
    assert!(!takes(&outside).contains(&Action::ScrollIntoView));
}

#[test]
fn invoke_presses_else_selects_else_expands() {
    let pressed = detail(
        &raw(role::PUSH_BUTTON, &[]),
        &["jump", "click"],
        Toolkit::Gtk,
    );
    assert_eq!(
        choose(Action::Invoke, &pressed, None).unwrap(),
        (Call::Do(1), Pattern::Invoke),
        "click comes before jump"
    );
    let mut selectable = detail(
        &raw(role::LIST_ITEM, &[state::SELECTABLE]),
        &[],
        Toolkit::Gtk,
    );
    selectable.place.parent_selection = true;
    assert_eq!(
        choose(Action::Invoke, &selectable, None).unwrap(),
        (Call::SelectChild, Pattern::SelectionItem)
    );
    let folder = detail(
        &raw(role::TREE_ITEM, &[state::EXPANDABLE]),
        &["expand or contract"],
        Toolkit::Gtk,
    );
    assert_eq!(
        choose(Action::Invoke, &folder, None).unwrap(),
        (Call::Do(0), Pattern::ExpandCollapse)
    );
    let check = detail(&raw(role::CHECK_BOX, &[]), &["click"], Toolkit::Gtk);
    assert_eq!(
        choose(Action::Invoke, &check, None).unwrap(),
        (Call::Do(0), Pattern::Toggle)
    );
    let bare = detail(&raw(role::LABEL, &[]), &[], Toolkit::Gtk);
    assert_eq!(
        choose(Action::Invoke, &bare, None),
        Err(Refusal::Unsuitable)
    );
}

#[test]
fn expand_on_an_expanded_element_makes_no_call() {
    let open = detail(
        &raw(role::TABLE_CELL, &[state::EXPANDABLE, state::EXPANDED]),
        &["expand or contract", "edit", "activate"],
        Toolkit::Gtk,
    );
    assert_eq!(
        choose(Action::Expand, &open, None).unwrap(),
        (Call::Nothing, Pattern::ExpandCollapse)
    );
    assert_eq!(
        choose(Action::Collapse, &open, None).unwrap(),
        (Call::Do(0), Pattern::ExpandCollapse)
    );
    let closed = detail(
        &raw(role::TABLE_CELL, &[state::EXPANDABLE]),
        &["expand or contract", "edit", "activate"],
        Toolkit::Gtk,
    );
    assert_eq!(
        choose(Action::Expand, &closed, None).unwrap(),
        (Call::Do(0), Pattern::ExpandCollapse)
    );
    assert_eq!(
        choose(Action::Collapse, &closed, None).unwrap(),
        (Call::Nothing, Pattern::ExpandCollapse)
    );
    let gecko = detail(
        &raw(role::TREE_ITEM, &[state::EXPANDABLE]),
        &["expand", "collapse"],
        Toolkit::Gecko,
    );
    assert_eq!(
        choose(Action::Expand, &gecko, None).unwrap(),
        (Call::Do(0), Pattern::ExpandCollapse)
    );
    assert_eq!(
        choose(Action::Collapse, &gecko, None).unwrap(),
        (Call::Nothing, Pattern::ExpandCollapse)
    );
}

#[test]
fn select_in_a_table_adds_the_row_selection() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let beta = named(&tree, "beta").clone();
    assert!(beta.actions.contains(&Action::Select));
    let result = act(
        &mut source,
        &mut refs,
        &beta.reference,
        Action::Select,
        None,
    )
    .unwrap();
    assert_eq!(result.pattern, Pattern::SelectionItem);
    assert_eq!(result.effect, Effect::Changed);
    assert!(result.element.unwrap().states.contains(&State::Selected));
    let acts = &source.bus().acts;
    assert!(acts.contains(&(thunar.table, Act::RowAt(4))));
    assert!(acts.contains(&(thunar.table, Act::AddRowSelection(2))));
    assert!(
        acts.iter()
            .all(|(_, act)| !matches!(act, Act::SelectChild(_)))
    );
    assert!(
        source.bus().objects[thunar.beta]
            .states
            .has(state::SELECTED)
    );
}

// Thunar opens the selected rows at the view's row-activated, which GTK 3's 'activate' emits for the cell's row without
// selecting it: the row takes the cursor first, which selects it alone, as a double-click's first click does.
#[test]
fn invoke_on_a_gtk_3_row_gives_it_the_cursor_before_activate() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    bus.objects[thunar.beta].states = bus.objects[thunar.beta].states.with(state::SELECTED);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let alpha = named(&tree, "alpha").reference.clone();
    let result = act(&mut source, &mut refs, &alpha, Action::Invoke, None).unwrap();
    assert_eq!(result.pattern, Pattern::Invoke);
    assert_eq!(
        source.bus().acts,
        [(thunar.alpha, Act::GrabFocus), (thunar.alpha, Act::Do(2))]
    );
    let objects = &source.bus().objects;
    assert!(objects[thunar.alpha].states.has(state::SELECTED));
    assert!(!objects[thunar.beta].states.has(state::SELECTED));
}

// A row that would not take the cursor is not activated: the app would act on the rows selected before.
#[test]
fn a_gtk_3_row_that_refuses_the_cursor_is_not_activated() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    bus.refuses_focus = true;
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let alpha = named(&tree, "alpha").reference.clone();
    let refused = act(&mut source, &mut refs, &alpha, Action::Invoke, None).unwrap_err();
    assert!(
        refused.message.contains("AT-SPI answered false"),
        "{refused:?}"
    );
    assert_eq!(source.bus().acts, [(thunar.alpha, Act::GrabFocus)]);
}

#[test]
fn select_on_a_selected_element_makes_no_call() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    bus.objects[thunar.alpha].states = bus.objects[thunar.alpha].states.with(state::SELECTED);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let alpha = named(&tree, "alpha").reference.clone();
    let result = act(&mut source, &mut refs, &alpha, Action::Select, None).unwrap();
    assert_eq!((result.answered, result.effect), (true, Effect::Unchanged));
    assert!(source.bus().acts.is_empty());
}

#[test]
fn select_in_a_list_selects_the_child_at_its_index() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("xfce4-appfinder", 1900, "gtk", "3.24.49");
    let window = bus.window(app, "Application Finder", (0, 0, 600, 400));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut list = object(role::LIST, "Categories");
    list.interfaces.push(interface::SELECTION);
    let list = bus.add(window, list);
    let mut items = Vec::new();
    for name in ["All Applications", "Accessories", "Settings"] {
        items.push(bus.add(
            list,
            with(object(role::LIST_ITEM, name), &[state::SELECTABLE]),
        ));
    }
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let accessories = named(&tree, "Accessories").clone();
    assert!(accessories.actions.contains(&Action::Select));
    let result = act(
        &mut source,
        &mut refs,
        &accessories.reference,
        Action::Select,
        None,
    )
    .unwrap();
    assert_eq!(
        (result.pattern, result.effect),
        (Pattern::SelectionItem, Effect::Changed)
    );
    assert!(result.element.unwrap().states.contains(&State::Selected));
    assert_eq!(source.bus().acts, [(list, Act::SelectChild(1))]);
    assert!(source.bus().objects[items[1]].states.has(state::SELECTED));
}

#[test]
fn set_value_on_a_slider_sets_its_number() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("xfce4-mouse-settings", 2000, "gtk", "3.24.49");
    let window = bus.window(app, "Mouse and Touchpad", (0, 0, 600, 400));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut slider = object(role::SLIDER, "Acceleration");
    slider.interfaces.push(interface::VALUE);
    slider.value = Some((2.0, 0.0, 10.0));
    let slider = bus.add(window, slider);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let acceleration = named(&tree, "Acceleration").clone();
    assert_eq!(acceleration.value.as_deref(), Some("2"));
    assert!(acceleration.actions.contains(&Action::SetValue));
    let result = act(
        &mut source,
        &mut refs,
        &acceleration.reference,
        Action::SetValue,
        Some("4"),
    )
    .unwrap();
    assert_eq!(
        (result.pattern, result.effect),
        (Pattern::RangeValue, Effect::Changed)
    );
    assert_eq!(result.element.unwrap().value.as_deref(), Some("4"));
    assert_eq!(source.bus().acts, [(slider, Act::SetNumber(4.0))]);
}

#[test]
fn a_true_do_action_is_judged_by_the_read_after() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("zenity", 1400, "gtk", "3.24.49");
    let window = bus.window(app, "Pick", (0, 0, 400, 300));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut toggle = object(role::CHECK_BOX, "one");
    toggle.interfaces.push(interface::ACTION);
    toggle.actions = vec!["click".into()];
    let toggle = bus.add(window, toggle);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let one = named(&tree, "one").reference.clone();
    let result = act(&mut source, &mut refs, &one, Action::Toggle, None).unwrap();
    assert_eq!(result.effect, Effect::Changed);
    assert!(result.element.unwrap().states.contains(&State::Checked));
    // at-spi2-atk answers true and the app ignores it: the read after says nothing changed.
    source.bus().act_answer = Some(Ok(Acted::Yes(true)));
    assert!(source.bus().objects[toggle].states.has(state::CHECKED));
    let result = act(&mut source, &mut refs, &one, Action::Toggle, None).unwrap();
    assert_eq!((result.answered, result.effect), (true, Effect::Unchanged));
}

#[test]
fn set_value_uses_editable_text_else_value_in_range_else_is_read_only() {
    let mut entry = detail(
        &raw(role::TEXT, &[state::EDITABLE, state::FOCUSABLE]),
        &["activate"],
        Toolkit::Gtk,
    );
    entry.interfaces.editable_text = true;
    entry.interfaces.component = true;
    assert_eq!(
        choose(Action::SetValue, &entry, Some("mouse")).unwrap(),
        (
            Call::SetText {
                text: "mouse".into(),
                focus: true
            },
            Pattern::Value
        )
    );
    let mut slider = detail(&raw(role::SLIDER, &[]), &[], Toolkit::Gtk);
    slider.interfaces.value = true;
    slider.range = Some((0.0, 10.0));
    assert_eq!(
        choose(Action::SetValue, &slider, Some("4")).unwrap(),
        (
            Call::SetNumber {
                number: 4.0,
                focus: false
            },
            Pattern::RangeValue
        )
    );
    assert_eq!(
        choose(Action::SetValue, &slider, Some("11")),
        Err(Refusal::OutOfRange(0.0, 10.0))
    );
    slider.range = Some((5.0, 5.0));
    assert_eq!(
        choose(Action::SetValue, &slider, Some("5")),
        Err(Refusal::Unsuitable)
    );
    let mut label = detail(&raw(role::TEXT, &[]), &[], Toolkit::Gtk);
    label.interfaces.text = true;
    assert_eq!(
        choose(Action::SetValue, &label, Some("x")),
        Err(Refusal::ReadOnly)
    );
    let mut gecko_button = detail(&raw(role::PUSH_BUTTON, &[]), &["press"], Toolkit::Gecko);
    gecko_button.interfaces.editable_text = true;
    assert!(!takes(&gecko_button).contains(&Action::SetValue));
}

#[test]
fn a_failed_grab_focus_does_not_stop_set_value() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("gnome-control-center", 1500, "GTK", "4.18.4");
    let window = bus.window(app, "Settings", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut search = with(
        object(role::ENTRY, "Search"),
        &[state::EDITABLE, state::FOCUSABLE],
    );
    search
        .interfaces
        .extend([interface::EDITABLE_TEXT, interface::TEXT]);
    search.text = Some(String::new());
    let search = bus.add(window, search);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let field = named(&tree, "Search").clone();
    assert!(field.actions.contains(&Action::SetValue));
    assert!(
        !field.actions.contains(&Action::Focus),
        "GTK 4 refuses GrabFocus"
    );
    let result = act(
        &mut source,
        &mut refs,
        &field.reference,
        Action::SetValue,
        Some("mouse"),
    )
    .unwrap();
    assert_eq!(
        (result.pattern, result.effect),
        (Pattern::Value, Effect::Changed)
    );
    assert_eq!(source.bus().objects[search].text.as_deref(), Some("mouse"));

    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("xfce4-settings-manager", 1300, "gtk", "3.24.49");
    let window = bus.window(app, "Settings", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut search = with(
        object(role::TEXT, "Search"),
        &[state::EDITABLE, state::FOCUSABLE],
    );
    search
        .interfaces
        .extend([interface::EDITABLE_TEXT, interface::TEXT]);
    search.text = Some(String::new());
    let search = bus.add(window, search);
    bus.refuses_focus = true;
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let field = named(&tree, "Search").reference.clone();
    let result = act(
        &mut source,
        &mut refs,
        &field,
        Action::SetValue,
        Some("mouse"),
    )
    .unwrap();
    assert_eq!(result.effect, Effect::Changed);
    let acts: Vec<&Act> = source.bus().acts.iter().map(|(_, act)| act).collect();
    assert_eq!(acts, [&Act::GrabFocus, &Act::SetText("mouse".into())]);
    assert_eq!(source.bus().objects[search].text.as_deref(), Some("mouse"));
}

#[test]
fn x11_gives_screen_positions_and_gtk_4_none() {
    assert!(has_boxes(Toolkit::Gtk) && has_boxes(Toolkit::Qt) && has_boxes(Toolkit::Gecko));
    assert!(!has_boxes(Toolkit::Gtk4));
    assert!(from_surface(Toolkit::Gtk) && !from_surface(Toolkit::Qt));
    assert_eq!(Toolkit::named("GTK", "4.18.4"), Toolkit::Gtk4);
    assert_eq!(Toolkit::named("gtk", "3.24.49"), Toolkit::Gtk);
    assert_eq!(Toolkit::named("Gecko", "153.6.0"), Toolkit::Gecko);
}

// GNOME Files on GTK 4 beside Thunar on GTK 3: a window at 100, 100 of 600 x 400 with a Back button at 120, 130.
fn files_beside_thunar(wayland: bool) -> (FakeBus, usize) {
    let mut bus = FakeBus::new(Instant::now());
    bus.wayland = wayland;
    thunar(&mut bus);
    let files = bus.app("nautilus", 1600, "GTK", "4.18.4");
    let window = bus.window(files, "Files", (100, 100, 600, 400));
    let mut back = button("Back");
    back.extents = (120, 130, 80, 24);
    bus.add(window, back);
    (bus, window)
}

fn placed(pid: u32, title: &str, frame: [f64; 4]) -> places::Placed {
    places::Placed::new(pid, title, places::Area::of(frame).unwrap(), None, true)
}

// Omarchy's display, 2880 x 1800 at scale 2, with the windows at their places in the layout.
fn omarchy(windows: Vec<places::Placed>) -> places::Places {
    places::Places {
        display: Some(walk::Bounds {
            x: 0,
            y: 0,
            width: 2880,
            height: 1800,
        }),
        units: crate::display_wire::Units::Logical,
        origin: (0.0, 0.0),
        scale: 2.0,
        windows,
    }
}

fn extents_asked_of(source: &mut AtspiSource<FakeBus>, to: &str) -> usize {
    source
        .bus()
        .asked
        .iter()
        .filter(|asked| asked.method == "GetExtents" && &*asked.to == to)
        .count()
}

#[test]
fn gtk_4_gives_no_box_anywhere() {
    let (bus, _) = files_beside_thunar(false);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Screen));
    assert!(tree.display.is_some());
    assert!(named(&tree, "alpha").bounds.is_some());
    assert_eq!(named(&tree, "Back").bounds, None);
    assert_eq!(named(&tree, "Files").bounds, None);
    assert_eq!(extents_asked_of(&mut source, ":1.101"), 0);
    assert_eq!(source.bus().places_asked, 0, "X11 needs no window places");

    let (mut bus, _) = files_beside_thunar(true);
    bus.places = Ok(omarchy(vec![placed(
        1600,
        "Files",
        [50.0, 40.0, 600.0, 400.0],
    )]));
    let mut wayland = AtspiSource::new(bus, true);
    let tree = read(&mut wayland, &mut Refs::new(1), &params(Scope::Screen));
    assert!(tree.display.is_some());
    assert_eq!(
        named(&tree, "Back").bounds,
        None,
        "the desktop's place does not mend GTK 4's"
    );
    assert_eq!(named(&tree, "Files").bounds, None);
    assert_eq!(extents_asked_of(&mut wayland, ":1.101"), 0);
}

#[test]
fn a_wayland_desktop_that_says_where_its_windows_are_gives_boxes_on_its_display() {
    let (bus, _) = files_beside_thunar(true);
    let mut wayland = AtspiSource::new(bus, true);
    let tree = read(&mut wayland, &mut Refs::new(1), &params(Scope::Screen));
    assert_eq!(tree.display, None);
    assert!(tree.elements.iter().all(|element| element.bounds.is_none()));
    assert!(
        wayland
            .bus()
            .asked
            .iter()
            .all(|asked| asked.method != "GetExtents")
    );

    // Thunar's window, 650 x 514 at 0, 27 in the fake's screen, shows at 50, 40 of the layout.
    let (mut bus, _) = files_beside_thunar(true);
    bus.places = Ok(omarchy(vec![placed(
        1200,
        "work - Thunar",
        [50.0, 40.0, 650.0, 514.0],
    )]));
    let mut wayland = AtspiSource::new(bus, true);
    let tree = read(&mut wayland, &mut Refs::new(1), &params(Scope::Screen));
    let display = tree
        .display
        .as_ref()
        .map(|display| (display.width, display.height));
    assert_eq!(display, Some((2880, 1800)));
    assert_eq!(
        named(&tree, "work - Thunar").bounds,
        Some([100, 80, 1300, 1028])
    );
    assert_eq!(named(&tree, "alpha").bounds, Some([114, 226, 332, 48]));
    assert!(
        wayland
            .bus()
            .asked
            .iter()
            .filter(|asked| asked.method == "GetExtents")
            .all(|asked| asked.args == source::Args::Coords(SCREEN))
    );

    let (mut bus, _) = files_beside_thunar(true);
    let mut unknown = omarchy(vec![placed(
        1200,
        "work - Thunar",
        [50.0, 40.0, 650.0, 514.0],
    )]);
    unknown.display = None;
    bus.places = Ok(unknown);
    let mut wayland = AtspiSource::new(bus, true);
    let tree = read(&mut wayland, &mut Refs::new(1), &params(Scope::Screen));
    assert_eq!(tree.display, None, "no display 0 known");
    assert!(tree.elements.iter().all(|element| element.bounds.is_none()));
}

#[test]
fn a_subtree_and_an_act_read_their_windows_place_again() {
    let mut bus = FakeBus::new(Instant::now());
    bus.wayland = true;
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(app, "Notes", (100, 100, 600, 400));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut pane = object(role::PANEL, "Pane");
    pane.extents = (110, 120, 300, 200);
    let pane = bus.add(window, pane);
    let mut search = with(
        object(role::ENTRY, "Search"),
        &[state::EDITABLE, state::FOCUSABLE],
    );
    search
        .interfaces
        .extend([interface::EDITABLE_TEXT, interface::TEXT]);
    search.text = Some(String::new());
    search.extents = (130, 140, 100, 20);
    bus.add(pane, search);
    bus.places = Ok(omarchy(vec![placed(
        1700,
        "Notes",
        [50.0, 40.0, 600.0, 400.0],
    )]));
    let mut source = AtspiSource::new(bus, true);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(named(&tree, "Search").bounds, Some([160, 160, 200, 40]));
    let pane_ref = named(&tree, "Pane").reference.clone();
    let search_ref = named(&tree, "Search").reference.clone();

    source.bus().places = Ok(omarchy(vec![placed(
        1700,
        "Notes",
        [150.0, 40.0, 600.0, 400.0],
    )]));
    let asked = source.bus().asked.len();
    let subtree = read(
        &mut source,
        &mut refs,
        &TreeParams {
            reference: Some(pane_ref),
            ..params(Scope::Element)
        },
    );
    assert_eq!(named(&subtree, "Search").bounds, Some([360, 160, 200, 40]));
    let window_read = source.bus().asked[asked..]
        .iter()
        .any(|asked| asked.method == "GetExtents" && asked.path.ends_with(&format!("/{window}")));
    assert!(window_read, "the window's own extents, for its offset");

    let result = act(
        &mut source,
        &mut refs,
        &search_ref,
        Action::SetValue,
        Some("x"),
    )
    .unwrap();
    assert_eq!(
        result.element.and_then(|element| element.bounds),
        Some([360, 160, 200, 40])
    );
    let _ = pane;
}

// An open GTK 3 combo box's menu shows in a popup surface of its own below the combo, at 120, 330 of the fake's screen;
// its items' window positions would start at the popup's corner, their screen ones start at the toplevel's.
#[test]
fn a_gtk_3_popup_on_wayland_counts_from_its_toplevel() {
    let mut bus = FakeBus::new(Instant::now());
    bus.wayland = true;
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(app, "Notes", (100, 100, 600, 400));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut combo = object(role::COMBO_BOX, "Colour");
    combo.extents = (120, 300, 200, 30);
    let combo = bus.add(window, combo);
    let mut menu = object(role::MENU, "");
    menu.extents = (120, 330, 200, 60);
    let menu = bus.add(combo, menu);
    let mut green = object(role::MENU_ITEM, "Green");
    green.extents = (124, 360, 192, 26);
    bus.add(menu, green);
    bus.places = Ok(omarchy(vec![placed(
        1700,
        "Notes",
        [50.0, 40.0, 600.0, 400.0],
    )]));
    let mut source = AtspiSource::new(bus, true);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Screen));
    assert_eq!(named(&tree, "Green").bounds, Some([148, 600, 384, 52]));
}

#[test]
fn extents_at_i32_limits_never_overflow() {
    assert_eq!(
        extents(i32::MAX, i32::MAX, i32::MAX, i32::MAX),
        Some(walk::Rect {
            left: i32::MAX,
            top: i32::MAX,
            right: i32::MAX,
            bottom: i32::MAX
        })
    );
    let low = extents(i32::MIN, i32::MIN, 10, 10).unwrap();
    assert_eq!((low.left, low.right), (i32::MIN, i32::MIN + 10));
    let display = walk::Bounds {
        x: 0,
        y: 0,
        width: 1280,
        height: 800,
    };
    for rect in [
        extents(i32::MIN, i32::MIN, i32::MAX, i32::MAX),
        extents(i32::MAX - 5, 0, 100, 100),
    ] {
        let (bounds, _) = walk::boxed(rect, Some(&display));
        if let Some([x, y, width, height]) = bounds {
            assert!(x >= 0 && y >= 0 && x + width <= 1280 && y + height <= 800);
        }
    }
}

#[test]
fn a_size_below_zero_gives_no_box() {
    assert_eq!(extents(8, 6185, -1, -1), None);
    assert_eq!(extents(8, 6185, 131, -1), None);
    let bytes = body(signature::EXTENTS, &(5i32, 5i32, -1i32, -1i32));
    assert_eq!(replies::extents(&bytes), Ok(None));
}

#[test]
fn a_reference_with_an_empty_name_is_a_fault_not_a_panic() {
    let list = vec![
        (":1.5".to_string(), path("/org/a11y/atspi/accessible/7")),
        (String::new(), path("/org/a11y/atspi/accessible/8")),
        (String::new(), path(replies::NULL_PATH)),
    ];
    let (kept, faults) = replies::children(&body(signature::CHILDREN, &list)).unwrap();
    assert_eq!(kept.len(), 1);
    assert_eq!(faults, 1);
    assert!(replies::reference("", "/org/a11y/atspi/accessible/8").is_err());
}

#[test]
fn a_well_known_name_in_a_reference_is_read() {
    assert_eq!(
        replies::reference(replies::REGISTRY, "/org/a11y/atspi/accessible/root"),
        Ok(Some(replies::Ref {
            to: replies::REGISTRY.into(),
            path: "/org/a11y/atspi/accessible/root".into()
        }))
    );
    assert!(replies::reference("org.example.Other", "/a").is_err());
    let long = format!(":{}", "1".repeat(300));
    assert!(replies::reference(&long, "/a").is_err());
}

#[test]
fn a_null_reference_is_skipped() {
    assert_eq!(replies::reference(":1.5", replies::NULL_PATH), Ok(None));
    assert_eq!(replies::reference("", replies::NULL_PATH), Ok(None));
    let null = body(signature::CHILD, &(":1.5", path(replies::NULL_PATH)));
    assert_eq!(replies::child(&null), Ok(None));
}

#[test]
fn unknown_state_bits_and_interface_names_are_ignored() {
    let words = body(signature::STATES, &vec![u32::MAX, u32::MAX, 7u32]);
    let states = States(replies::states(&words).unwrap());
    assert!(states.has(state::SHOWING) && states.has(state::READ_ONLY) && states.has(63));
    assert!(!states.has(64) && !states.has(u32::MAX));
    let short = body(signature::STATES, &Vec::<u32>::new());
    assert_eq!(replies::states(&short), Ok([0, 0]));
    let names = body(
        signature::INTERFACES,
        &vec![
            "org.a11y.atspi.Accessible",
            "org.a11y.atspi.Hyperlink2",
            "org.a11y.atspi.Action",
        ],
    );
    let interfaces = Interfaces::named(&replies::interfaces(&names).unwrap());
    assert!(interfaces.action);
    assert!(!interfaces.component && !interfaces.value);
}

#[test]
fn a_body_of_another_signature_is_a_fault() {
    let role = body(signature::ROLE, &43u32);
    assert_eq!(replies::role(&role), Ok(43));
    let wrong = Body {
        signature: "s".into(),
        ..role.clone()
    };
    assert!(replies::role(&wrong).is_err());
    let short = Body {
        bytes: vec![1, 2],
        ..role.clone()
    };
    assert!(replies::role(&short).is_err());
    let long = Body {
        bytes: [role.bytes.clone(), vec![0; 4]].concat(),
        ..role
    };
    assert!(replies::role(&long).is_err());
    let garbage = Body {
        signature: signature::CHILDREN.into(),
        bytes: vec![0xff; 64],
        big_endian: false,
    };
    assert!(replies::children(&garbage).is_err());
}

#[test]
fn strings_are_cut_at_their_limits() {
    let long = "x".repeat(1 << 20);
    let text = body(signature::TEXT, &long);
    assert_eq!(
        replies::text(&text, replies::TEXT_CHARS)
            .unwrap()
            .chars()
            .count(),
        replies::TEXT_CHARS
    );
    assert_eq!(
        replies::text(&text, replies::ACTION_CHARS)
            .unwrap()
            .chars()
            .count(),
        64
    );
    let mut all = std::collections::HashMap::new();
    all.insert("Name".to_string(), variant_text(&long));
    all.insert(
        "AccessibleId".to_string(),
        variant_text(&"\u{202e}id\u{7}".repeat(200)),
    );
    let accessible = replies::accessible(&body(signature::PROPERTIES, &all)).unwrap();
    assert_eq!(accessible.name.chars().count(), replies::NAME_CHARS);
    assert_eq!(accessible.id.chars().count(), replies::ID_CHARS);
    assert_eq!(replies::cut("Xin chào", 5), "Xin c");
}

#[cfg(not(target_os = "linux"))]
fn variant_text(text: &str) -> ::zvariant::Value<'static> {
    ::zvariant::Value::from(text.to_string())
}

#[cfg(target_os = "linux")]
fn variant_text(text: &str) -> zbus::zvariant::Value<'static> {
    zbus::zvariant::Value::from(text.to_string())
}

// The seeds `cargo test writes_seeds` makes are the files committed, and each replays.
#[test]
fn the_replies_corpus_replays() {
    let folder =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("fuzz/corpus/agent_atspi_replies");
    let seeds: Vec<(String, Vec<u8>)> = crate::fuzzing::seeds()
        .into_iter()
        .filter(|(target, _, _)| *target == "agent_atspi_replies")
        .map(|(_, label, bytes)| (label, bytes))
        .collect();
    assert!(seeds.len() >= 10);
    for (label, bytes) in seeds {
        let file = folder.join(format!("seed-{label}"));
        assert_eq!(
            std::fs::read(&file).ok().as_ref(),
            Some(&bytes),
            "{label} is as written; OSMATES_FUZZ_WRITE_SEEDS=1 cargo test writes_seeds"
        );
        crate::fuzzing::atspi::replies(&bytes);
    }
}

#[test]
fn registry_apps_give_their_showing_windows_as_roots() {
    let mut bus = FakeBus::new(Instant::now());
    xfwm(&mut bus);
    let thunar = thunar(&mut bus);
    let mut hidden = object(role::FRAME, "Closed");
    hidden.states = States::default().with(state::ENABLED);
    let root = bus.apps[thunar.app].root;
    bus.add(root, hidden);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Screen));
    let roots: Vec<&str> = tree
        .elements
        .iter()
        .filter(|element| element.depth == 0)
        .map(|element| element.name.as_str())
        .collect();
    assert_eq!(roots, ["work - Thunar", ""]);
    assert_eq!(tree.scope, Scope::Screen);
    let mut offscreen = params(Scope::Screen);
    offscreen.offscreen = true;
    let tree = read(&mut source, &mut Refs::new(1), &offscreen);
    assert!(named(&tree, "Closed").states.contains(&State::Offscreen));
}

#[test]
fn focused_takes_the_active_window_and_its_apps_popups_in_front() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    let root = bus.apps[thunar.app].root;
    let popup = bus.add(root, object(role::WINDOW, ""));
    let mut menu = object(role::MENU, "File");
    menu.children = Vec::new();
    let menu = bus.add(popup, menu);
    let mut item = object(role::MENU_ITEM, "New Window");
    item.interfaces.push(interface::ACTION);
    item.actions = vec!["click".into()];
    bus.add(menu, item);
    let other = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(other, "Untitled", (700, 0, 500, 500));
    bus.add(window, button("Save"));
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(tree.scope, Scope::Focused);
    let roots: Vec<(&str, Role)> = tree
        .elements
        .iter()
        .filter(|element| element.depth == 0)
        .map(|element| (element.name.as_str(), element.role))
        .collect();
    assert_eq!(roots, [("", Role::Window), ("work - Thunar", Role::Window)]);
    assert!(tree.elements.iter().all(|element| element.name != "Save"));
    let _ = named(&tree, "New Window");
}

#[test]
fn a_childless_active_window_is_not_the_active_window() {
    let mut bus = FakeBus::new(Instant::now());
    xfwm(&mut bus);
    thunar(&mut bus);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(tree.scope, Scope::Focused);
    assert_eq!(tree.elements[0].name, "work - Thunar");
    assert_eq!(tree.elements[0].app.as_deref(), Some("thunar"));
    assert!(
        tree.elements
            .iter()
            .all(|element| element.app.as_deref() != Some("xfwm4"))
    );
}

#[test]
fn application_properties_are_read_by_get_and_never_switch_the_app() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(app, "Untitled", (0, 0, 500, 500));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    bus.add(window, button("Save"));
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert!(!tree.elements.is_empty());
    let asked = &source.bus().asked;
    assert!(asked.iter().any(|asked| asked.method == "Get"
        && asked.args == source::Args::Texts(interface::APPLICATION, "ToolkitName")));
    assert!(
        asked
            .iter()
            .all(|asked| asked.args != source::Args::Text(interface::APPLICATION))
    );
    assert!(
        asked
            .iter()
            .all(|asked| asked.args != source::Args::Texts(interface::ACCESSIBLE, "Name")),
        "GTK's elements stay on GetAll"
    );
}

#[test]
fn the_deepest_focused_element_is_marked() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    bus.objects[thunar.table].states = bus.objects[thunar.table].states.with(state::FOCUSED);
    let hidden_cell = bus.objects[thunar.beta].children[1];
    bus.objects[hidden_cell].states = bus.objects[hidden_cell].states.with(state::FOCUSED);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(
        focused(&tree),
        ["beta"],
        "the cursor's row cell, not its table"
    );
}

#[test]
fn action_names_are_read_with_the_children() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("xfce4-settings-manager", 1300, "gtk", "3.24.49");
    let window = bus.window(app, "Settings", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    for name in ["Help", "All Settings", "Close"] {
        bus.add(window, button(name));
    }
    let mut source = x11(bus);
    read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    let bus = source.bus();
    let names: usize = bus
        .asked
        .iter()
        .filter(|asked| asked.method == "GetName")
        .count();
    assert_eq!(names, 3);
    assert!(
        bus.rounds.contains(&3),
        "the three names in one round: {:?}",
        bus.rounds
    );
}

#[test]
fn no_active_window_reads_the_screen_and_says_so() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(app, "Untitled", (0, 0, 500, 500));
    bus.add(window, button("Save"));
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(tree.scope, Scope::Screen);
    let _ = named(&tree, "Save");
}

#[test]
fn desktop_frames_come_last() {
    let mut bus = FakeBus::new(Instant::now());
    let desktop = bus.app("xfdesktop", 800, "gtk", "3.24.49");
    let root = bus.apps[desktop].root;
    let frame = bus.add(root, object(role::DESKTOP_FRAME, "Desktop"));
    bus.add(frame, object(role::DESKTOP_ICON, "Home"));
    thunar(&mut bus);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Screen));
    let roots: Vec<&str> = tree
        .elements
        .iter()
        .filter(|element| element.depth == 0)
        .map(|element| element.name.as_str())
        .collect();
    assert_eq!(roots, ["work - Thunar", "Desktop"]);
}

#[test]
fn a_modal_window_blocks_its_apps_other_windows() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    let root = bus.apps[thunar.app].root;
    let dialog = bus.add(root, with(object(role::DIALOG, "Rename"), &[state::MODAL]));
    bus.add(dialog, button("OK"));
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Screen));
    assert!(
        named(&tree, "work - Thunar")
            .states
            .contains(&State::Blocked)
    );
    assert!(!named(&tree, "Rename").states.contains(&State::Blocked));
}

#[test]
fn an_app_that_does_not_answer_in_250_ms_is_unresponsive_and_the_next_is_walked() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    bus.apps[thunar.app].hung = true;
    let other = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(other, "Untitled", (700, 0, 500, 500));
    bus.add(window, button("Save"));
    let start = bus.clock;
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Screen));
    let stopped = named(&tree, "thunar");
    assert_eq!(stopped.states, [State::Unresponsive]);
    assert_eq!((stopped.bounds, stopped.cut), (None, true));
    let _ = named(&tree, "Save");
    let waited = source.bus().clock - start;
    assert!(
        waited >= Duration::from_millis(250) && waited < Duration::from_secs(1),
        "{waited:?}"
    );
}

#[test]
fn a_chunk_is_read_in_one_batch_within_the_budget() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("thunar", 1200, "gtk", "3.24.49");
    let window = bus.window(app, "Many", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    for at in 0..100 {
        bus.add(window, object(role::LABEL, &format!("label {at}")));
    }
    let mut source = x11(bus);
    let mut few = params(Scope::Focused);
    few.max_elements = 30;
    let tree = read(&mut source, &mut Refs::new(1), &few);
    assert_eq!(tree.truncated, Some(Truncation::Elements));
    let rounds = &source.bus().rounds;
    assert!(
        rounds.contains(&(30 * 4)),
        "30 children's first batch at once: {rounds:?}"
    );
    assert!(rounds.iter().all(|&round| round <= 64 * 4));
    let mut all = params(Scope::Focused);
    all.max_elements = 2000;
    source.bus().rounds.clear();
    let tree = read(&mut source, &mut Refs::new(1), &all);
    assert_eq!(tree.listed, 101);
    assert!(source.bus().rounds.contains(&(64 * 4)));
}

#[test]
fn an_app_whose_getall_errs_is_read_by_get_and_never_gone() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("dolphin", 1800, "Qt", "6.8.2");
    let window = bus.window(app, "Home - Dolphin", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut places = object(role::LIST, "Places");
    places.interfaces.push(interface::SELECTION);
    let places = bus.add(window, places);
    let mut home = with(object(role::LIST_ITEM, "Home"), &[state::SELECTABLE]);
    home.interfaces.push(interface::ACTION);
    home.actions = vec!["Press".into(), "SetFocus".into()];
    bus.add(places, home);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    let home = named(&tree, "Home");
    assert_eq!(home.actions, [Action::Invoke, Action::Select]);
    let _ = named(&tree, "Places");
    let asked = &source.bus().asked;
    let get_alls = asked
        .iter()
        .filter(|asked| asked.args == source::Args::Text(interface::ACCESSIBLE))
        .count();
    assert_eq!(get_alls, 1, "one GetAll fails, then the app reads by Get");
}

#[test]
fn an_unknown_object_answer_to_get_role_is_gone() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(app, "Untitled", (0, 0, 500, 500));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let gone = bus.add(window, button("Gone"));
    bus.add(window, button("Kept"));
    bus.answers.insert(
        (gone, "GetRole"),
        Err(Failure::Named(
            "org.freedesktop.DBus.Error.UnknownObject".into(),
        )),
    );
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert!(tree.elements.iter().all(|element| element.name != "Gone"));
    assert!(!named(&tree, "Untitled").cut);
    let _ = named(&tree, "Kept");
}

// An element that went away answers GetAll, GetRole and GetState UnknownObject, as at-spi2-core's droute does for a
// path without an object, often on the read after an action closed it; its GTK app stays on GetAll.
#[test]
fn an_element_gone_before_its_read_keeps_its_app_on_getall() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(app, "Untitled", (0, 0, 500, 500));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let gone = bus.add(window, button("Gone"));
    bus.add(window, button("Kept"));
    for method in ["GetAll", "GetRole", "GetState", "GetInterfaces"] {
        bus.answers.insert(
            (gone, method),
            Err(Failure::Named(
                "org.freedesktop.DBus.Error.UnknownObject".into(),
            )),
        );
    }
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert!(tree.elements.iter().all(|element| element.name != "Gone"));
    let _ = named(&tree, "Kept");
    source.bus().asked.clear();
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    let _ = named(&tree, "Kept");
    let asked = &source.bus().asked;
    assert!(
        asked
            .iter()
            .any(|asked| asked.args == source::Args::Text(interface::ACCESSIBLE))
    );
    assert!(
        asked
            .iter()
            .all(|asked| asked.args != source::Args::Texts(interface::ACCESSIBLE, "Name")),
        "the app stays on GetAll"
    );
}

// A connection that closes after a read, then one that is closed at once, then one that stays.
#[test]
fn a_closed_connection_says_so_and_the_next_job_connects_again() {
    let mut probe = x11({
        let mut bus = FakeBus::new(Instant::now());
        thunar(&mut bus);
        bus
    });
    read(&mut probe, &mut Refs::new(1), &params(Scope::Focused));
    let calls = probe.bus().asked.len();
    let made = std::rc::Rc::new(std::cell::Cell::new(0));
    let counted = std::rc::Rc::clone(&made);
    let mut reads = source::Reads::new(
        move || {
            counted.set(counted.get() + 1);
            let mut bus = FakeBus::new(Instant::now());
            thunar(&mut bus);
            bus.closes = match counted.get() {
                1 => Some(calls),
                2 => Some(0),
                _ => None,
            };
            Ok(bus)
        },
        false,
        0xaa,
    );
    let mut serve = |job| reads.serve(job, Instant::now());
    let alpha = |tree: &serde_json::Value| {
        tree["elements"]
            .as_array()
            .unwrap()
            .iter()
            .find(|element| element["name"] == "alpha")
            .map(|element| element["ref"].as_str().unwrap().to_string())
            .unwrap()
    };
    let before = alpha(&serve(walk::Job::Tree(params(Scope::Focused))).unwrap());
    let error = serve(walk::Job::Tree(params(Scope::Focused))).unwrap_err();
    assert_eq!(error.code, RpcError::SYSTEM_ERROR);
    assert!(
        error
            .message
            .contains("connection to the accessibility bus closed"),
        "{}",
        error.message
    );
    let after = alpha(&serve(walk::Job::Tree(params(Scope::Focused))).unwrap());
    assert_ne!(before, after);
    let old = ActParams {
        reference: before,
        action: Action::Select,
        value: None,
        timeout_ms: 5000,
        epoch: EPOCH.into(),
    };
    let stale = serve(walk::Job::Act(old)).unwrap_err();
    assert_eq!(stale.code, RpcError::STALE);
    assert_eq!(made.get(), 3);
}

#[test]
fn the_first_of_two_focused_elements_at_one_depth_is_marked() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(app, "Untitled", (0, 0, 500, 500));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    bus.add(window, with(button("First"), &[state::FOCUSED]));
    bus.add(window, with(button("Second"), &[state::FOCUSED]));
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(focused(&tree), ["First"]);
}

// Decision 8: without xrandr an X11 tree cannot be held to the screenshot and fails; an action still answers, without
// a box.
#[test]
fn an_x_screen_that_cannot_be_read_fails_the_tree_and_not_an_action() {
    let mut bus = FakeBus::new(Instant::now());
    thunar(&mut bus);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let beta = named(&tree, "beta").reference.clone();
    source.bus().screen = Err("xrandr: not found".into());
    let arrived = source.bus().clock;
    let error = walk::tree(
        &mut source,
        &mut refs,
        &params(Scope::Focused),
        0xaa,
        arrived,
    )
    .unwrap_err();
    assert_eq!(error.code, RpcError::SYSTEM_ERROR);
    assert!(
        error.message.contains("X screen") && error.message.contains("xrandr: not found"),
        "{}",
        error.message
    );
    let result = act(&mut source, &mut refs, &beta, Action::Select, None).unwrap();
    assert_eq!(result.effect, Effect::Changed);
    let element = result.element.unwrap();
    assert_eq!(element.bounds, None);
    assert!(!element.states.contains(&State::Offscreen));
}

#[test]
fn a_container_that_manages_descendants_is_read_by_index_and_cut_after_a_chunk_that_shows_nothing()
{
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("thunar", 1200, "gtk", "3.24.49");
    let window = bus.window(app, "Files", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut list = with(
        object(role::TABLE, "File list"),
        &[state::MANAGES_DESCENDANTS],
    );
    list.interfaces.push(interface::TABLE);
    let list = bus.add(window, list);
    for at in 0..300 {
        let mut row = cell(&format!("file {at}"), &["activate"]);
        if at >= 70 {
            row.states = States::default().with(state::ENABLED);
        }
        bus.add(list, row);
    }
    let mut source = x11(bus);
    let mut budget = params(Scope::Focused);
    budget.max_elements = 2000;
    let tree = read(&mut source, &mut Refs::new(1), &budget);
    let files = tree
        .elements
        .iter()
        .filter(|element| element.name.starts_with("file "))
        .count();
    assert_eq!(files, 70);
    assert!(named(&tree, "File list").cut);
    let bus = source.bus();
    assert!(
        bus.asked
            .iter()
            .any(|asked| asked.method == "GetChildAtIndex")
    );
    assert!(
        bus.asked
            .iter()
            .filter(|asked| asked.method == "GetChildAtIndex")
            .count()
            <= 192,
        "three chunks read"
    );
}

#[test]
fn get_children_past_its_limit_reads_by_index() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("thunar", 1200, "gtk", "3.24.49");
    let window = bus.window(app, "Files", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let list = bus.add(window, object(role::LIST, "Huge"));
    bus.objects[list].too_many = true;
    for name in ["one", "two", "three"] {
        bus.add(list, object(role::LIST_ITEM, name));
    }
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    for name in ["one", "two", "three"] {
        assert_eq!(named(&tree, name).role, Role::Listitem);
    }
}

#[test]
fn a_child_on_another_bus_name_is_named_by_its_process() {
    let mut bus = FakeBus::new(Instant::now());
    let panel = bus.app("xfce4-panel", 1000, "gtk", "3.24.49");
    let window = bus.window(panel, "xfce4-panel", (0, 0, 1280, 30));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let plugin = bus.app("wrapper-2.0", 1100, "gtk", "3.24.49");
    let socket = bus.add_to(window, plugin, object(role::FILLER, ""));
    bus.add(socket, button("Clock"));
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(named(&tree, "Clock").app.as_deref(), Some("wrapper-2.0"));
    assert_eq!(
        named(&tree, "xfce4-panel").app.as_deref(),
        Some("xfce4-panel")
    );
}

#[test]
fn hidden_subtrees_are_left_out_unless_offscreen() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("xfce4-settings-manager", 1300, "gtk", "3.24.49");
    let window = bus.window(app, "Settings", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut page = object(role::PANEL, "Other page");
    page.states = States::default().with(state::ENABLED);
    let page = bus.add(window, page);
    let mut behind = button("Behind");
    behind.states = States::default().with(state::ENABLED);
    bus.add(page, behind);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert!(tree.elements.iter().all(|element| element.name != "Behind"));
    let mut offscreen = params(Scope::Focused);
    offscreen.offscreen = true;
    let tree = read(&mut source, &mut Refs::new(1), &offscreen);
    assert!(named(&tree, "Behind").states.contains(&State::Offscreen));
}

#[test]
fn an_app_that_leaves_the_bus_makes_its_refs_stale() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let alpha = named(&tree, "alpha").reference.clone();
    source.bus().apps[thunar.app].gone = true;
    let error = act(&mut source, &mut refs, &alpha, Action::Invoke, None).unwrap_err();
    assert_eq!(error.code, RpcError::STALE);
    let _ = thunar.window;
}

#[test]
fn a_timeout_at_the_deadline_cuts_the_tree_without_blaming_the_app() {
    let mut bus = FakeBus::new(Instant::now());
    let app = bus.app("thunar", 1200, "gtk", "3.24.49");
    let window = bus.window(app, "Deep", (0, 0, 800, 600));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    let mut parent = window;
    for depth in 0..20 {
        parent = bus.add(parent, object(role::PANEL, &format!("level {depth}")));
    }
    bus.per_round = Duration::from_millis(100);
    let mut source = x11(bus);
    let mut short = params(Scope::Focused);
    short.timeout_ms = 1000;
    let tree = read(&mut source, &mut Refs::new(1), &short);
    assert_eq!(tree.truncated, Some(Truncation::Time));
    assert!(
        tree.elements
            .iter()
            .all(|element| !element.states.contains(&State::Unresponsive))
    );
}

#[test]
fn an_exo_cursor_item_is_focused_only_while_its_view_is() {
    let desktop = |view_focused: bool| {
        let mut bus = FakeBus::new(Instant::now());
        let app = bus.app("xfce4-settings-manager", 1300, "gtk", "3.24.49");
        let window = bus.window(app, "Settings", (0, 0, 800, 600));
        bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
        let mut search = with(object(role::TEXT, "Search"), &[state::EDITABLE]);
        if !view_focused {
            search.states = search.states.with(state::FOCUSED);
        }
        bus.add(window, search);
        let mut view = object(role::LAYERED_PANE, "Personal");
        view.interfaces.push(interface::SELECTION);
        if view_focused {
            view.states = view.states.with(state::FOCUSED);
        }
        let view = bus.add(window, view);
        let mut item = with(
            object(role::ICON, "Appearance"),
            &[state::SELECTABLE, state::FOCUSED],
        );
        item.interfaces.push(interface::ACTION);
        item.actions = vec!["activate".into()];
        bus.add(view, item);
        bus
    };
    let mut source = x11(desktop(false));
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(focused(&tree), ["Search"]);
    assert_eq!(named(&tree, "Appearance").role, Role::Listitem);
    let mut source = x11(desktop(true));
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(focused(&tree), ["Appearance"]);
}

#[test]
fn the_focused_element_is_marked_once_in_the_active_app_only() {
    let mut bus = FakeBus::new(Instant::now());
    let other = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = bus.window(other, "Untitled", (700, 0, 500, 500));
    bus.add(window, with(button("Save"), &[state::FOCUSED]));
    let thunar = thunar(&mut bus);
    let row = bus.objects[thunar.alpha].children[2];
    bus.objects[thunar.table].states = bus.objects[thunar.table].states.with(state::FOCUSED);
    bus.objects[row].states = bus.objects[row].states.with(state::FOCUSED);
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Screen));
    assert_eq!(focused(&tree), ["alpha"]);
}

#[test]
fn apps_are_named_by_their_executable() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    bus.objects[bus.apps[thunar.app].root].name = "Thunar File Manager".into();
    let mut source = x11(bus);
    let tree = read(&mut source, &mut Refs::new(1), &params(Scope::Focused));
    assert_eq!(tree.elements[0].app.as_deref(), Some("thunar"));
}

#[test]
fn a_false_answer_is_refused_naming_the_action() {
    let mut bus = FakeBus::new(Instant::now());
    let thunar = thunar(&mut bus);
    let mut source = x11(bus);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let alpha = named(&tree, "alpha").reference.clone();
    let wrong = act(&mut source, &mut refs, &alpha, Action::Toggle, None).unwrap_err();
    assert_eq!(wrong.code, RpcError::SYSTEM_ERROR);
    assert!(
        wrong.message.ends_with("it takes invoke, select"),
        "{}",
        wrong.message
    );
    source.bus().act_answer = Some(Ok(Acted::Yes(false)));
    let refused = act(&mut source, &mut refs, &alpha, Action::Invoke, None).unwrap_err();
    assert_eq!(refused.code, RpcError::SYSTEM_ERROR);
    assert!(
        refused.message.contains("did not take the action"),
        "{}",
        refused.message
    );
    source.bus().act_answer = Some(Err(Failure::TimedOut));
    let late = act(&mut source, &mut refs, &alpha, Action::Invoke, None).unwrap();
    assert!(!late.answered);
    let _ = thunar.window;
}
