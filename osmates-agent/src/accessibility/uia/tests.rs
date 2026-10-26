use std::time::Instant;

use super::*;
use crate::accessibility::refs::Refs;
use crate::accessibility::walk::focus_first;
use crate::accessibility::walk::tests::{
    FakeSource, act_on, button, named, notepad, pane, params, read, rect,
};

fn call(action: Action, raw: &Raw, value: Option<&str>) -> Result<Call, Refusal> {
    choose(action, &props(raw), value).map(|(call, _)| call)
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
fn invoke_falls_back_through_the_patterns() {
    let with = |patterns: Patterns, expand: Option<i32>| Raw {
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
        call(Action::Invoke, &with(all, Some(0)), None),
        Ok(Call::Invoke)
    );
    let toggle = Patterns {
        invoke: false,
        ..all
    };
    assert_eq!(
        call(Action::Invoke, &with(toggle, Some(0)), None),
        Ok(Call::Toggle)
    );
    let select = Patterns {
        toggle: false,
        ..toggle
    };
    assert_eq!(
        call(Action::Invoke, &with(select, Some(0)), None),
        Ok(Call::Select)
    );
    let expand = Patterns {
        selection_item: false,
        ..select
    };
    assert_eq!(
        call(Action::Invoke, &with(expand, Some(0)), None),
        Ok(Call::Expand)
    );
    assert_eq!(
        call(Action::Invoke, &with(expand, Some(2)), None),
        Ok(Call::Expand)
    );
    assert_eq!(
        call(Action::Invoke, &with(expand, Some(1)), None),
        Ok(Call::Collapse)
    );
    assert_eq!(
        call(Action::Invoke, &with(expand, Some(3)), None),
        Err(Refusal::Unsuitable)
    );
    assert_eq!(
        call(Action::Invoke, &with(Patterns::default(), None), None),
        Err(Refusal::Unsuitable)
    );

    let range = Raw {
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
        call(Action::SetValue, &range, Some("7.5")),
        Ok(Call::SetRange(7.5))
    );
    assert_eq!(
        call(Action::SetValue, &range, Some("11")),
        Err(Refusal::OutOfRange(0.0, 10.0))
    );
    assert_eq!(
        call(Action::SetValue, &range, Some("loud")),
        Err(Refusal::NotANumber)
    );
    let read_only = Raw {
        patterns: Patterns {
            value: true,
            ..Default::default()
        },
        value_read_only: Some(true),
        ..Default::default()
    };
    assert_eq!(
        call(Action::SetValue, &read_only, Some("x")),
        Err(Refusal::ReadOnly)
    );
}

#[test]
fn auto_set_focus_is_off_in_menus_combo_boxes_and_popups() {
    assert!(focus_first(false, false));
    assert!(!focus_first(true, false));
    assert!(!focus_first(false, true));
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
        Raw {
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
    source.nodes[start].raw.handle = 9;
    source.uia_roots = vec![start];
    source.foreground = 1;
    let mut refs = Refs::new(1);
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert!(!tree.elements.iter().any(|element| element.name == "Start"));
    source.foreground = 9;
    let tree = read(&mut source, &mut refs, &params(Scope::Screen));
    assert_eq!(tree.elements[0].name, "Start");
}
