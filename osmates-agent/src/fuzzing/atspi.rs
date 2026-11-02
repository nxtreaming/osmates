// agent_atspi_replies (ADR-0146): AT-SPI's replies through the helper's rules and the walk. Seven bytes pick the scope,
// offscreen, Wayland, the budget and the X screen's size; the rest answers each call in turn, as fake.rs's ScriptBus.

use std::time::Instant;

use crate::tree::atspi::fake::{FakeBus, Object, ScriptBus, body, object};
use crate::tree::atspi::replies::{Body, signature};
use crate::tree::atspi::source::{Answer, AtspiSource, Bus, Failure};
use crate::tree::atspi::{States, interface, role, state};
use crate::tree::refs::Refs;
use crate::tree::walk::{
    self, APP_CHARS, ID_CHARS, MAX_ANSWER, NAME_CHARS, NATIVE_CHARS, Tree, VALUE_CHARS,
};
use crate::tree::{ActParams, Action, Scope, TreeParams};

const HEADER: usize = 7;
const EPOCH: &str = "00000000000000aa";
// Elements that list actions and are acted on.
const ACTED: usize = 6;

#[derive(Debug, Clone, Copy)]
pub struct Header {
    pub screen_scope: bool,
    pub offscreen: bool,
    pub wayland: bool,
    pub budget: u16,
    pub screen: (u16, u16),
}

impl Header {
    fn read(data: &[u8]) -> Option<Header> {
        let head = data.get(..HEADER)?;
        Some(Header {
            screen_scope: head[0] & 1 != 0,
            offscreen: head[0] & 2 != 0,
            wayland: head[0] & 4 != 0,
            budget: u16::from_be_bytes([head[1], head[2]]).clamp(1, 2000),
            screen: (
                u16::from_be_bytes([head[3], head[4]]).clamp(1, 8192),
                u16::from_be_bytes([head[5], head[6]]).clamp(1, 8192),
            ),
        })
    }

    fn bytes(&self) -> Vec<u8> {
        let flags = u8::from(self.screen_scope)
            | (u8::from(self.offscreen) << 1)
            | (u8::from(self.wayland) << 2);
        let mut bytes = vec![flags];
        bytes.extend_from_slice(&self.budget.to_be_bytes());
        bytes.extend_from_slice(&self.screen.0.to_be_bytes());
        bytes.extend_from_slice(&self.screen.1.to_be_bytes());
        bytes
    }

    fn params(&self, scope: Scope, reference: Option<String>) -> TreeParams {
        TreeParams {
            scope,
            reference,
            max_depth: 30,
            max_elements: u32::from(self.budget),
            offscreen: self.offscreen,
            timeout_ms: 5000,
            epoch: EPOCH.into(),
        }
    }
}

// What the target checks: each tree and acted element, with the refs' tag when it was given.
enum Read {
    Tree(Tree, String),
    Element(walk::Element, String),
}

// The calls the target makes, the same whichever bus answers them.
fn drive<B: Bus>(source: &mut AtspiSource<B>, header: &Header) -> Vec<Read> {
    let mut refs = Refs::new(7);
    let mut reads = Vec::new();
    let scope = if header.screen_scope {
        Scope::Screen
    } else {
        Scope::Focused
    };
    let arrived = source.bus().now();
    let Ok(tree) = walk::tree(
        source,
        &mut refs,
        &header.params(scope, None),
        0xaa,
        arrived,
    ) else {
        return reads;
    };
    let acted: Vec<(String, Vec<Action>)> = tree
        .elements
        .iter()
        .filter(|element| !element.actions.is_empty())
        .take(ACTED)
        .map(|element| (element.reference.clone(), element.actions.clone()))
        .collect();
    let first = tree
        .elements
        .first()
        .map(|element| element.reference.clone());
    reads.push(Read::Tree(tree, refs.tag().to_string()));
    for (reference, actions) in acted {
        for action in actions {
            let params = ActParams {
                reference: reference.clone(),
                action,
                value: (action == Action::SetValue).then(|| "1".to_string()),
                timeout_ms: 5000,
                epoch: EPOCH.into(),
            };
            let arrived = source.bus().now();
            if let Ok(result) = walk::act(source, &mut refs, &params, 0xaa, arrived)
                && let Some(element) = result.element
            {
                reads.push(Read::Element(element, refs.tag().to_string()));
            }
        }
    }
    if let Some(first) = first {
        let arrived = source.bus().now();
        let params = header.params(Scope::Element, Some(first));
        if let Ok(tree) = walk::tree(source, &mut refs, &params, 0xaa, arrived) {
            reads.push(Read::Tree(tree, refs.tag().to_string()));
        }
    }
    reads
}

fn check_element(element: &walk::Element, tag: &str, header: &Header) {
    assert!(
        element.name.chars().count() <= NAME_CHARS,
        "a name within its cut"
    );
    assert!(
        element.native.chars().count() <= NATIVE_CHARS,
        "a native type within its cut"
    );
    assert!(
        element.id.chars().count() <= ID_CHARS,
        "an id within its cut"
    );
    assert!(
        element
            .value
            .as_ref()
            .is_none_or(|value| value.chars().count() <= VALUE_CHARS),
        "a value within its cut"
    );
    assert!(
        element
            .app
            .as_ref()
            .is_none_or(|app| app.chars().count() <= APP_CHARS),
        "an app within its cut"
    );
    assert!(
        element.reference.starts_with(tag),
        "a ref of the helper's tag"
    );
    if let Some([x, y, width, height]) = element.bounds {
        assert!(!header.wayland, "no box on Wayland");
        let (right, bottom) = (
            i64::from(x) + i64::from(width),
            i64::from(y) + i64::from(height),
        );
        assert!(
            x >= 0
                && y >= 0
                && width > 0
                && height > 0
                && right <= i64::from(header.screen.0)
                && bottom <= i64::from(header.screen.1),
            "a box inside the display"
        );
    }
}

fn check(read: &Read, header: &Header) {
    match read {
        Read::Tree(tree, tag) => {
            assert!(
                tree.elements.len() <= usize::from(header.budget),
                "no more elements than the budget"
            );
            assert_eq!(
                tree.display.is_none(),
                header.wayland,
                "a display on X11 only"
            );
            let size: usize = tree
                .elements
                .iter()
                .map(|element| serde_json::to_vec(element).map_or(0, |json| json.len() + 1))
                .sum();
            assert!(size <= MAX_ANSWER, "an answer within MAX_ANSWER");
            for element in &tree.elements {
                check_element(element, tag, header);
            }
            let focused = tree
                .elements
                .iter()
                .filter(|element| element.states.contains(&walk::State::Focused))
                .count();
            assert!(focused <= 1, "one focused element at most");
        }
        Read::Element(element, tag) => check_element(element, tag, header),
    }
}

pub fn replies(data: &[u8]) {
    let Some(header) = Header::read(data) else {
        return;
    };
    let screen = (u32::from(header.screen.0), u32::from(header.screen.1));
    let bus = ScriptBus::new(&data[HEADER..], Instant::now(), screen);
    let mut source = AtspiSource::new(bus, header.wayland);
    for read in drive(&mut source, &header) {
        check(&read, &header);
    }
}

fn header(screen_scope: bool) -> Header {
    Header {
        screen_scope,
        offscreen: false,
        wayland: false,
        budget: 500,
        screen: (1280, 800),
    }
}

// A seed: the fake desktop's answers to the target's calls, after the header.
fn record(bus: FakeBus, header: Header) -> Vec<u8> {
    let mut bus = bus;
    bus.script = Some(Vec::new());
    let mut source = AtspiSource::new(bus, header.wayland);
    drive(&mut source, &header);
    [
        header.bytes(),
        source.bus().script.take().unwrap_or_default(),
    ]
    .concat()
}

fn with(mut object: Object, states: &[u32]) -> Object {
    for state in states {
        object.states = object.states.with(*state);
    }
    object
}

fn actions(mut object: Object, names: &[&str]) -> Object {
    object.interfaces.push(interface::ACTION);
    object.actions = names.iter().map(|name| name.to_string()).collect();
    object
}

fn active(bus: &mut FakeBus, app: usize, name: &str) -> usize {
    let window = bus.window(app, name, (0, 27, 650, 514));
    bus.objects[window].states = bus.objects[window].states.with(state::ACTIVE);
    window
}

// xfwm4's childless ACTIVE window, then Thunar's Detailed List with row cells of 0 px cells named like the row.
fn thunar(bus: &mut FakeBus, columns: i32) -> usize {
    let xfwm = bus.app("xfwm4", 900, "gtk", "3.24.49");
    let root = bus.apps[xfwm].root;
    bus.add(root, with(object(role::WINDOW, ""), &[state::ACTIVE]));
    let app = bus.app("thunar", 1200, "gtk", "3.24.49");
    let window = active(bus, app, "lx05 - Thunar");
    let mut table = with(
        object(role::TABLE, ""),
        &[state::FOCUSABLE, state::FOCUSED, state::MANAGES_DESCENDANTS],
    );
    table
        .interfaces
        .extend([interface::SELECTION, interface::TABLE]);
    table.columns = columns;
    let table = bus.add(window, table);
    for name in ["Name", "Size", "Type", "Date Modified"]
        .iter()
        .take(columns as usize)
    {
        bus.add(table, object(role::TABLE_COLUMN_HEADER, name));
    }
    for (at, name) in ["alpha", "beta"].into_iter().enumerate() {
        let y = 100 + 25 * at as i32;
        let cell = |name: &str, x: i32, width: i32| {
            let mut cell = actions(
                with(object(role::TABLE_CELL, name), &[state::SELECTABLE]),
                &["expand or contract", "edit", "activate"],
            );
            cell.extents = (x, y, width, 24);
            cell
        };
        let row = bus.add(table, cell("", 7, 166));
        bus.add(row, cell("", 7, 0));
        bus.add(row, cell(name, 7, 0));
        bus.add(row, cell(name, 47, 130));
        for column in 1..columns {
            bus.add(table, cell("4.0 KiB", 180 + 80 * column, 80));
        }
    }
    let side = bus.add(window, object(role::SCROLL_PANE, ""));
    let entry = bus.add(
        side,
        with(object(role::TEXT, "/home/dat/lx05"), &[state::EDITABLE]),
    );
    bus.objects[entry]
        .interfaces
        .extend([interface::EDITABLE_TEXT, interface::TEXT]);
    bus.objects[entry].text = Some("/home/dat/lx05".into());
    bus.add(entry, actions(object(role::ICON, ""), &[""]));
    app
}

// Settings Manager: its search field, buttons whose GetName is 'click', and an icon view as exo's accessible would give.
fn settings(bus: &mut FakeBus) -> usize {
    let app = bus.app("xfce4-settings-manager", 1300, "gtk", "3.24.49");
    let window = active(bus, app, "Settings");
    let mut search = with(
        object(role::TEXT, "Search"),
        &[state::EDITABLE, state::FOCUSABLE, state::FOCUSED],
    );
    search
        .interfaces
        .extend([interface::EDITABLE_TEXT, interface::TEXT]);
    search.text = Some(String::new());
    bus.add(window, actions(search, &["activate"]));
    for name in ["Help", "All Settings", "Close"] {
        bus.add(
            window,
            actions(
                with(object(role::PUSH_BUTTON, name), &[state::FOCUSABLE]),
                &["click"],
            ),
        );
    }
    let mut view = object(role::LAYERED_PANE, "Personal");
    view.interfaces.push(interface::SELECTION);
    let view = bus.add(window, view);
    for name in ["Appearance", "Mouse and Touchpad"] {
        bus.add(
            view,
            actions(
                with(
                    object(role::ICON, name),
                    &[state::SELECTABLE, state::FOCUSED],
                ),
                &["activate"],
            ),
        );
    }
    let mut split = object(role::SPLIT_PANE, "");
    split.interfaces.push(interface::VALUE);
    split.value = Some((200.0, 0.0, 800.0));
    bus.add(window, split);
    app
}

fn qt(bus: &mut FakeBus) {
    let app = bus.app("dolphin", 1800, "Qt", "6.8.2");
    let window = active(bus, app, "Home - Dolphin");
    let mut places = object(role::LIST, "Places");
    places.interfaces.push(interface::SELECTION);
    let places = bus.add(window, places);
    for name in ["Home", "Desktop", "Trash"] {
        bus.add(
            places,
            actions(
                with(
                    object(role::LIST_ITEM, name),
                    &[state::SELECTABLE, state::FOCUSABLE],
                ),
                &["Press", "SetFocus"],
            ),
        );
    }
}

fn raw(signature: &str, bytes: Vec<u8>) -> Answer {
    Ok(Body {
        signature: signature.into(),
        bytes,
        big_endian: false,
    })
}

pub fn seeds() -> Vec<(&'static str, String, Vec<u8>)> {
    let mut seeds = Vec::new();
    let mut seed = |label: &str, bytes: Vec<u8>| {
        seeds.push(("agent_atspi_replies", label.to_string(), bytes));
    };
    let start = Instant::now();

    let mut bus = FakeBus::new(start);
    thunar(&mut bus, 2);
    seed("thunar-detailed-list", record(bus, header(false)));

    let mut bus = FakeBus::new(start);
    thunar(&mut bus, 4);
    seed("gtk3-table-of-four-columns", record(bus, header(true)));

    let mut bus = FakeBus::new(start);
    settings(&mut bus);
    seed("settings-manager", record(bus, header(false)));

    let mut bus = FakeBus::new(start);
    qt(&mut bus);
    seed("qt-without-get-all", record(bus, header(false)));

    let mut bus = FakeBus::new(start);
    thunar(&mut bus, 2);
    seed(
        "wayland",
        record(
            bus,
            Header {
                wayland: true,
                ..header(true)
            },
        ),
    );

    let mut bus = FakeBus::new(start);
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = active(&mut bus, app, "References");
    let child = bus.add(window, object(role::LABEL, "kept"));
    let (to, path) = bus.reference(child);
    let list: Vec<(String, String)> = vec![
        (String::new(), "/org/a11y/atspi/accessible/9".into()),
        (
            "org.example.Other".into(),
            "/org/a11y/atspi/accessible/9".into(),
        ),
        (to.clone(), "/org/a11y/atspi/null".into()),
        (to, path.as_str().to_string()),
    ];
    bus.answers.insert(
        (window, "GetChildren"),
        Ok(body(signature::CHILDREN, &list)),
    );
    seed(
        "references-empty-and-well-known",
        record(bus, header(false)),
    );

    let mut bus = FakeBus::new(start);
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = active(&mut bus, app, "Roles");
    for role in [role::SWITCH, 131, u32::MAX] {
        let mut odd = actions(object(role, "odd"), &["toggle"]);
        odd.states = States([u32::MAX, u32::MAX]);
        odd.interfaces
            .extend(["org.a11y.atspi.Hyperlink2", "org.example.Unknown"]);
        bus.add(window, odd);
    }
    seed("roles-and-states-past-atspis", record(bus, header(true)));

    let mut bus = FakeBus::new(start);
    let app = bus.app("firefox-esr", 1900, "Gecko", "153.6.0");
    let window = active(&mut bus, app, "lx05 scroll");
    let document = bus.add(window, object(role::DOCUMENT_WEB, "lx05 scroll"));
    for (name, extents) in [
        ("minimum", (i32::MIN, i32::MIN, i32::MAX, i32::MAX)),
        ("maximum", (i32::MAX, i32::MAX, 10, 10)),
        ("negative size", (5, 5, -1, -1)),
    ] {
        let mut odd = actions(object(role::PUSH_BUTTON, name), &["press"]);
        odd.extents = extents;
        bus.add(document, odd);
    }
    let mut far = actions(object(role::PUSH_BUTTON, "lx05 far button"), &["press"]);
    far.states = States::default().with(state::ENABLED);
    far.extents = (8, 6185, 131, 25);
    bus.add(document, far);
    seed(
        "extents-at-i32-limits",
        record(
            bus,
            Header {
                offscreen: true,
                ..header(false)
            },
        ),
    );

    let mut bus = FakeBus::new(start);
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = active(&mut bus, app, "Values");
    for (name, value) in [
        ("nan", (f64::NAN, 0.0, 1.0)),
        ("inverted", (5.0, 10.0, 0.0)),
    ] {
        let mut slider = object(role::SLIDER, name);
        slider.interfaces.push(interface::VALUE);
        slider.value = Some(value);
        bus.add(window, slider);
    }
    seed("values-nan-and-inverted", record(bus, header(false)));

    let mut bus = FakeBus::new(start);
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = active(&mut bus, app, "Names");
    bus.add(window, object(role::LABEL, &"x".repeat(1 << 16)));
    bus.add(
        window,
        object(role::LABEL, "bidi \u{202e}cba\u{202c} and \u{7} bell"),
    );
    seed("names-long-and-control", record(bus, header(false)));

    let mut bus = FakeBus::new(start);
    let app = bus.app("mousepad", 1700, "gtk", "3.24.49");
    let window = active(&mut bus, app, "Signatures");
    let wrong = bus.add(window, object(role::LABEL, "wrong"));
    bus.answers.insert(
        (wrong, "GetRole"),
        raw("s", body("s", &"push button").bytes),
    );
    bus.answers
        .insert((wrong, "GetState"), raw(signature::STATES, vec![0xff; 3]));
    seed("bodies-of-another-signature", record(bus, header(false)));

    let mut bus = FakeBus::new(start);
    let app = thunar(&mut bus, 2);
    bus.leaves = Some((app, 40));
    seed("app-leaves-mid-walk", record(bus, header(true)));

    let mut bus = FakeBus::new(start);
    let app = bus.app("thunar", 1200, "gtk", "3.24.49");
    let window = active(&mut bus, app, "Huge");
    let mut list = with(object(role::TABLE, "huge"), &[state::MANAGES_DESCENDANTS]);
    list.child_count = Some(i32::MAX);
    let list = bus.add(window, list);
    for name in ["one", "two", "three"] {
        bus.add(list, object(role::TABLE_CELL, name));
    }
    seed(
        "a-child-count-of-2-to-the-31",
        record(
            bus,
            Header {
                budget: 200,
                ..header(false)
            },
        ),
    );

    let mut bus = FakeBus::new(start);
    let app = thunar(&mut bus, 2);
    bus.apps[app].hung = true;
    settings(&mut bus);
    bus.answers
        .insert((1, "GetExtents"), Err(Failure::TimedOut));
    seed("an-app-that-does-not-answer", record(bus, header(true)));

    seeds
}

#[cfg(test)]
mod tests {
    use super::*;

    type Listed = (String, walk::Role, Option<[i32; 4]>, Vec<Action>);

    fn trees(reads: &[Read]) -> Vec<Vec<Listed>> {
        reads
            .iter()
            .filter_map(|read| match read {
                Read::Tree(tree, _) => Some(
                    tree.elements
                        .iter()
                        .map(|element| {
                            (
                                element.name.clone(),
                                element.role,
                                element.bounds,
                                element.actions.clone(),
                            )
                        })
                        .collect(),
                ),
                Read::Element(..) => None,
            })
            .collect()
    }

    // A seed answers the target's calls as the fake desktop did, so its mutations start from a whole desktop.
    #[test]
    fn a_seed_replays_the_fake_desktops_trees() {
        let desktop = || {
            let mut bus = FakeBus::new(Instant::now());
            thunar(&mut bus, 2);
            bus
        };
        let mut fake = AtspiSource::new(desktop(), false);
        let expected = trees(&drive(&mut fake, &header(false)));
        assert!(expected[0].len() > 8, "{expected:?}");
        assert!(expected[0].iter().any(|(name, ..)| name == "alpha"));
        let seed = record(desktop(), header(false));
        let mut script = AtspiSource::new(
            ScriptBus::new(&seed[HEADER..], Instant::now(), (1280, 800)),
            false,
        );
        assert_eq!(trees(&drive(&mut script, &header(false))), expected);
    }
}
