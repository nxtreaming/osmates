use std::collections::BTreeMap;

use super::*;

fn rect(left: i32, top: i32, width: i32, height: i32) -> Rect {
    Rect {
        left,
        top,
        right: left + width,
        bottom: top + height,
    }
}

fn area(x: f64, y: f64, width: f64, height: f64) -> Area {
    Area::of([x, y, width, height]).unwrap()
}

fn pixels(windows: Vec<Placed>) -> Places {
    Places {
        display: None,
        units: Units::Pixels,
        origin: (0.0, 0.0),
        scale: 1.0,
        windows,
    }
}

fn logical(windows: Vec<Placed>, origin: (f64, f64), scale: f64) -> Places {
    Places {
        display: None,
        units: Units::Logical,
        origin,
        scale,
        windows,
    }
}

// GNOME's physical layout mode: mutter counts the display's pixels, two to each of GTK's at scale 2.
#[test]
fn a_desktop_in_pixels_takes_a_whole_factor() {
    let places = pixels(vec![Placed::new(
        4321,
        "Pick",
        area(246.0, 134.0, 800.0, 600.0),
        None,
        true,
    )]);
    let offset = places
        .offset(4321, "Pick", rect(0, 0, 400, 300), false)
        .unwrap();
    assert_eq!(
        offset.apply(rect(12, 40, 16, 16)),
        Some(rect(270, 214, 32, 32))
    );
    assert_eq!(
        places.offset(4321, "Pick", rect(0, 0, 300, 300), false),
        None,
        "no whole factor fits both sides"
    );
}

#[test]
fn a_window_matches_by_process_title_and_size_or_not_at_all() {
    let frame = area(10.0, 10.0, 400.0, 300.0);
    let other = area(500.0, 10.0, 200.0, 100.0);
    let places = pixels(vec![
        Placed::new(7, "Pick", frame, None, true),
        Placed::new(7, "Pick", other, None, true),
        Placed::new(8, "Pick", area(0.0, 0.0, 400.0, 300.0), None, true),
    ]);
    let offset = places
        .offset(7, "Pick", rect(0, 0, 200, 100), false)
        .unwrap();
    assert_eq!(
        offset.apply(rect(0, 0, 10, 10)),
        Some(rect(500, 10, 10, 10)),
        "the size tells two titles apart"
    );
    assert_eq!(places.offset(7, "Other", rect(0, 0, 400, 300), false), None);
    assert_eq!(places.offset(9, "Pick", rect(0, 0, 400, 300), false), None);

    let twins = pixels(vec![
        Placed::new(7, "Pick", frame, None, true),
        Placed::new(7, "Pick", frame, None, true),
    ]);
    assert_eq!(
        twins.offset(7, "Pick", rect(0, 0, 400, 300), false),
        None,
        "two windows alike"
    );
    assert_eq!(
        twins.offset(7, "Pick", rect(0, 0, 0, 300), false),
        None,
        "an empty window"
    );

    // A toolkit lists a window on another workspace, minimized or behind a group's tab as it lists a shown one.
    let away = pixels(vec![
        Placed::new(7, "Pick", frame, None, true),
        Placed::new(7, "Pick", other, None, false),
    ]);
    assert!(
        away.offset(7, "Pick", rect(0, 0, 400, 300), false)
            .is_some()
    );
    assert_eq!(
        away.offset(7, "Pick", rect(0, 0, 200, 100), false),
        None,
        "a window the desktop does not show"
    );
    let hidden_twin = pixels(vec![
        Placed::new(7, "Pick", frame, None, true),
        Placed::new(7, "Pick", area(900.0, 10.0, 400.0, 300.0), None, false),
    ]);
    assert_eq!(
        hidden_twin.offset(7, "Pick", rect(0, 0, 400, 300), false),
        None,
        "a twin the desktop does not show"
    );
}

#[test]
fn titles_compare_as_kwin_keeps_them() {
    let places = pixels(vec![Placed::new(
        7,
        "  Two   words ",
        area(0.0, 0.0, 40.0, 30.0),
        None,
        true,
    )]);
    assert!(
        places
            .offset(7, "Two words", rect(0, 0, 40, 30), false)
            .is_some()
    );
    let long = "x".repeat(NAME_CHARS + 10);
    let places = pixels(vec![Placed::new(
        7,
        &long,
        area(0.0, 0.0, 40.0, 30.0),
        None,
        true,
    )]);
    assert!(
        places
            .offset(7, &long[..NAME_CHARS], rect(0, 0, 40, 30), false)
            .is_some()
    );
}

#[test]
fn a_logical_desktop_scales_to_the_display_and_needs_equal_sizes() {
    // Omarchy at 2880 x 1800, scale 2: a window at 100, 60 of the layout, the display's corner at 0, 0.
    let window = Placed::new(55, "Pick", area(100.0, 60.0, 400.0, 300.0), None, true);
    let places = logical(vec![window], (0.0, 0.0), 2.0);
    let offset = places
        .offset(55, "Pick", rect(0, 0, 400, 300), false)
        .unwrap();
    assert_eq!(
        offset.apply(rect(12, 40, 16, 16)),
        Some(rect(224, 200, 32, 32))
    );
    assert_eq!(
        places.offset(55, "Pick", rect(0, 0, 200, 150), false),
        None,
        "a logical desktop takes no factor"
    );

    let second = Placed::new(55, "Pick", area(1540.0, 60.0, 400.0, 300.0), None, true);
    let places = logical(vec![second], (1440.0, 0.0), 1.5);
    let offset = places
        .offset(55, "Pick", rect(0, 0, 400, 300), false)
        .unwrap();
    assert_eq!(
        offset.apply(rect(10, 10, 10, 10)),
        Some(rect(165, 105, 15, 15))
    );
}

#[test]
fn gtk_3_starts_at_the_surface_where_the_desktop_names_it() {
    let frame = area(110.0, 80.0, 400.0, 300.0);
    let surface = area(100.0, 70.0, 420.0, 330.0);
    let places = logical(
        vec![Placed::new(9, "Files", frame, Some(surface), true)],
        (0.0, 0.0),
        1.0,
    );
    let offset = places
        .offset(9, "Files", rect(0, 0, 420, 330), true)
        .unwrap();
    assert_eq!(
        offset.apply(rect(20, 20, 10, 10)),
        Some(rect(120, 90, 10, 10))
    );
    assert_eq!(places.offset(9, "Files", rect(0, 0, 420, 330), false), None);

    let hyprland = logical(
        vec![Placed::new(9, "Files", frame, None, true)],
        (0.0, 0.0),
        1.0,
    );
    assert_eq!(
        hyprland.offset(9, "Files", rect(0, 0, 420, 330), true),
        None,
        "a shadow Hyprland does not name"
    );
    assert!(
        hyprland
            .offset(9, "Files", rect(0, 0, 400, 300), true)
            .is_some(),
        "a tiled window has none"
    );
}

#[test]
fn a_window_that_starts_past_its_own_corner_keeps_its_children_in_place() {
    let places = pixels(vec![Placed::new(
        3,
        "Win",
        area(50.0, 50.0, 100.0, 80.0),
        None,
        true,
    )]);
    let offset = places
        .offset(3, "Win", rect(-6, -6, 100, 80), false)
        .unwrap();
    assert_eq!(
        offset.apply(rect(-6, -6, 100, 80)),
        Some(rect(50, 50, 100, 80))
    );
    assert_eq!(offset.apply(rect(4, 4, 10, 10)), Some(rect(60, 60, 10, 10)));
}

#[test]
fn offsets_past_i32_give_no_box() {
    let places = logical(
        vec![Placed::new(
            3,
            "Win",
            area(65000.0, 0.0, 10.0, 10.0),
            None,
            true,
        )],
        (-65000.0, 0.0),
        8.0,
    );
    let offset = places.offset(3, "Win", rect(0, 0, 10, 10), false).unwrap();
    assert_eq!(offset.apply(rect(i32::MAX - 1, 0, 1, 1)), None);
}

fn monitors(text: &str) -> Read {
    display_wire::hyprland(text).unwrap()
}

const MONITORS: &str = r#"[{"id":0,"name":"Virtual-1","width":2880,"height":1800,"x":0,"y":0,"scale":2,
    "activeWorkspace":{"id":1,"name":"1"},"specialWorkspace":{"id":0,"name":""}},
    {"id":1,"name":"Virtual-2","width":1280,"height":800,"x":1440,"y":0,"scale":1,
    "activeWorkspace":{"id":3,"name":"3"},"specialWorkspace":{"id":-98,"name":"special:scratch"}}]"#;

#[test]
fn hyprland_shows_the_windows_of_each_monitors_open_workspaces_and_lists_the_rest() {
    let clients = r#"[
        {"address":"0x1","mapped":true,"hidden":false,"at":[10,40],"size":[400,300],"workspace":{"id":1,"name":"1"},
         "monitor":0,"pid":101,"title":"Pick","class":"zenity","xwayland":false},
        {"address":"0x2","mapped":true,"hidden":false,"at":[10,40],"size":[400,300],"workspace":{"id":2,"name":"2"},
         "monitor":0,"pid":102,"title":"Away"},
        {"address":"0x3","mapped":true,"hidden":true,"at":[10,40],"size":[400,300],"workspace":{"id":1,"name":"1"},
         "monitor":0,"pid":103,"title":"Grouped"},
        {"address":"0x4","mapped":false,"hidden":false,"at":[10,40],"size":[400,300],"workspace":{"id":1},
         "monitor":0,"pid":104,"title":"Unmapped"},
        {"address":"0x5","mapped":true,"hidden":false,"at":[1500,40],"size":[300,200],"workspace":{"id":-98},
         "monitor":1,"pid":105,"title":"Scratch"},
        {"address":"0x6","mapped":true,"hidden":false,"at":[1500,40],"size":[300,200],"workspace":{"id":3},
         "monitor":1,"pid":-1,"title":"No process"},
        {"address":"0x7","mapped":true,"hidden":false,"at":[1e300,40],"size":[300,200],"workspace":{"id":3},
         "monitor":1,"pid":107,"title":"Far"}
    ]"#;
    let windows = hyprland(clients, MONITORS).unwrap();
    let titles: Vec<(&str, bool)> = windows
        .iter()
        .map(|window| (window.title.as_str(), window.shown))
        .collect();
    assert_eq!(
        titles,
        [
            ("Pick", true),
            ("Away", false),
            ("Grouped", false),
            ("Unmapped", false),
            ("Scratch", true)
        ]
    );
    assert!(hyprland("{}", MONITORS).is_err());
    assert!(hyprland("[]", "nope").is_err());
}

#[test]
fn hyprland_places_display_0_by_its_port_and_else_its_only_monitor() {
    let read = monitors(MONITORS);
    let ports = BTreeMap::from([("Virtual-2".to_string(), 0), ("Virtual-1".to_string(), 1)]);
    let places = Places::on(&read, &ports, Vec::new());
    assert_eq!(
        places.display,
        Some(Bounds {
            x: 0,
            y: 0,
            width: 1280,
            height: 800
        })
    );
    assert_eq!((places.origin, places.scale), ((1440.0, 0.0), 1.0));

    let unmapped = Places::on(&read, &BTreeMap::new(), Vec::new());
    assert_eq!(unmapped.display, None, "two monitors and no port");

    let one = monitors(
        r#"[{"id":0,"name":"Virtual-1","width":2880,"height":1800,"x":0,"y":0,"scale":2,"activeWorkspace":{"id":1}}]"#,
    );
    let places = Places::on(&one, &BTreeMap::new(), Vec::new());
    assert_eq!(
        places.display,
        Some(Bounds {
            x: 0,
            y: 0,
            width: 2880,
            height: 1800
        })
    );
    assert_eq!(
        (places.units, places.origin, places.scale),
        (Units::Logical, (0.0, 0.0), 2.0)
    );
}

#[test]
fn kwin_reports_its_windows_and_outputs() {
    let report = r#"{"windows":[
        {"pid":300,"title":"Dolphin","frame":[100,80,800,600],"surface":[100,80,800,600],"shown":true},
        {"pid":301,"title":"Other desktop","frame":[100,80,800,600],"surface":[100,80,800,600],"shown":false},
        {"pid":302,"title":"Bad","frame":[100,80,0,600],"shown":true}
    ],"outputs":[{"name":"Virtual-1","frame":[0,0,1280,800],"scale":1.25}]}"#;
    let (windows, read) = kwin(report).unwrap();
    let shown: Vec<bool> = windows.iter().map(|window| window.shown).collect();
    assert_eq!(shown, [true, false]);
    assert_eq!(windows[0].surface, Some(area(100.0, 80.0, 800.0, 600.0)));
    let places = Places::on(&read, &BTreeMap::new(), windows);
    assert_eq!(
        places.display,
        Some(Bounds {
            x: 0,
            y: 0,
            width: 1600,
            height: 1000
        })
    );
    assert!(kwin(r#"{"windows":[],"outputs":[],"extra":1}"#).is_err());
}

#[test]
fn gnome_reports_its_windows_in_physical_or_logical_units() {
    let text = r#"[{"pid":400,"title":"Files","frame":[200,100,1600,1200],"surface":[150,50,1700,1300],"shown":true}]"#;
    let windows = gnome(text).unwrap();
    // The physical layout mode: mutter's units are the display's pixels, twice GTK's at scale 2.
    let physical = Read {
        units: Units::Pixels,
        outputs: vec![Raw {
            connector: "Virtual-1".into(),
            x: 0,
            y: 0,
            width: 2560,
            height: 1600,
            scale: 2.0,
            transform: 0,
            primary: true,
        }],
    };
    let places = Places::on(&physical, &BTreeMap::new(), windows.clone());
    let offset = places
        .offset(400, "Files", rect(0, 0, 800, 600), false)
        .unwrap();
    assert_eq!(
        offset.apply(rect(10, 10, 10, 10)),
        Some(rect(220, 120, 20, 20))
    );
    assert_eq!(places.display.map(|display| display.width), Some(2560));

    let logical_mode = Read {
        units: Units::Logical,
        outputs: vec![Raw {
            width: 1280,
            height: 800,
            ..physical.outputs[0].clone()
        }],
    };
    let windows =
        gnome(r#"[{"pid":400,"title":"Files","frame":[100,50,800,600],"shown":true}]"#).unwrap();
    let places = Places::on(&logical_mode, &BTreeMap::new(), windows);
    let offset = places
        .offset(400, "Files", rect(0, 0, 800, 600), false)
        .unwrap();
    assert_eq!(
        offset.apply(rect(10, 10, 10, 10)),
        Some(rect(220, 120, 20, 20))
    );
    assert!(gnome(r#"[{"pid":1,"title":"x","frame":[0,0,1,1],"shown":true,"more":0}]"#).is_err());
}
