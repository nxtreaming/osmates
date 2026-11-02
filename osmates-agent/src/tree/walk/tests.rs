// The walker's own steps, which the executable's walk tests cannot reach through a source.

use std::collections::{HashMap, HashSet};
use std::time::{Duration, Instant};

use super::*;

// A source with nothing on it, for the walker's steps that read nothing.
struct Empty;

impl Source for Empty {
    type Node = usize;
    type Detail = ();
    type Call = ();

    fn now(&mut self) -> Instant {
        Instant::now()
    }

    fn set_deadline(&mut self, _: Instant) {}

    fn display(&mut self) -> Result<Option<Bounds>, Fault> {
        Ok(None)
    }

    fn roots(
        &mut self,
        scope: Scope,
        _: Option<&Bounds>,
        _: bool,
    ) -> Result<(Vec<Root<usize, ()>>, Scope), Fault> {
        Ok((Vec::new(), scope))
    }

    fn read_focus(&mut self) {}

    fn app(&mut self, _: u32) -> Option<String> {
        None
    }

    fn first_child(&mut self, _: &usize) -> Next<usize, ()> {
        Ok(None)
    }

    fn next_sibling(&mut self, _: &usize) -> Next<usize, ()> {
        Ok(None)
    }

    fn is_focused(&mut self, _: &usize) -> bool {
        false
    }

    fn has_focus(&mut self, _: &usize) -> Result<bool, Fault> {
        Ok(false)
    }

    fn text(&mut self, _: &usize, _: usize) -> Result<String, Fault> {
        Err(Fault::Unsupported)
    }

    fn value(&mut self, _: &usize) -> Result<String, Fault> {
        Err(Fault::Unsupported)
    }

    fn refresh(&mut self, _: &usize) -> Result<Found<usize, ()>, Fault> {
        Err(Fault::Gone)
    }

    fn choose(
        &mut self,
        _: &usize,
        _: &Props<()>,
        _: Action,
        _: Option<&str>,
    ) -> Result<((), Pattern), Refusal> {
        Err(Refusal::Unsuitable)
    }

    fn perform(&mut self, _: &usize, _: &(), _: bool) -> Result<(), Fault> {
        Err(Fault::Unsupported)
    }
}

fn listed(name: &str, depth: u32) -> Element {
    Element {
        reference: format!("abcde{}", depth + 1),
        depth,
        role: if depth == 0 {
            Role::Listitem
        } else {
            Role::Text
        },
        native: "ListItem".into(),
        name: name.into(),
        id: String::new(),
        value: None,
        value_cut: false,
        bounds: Some([0, 0, 10, 10]),
        states: Vec::new(),
        actions: Vec::new(),
        app: None,
        cut: false,
    }
}

#[test]
fn a_derived_name_is_dropped_at_the_size_limit() {
    let mut source = Empty;
    let display = Some(Bounds {
        x: 0,
        y: 0,
        width: 1280,
        height: 800,
    });
    let mut refs = Refs::new(1);
    let params: TreeParams = serde_json::from_value(
        serde_json::json!({ "scope": "screen", "epoch": "00000000000000aa" }),
    )
    .unwrap();
    let elements = vec![listed("", 0), listed("mg04 alpha.txt", 1)];
    let size: usize = elements.iter().map(Walker::<Empty>::size_of).sum();
    let waiting = || {
        vec![Unnamed {
            index: 0,
            depth: 0,
            control: None,
            unfinished: false,
        }]
    };
    let mut walker = Walker {
        deadline: Instant::now() + Duration::from_secs(5),
        source: &mut source,
        refs: &mut refs,
        params: &params,
        display,
        apps: HashMap::new(),
        elements,
        listing: Vec::new(),
        walked: 2,
        size,
        truncated: None,
        stopped: false,
        roots: HashSet::new(),
        unnamed: waiting(),
        refused: None,
        focused: None,
    };
    walker.name_rows(1);
    assert_eq!(walker.elements[0].name, "mg04 alpha.txt");
    let named = Walker::<Empty>::size_of(&walker.elements[0]);
    assert_eq!(
        walker.size,
        named + Walker::<Empty>::size_of(&walker.elements[1])
    );
    assert!(walker.unnamed.is_empty());

    walker.elements[0].name.clear();
    walker.unnamed = waiting();
    walker.size = MAX_ANSWER - 4;
    walker.name_rows(1);
    assert_eq!(walker.elements[0].name, "");
    assert_eq!(walker.size, MAX_ANSWER - 4);
    assert_eq!(walker.truncated, Some(Truncation::Size));
    assert!(walker.stopped);

    walker.elements[1].role = Role::Button;
    walker.size = walker.elements.iter().map(Walker::<Empty>::size_of).sum();
    let before = walker.size;
    (walker.truncated, walker.stopped) = (None, false);
    walker.unnamed = waiting();
    walker.name_rows(1);
    assert_eq!(
        (walker.elements[0].name.as_str(), walker.size),
        ("", before),
        "a button names its row once the row's children end"
    );
    let row = Frame {
        node: 0,
        cursor: None,
        before: None,
        children: 1,
        resumed: None,
        depth: 1,
        process: 10,
        in_menu: false,
        listed: Some(0),
    };
    walker.close(&row);
    assert_eq!(walker.elements[0].name, "mg04 alpha.txt");
    assert_eq!(
        walker.size,
        before + named - Walker::<Empty>::size_of(&listed("", 0))
    );

    walker.elements[0].name.clear();
    walker.unnamed = waiting();
    walker.size = MAX_ANSWER - 4;
    walker.name_rows(1);
    walker.close(&row);
    assert_eq!(walker.elements[0].name, "");
    assert_eq!(walker.size, MAX_ANSWER - 4);
    assert_eq!(walker.truncated, Some(Truncation::Size));
    assert!(walker.stopped);
}
