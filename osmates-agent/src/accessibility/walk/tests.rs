use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use super::*;
use crate::accessibility::Action;

pub const EPOCH: &str = "00000000000000aa";

// The control types only the tests use.
pub mod controls {
    pub const BUTTON: i32 = 50000;
    pub const EDIT: i32 = 50004;
    pub const LIST_ITEM: i32 = 50007;
    pub const LIST: i32 = 50008;
    pub const DOCUMENT: i32 = 50030;
    pub const PANE: i32 = 50033;
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum Op {
    Root,
    FirstChild,
    NextSibling,
    Text,
    Value,
    Refresh,
    Perform,
}

#[derive(Debug, Clone, Default)]
pub struct FakeNode {
    pub props: Props,
    pub parent: Option<usize>,
    pub children: Vec<usize>,
    pub text: Option<String>,
    pub value: Option<String>,
}

// A tree of nodes by index, with windows that name their root nodes, and a clock that moves with every call.
pub struct FakeSource {
    pub nodes: Vec<FakeNode>,
    pub windows: Vec<Window>,
    pub uia_roots: Vec<usize>,
    pub roots: HashMap<usize, usize>,
    pub focus: Option<usize>,
    pub focused: Option<usize>,
    // Whether focus() ran in this request, as UIA's focused element is read there.
    pub focus_read: bool,
    pub foreground: usize,
    pub hosted: HashMap<usize, Vec<u32>>,
    pub integrity: HashMap<u32, u32>,
    pub own: u32,
    pub hung: HashSet<usize>,
    pub probed: Vec<usize>,
    pub apps: HashMap<u32, String>,
    pub display: Bounds,
    pub clock: Instant,
    pub per_call: Duration,
    pub faults: HashMap<(usize, Op), Fault>,
    pub roots_fault: Option<Fault>,
    pub gone: HashSet<usize>,
    // Nodes that go away from their parent when their children are asked for.
    pub vanishing: HashSet<usize>,
    pub performed: Vec<(usize, Call, bool)>,
    pub calls: usize,
    pub text_reads: Vec<(usize, usize)>,
    pub value_reads: Vec<usize>,
}

impl FakeSource {
    pub fn new(start: Instant) -> FakeSource {
        FakeSource {
            nodes: Vec::new(),
            windows: Vec::new(),
            uia_roots: Vec::new(),
            roots: HashMap::new(),
            focus: None,
            focused: None,
            focus_read: false,
            foreground: 0,
            hosted: HashMap::new(),
            integrity: HashMap::new(),
            own: 0x2000,
            hung: HashSet::new(),
            probed: Vec::new(),
            apps: HashMap::from([
                (10, "Notepad.exe".to_string()),
                (20, "explorer.exe".to_string()),
            ]),
            display: Bounds {
                x: 0,
                y: 0,
                width: 2880,
                height: 1800,
            },
            clock: start,
            per_call: Duration::from_millis(1),
            faults: HashMap::new(),
            roots_fault: None,
            gone: HashSet::new(),
            vanishing: HashSet::new(),
            performed: Vec::new(),
            calls: 0,
            text_reads: Vec::new(),
            value_reads: Vec::new(),
        }
    }

    pub fn add(&mut self, parent: Option<usize>, props: Props) -> usize {
        let index = self.nodes.len();
        self.nodes.push(FakeNode {
            props,
            parent,
            ..Default::default()
        });
        if let Some(parent) = parent {
            self.nodes[parent].children.push(index);
        }
        index
    }

    // A top-level window of the chain with its root element.
    pub fn window(&mut self, handle: usize, process: u32, name: &str, frame: Rect) -> usize {
        let node = self.add(
            None,
            Props {
                control_type: control::WINDOW,
                name: name.into(),
                rect: Some(frame),
                enabled: true,
                focusable: true,
                process,
                handle,
                patterns: Patterns {
                    window: true,
                    ..Default::default()
                },
                interaction: Some(2),
                ..Default::default()
            },
        );
        self.windows.push(Window {
            handle,
            process,
            title: name.into(),
            frame,
            visible: true,
            minimized: false,
            cloaked: false,
        });
        self.roots.insert(handle, node);
        self.integrity.insert(process, 0x2000);
        node
    }

    fn tick(&mut self) {
        self.calls += 1;
        self.clock += self.per_call;
    }

    fn fault(&self, node: usize, op: Op) -> Result<(), Fault> {
        if self.gone.contains(&node) {
            return Err(Fault::Gone);
        }
        self.faults.get(&(node, op)).cloned().map_or(Ok(()), Err)
    }

    fn found(&self, node: usize) -> (usize, Props) {
        (node, self.nodes[node].props.clone())
    }
}

pub fn rect(left: i32, top: i32, width: i32, height: i32) -> Rect {
    Rect {
        left,
        top,
        right: left + width,
        bottom: top + height,
    }
}

pub fn button(name: &str, process: u32) -> Props {
    Props {
        control_type: control::BUTTON,
        name: name.into(),
        rect: Some(rect(100, 100, 80, 30)),
        enabled: true,
        focusable: true,
        process,
        patterns: Patterns {
            invoke: true,
            ..Default::default()
        },
        ..Default::default()
    }
}

pub fn pane(process: u32) -> Props {
    Props {
        control_type: control::PANE,
        rect: Some(rect(0, 0, 500, 500)),
        enabled: true,
        process,
        ..Default::default()
    }
}

impl Source for FakeSource {
    type Node = usize;

    fn now(&mut self) -> Instant {
        self.clock
    }

    fn set_deadline(&mut self, _: Instant) {
        self.focus_read = false;
    }

    fn display(&mut self) -> Result<Bounds, Fault> {
        Ok(self.display)
    }

    fn windows(&mut self) -> Vec<Window> {
        self.windows.clone()
    }

    fn uia_roots(&mut self) -> Result<Vec<(usize, Props)>, Fault> {
        self.tick();
        if let Some(fault) = self.roots_fault.clone() {
            return Err(fault);
        }
        Ok(self
            .uia_roots
            .iter()
            .map(|&node| self.found(node))
            .collect())
    }

    fn foreground(&mut self) -> usize {
        self.foreground
    }

    fn focus(&mut self) -> Result<Option<Focus<usize>>, Fault> {
        self.tick();
        self.focus_read = true;
        Ok(self.focus.map(|node| Focus {
            handle: self.nodes[node].props.handle,
            top: Some((node, self.nodes[node].props.clone())),
        }))
    }

    fn hosted(&mut self, handle: usize) -> Vec<u32> {
        self.hosted.get(&handle).cloned().unwrap_or_default()
    }

    fn own_integrity(&mut self) -> u32 {
        self.own
    }

    fn integrity(&mut self, process: u32) -> Option<u32> {
        self.integrity.get(&process).copied()
    }

    fn responds(&mut self, handle: usize) -> bool {
        self.probed.push(handle);
        !self.hung.contains(&handle)
    }

    fn apps(&mut self) -> HashMap<u32, String> {
        self.apps.clone()
    }

    fn root(&mut self, handle: usize) -> Result<(usize, Props), Fault> {
        self.tick();
        let node = *self.roots.get(&handle).ok_or(Fault::Gone)?;
        self.fault(node, Op::Root)?;
        Ok(self.found(node))
    }

    fn first_child(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.tick();
        if self.vanishing.remove(node) {
            if let Some(parent) = self.nodes[*node].parent {
                self.nodes[parent].children.retain(|child| child != node);
            }
            self.gone.insert(*node);
        }
        self.fault(*node, Op::FirstChild)?;
        Ok(self.nodes[*node]
            .children
            .first()
            .map(|&child| self.found(child)))
    }

    fn next_sibling(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.tick();
        self.fault(*node, Op::NextSibling)?;
        let Some(parent) = self.nodes[*node].parent else {
            return Ok(None);
        };
        let siblings = &self.nodes[parent].children;
        let position = siblings.iter().position(|&sibling| sibling == *node);
        Ok(position
            .and_then(|position| siblings.get(position + 1))
            .map(|&sibling| self.found(sibling)))
    }

    fn same(&mut self, one: &usize, other: &usize) -> bool {
        one == other
    }

    fn is_focused(&mut self, node: &usize) -> bool {
        self.focus_read && self.focused == Some(*node)
    }

    fn has_focus(&mut self, node: &usize) -> Result<bool, Fault> {
        self.tick();
        Ok(self.focused == Some(*node))
    }

    fn text(&mut self, node: &usize, max: usize) -> Result<String, Fault> {
        self.tick();
        self.fault(*node, Op::Text)?;
        self.text_reads.push((*node, max));
        let text = self.nodes[*node].text.clone().unwrap_or_default();
        Ok(text.chars().take(max).collect())
    }

    fn value(&mut self, node: &usize) -> Result<String, Fault> {
        self.tick();
        self.fault(*node, Op::Value)?;
        self.value_reads.push(*node);
        Ok(self.nodes[*node].value.clone().unwrap_or_default())
    }

    fn refresh(&mut self, node: &usize) -> Result<(usize, Props), Fault> {
        self.tick();
        self.fault(*node, Op::Refresh)?;
        Ok(self.found(*node))
    }

    // Acts as a provider would on the fake's state.
    fn perform(&mut self, node: &usize, call: &Call, auto_set_focus: bool) -> Result<(), Fault> {
        self.tick();
        self.fault(*node, Op::Perform)?;
        self.performed.push((*node, call.clone(), auto_set_focus));
        let props = &mut self.nodes[*node].props;
        match call {
            Call::Toggle => props.toggle = Some(if props.toggle == Some(1) { 0 } else { 1 }),
            Call::Select => props.selected = Some(true),
            Call::Expand => props.expand = Some(1),
            Call::Collapse => props.expand = Some(0),
            Call::SetValue(value) => self.nodes[*node].value = Some(value.clone()),
            Call::SetRange(value) => {
                if let Some(range) = props.range.as_mut() {
                    range.value = *value;
                }
            }
            Call::Focus => {
                props.has_keyboard_focus = true;
                self.focused = Some(*node);
            }
            Call::Invoke | Call::ScrollIntoView => {}
        }
        Ok(())
    }
}

pub fn params(scope: Scope) -> TreeParams {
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

pub fn read(source: &mut FakeSource, refs: &mut Refs<usize>, params: &TreeParams) -> Tree {
    let arrived = source.clock;
    tree(source, refs, params, 0xaa, arrived).unwrap()
}

fn act_on(
    source: &mut FakeSource,
    refs: &mut Refs<usize>,
    reference: &str,
    action: Action,
    value: Option<&str>,
) -> Result<ActResult, RpcError> {
    let arrived = source.clock;
    let params = ActParams {
        reference: reference.into(),
        action,
        value: value.map(str::to_string),
        timeout_ms: 5000,
        epoch: EPOCH.into(),
    };
    act(source, refs, &params, 0xaa, arrived)
}

fn named<'a>(tree: &'a Tree, name: &str) -> &'a Element {
    tree.elements
        .iter()
        .find(|element| element.name == name)
        .unwrap_or_else(|| panic!("no element named {name}: {tree:?}"))
}

fn names(tree: &Tree) -> Vec<(u32, &str)> {
    tree.elements
        .iter()
        .map(|element| (element.depth, element.name.as_str()))
        .collect()
}

fn notepad(source: &mut FakeSource) -> usize {
    let window = source.window(1, 10, "Untitled - Notepad", rect(100, 100, 1000, 800));
    let toolbar = source.add(Some(window), pane(10));
    source.add(Some(toolbar), button("File", 10));
    source.add(Some(toolbar), button("Edit", 10));
    let document = source.add(
        Some(window),
        Props {
            control_type: control::DOCUMENT,
            name: "Text editor".into(),
            rect: Some(rect(110, 200, 980, 690)),
            enabled: true,
            focusable: true,
            has_keyboard_focus: true,
            process: 10,
            patterns: Patterns {
                value: true,
                text: true,
                ..Default::default()
            },
            value_read_only: Some(false),
            ..Default::default()
        },
    );
    source.nodes[document].text = Some("hello".into());
    source.nodes[document].value = Some("from value".into());
    source.focused = Some(document);
    source.focus = Some(window);
    window
}

#[test]
fn lists_a_window_in_preorder_with_refs_and_boxes() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    assert_eq!(
        names(&tree),
        [
            (0, "Untitled - Notepad"),
            (1, "File"),
            (1, "Edit"),
            (1, "Text editor")
        ],
        "the toolbar's unnamed pane is walked, not listed"
    );
    assert_eq!((tree.walked, tree.listed, tree.truncated), (5, 4, None));
    assert_eq!(tree.scope, Scope::Focused);
    assert_eq!(
        tree.display,
        DisplaySize {
            width: 2880,
            height: 1800
        }
    );
    let window = &tree.elements[0];
    assert_eq!(window.role, Role::Window);
    assert_eq!(window.app.as_deref(), Some("Notepad.exe"));
    assert_eq!(window.bounds, Some([100, 100, 1000, 800]));
    assert!(window.reference.starts_with(refs.tag()));
    let file = named(&tree, "File");
    assert_eq!(file.role, Role::Button);
    assert_eq!(file.native, "Button");
    assert_eq!(file.actions, [Action::Invoke, Action::Focus]);
    assert_eq!(file.app, None, "the same process as its parent");
    let document = named(&tree, "Text editor");
    assert_eq!(
        document.value.as_deref(),
        Some("hello"),
        "the Text pattern, not Value"
    );
    assert!(document.states.contains(&State::Focused));
    assert!(document.actions.contains(&Action::SetValue));
    let unique: HashSet<_> = tree
        .elements
        .iter()
        .map(|element| &element.reference)
        .collect();
    assert_eq!(unique.len(), tree.elements.len());
}

#[test]
fn a_deep_tree_is_flat_and_cut_at_its_depth() {
    let mut source = FakeSource::new(Instant::now());
    let mut parent = source.window(1, 10, "deep", rect(0, 0, 100, 100));
    source.focus = Some(parent);
    for level in 0..150 {
        parent = source.add(Some(parent), button(&format!("level {level}"), 10));
    }
    let mut refs = Refs::new(1);
    let mut deep = params(Scope::Focused);
    deep.max_depth = 100;
    let tree = read(&mut source, &mut refs, &deep);
    assert_eq!(tree.elements.len(), 101);
    assert_eq!(tree.truncated, Some(Truncation::Depth));
    let mut previous = None;
    for element in &tree.elements {
        match previous {
            None => assert_eq!(element.depth, 0),
            Some(depth) => assert!(element.depth <= depth + 1),
        }
        previous = Some(element.depth);
    }
    let last = tree.elements.last().unwrap();
    assert_eq!((last.depth, last.cut), (100, true));
    assert!(tree.elements[..100].iter().all(|element| !element.cut));
}

#[test]
fn the_front_window_takes_the_element_budget_first() {
    let mut source = FakeSource::new(Instant::now());
    for (handle, process) in [(1, 10), (2, 20), (3, 30)] {
        let window = source.window(
            handle,
            process,
            &format!("window {handle}"),
            rect(0, 0, 300, 300),
        );
        for index in 0..6 {
            source.add(Some(window), button(&format!("{handle}.{index}"), process));
        }
    }
    let mut refs = Refs::new(1);
    let mut screen = params(Scope::Screen);
    screen.max_elements = 10;
    let tree = read(&mut source, &mut refs, &screen);
    assert_eq!(tree.truncated, Some(Truncation::Elements));
    assert_eq!(tree.walked, 10);
    assert_eq!(
        names(&tree)[..7]
            .iter()
            .filter(|(_, name)| name.starts_with('1'))
            .count(),
        6
    );
    assert_eq!(names(&tree)[7].1, "window 2");
    assert!(
        !names(&tree)
            .iter()
            .any(|(_, name)| name.starts_with("window 3"))
    );
    assert_eq!(tree.scope, Scope::Screen);
}

#[test]
fn a_slow_source_answers_what_it_has_at_the_deadline() {
    let start = Instant::now();
    let mut source = FakeSource::new(start);
    let window = source.window(1, 10, "slow", rect(0, 0, 300, 300));
    for index in 0..20 {
        source.add(Some(window), button(&format!("button {index}"), 10));
    }
    source.focus = Some(window);
    source.per_call = Duration::from_secs(1);
    let mut refs = Refs::new(1);
    let mut slow = params(Scope::Focused);
    slow.timeout_ms = 2500;
    let tree = read(&mut source, &mut refs, &slow);
    assert_eq!(tree.truncated, Some(Truncation::Time));
    assert!(!tree.elements.is_empty());
    assert!(tree.elements.len() < 21);
    // The last call begins before the deadline and may end one call after it.
    assert!(tree.elapsed_ms <= 3500, "{}", tree.elapsed_ms);
}

#[test]
fn checks_a_root_before_any_uia_call() {
    let mut probed = false;
    assert_eq!(
        root_check(Some(0x3000), 0x2000, || {
            probed = true;
            true
        }),
        Check::Denied
    );
    assert!(!probed, "no message goes to an elevated window");
    assert_eq!(root_check(Some(0x2000), 0x2000, || true), Check::Walk);
    assert_eq!(root_check(Some(0x1000), 0x2000, || true), Check::Walk);
    // dwm.exe's ghost of a hung window cannot be opened, and answers WM_NULL.
    assert_eq!(root_check(None, 0x2000, || true), Check::Walk);
    assert_eq!(root_check(None, 0x2000, || false), Check::Unresponsive);
    assert_eq!(
        root_check(Some(0x2000), 0x2000, || false),
        Check::Unresponsive
    );
}

#[test]
fn lists_denied_and_unresponsive_windows_without_their_controls() {
    let mut source = FakeSource::new(Instant::now());
    let elevated = source.window(11, 30, "About Windows", rect(10, 10, 400, 300));
    source.add(Some(elevated), button("OK", 30));
    source.integrity.insert(30, 0x3000);
    source.apps.insert(30, "winver.exe".into());
    let hung = source.window(12, 40, "OSMates hang probe form", rect(300, 300, 900, 500));
    source.add(Some(hung), button("OSMates hang probe", 40));
    source.hung.insert(12);
    // The ghost that Windows draws in front of it, of a process the helper cannot open.
    let ghost = source.window(
        13,
        50,
        "OSMates hang probe form (Not Responding)",
        rect(300, 300, 900, 500),
    );
    source.integrity.remove(&50);
    source.apps.insert(50, "dwm.exe".into());
    let notepad = notepad(&mut source);
    let _ = (ghost, notepad);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    let about = named(&tree, "About Windows");
    assert_eq!(about.states, [State::Denied]);
    assert!(about.cut);
    assert_eq!(about.app.as_deref(), Some("winver.exe"));
    assert_eq!(about.bounds, Some([10, 10, 400, 300]));
    let form = named(&tree, "OSMates hang probe form");
    assert_eq!(form.states, [State::Unresponsive]);
    assert_eq!(form.bounds, Some([300, 300, 900, 500]));
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "OK" || element.name == "OSMates hang probe")
    );
    let ghost = named(&tree, "OSMates hang probe form (Not Responding)");
    assert_eq!(ghost.app.as_deref(), Some("dwm.exe"));
    assert!(!ghost.states.contains(&State::Unresponsive));
    assert!(
        !source.probed.contains(&11),
        "no message to the elevated window"
    );
    assert!(source.probed.contains(&13), "the ghost is probed");
    named(&tree, "File");
}

#[test]
fn a_window_that_does_not_respond_through_uia_is_listed_and_the_next_is_walked() {
    let mut source = FakeSource::new(Instant::now());
    let first = source.window(1, 10, "first", rect(0, 0, 300, 300));
    source.add(Some(first), button("hidden", 10));
    source.faults.insert((first, Op::Root), Fault::TimedOut);
    let blocked = source.window(2, 20, "blocked", rect(0, 0, 300, 300));
    source.nodes[blocked].props.interaction = Some(3);
    source.add(Some(blocked), button("behind the dialog", 20));
    let not_responding = source.window(3, 30, "not responding", rect(0, 0, 300, 300));
    source.nodes[not_responding].props.interaction = Some(4);
    source.add(Some(not_responding), button("unseen", 30));
    let denying = source.window(4, 40, "denying", rect(0, 0, 300, 300));
    source
        .faults
        .insert((denying, Op::FirstChild), Fault::Denied);
    source.add(Some(denying), button("refused", 40));
    // UIA keeps giving a child that is gone, so the walk cannot get past it.
    let gone_parent = source.window(5, 50, "with a gone child", rect(0, 0, 300, 300));
    let gone = source.add(Some(gone_parent), button("gone", 50));
    source.add(Some(gone_parent), button("after the gone one", 50));
    source.gone.insert(gone);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(named(&tree, "first").states, [State::Unresponsive]);
    assert!(named(&tree, "blocked").states.contains(&State::Blocked));
    named(&tree, "behind the dialog");
    let unresponsive = named(&tree, "not responding");
    assert!(unresponsive.states.contains(&State::Unresponsive) && unresponsive.cut);
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "unseen" || element.name == "hidden")
    );
    let denied = named(&tree, "denying");
    assert!(denied.states.contains(&State::Denied) && denied.cut);
    assert_eq!(denied.name, "denying", "it keeps what was cached");
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "refused")
    );
    assert!(named(&tree, "with a gone child").cut);
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "gone" || element.name == "after the gone one")
    );
}

#[test]
fn an_element_that_goes_away_is_dropped_and_its_siblings_are_walked() {
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "changing", rect(0, 0, 300, 300));
    source.add(Some(window), button("before", 10));
    let vanishing = source.add(Some(window), button("closing", 10));
    source.add(Some(vanishing), button("inside it", 10));
    source.add(Some(window), button("after", 10));
    source.add(Some(window), button("last", 10));
    source.vanishing.insert(vanishing);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(
        names(&tree),
        [(0, "changing"), (1, "before"), (1, "after"), (1, "last")]
    );
    assert!(!named(&tree, "changing").cut);
    assert_eq!(tree.truncated, None);
    assert_eq!(tree.listed, 4);

    // The first child going away is asked of the parent again.
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "changing", rect(0, 0, 300, 300));
    let vanishing = source.add(Some(window), button("closing", 10));
    source.add(Some(window), button("after", 10));
    source.vanishing.insert(vanishing);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(names(&tree), [(0, "changing"), (1, "after")]);

    // A window that closes while it is walked is not listed.
    let mut source = FakeSource::new(Instant::now());
    let closing = source.window(9, 90, "closing", rect(0, 0, 300, 300));
    source.add(Some(closing), button("inside it", 90));
    source.vanishing.insert(closing);
    notepad(&mut source);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(names(&tree)[0], (0, "Untitled - Notepad"));
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "closing")
    );
}

// A call whose timeout ran out with the request's time stops the walk; one that ran out before is the program's.
#[test]
fn a_timeout_at_the_deadline_cuts_the_tree_without_blaming_the_program() {
    let slow = |per_call: Duration, timeout_ms: u64| {
        let mut source = FakeSource::new(Instant::now());
        let window = source.window(1, 10, "window", rect(0, 0, 300, 300));
        let child = source.add(Some(window), button("child", 10));
        source.add(Some(child), button("grandchild", 10));
        source
            .faults
            .insert((child, Op::FirstChild), Fault::TimedOut);
        source.per_call = per_call;
        let mut refs = Refs::new(1);
        let mut asked = params(Scope::Screen);
        asked.timeout_ms = timeout_ms;
        read(&mut source, &mut refs, &asked)
    };
    // focus, root and the window's first child take a second each, so the child's call ends past 3.5 seconds.
    let late = slow(Duration::from_secs(1), 3500);
    assert_eq!(late.truncated, Some(Truncation::Time));
    assert_eq!(names(&late), [(0, "window"), (1, "child")]);
    assert!(
        late.elements
            .iter()
            .all(|element| !element.cut && !element.states.contains(&State::Unresponsive))
    );
    let hung = slow(Duration::from_millis(1), 5000);
    assert_eq!(hung.truncated, None);
    let child = named(&hung, "child");
    assert!(child.states.contains(&State::Unresponsive) && child.cut);

    let window = |per_call: Duration, timeout_ms: u64| {
        let mut source = FakeSource::new(Instant::now());
        let window = source.window(1, 10, "window", rect(0, 0, 300, 300));
        source.faults.insert((window, Op::Root), Fault::TimedOut);
        source.per_call = per_call;
        let mut refs = Refs::new(1);
        let mut asked = params(Scope::Screen);
        asked.timeout_ms = timeout_ms;
        read(&mut source, &mut refs, &asked)
    };
    let late = window(Duration::from_secs(1), 1500);
    assert_eq!(
        (late.elements.len(), late.truncated),
        (0, Some(Truncation::Time))
    );
    let hung = window(Duration::from_millis(1), 5000);
    assert_eq!(hung.elements[0].states, [State::Unresponsive]);
}

#[test]
fn offscreen_subtrees_are_left_out_unless_asked() {
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "scrolled", rect(0, 0, 300, 300));
    let mut hidden = button("scrolled away", 10);
    hidden.offscreen = true;
    let away = source.add(Some(window), hidden);
    source.add(Some(away), button("inside it", 10));
    source.add(Some(window), button("visible", 10));
    let unnamed = source.add(Some(window), pane(10));
    source.add(Some(unnamed), button("in an unnamed pane", 10));
    let mut acting = pane(10);
    acting.patterns.invoke = true;
    source.add(Some(window), acting);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(
        names(&tree),
        [
            (0, "scrolled"),
            (1, "visible"),
            (1, "in an unnamed pane"),
            (1, "")
        ],
        "a container with an action stays"
    );
    let mut offscreen = params(Scope::Screen);
    offscreen.offscreen = true;
    let tree = read(&mut source, &mut refs, &offscreen);
    let away = named(&tree, "scrolled away");
    assert!(away.states.contains(&State::Offscreen));
    assert_eq!(named(&tree, "inside it").depth, 2);
}

#[test]
fn reads_values_as_the_patterns_allow() {
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "values", rect(0, 0, 300, 300));
    let mut password = button("password", 10);
    password.control_type = control::EDIT;
    password.password = true;
    password.patterns = Patterns {
        value: true,
        ..Default::default()
    };
    let secret = source.add(Some(window), password);
    source.nodes[secret].value = Some("hunter2".into());
    let mut document = button("long", 10);
    document.control_type = control::DOCUMENT;
    document.patterns = Patterns {
        text: true,
        value: true,
        ..Default::default()
    };
    let long = source.add(Some(window), document);
    source.nodes[long].text = Some("é".repeat(3000));
    let mut slider = button("volume", 10);
    slider.control_type = 50015;
    slider.patterns = Patterns {
        range_value: true,
        ..Default::default()
    };
    slider.range = Some(RangeProps {
        value: 40.0,
        minimum: 0.0,
        maximum: 100.0,
        read_only: false,
    });
    source.add(Some(window), slider);
    source.add(Some(window), button("tab\there\u{1b}[2J", 10));
    source.add(Some(window), button(&"n".repeat(600), 10));
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    let password = named(&tree, "password");
    assert_eq!(password.value, None);
    assert!(password.states.contains(&State::Password));
    assert!(!source.value_reads.contains(&secret));
    let long = named(&tree, "long");
    assert_eq!(
        long.value.as_ref().map(|value| value.chars().count()),
        Some(1024)
    );
    assert!(long.value_cut);
    assert_eq!(source.text_reads, [(long_index(&source, "long"), 1025)]);
    assert!(!source.value_reads.contains(&long_index(&source, "long")));
    let volume = named(&tree, "volume");
    assert_eq!(volume.value.as_deref(), Some("40"));
    assert_eq!(volume.role, Role::Slider);
    assert!(volume.actions.contains(&Action::SetValue));
    named(&tree, "tab here [2J");
    assert!(
        tree.elements
            .iter()
            .any(|element| element.name.chars().count() == 512 && element.name.starts_with('n'))
    );
}

fn long_index(source: &FakeSource, name: &str) -> usize {
    source
        .nodes
        .iter()
        .position(|node| node.props.name == name)
        .unwrap()
}

#[test]
fn a_large_answer_stops_below_its_limit() {
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "large", rect(0, 0, 300, 300));
    for index in 0..2000 {
        let mut props = button(&format!("{index} {}", "x".repeat(500)), 10);
        props.id = "i".repeat(300);
        props.patterns.value = true;
        let node = source.add(Some(window), props);
        source.nodes[node].value = Some("v".repeat(2000));
    }
    let mut refs = Refs::new(1);
    let mut large = params(Scope::Screen);
    large.max_elements = 2000;
    let tree = read(&mut source, &mut refs, &large);
    assert_eq!(tree.truncated, Some(Truncation::Size));
    let size = serde_json::to_vec(&tree).unwrap().len();
    assert!(size < 900 * 1024, "{size}");
    assert!(size > 800 * 1024, "{size}");
}

#[test]
fn boxes_are_display_pixels_clipped_to_the_display() {
    let display = Bounds {
        x: -1024,
        y: 0,
        width: 1600,
        height: 1000,
    };
    assert_eq!(
        boxed(Some(rect(-1024, 0, 100, 50)), &display),
        (Some([0, 0, 100, 50]), false)
    );
    assert_eq!(
        boxed(Some(rect(-1100, -20, 200, 100)), &display),
        (Some([0, 0, 124, 80]), false)
    );
    assert_eq!(
        boxed(Some(rect(500, 900, 200, 200)), &display),
        (Some([1524, 900, 76, 100]), false)
    );
    assert_eq!(boxed(Some(rect(600, 0, 100, 100)), &display), (None, true));
    assert_eq!(
        boxed(Some(rect(-2000, 0, 100, 100)), &display),
        (None, true)
    );
    assert_eq!(boxed(Some(rect(0, 0, 0, 10)), &display), (None, false));
    assert_eq!(boxed(None, &display), (None, false));

    let mut source = FakeSource::new(Instant::now());
    source.display = display;
    let window = source.window(1, 10, "left", rect(-1024, 0, 800, 600));
    let mut off = button("off the display", 10);
    off.rect = Some(rect(700, 0, 50, 50));
    source.add(Some(window), off);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(named(&tree, "left").bounds, Some([0, 0, 800, 600]));
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "off the display")
    );
    let mut offscreen = params(Scope::Screen);
    offscreen.offscreen = true;
    let tree = read(&mut source, &mut refs, &offscreen);
    let off = named(&tree, "off the display");
    assert_eq!(off.bounds, None);
    assert!(off.states.contains(&State::Offscreen));
}

#[test]
fn scopes_take_the_focused_window_and_its_popups() {
    let window = |handle: usize, process: u32| Window {
        handle,
        process,
        title: String::new(),
        frame: rect(0, 0, 100, 100),
        visible: true,
        minimized: false,
        cloaked: false,
    };
    // A menu of the app, a popup of the hosted process, another app, the focused frame, a window behind it.
    let roots = [
        window(1, 10),
        window(2, 11),
        window(3, 99),
        window(4, 10),
        window(5, 10),
    ];
    assert_eq!(
        in_scope(&roots, Some(3), &[11], Scope::Focused),
        (vec![0, 1, 3], Scope::Focused)
    );
    assert_eq!(
        in_scope(&roots, Some(3), &[], Scope::Focused),
        (vec![0, 3], Scope::Focused)
    );
    assert_eq!(
        in_scope(&roots, None, &[], Scope::Focused),
        (vec![0, 1, 2, 3, 4], Scope::Screen)
    );
    assert_eq!(
        in_scope(&roots, Some(3), &[11], Scope::Screen),
        (vec![0, 1, 2, 3, 4], Scope::Screen)
    );

    let display = Bounds {
        x: 0,
        y: 0,
        width: 1000,
        height: 1000,
    };
    assert!(kept(&window(1, 1), &display));
    for hidden in [
        Window {
            visible: false,
            ..window(1, 1)
        },
        Window {
            minimized: true,
            ..window(1, 1)
        },
        Window {
            cloaked: true,
            ..window(1, 1)
        },
        Window {
            frame: rect(10, 10, 0, 0),
            ..window(1, 1)
        },
        Window {
            frame: rect(2000, 10, 100, 100),
            ..window(1, 1)
        },
    ] {
        assert!(!kept(&hidden, &display), "{hidden:?}");
    }
}

#[test]
fn start_shows_in_front_of_the_chain_and_the_focus_picks_the_root() {
    let mut source = FakeSource::new(Instant::now());
    let settings = source.window(1, 10, "Settings", rect(0, 0, 300, 300));
    source.add(Some(settings), button("Bluetooth & devices", 11));
    source.hosted.insert(1, vec![11]);
    let notepad = source.window(2, 20, "Notepad", rect(0, 0, 300, 300));
    source.add(Some(notepad), button("File", 20));
    // Start is a root child of UIA that the chain lacks, and Settings is both.
    let start = source.add(
        None,
        Props {
            handle: 9,
            ..source.nodes[settings].props.clone()
        },
    );
    source.nodes[start].props.name = "Start".into();
    source.nodes[start].props.process = 30;
    source.add(Some(start), button("Search box", 31));
    source.uia_roots = vec![start, settings];
    source.focus = Some(start);
    // SearchHost's window, which the chain lacks.
    source.foreground = 31;
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    let roots: Vec<_> = tree
        .elements
        .iter()
        .filter(|element| element.depth == 0)
        .map(|element| element.name.as_str())
        .collect();
    assert_eq!(roots, ["Start", "Settings", "Notepad"]);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    assert_eq!(names(&tree), [(0, "Start"), (1, "Search box")]);
    assert_eq!(
        named(&tree, "Search box").app,
        None,
        "its app is unknown to the snapshot"
    );

    source.focus = Some(settings);
    source.foreground = 1;
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    assert_eq!(names(&tree)[0], (0, "Settings"));
    assert!(
        !tree
            .elements
            .iter()
            .any(|element| element.name == "Notepad")
    );
}

#[test]
fn refs_are_new_at_every_listing_and_stale_once_their_element_changed() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let mut refs = Refs::new(1);
    let first = read(&mut source, &mut refs, &params(Scope::Focused));
    let second = read(&mut source, &mut refs, &params(Scope::Focused));
    let (old, new) = (named(&first, "File"), named(&second, "File"));
    assert_ne!(old.reference, new.reference);
    for reference in [&old.reference, &new.reference] {
        let result = act_on(&mut source, &mut refs, reference, Action::Invoke, None).unwrap();
        assert_eq!(
            (result.pattern, result.answered, result.effect),
            (Pattern::Invoke, true, Effect::Unknown)
        );
        assert_eq!(
            result.element.unwrap().reference,
            *reference,
            "the element is what it was"
        );
    }
    let edit = named(&second, "Edit").reference.clone();
    let node = long_index(&source, "Edit");
    source.nodes[node].props.name = "Edit menu".into();
    let stale = act_on(&mut source, &mut refs, &edit, Action::Invoke, None).unwrap_err();
    assert_eq!(stale.code, RpcError::STALE);
    assert_eq!(
        stale.data,
        Some(serde_json::json!({
            "ref": edit, "reason": "it has another name or type than it was listed with"
        }))
    );

    let gone = named(&second, "Text editor").reference.clone();
    source.gone.insert(long_index(&source, "Text editor"));
    let stale = act_on(&mut source, &mut refs, &gone, Action::Focus, None).unwrap_err();
    assert_eq!(
        (stale.code, stale.message.as_str()),
        (
            RpcError::STALE,
            &*format!("element {gone} is stale: it is gone")
        )
    );

    let foreign = format!(
        "{}{}",
        if refs.tag() == "aaaaa" {
            "bbbbb"
        } else {
            "aaaaa"
        },
        1
    );
    assert_eq!(
        act_on(&mut source, &mut refs, &foreign, Action::Invoke, None)
            .unwrap_err()
            .code,
        RpcError::STALE
    );
    let unknown = format!("{}999999", refs.tag());
    assert_eq!(
        act_on(&mut source, &mut refs, &unknown, Action::Invoke, None)
            .unwrap_err()
            .code,
        RpcError::STALE
    );
}

#[test]
fn an_act_that_renames_its_element_gives_it_a_new_ref() {
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "player", rect(0, 0, 300, 300));
    let mut play = button("Play", 10);
    play.patterns = Patterns {
        toggle: true,
        ..Default::default()
    };
    play.toggle = Some(0);
    let node = source.add(Some(window), play);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    let reference = named(&tree, "Play").reference.clone();
    let toggled = act_on(&mut source, &mut refs, &reference, Action::Toggle, None).unwrap();
    assert_eq!(
        (toggled.pattern, toggled.effect),
        (Pattern::Toggle, Effect::Changed)
    );
    let element = toggled.element.unwrap();
    assert_eq!(element.reference, reference);
    assert!(element.states.contains(&State::Checked));

    // A provider that renames its button as it toggles, the way a play button becomes Pause.
    let mut renaming = RenamingSource {
        inner: &mut source,
        node,
        to: "Pause",
    };
    let arrived = renaming.inner.clock;
    let params = ActParams {
        reference: reference.clone(),
        action: Action::Toggle,
        value: None,
        timeout_ms: 5000,
        epoch: EPOCH.into(),
    };
    let result = act(&mut renaming, &mut refs, &params, 0xaa, arrived).unwrap();
    let element = result.element.unwrap();
    assert_eq!(element.name, "Pause");
    assert_ne!(element.reference, reference);
    assert_eq!(refs.find(&element.reference).unwrap().1.name, "Pause");
    let stale = act_on(&mut source, &mut refs, &reference, Action::Toggle, None).unwrap_err();
    assert_eq!(stale.code, RpcError::STALE, "the old ref named Play");
}

// Renames a node once it is acted on.
struct RenamingSource<'a> {
    inner: &'a mut FakeSource,
    node: usize,
    to: &'static str,
}

impl Source for RenamingSource<'_> {
    type Node = usize;
    fn now(&mut self) -> Instant {
        self.inner.now()
    }
    fn set_deadline(&mut self, deadline: Instant) {
        self.inner.set_deadline(deadline)
    }
    fn display(&mut self) -> Result<Bounds, Fault> {
        self.inner.display()
    }
    fn windows(&mut self) -> Vec<Window> {
        self.inner.windows()
    }
    fn uia_roots(&mut self) -> Result<Vec<(usize, Props)>, Fault> {
        self.inner.uia_roots()
    }
    fn foreground(&mut self) -> usize {
        self.inner.foreground()
    }
    fn focus(&mut self) -> Result<Option<Focus<usize>>, Fault> {
        self.inner.focus()
    }
    fn hosted(&mut self, handle: usize) -> Vec<u32> {
        self.inner.hosted(handle)
    }
    fn own_integrity(&mut self) -> u32 {
        self.inner.own_integrity()
    }
    fn integrity(&mut self, process: u32) -> Option<u32> {
        self.inner.integrity(process)
    }
    fn responds(&mut self, handle: usize) -> bool {
        self.inner.responds(handle)
    }
    fn apps(&mut self) -> HashMap<u32, String> {
        self.inner.apps()
    }
    fn root(&mut self, handle: usize) -> Result<(usize, Props), Fault> {
        self.inner.root(handle)
    }
    fn first_child(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.inner.first_child(node)
    }
    fn next_sibling(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.inner.next_sibling(node)
    }
    fn same(&mut self, one: &usize, other: &usize) -> bool {
        self.inner.same(one, other)
    }
    fn is_focused(&mut self, node: &usize) -> bool {
        self.inner.is_focused(node)
    }
    fn has_focus(&mut self, node: &usize) -> Result<bool, Fault> {
        self.inner.has_focus(node)
    }
    fn text(&mut self, node: &usize, max: usize) -> Result<String, Fault> {
        self.inner.text(node, max)
    }
    fn value(&mut self, node: &usize) -> Result<String, Fault> {
        self.inner.value(node)
    }
    fn refresh(&mut self, node: &usize) -> Result<(usize, Props), Fault> {
        self.inner.refresh(node)
    }
    fn perform(&mut self, node: &usize, call: &Call, auto: bool) -> Result<(), Fault> {
        self.inner.perform(node, call, auto)?;
        self.inner.nodes[self.node].props.name = self.to.into();
        Ok(())
    }
}

#[test]
fn a_new_epoch_gives_a_new_tag_and_old_refs_go_stale() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let file = named(&tree, "File").reference.clone();
    let tag = refs.tag().to_string();
    let arrived = source.clock;
    let mut later = params(Scope::Focused);
    later.epoch = "00000000000000bb".into();
    let tree = tree_with(&mut source, &mut refs, &later, 0xbb, arrived);
    assert_ne!(refs.tag(), tag);
    assert!(!named(&tree, "File").reference.starts_with(&tag));
    let params = ActParams {
        reference: file,
        action: Action::Invoke,
        value: None,
        timeout_ms: 5000,
        epoch: "00000000000000bb".into(),
    };
    assert_eq!(
        act(&mut source, &mut refs, &params, 0xbb, arrived)
            .unwrap_err()
            .code,
        RpcError::STALE
    );
}

fn tree_with(
    source: &mut FakeSource,
    refs: &mut Refs<usize>,
    params: &TreeParams,
    epoch: u64,
    arrived: Instant,
) -> Tree {
    tree(source, refs, params, epoch, arrived).unwrap()
}

#[test]
fn invoke_falls_back_through_the_patterns() {
    let with = |patterns: Patterns, expand: Option<i32>| Props {
        patterns,
        expand,
        enabled: true,
        ..Default::default()
    };
    let all = Patterns {
        invoke: true,
        toggle: true,
        selection_item: true,
        expand_collapse: true,
        ..Default::default()
    };
    assert_eq!(
        choose(Action::Invoke, &with(all, Some(0)), None),
        Ok(Call::Invoke)
    );
    let toggle = Patterns {
        invoke: false,
        ..all
    };
    assert_eq!(
        choose(Action::Invoke, &with(toggle, Some(0)), None),
        Ok(Call::Toggle)
    );
    let select = Patterns {
        toggle: false,
        ..toggle
    };
    assert_eq!(
        choose(Action::Invoke, &with(select, Some(0)), None),
        Ok(Call::Select)
    );
    let expand = Patterns {
        selection_item: false,
        ..select
    };
    assert_eq!(
        choose(Action::Invoke, &with(expand, Some(0)), None),
        Ok(Call::Expand)
    );
    assert_eq!(
        choose(Action::Invoke, &with(expand, Some(2)), None),
        Ok(Call::Expand)
    );
    assert_eq!(
        choose(Action::Invoke, &with(expand, Some(1)), None),
        Ok(Call::Collapse)
    );
    assert_eq!(
        choose(Action::Invoke, &with(expand, Some(3)), None),
        Err(Refusal::Unsuitable)
    );
    assert_eq!(
        choose(Action::Invoke, &with(Patterns::default(), None), None),
        Err(Refusal::Unsuitable)
    );

    let range = Props {
        patterns: Patterns {
            range_value: true,
            ..Default::default()
        },
        range: Some(RangeProps {
            value: 1.0,
            minimum: 0.0,
            maximum: 10.0,
            read_only: false,
        }),
        ..Default::default()
    };
    assert_eq!(
        choose(Action::SetValue, &range, Some("7.5")),
        Ok(Call::SetRange(7.5))
    );
    assert_eq!(
        choose(Action::SetValue, &range, Some("11")),
        Err(Refusal::OutOfRange(0.0, 10.0))
    );
    assert_eq!(
        choose(Action::SetValue, &range, Some("loud")),
        Err(Refusal::NotANumber)
    );
    let read_only = Props {
        patterns: Patterns {
            value: true,
            ..Default::default()
        },
        value_read_only: Some(true),
        ..Default::default()
    };
    assert_eq!(
        choose(Action::SetValue, &read_only, Some("x")),
        Err(Refusal::ReadOnly)
    );
}

#[test]
fn acts_and_reports_the_effect() {
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "controls", rect(0, 0, 600, 600));
    let mut nav = button("Bluetooth & devices", 11);
    nav.control_type = control::LIST_ITEM;
    nav.patterns = Patterns {
        selection_item: true,
        scroll_item: true,
        ..Default::default()
    };
    nav.selected = Some(false);
    nav.focusable = false;
    let list = source.add(
        Some(window),
        Props {
            control_type: control::LIST,
            name: "nav".into(),
            ..pane(11)
        },
    );
    source.add(Some(list), nav);
    let mut field = button("Search box", 11);
    field.control_type = control::EDIT;
    field.patterns = Patterns {
        value: true,
        ..Default::default()
    };
    field.value_read_only = Some(false);
    source.add(Some(window), field);
    let mut disabled = button("Apply", 10);
    disabled.enabled = false;
    source.add(Some(window), disabled);
    let mut label = button("Label", 10);
    label.control_type = 50020;
    label.patterns = Patterns::default();
    label.focusable = false;
    source.add(Some(window), label);
    let closing = source.add(Some(window), button("Close", 10));
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    let reference = |name: &str| named(&tree, name).reference.clone();

    let selected = act_on(
        &mut source,
        &mut refs,
        &reference("Bluetooth & devices"),
        Action::Invoke,
        None,
    )
    .unwrap();
    assert_eq!(
        (selected.pattern, selected.effect),
        (Pattern::SelectionItem, Effect::Changed)
    );
    assert!(selected.element.unwrap().states.contains(&State::Selected));

    let set = act_on(
        &mut source,
        &mut refs,
        &reference("Search box"),
        Action::SetValue,
        Some("display"),
    )
    .unwrap();
    assert_eq!((set.pattern, set.effect), (Pattern::Value, Effect::Changed));
    assert_eq!(set.element.unwrap().value.as_deref(), Some("display"));
    let again = act_on(
        &mut source,
        &mut refs,
        &reference("Search box"),
        Action::SetValue,
        Some("display"),
    )
    .unwrap();
    assert_eq!(again.effect, Effect::Unchanged);

    let focused = act_on(
        &mut source,
        &mut refs,
        &reference("Search box"),
        Action::Focus,
        None,
    )
    .unwrap();
    assert_eq!(
        (focused.pattern, focused.effect),
        (Pattern::SetFocus, Effect::Changed)
    );
    assert!(focused.element.unwrap().states.contains(&State::Focused));
    let refused = act_on(
        &mut source,
        &mut refs,
        &reference("Bluetooth & devices"),
        Action::Focus,
        None,
    );
    assert_eq!(
        refused.unwrap_err().code,
        RpcError::SYSTEM_ERROR,
        "an item that takes no focus"
    );

    let refused = act_on(
        &mut source,
        &mut refs,
        &reference("Apply"),
        Action::Invoke,
        None,
    )
    .unwrap_err();
    assert_eq!(refused.code, RpcError::SYSTEM_ERROR);
    assert_eq!(
        refused.message,
        "button \"Apply\" is disabled; it takes invoke, focus"
    );
    let refused = act_on(
        &mut source,
        &mut refs,
        &reference("Label"),
        Action::Invoke,
        None,
    )
    .unwrap_err();
    assert_eq!(
        refused.message,
        "text \"Label\" does not take that action; it takes no action"
    );
    let refused = act_on(
        &mut source,
        &mut refs,
        &reference("Close"),
        Action::Toggle,
        None,
    )
    .unwrap_err();
    assert_eq!(
        refused.message,
        "button \"Close\" does not take that action; it takes invoke, focus"
    );

    source.faults.insert((closing, Op::Refresh), Fault::Gone);
    let closed = act_on(
        &mut source,
        &mut refs,
        &reference("Close"),
        Action::Invoke,
        None,
    );
    assert_eq!(
        closed.unwrap_err().code,
        RpcError::STALE,
        "gone before the act is stale"
    );
    source.faults.clear();
    let close = reference("Close");
    let mut closing_source = GoneAfterAct {
        inner: &mut source,
        node: closing,
    };
    let arrived = closing_source.inner.clock;
    let params = ActParams {
        reference: close,
        action: Action::Invoke,
        value: None,
        timeout_ms: 5000,
        epoch: EPOCH.into(),
    };
    let result = act(&mut closing_source, &mut refs, &params, 0xaa, arrived).unwrap();
    assert_eq!(
        (result.effect, result.element),
        (Effect::Gone, None),
        "gone after invoke is an effect"
    );

    source.faults.insert(
        (long_index(&source, "Search box"), Op::Perform),
        Fault::TimedOut,
    );
    let late = act_on(
        &mut source,
        &mut refs,
        &reference("Search box"),
        Action::SetValue,
        Some("x"),
    )
    .unwrap();
    assert_eq!((late.answered, late.effect), (false, Effect::Unknown));
}

struct GoneAfterAct<'a> {
    inner: &'a mut FakeSource,
    node: usize,
}

impl Source for GoneAfterAct<'_> {
    type Node = usize;
    fn now(&mut self) -> Instant {
        self.inner.now()
    }
    fn set_deadline(&mut self, deadline: Instant) {
        self.inner.set_deadline(deadline)
    }
    fn display(&mut self) -> Result<Bounds, Fault> {
        self.inner.display()
    }
    fn windows(&mut self) -> Vec<Window> {
        self.inner.windows()
    }
    fn uia_roots(&mut self) -> Result<Vec<(usize, Props)>, Fault> {
        self.inner.uia_roots()
    }
    fn foreground(&mut self) -> usize {
        self.inner.foreground()
    }
    fn focus(&mut self) -> Result<Option<Focus<usize>>, Fault> {
        self.inner.focus()
    }
    fn hosted(&mut self, handle: usize) -> Vec<u32> {
        self.inner.hosted(handle)
    }
    fn own_integrity(&mut self) -> u32 {
        self.inner.own_integrity()
    }
    fn integrity(&mut self, process: u32) -> Option<u32> {
        self.inner.integrity(process)
    }
    fn responds(&mut self, handle: usize) -> bool {
        self.inner.responds(handle)
    }
    fn apps(&mut self) -> HashMap<u32, String> {
        self.inner.apps()
    }
    fn root(&mut self, handle: usize) -> Result<(usize, Props), Fault> {
        self.inner.root(handle)
    }
    fn first_child(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.inner.first_child(node)
    }
    fn next_sibling(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.inner.next_sibling(node)
    }
    fn same(&mut self, one: &usize, other: &usize) -> bool {
        self.inner.same(one, other)
    }
    fn is_focused(&mut self, node: &usize) -> bool {
        self.inner.is_focused(node)
    }
    fn has_focus(&mut self, node: &usize) -> Result<bool, Fault> {
        self.inner.has_focus(node)
    }
    fn text(&mut self, node: &usize, max: usize) -> Result<String, Fault> {
        self.inner.text(node, max)
    }
    fn value(&mut self, node: &usize) -> Result<String, Fault> {
        self.inner.value(node)
    }
    fn refresh(&mut self, node: &usize) -> Result<(usize, Props), Fault> {
        self.inner.refresh(node)
    }
    fn perform(&mut self, node: &usize, call: &Call, auto: bool) -> Result<(), Fault> {
        self.inner.perform(node, call, auto)?;
        self.inner.gone.insert(self.node);
        Ok(())
    }
}

#[test]
fn auto_set_focus_is_off_in_menus_combo_boxes_and_popups() {
    assert!(auto_set_focus(false, false));
    assert!(!auto_set_focus(true, false));
    assert!(!auto_set_focus(false, true));
    for control in [
        control::MENU,
        control::MENU_BAR,
        control::MENU_ITEM,
        control::COMBO_BOX,
    ] {
        assert!(closes_on_focus(control));
    }
    assert!(!closes_on_focus(control::BUTTON));

    let mut source = FakeSource::new(Instant::now());
    // Another app's window and a popup of the focused window's process in front of it, and a menu bar inside it.
    let other = source.window(3, 20, "Other", rect(0, 0, 100, 100));
    source.add(Some(other), button("OK", 20));
    let popup = source.window(1, 10, "Context", rect(0, 0, 100, 100));
    let mut item = button("Copy", 10);
    item.control_type = control::MENU_ITEM;
    source.add(Some(popup), item);
    source.add(Some(popup), button("Paste", 10));
    let window = source.window(2, 10, "Notepad", rect(0, 0, 600, 600));
    let bar = source.add(
        Some(window),
        Props {
            control_type: control::MENU_BAR,
            name: "Menu".into(),
            ..pane(10)
        },
    );
    source.add(Some(bar), button("File", 10));
    source.add(Some(window), button("Save", 10));
    source.focus = Some(window);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    for (name, expected) in [
        ("OK", true),
        ("Copy", false),
        ("Paste", false),
        ("File", false),
        ("Save", true),
    ] {
        let reference = named(&tree, name).reference.clone();
        act_on(&mut source, &mut refs, &reference, Action::Invoke, None).unwrap();
        assert_eq!(source.performed.last().unwrap().2, expected, "{name}");
    }
}

#[test]
fn roles_follow_the_table() {
    assert_eq!(role(control::BUTTON, false), Role::Button);
    assert_eq!(role(50031, false), Role::Button);
    assert_eq!(role(control::EDIT, false), Role::Textbox);
    assert_eq!(role(control::WINDOW, false), Role::Window);
    assert_eq!(role(control::WINDOW, true), Role::Dialog);
    assert_eq!(role(control::PANE, false), Role::Generic);
    assert_eq!(role(50035, false), Role::Columnheader);
    assert_eq!(role(50040, false), Role::Toolbar);
    assert_eq!(
        role(50100, false),
        Role::Generic,
        "a type Windows adds later"
    );
    assert_eq!(native(control::CUSTOM, "tile"), "tile");
    assert_eq!(native(control::BUTTON, "button"), "Button");
    assert_eq!(native(50100, ""), "Custom");
    let json =
        serde_json::to_value([Role::Listitem, Role::Columnheader, Role::Spinbutton]).unwrap();
    assert_eq!(
        json,
        serde_json::json!(["listitem", "columnheader", "spinbutton"])
    );
    let states = serde_json::to_value([State::ReadOnly, State::Unresponsive]).unwrap();
    assert_eq!(states, serde_json::json!(["readOnly", "unresponsive"]));
}

#[test]
fn reads_a_subtree_by_ref() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    let window = tree.elements[0].reference.clone();
    let mut element = params(Scope::Element);
    element.reference = Some(window);
    let subtree = read(&mut source, &mut refs, &element);
    assert_eq!(subtree.scope, Scope::Element);
    assert_eq!(names(&subtree), names(&tree));
    assert_ne!(subtree.elements[0].reference, tree.elements[0].reference);
    assert!(
        named(&subtree, "Text editor")
            .states
            .contains(&State::Focused)
    );
    let mut missing = params(Scope::Element);
    missing.reference = Some(format!("{}424242", refs.tag()));
    let arrived = source.clock;
    assert_eq!(
        tree_err(&mut source, &mut refs, &missing, arrived),
        RpcError::STALE
    );
}

fn tree_err(
    source: &mut FakeSource,
    refs: &mut Refs<usize>,
    params: &TreeParams,
    arrived: Instant,
) -> i64 {
    tree(source, refs, params, 0xaa, arrived).unwrap_err().code
}

#[test]
fn a_provider_that_refuses_an_action_is_named() {
    let mut source = FakeSource::new(Instant::now());
    let window = source.window(1, 10, "refusing", rect(0, 0, 300, 300));
    let ok = source.add(Some(window), button("OK", 10));
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    let reference = named(&tree, "OK").reference.clone();
    for (fault, message) in [
        (Fault::NotEnabled, "button \"OK\" is disabled"),
        (
            Fault::Unsupported,
            "button \"OK\" did not take the action: it does not support that",
        ),
        (
            Fault::Other("Catastrophic failure (0x8000ffff)".into()),
            "button \"OK\" did not take the action: Catastrophic failure (0x8000ffff)",
        ),
        (
            Fault::Denied,
            "button \"OK\" did not take the action: Windows denies access to it",
        ),
    ] {
        source.faults.insert((ok, Op::Perform), fault);
        let refused = act_on(&mut source, &mut refs, &reference, Action::Invoke, None).unwrap_err();
        assert_eq!(
            (refused.code, refused.message.as_str()),
            (RpcError::SYSTEM_ERROR, message)
        );
    }
}

#[test]
fn the_uia_thread_answers_json() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let arrived = source.clock;
    let mut accessibility = Accessibility::new(source, 1);
    let tree = accessibility
        .serve(Job::Tree(params(Scope::Focused)), arrived)
        .unwrap();
    assert_eq!(tree["scope"], "focused");
    assert_eq!(tree["truncated"], serde_json::Value::Null);
    assert_eq!(tree["elements"][0]["depth"], 0);
    assert_eq!(tree["elements"][0]["app"], "Notepad.exe");
    let file = tree["elements"][1]["ref"].as_str().unwrap().to_string();
    let acted = accessibility
        .serve(
            Job::Act(ActParams {
                reference: file,
                action: Action::Invoke,
                value: None,
                timeout_ms: 5000,
                epoch: EPOCH.into(),
            }),
            arrived,
        )
        .unwrap();
    assert_eq!(acted["pattern"], "Invoke");
    assert_eq!(acted["effect"], "unknown");
    assert!(accessibility.refs.holds());
    let mut wrong = params(Scope::Focused);
    wrong.max_depth = 0;
    let refused = accessibility.serve(Job::Tree(wrong), arrived).unwrap_err();
    assert_eq!(refused.code, RpcError::INVALID_PARAMS);
}

// The foreground window that does not answer is the focused one, without UIA's focused element, which would wait on it.
#[test]
fn a_hung_foreground_window_is_the_focused_one() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let hung = source.window(7, 70, "Hung", rect(0, 0, 300, 300));
    source.add(Some(hung), button("never read", 70));
    source.hung.insert(7);
    let mut refs = Refs::new(1);
    let mut hanging = HungForeground {
        inner: &mut source,
        handle: 7,
    };
    let arrived = hanging.inner.clock;
    let tree = tree(
        &mut hanging,
        &mut refs,
        &params(Scope::Focused),
        0xaa,
        arrived,
    )
    .unwrap();
    assert_eq!(tree.scope, Scope::Focused);
    assert_eq!(names(&tree), [(0, "Hung")]);
    assert_eq!(tree.elements[0].states, [State::Unresponsive]);
}

struct HungForeground<'a> {
    inner: &'a mut FakeSource,
    handle: usize,
}

impl Source for HungForeground<'_> {
    type Node = usize;
    fn now(&mut self) -> Instant {
        self.inner.now()
    }
    fn set_deadline(&mut self, deadline: Instant) {
        self.inner.set_deadline(deadline)
    }
    fn display(&mut self) -> Result<Bounds, Fault> {
        self.inner.display()
    }
    fn windows(&mut self) -> Vec<Window> {
        self.inner.windows()
    }
    fn uia_roots(&mut self) -> Result<Vec<(usize, Props)>, Fault> {
        self.inner.uia_roots()
    }
    fn foreground(&mut self) -> usize {
        self.inner.foreground()
    }
    fn focus(&mut self) -> Result<Option<Focus<usize>>, Fault> {
        Ok(Some(Focus {
            handle: self.handle,
            top: None,
        }))
    }
    fn hosted(&mut self, handle: usize) -> Vec<u32> {
        self.inner.hosted(handle)
    }
    fn own_integrity(&mut self) -> u32 {
        self.inner.own_integrity()
    }
    fn integrity(&mut self, process: u32) -> Option<u32> {
        self.inner.integrity(process)
    }
    fn responds(&mut self, handle: usize) -> bool {
        self.inner.responds(handle)
    }
    fn apps(&mut self) -> HashMap<u32, String> {
        self.inner.apps()
    }
    fn root(&mut self, handle: usize) -> Result<(usize, Props), Fault> {
        self.inner.root(handle)
    }
    fn first_child(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.inner.first_child(node)
    }
    fn next_sibling(&mut self, node: &usize) -> Result<Option<(usize, Props)>, Fault> {
        self.inner.next_sibling(node)
    }
    fn same(&mut self, one: &usize, other: &usize) -> bool {
        self.inner.same(one, other)
    }
    fn is_focused(&mut self, node: &usize) -> bool {
        self.inner.is_focused(node)
    }
    fn has_focus(&mut self, node: &usize) -> Result<bool, Fault> {
        self.inner.has_focus(node)
    }
    fn text(&mut self, node: &usize, max: usize) -> Result<String, Fault> {
        self.inner.text(node, max)
    }
    fn value(&mut self, node: &usize) -> Result<String, Fault> {
        self.inner.value(node)
    }
    fn refresh(&mut self, node: &usize) -> Result<(usize, Props), Fault> {
        self.inner.refresh(node)
    }
    fn perform(&mut self, node: &usize, call: &Call, auto: bool) -> Result<(), Fault> {
        self.inner.perform(node, call, auto)
    }
}

#[test]
fn a_focused_window_no_root_lists_leads_the_focused_tree() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let mut props = button("Flyout", 40);
    props.control_type = control::WINDOW;
    props.handle = 77;
    let flyout = source.add(None, props);
    source.add(Some(flyout), button("Inside", 40));
    source.focus = Some(flyout);
    source.foreground = 1;
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    assert_eq!(tree.scope, Scope::Focused);
    assert_eq!(names(&tree), [(0, "Flyout"), (1, "Inside")]);
}

#[test]
fn a_failed_read_of_uias_roots_leaves_the_chain() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let start = source.add(None, button("Start", 30));
    source.nodes[start].props.handle = 9;
    source.uia_roots = vec![start];
    source.foreground = 9;
    source.roots_fault = Some(Fault::TimedOut);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Focused));
    assert_eq!(names(&tree)[0], (0, "Untitled - Notepad"));
    named(&tree, "File");
    assert!(!tree.elements.iter().any(|element| element.name == "Start"));
}

#[test]
fn a_focused_uia_root_without_a_window_handle_is_listed_once() {
    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let mut props = button("Start", 30);
    props.control_type = control::WINDOW;
    let start = source.add(None, props);
    source.add(Some(start), button("Search box", 30));
    source.uia_roots = vec![start];
    source.foreground = 31;
    source.focus = Some(start);
    let mut refs = Refs::new(1);
    for scope in [Scope::Focused, Scope::Screen] {
        let tree = read(&mut source, &mut refs, &params(scope));
        assert_eq!(tree.scope, scope);
        assert_eq!(names(&tree)[0], (0, "Start"));
        let starts = tree
            .elements
            .iter()
            .filter(|element| element.name == "Start")
            .count();
        assert_eq!(starts, 1, "{scope:?}");
    }
}

#[test]
fn a_text_cut_inside_a_surrogate_pair_drops_its_first_half() {
    let units: Vec<u16> = format!("a{}", "😀".repeat(1100)).encode_utf16().collect();
    let asked = 2 * 1025;
    let text = decode_units(&units[..asked], asked);
    assert!(!text.contains('\u{FFFD}'));
    assert_eq!(text.chars().count(), 1025);
    let (value, was_cut) = cut(text, 1024);
    assert_eq!((value.chars().count(), was_cut), (1024, true));
    // 600 emoji take 1200 units, all of what the provider has.
    let whole: Vec<u16> = "😀".repeat(600).encode_utf16().collect();
    let (value, was_cut) = cut(decode_units(&whole, asked), 1024);
    assert_eq!((value.chars().count(), was_cut), (600, false));
    let lone = [0x61, 0xD83D];
    assert_eq!(decode_units(&lone, 4), "a\u{FFFD}", "a text that ends so");
}

#[test]
fn asks_uia_for_roots_only_while_the_chain_lacks_the_foreground_window() {
    let window = |handle| Window {
        handle,
        ..Default::default()
    };
    let chain = [window(1), window(2)];
    assert!(!asks_uia_for_roots(&chain, 1));
    assert!(
        !asks_uia_for_roots(&chain, 0),
        "no foreground window, as at a prompt"
    );
    assert!(
        asks_uia_for_roots(&chain, 9),
        "SearchHost's window while Start shows"
    );

    let mut source = FakeSource::new(Instant::now());
    notepad(&mut source);
    let start = source.add(None, button("Start", 30));
    source.nodes[start].props.handle = 9;
    source.uia_roots = vec![start];
    source.foreground = 1;
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert!(!tree.elements.iter().any(|element| element.name == "Start"));
    source.foreground = 9;
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(tree.elements[0].name, "Start");
}

// Notepad's menu shows in a popup window that says it is offscreen and has no rectangle.
#[test]
fn an_offscreen_element_without_a_box_keeps_its_children() {
    let mut source = FakeSource::new(Instant::now());
    let host = source.window(1, 10, "PopupHost", rect(0, 0, 300, 600));
    let mut popup = pane(10);
    popup.name = "Popup".into();
    popup.control_type = control::WINDOW;
    popup.offscreen = true;
    popup.rect = Some(Rect::default());
    let popup = source.add(Some(host), popup);
    let mut item = button("Save as", 10);
    item.control_type = control::MENU_ITEM;
    source.add(Some(popup), item);
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(
        names(&tree),
        [(0, "PopupHost"), (1, "Popup"), (2, "Save as")]
    );
    assert!(named(&tree, "Popup").states.contains(&State::Offscreen));
    assert_eq!(named(&tree, "Popup").bounds, None);
}

// Notepad's XAML menu shows in a window Notepad owns, which UIA also gives as the first child of Notepad's island.
#[test]
fn an_owned_popup_is_listed_once_as_its_own_root() {
    let mut source = FakeSource::new(Instant::now());
    let window = notepad(&mut source);
    let host = source.window(5, 10, "PopupHost", rect(100, 150, 300, 500));
    source.windows.rotate_right(1);
    let mut item = button("New tab", 10);
    item.control_type = control::MENU_ITEM;
    item.has_keyboard_focus = true;
    let focused = source.add(Some(host), item.clone());
    let copy = source.add(Some(window), source.nodes[host].props.clone());
    source.nodes[window].children.rotate_right(1);
    source.add(Some(copy), item);
    source.focused = Some(focused);
    let mut refs = Refs::new(1);
    for scope in [Scope::Focused, Scope::Screen] {
        let tree = read(&mut source, &mut refs, &params(scope));
        assert_eq!(tree.scope, scope);
        assert_eq!(
            names(&tree),
            [
                (0, "PopupHost"),
                (1, "New tab"),
                (0, "Untitled - Notepad"),
                (1, "File"),
                (1, "Edit"),
                (1, "Text editor")
            ],
            "{scope:?}"
        );
        assert!(named(&tree, "New tab").states.contains(&State::Focused));
    }

    // A child that gives its own root's window is that root's to list.
    source.nodes[copy].props.handle = 1;
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(
        names(&tree)[2..5],
        [(0, "Untitled - Notepad"), (1, "PopupHost"), (2, "New tab")]
    );
}
