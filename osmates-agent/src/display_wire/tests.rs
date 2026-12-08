use super::*;

pub fn edid(manufacturer: &str, product: u16, serial: u32) -> Vec<u8> {
    let mut bytes = vec![0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00];
    let letters: Vec<u16> = manufacturer
        .bytes()
        .map(|byte| u16::from(byte - b'@'))
        .collect();
    let vendor = letters[0] << 10 | letters[1] << 5 | letters[2];
    bytes.extend(vendor.to_be_bytes());
    bytes.extend(product.to_le_bytes());
    bytes.extend(serial.to_le_bytes());
    bytes.resize(128, 0);
    bytes
}

fn ports() -> BTreeMap<String, u32> {
    [("Virtual-1", 0), ("Virtual-2", 1), ("Virtual-3", 2)]
        .into_iter()
        .map(|(name, port)| (name.to_string(), port))
        .collect()
}

fn raw(connector: &str, x: i64, y: i64, width: u32, height: u32) -> Raw {
    Raw {
        connector: connector.to_string(),
        x,
        y,
        width,
        height,
        scale: 1.0,
        transform: 0,
        primary: false,
    }
}

#[test]
fn an_edid_names_its_port_by_its_serial() {
    assert_eq!(edid_port(&edid("OSM", 1, 1)), Some(0));
    assert_eq!(edid_port(&edid("OSM", 1, 4)), Some(3));
    assert_eq!(edid_port(&edid("OSM", 1, 0)), None, "no serial");
    assert_eq!(edid_port(&edid("OSM", 1, 5)), None, "past the ports");
    assert_eq!(edid_port(&edid("OSM", 2, 1)), None, "another product");
    assert_eq!(edid_port(&edid("RHT", 1, 1)), None, "another manufacturer");
    assert_eq!(edid_port(&edid("OSM", 1, 1)[..127]), None, "a short read");
    assert_eq!(
        edid_port(&[]),
        None,
        "a disconnected connector's empty file"
    );
}

#[test]
fn sysfs_entries_name_their_connector() {
    assert_eq!(sysfs_connector("card0-Virtual-1"), Some("Virtual-1"));
    assert_eq!(sysfs_connector("card12-HDMI-A-1"), Some("HDMI-A-1"));
    assert_eq!(sysfs_connector("card0"), None);
    assert_eq!(sysfs_connector("renderD128"), None);
    assert_eq!(sysfs_connector("cardx-Virtual-1"), None);
    assert_eq!(sysfs_connector("card0-"), None);
}

#[test]
fn a_layout_lists_outputs_on_ports_from_the_origin() {
    let read = Read {
        units: Units::Pixels,
        outputs: vec![
            raw("Virtual-2", 2560, 100, 1920, 1080),
            raw("Virtual-1", 640, 100, 1920, 1200),
            raw("HDMI-1", 0, 0, 640, 480),
            raw("Virtual-2", 0, 0, 800, 600),
        ],
    };
    let layout = layout("x11", &read, &ports(), 3);
    assert_eq!(
        (layout.generation, layout.desktop.as_str(), layout.units),
        (3, "x11", Units::Pixels)
    );
    let places: Vec<(u32, i64, i64)> = layout
        .displays
        .iter()
        .map(|output| (output.display, output.x, output.y))
        .collect();
    assert_eq!(places, vec![(0, 640, 100), (1, 2560, 100)]);
    assert_eq!(
        layout.others,
        vec![
            Area {
                x: 0,
                y: 0,
                width: 640,
                height: 480
            },
            Area {
                x: 0,
                y: 0,
                width: 800,
                height: 600
            },
        ],
        "the HDMI output and a second Virtual-2 are others"
    );
}

// Recorded from Omarchy on the engine while its GPU wasn't VGA: Hyprland listed the firmware's framebuffer, simpledrm's
// Unknown-1, right of the ports' outputs, and spread the pointer over it too.
const HYPRCTL_FIRMWARE: &str = r#"[{"id":0,"name":"Virtual-1","serial":"1","width":2880,"height":1800,"x":0,"y":0,
"scale":2.00,"transform":0,"disabled":false},{"id":1,"name":"Virtual-2","serial":"2","width":2880,"height":1800,
"x":1440,"y":0,"scale":2.00,"transform":0,"disabled":false},{"id":2,"name":"Unknown-1","description":"","serial":"",
"width":800,"height":600,"x":2880,"y":0,"scale":1.00,"transform":0,"disabled":false}]"#;

#[test]
fn another_output_widens_the_pointers_space() {
    let layout = layout(
        "hyprland",
        &hyprland(HYPRCTL_FIRMWARE).unwrap(),
        &ports(),
        1,
    );
    assert_eq!(layout.displays.len(), 2);
    assert_eq!(
        layout.others,
        vec![Area {
            x: 2880,
            y: 0,
            width: 800,
            height: 600
        }]
    );
    let only_others = Read {
        units: Units::Logical,
        outputs: vec![raw("Unknown-1", 0, 0, 800, 600)],
    };
    assert_eq!(
        layout_of_others(&only_others),
        (0, 0),
        "no others without a display"
    );
}

fn layout_of_others(read: &Read) -> (usize, usize) {
    let layout = layout("hyprland", read, &ports(), 1);
    (layout.displays.len(), layout.others.len())
}

#[test]
fn a_layout_wider_than_the_bounds_drops_the_others_then_everything() {
    let read = |outputs| Read {
        units: Units::Pixels,
        outputs,
    };
    let wide = layout(
        "x11",
        &read(vec![
            raw("Virtual-1", 0, 0, 1920, 1080),
            raw("HDMI-1", -65_000, 0, 640, 480),
        ]),
        &ports(),
        1,
    );
    assert_eq!((wide.displays.len(), wide.others.len()), (1, 0));
    assert_eq!(wide.displays[0].x, 0);
    let apart = layout(
        "x11",
        &read(vec![
            raw("Virtual-1", -65_000, 0, 1920, 1080),
            raw("Virtual-2", 60_000, 0, 1920, 1080),
        ]),
        &ports(),
        1,
    );
    assert!(apart.displays.is_empty());
}

#[test]
fn a_layout_leaves_out_outputs_past_the_bounds() {
    let mut huge = raw("Virtual-1", 65_000, 0, 1920, 1080);
    let layout_of = |raw: Raw| {
        layout(
            "x11",
            &Read {
                units: Units::Pixels,
                outputs: vec![raw],
            },
            &ports(),
            1,
        )
    };
    assert!(layout_of(huge.clone()).displays.is_empty());
    huge.x = 0;
    huge.scale = f64::NAN;
    assert!(layout_of(huge.clone()).displays.is_empty());
    huge.scale = 1.0;
    huge.transform = 8;
    assert!(layout_of(huge.clone()).displays.is_empty());
    huge.transform = 0;
    huge.width = 0;
    assert!(layout_of(huge).displays.is_empty());
}

// Recorded from Omarchy's Hyprland with two displays, the second at scale 1 to the right of the first at 2.
const HYPRCTL: &str = r#"[{"id":0,"name":"Virtual-1","description":"OSMates","make":"OSMates","model":"","serial":"1",
"width":2560,"height":1600,"refreshRate":60.0,"x":0,"y":0,"activeWorkspace":{"id":1,"name":"1"},"reserved":[0,0,0,0],
"scale":2.00,"transform":0,"focused":true,"dpmsStatus":true,"vrr":false,"disabled":false},
{"id":1,"name":"Virtual-2","description":"OSMates","width":1920,"height":1080,"refreshRate":60.0,"x":1280,"y":0,
"scale":1.00,"transform":1,"focused":false,"disabled":false},
{"id":2,"name":"Virtual-3","width":1920,"height":1080,"refreshRate":60.0,"x":0,"y":0,"scale":1.0,"disabled":true}]"#;

#[test]
fn hyprland_reports_logical_rectangles() {
    let read = hyprland(HYPRCTL).unwrap();
    assert_eq!(read.units, Units::Logical);
    assert_eq!(read.outputs.len(), 2, "the disabled monitor is left out");
    assert_eq!(
        (
            read.outputs[0].width,
            read.outputs[0].height,
            read.outputs[0].scale
        ),
        (1280, 800, 2.0)
    );
    assert_eq!(
        (
            read.outputs[1].x,
            read.outputs[1].width,
            read.outputs[1].height
        ),
        (1280, 1080, 1920)
    );
    assert_eq!(read.outputs[1].transform, 1);
    assert!(hyprland("{}").is_err() && hyprland("[{\"name\":1}]").is_err());
}

// Plasma 6's kscreen-doctor -j, cut to the fields the agent reads.
const KSCREEN: &str = r#"{"outputs":[{"id":1,"name":"Virtual-1","enabled":true,"connected":true,"priority":1,
"pos":{"x":0,"y":0},"size":{"width":3200,"height":1800},"scale":2,"rotation":1},
{"id":2,"name":"Virtual-2","enabled":true,"connected":true,"priority":2,"pos":{"x":1600,"y":0},
"size":{"width":1920,"height":1080},"scale":1,"rotation":8},
{"id":3,"name":"Virtual-3","enabled":false,"connected":false,"priority":0}]}"#;

#[test]
fn plasma_reports_logical_rectangles_and_its_primary() {
    let read = plasma(KSCREEN).unwrap();
    assert_eq!(read.outputs.len(), 2);
    assert_eq!(
        (
            read.outputs[0].width,
            read.outputs[0].height,
            read.outputs[0].primary
        ),
        (1600, 900, true)
    );
    assert_eq!(
        (
            read.outputs[1].transform,
            read.outputs[1].width,
            read.outputs[1].primary
        ),
        (3, 1080, false)
    );
    assert!(plasma("[]").is_err());
}

fn gnome_state(layout_mode: u32) -> GnomeState {
    let mode = |id: &str, width, height| {
        Some(GnomeMode {
            id: id.to_string(),
            width,
            height,
        })
    };
    GnomeState {
        serial: 7,
        monitors: vec![
            GnomeMonitor {
                connector: "Virtual-1".into(),
                mode: mode("2560x1600@60", 2560, 1600),
            },
            GnomeMonitor {
                connector: "Virtual-2".into(),
                mode: mode("1920x1080@60", 1920, 1080),
            },
            GnomeMonitor {
                connector: "Virtual-3".into(),
                mode: None,
            },
        ],
        logical: vec![
            GnomeLogical {
                x: 0,
                y: 0,
                scale: 2.0,
                transform: 0,
                primary: true,
                connectors: vec!["Virtual-1".into()],
            },
            GnomeLogical {
                x: 1280,
                y: 0,
                scale: 1.0,
                transform: 0,
                primary: false,
                connectors: vec!["Virtual-2".into(), "Virtual-3".into()],
            },
        ],
        layout_mode,
    }
}

#[test]
fn mutter_reports_logical_or_physical_rectangles() {
    let logical = gnome_read(&gnome_state(1));
    assert_eq!(logical.units, Units::Logical);
    assert_eq!(
        logical.outputs.len(),
        2,
        "a monitor without a mode is left out"
    );
    assert_eq!(
        (logical.outputs[0].width, logical.outputs[0].primary),
        (1280, true)
    );
    let physical = gnome_read(&gnome_state(2));
    assert_eq!(
        (physical.units, physical.outputs[0].width),
        (Units::Pixels, 2560)
    );
    let json = serde_json::to_string(&gnome_state(1)).unwrap();
    assert_eq!(gnome(&json).unwrap(), logical);
}

#[test]
fn randr_rotations_are_wayland_transforms() {
    assert_eq!(randr_transform(1), 0);
    assert_eq!(randr_transform(2), 1);
    assert_eq!(randr_transform(4), 2);
    assert_eq!(randr_transform(8), 3);
    assert_eq!(randr_transform(1 | 0x10), 4);
    assert_eq!(randr_transform(1 | 0x20), 6);
    assert_eq!(randr_transform(1 | 0x30), 2);
}

#[test]
fn the_x_server_reports_pixels() {
    let read = Read {
        units: Units::Pixels,
        outputs: vec![raw("Virtual-1", 0, 0, 1280, 800)],
    };
    assert_eq!(x11(&serde_json::to_string(&read).unwrap()).unwrap(), read);
    let logical = Read {
        units: Units::Logical,
        outputs: vec![],
    };
    assert!(x11(&serde_json::to_string(&logical).unwrap()).is_err());
}

#[test]
fn params_are_refused_past_their_bounds() {
    assert!(
        WatchParams {
            after: None,
            wait_ms: 10_000
        }
        .checked()
        .is_ok()
    );
    assert!(
        WatchParams {
            after: Some(1),
            wait_ms: 10_001
        }
        .checked()
        .is_err()
    );
    let place = |display, x| Place { display, x, y: 0 };
    let arrange = |displays: Vec<Place>, primary| {
        ArrangeParams {
            units: Units::Pixels,
            displays,
            primary,
        }
        .checked()
    };
    assert!(arrange(vec![place(1, 1920)], Some(0)).is_ok());
    assert!(arrange(vec![place(4, 0)], None).is_err());
    assert!(arrange(vec![place(1, 0), place(1, 10)], None).is_err());
    assert!(arrange(vec![place(1, 70_000)], None).is_err());
    assert!(arrange(vec![], Some(4)).is_err());
    assert!(
        serde_json::from_str::<ArrangeParams>(r#"{"units":"pixels","displays":[],"extra":1}"#)
            .is_err()
    );
}

#[test]
fn an_arrangement_keeps_the_others_and_starts_at_the_origin() {
    let read = Read {
        units: Units::Pixels,
        outputs: vec![
            raw("Virtual-1", 0, 0, 1920, 1080),
            raw("Virtual-2", 0, 0, 1920, 1080),
        ],
    };
    let current = layout("x11", &read, &ports(), 1);
    let params = ArrangeParams {
        units: Units::Pixels,
        displays: vec![Place {
            display: 1,
            x: 1920,
            y: 0,
        }],
        primary: None,
    };
    let places = arranged(&current, &params);
    assert_eq!(
        places,
        vec![
            ("Virtual-1".to_string(), 0, 0),
            ("Virtual-2".to_string(), 1920, 0)
        ]
    );
    let left = ArrangeParams {
        units: Units::Pixels,
        displays: vec![Place {
            display: 1,
            x: -1920,
            y: 0,
        }],
        primary: None,
    };
    assert_eq!(
        arranged(&current, &left)[0],
        ("Virtual-1".to_string(), 1920, 0)
    );
    assert_eq!(
        xrandr_arguments(&places, Some("Virtual-1")),
        [
            "--output",
            "Virtual-1",
            "--pos",
            "0x0",
            "--primary",
            "--output",
            "Virtual-2",
            "--pos",
            "1920x0"
        ]
    );
    assert_eq!(
        kscreen_arguments(&places, Some("Virtual-1")),
        [
            "output.Virtual-1.position.0,0",
            "output.Virtual-2.position.1920,0",
            "output.Virtual-1.priority.1"
        ]
    );
}

#[test]
fn a_resized_display_pins_every_other_output() {
    let row = Read {
        units: Units::Logical,
        outputs: vec![
            raw("Virtual-1", 0, 0, 1440, 900),
            raw("Virtual-2", 1440, 0, 1440, 900),
            raw("Virtual-3", 2880, 0, 1440, 900),
        ],
    };
    let moved = resized(&row, "Virtual-2", 1920, 1080);
    assert_eq!(moved, vec![("Virtual-3".to_string(), 3360, 0)]);
    assert_eq!(
        pinned(&row, "Virtual-2", &moved),
        vec![
            ("Virtual-1".to_string(), 0, 0),
            ("Virtual-3".to_string(), 3360, 0)
        ],
        "the output before it keeps its place, the one after it moves"
    );
    assert!(pinned(&row, "Virtual-1", &[]).len() == 2);
    assert!(
        pinned(
            &Read {
                units: Units::Logical,
                outputs: vec![]
            },
            "Virtual-1",
            &[]
        )
        .is_empty()
    );
}

#[test]
fn a_resized_display_moves_the_outputs_beside_it() {
    let row = Read {
        units: Units::Pixels,
        outputs: vec![
            raw("Virtual-1", 0, 0, 1280, 800),
            raw("Virtual-2", 1280, 0, 1280, 800),
            raw("Virtual-3", 2560, 0, 1600, 900),
        ],
    };
    assert_eq!(
        resized(&row, "Virtual-1", 1920, 1080),
        vec![
            ("Virtual-2".to_string(), 1920, 0),
            ("Virtual-3".to_string(), 3200, 0)
        ],
        "a row keeps touching"
    );
    assert_eq!(
        resized(&row, "Virtual-2", 1024, 768),
        vec![("Virtual-3".to_string(), 2304, 0)],
        "a smaller display draws the ones after it in"
    );
    assert!(
        resized(&row, "Virtual-3", 1920, 1080).is_empty(),
        "the last of a row moves nothing"
    );
    let column = Read {
        units: Units::Logical,
        outputs: vec![
            raw("Virtual-1", 0, 0, 1280, 800),
            raw("Virtual-2", 0, 800, 1280, 800),
            raw("Unknown-1", 1280, 0, 800, 600),
        ],
    };
    assert_eq!(
        resized(&column, "Virtual-1", 1440, 900),
        vec![
            ("Virtual-2".to_string(), 0, 900),
            ("Unknown-1".to_string(), 1440, 0)
        ],
        "below moves down, beside moves across, an output on no port too"
    );
    assert!(resized(&column, "Virtual-4", 1440, 900).is_empty());
    // KDE Plasma took Virtual-1's new mode by itself, so the read shows it beside a gap or over its neighbour.
    let gap = Read {
        units: Units::Logical,
        outputs: vec![
            raw("Virtual-1", 0, 0, 800, 450),
            raw("Virtual-2", 1600, 0, 960, 540),
            raw("Virtual-3", 2560, 0, 960, 540),
        ],
    };
    assert!(
        resized(&gap, "Virtual-1", 1600, 900).is_empty(),
        "the row already touches the new edge"
    );
    assert_eq!(
        resized(&gap, "Virtual-1", 1280, 720),
        vec![
            ("Virtual-2".to_string(), 1280, 0),
            ("Virtual-3".to_string(), 2240, 0)
        ],
        "the nearest output leads the row to the new edge"
    );
    let over = Read {
        units: Units::Logical,
        outputs: vec![
            raw("Virtual-1", 0, 0, 1600, 900),
            raw("Virtual-2", 1280, 0, 960, 540),
        ],
    };
    assert_eq!(
        resized(&over, "Virtual-1", 1600, 900),
        vec![("Virtual-2".to_string(), 1600, 0)]
    );
    // A grid keeps its shape: the outputs past each leader move with it.
    let grid = Read {
        units: Units::Logical,
        outputs: vec![
            raw("Virtual-1", 0, 0, 1280, 800),
            raw("Virtual-2", 1280, 0, 1280, 800),
            raw("Virtual-3", 0, 800, 1280, 800),
            raw("Virtual-4", 1280, 800, 1280, 800),
        ],
    };
    assert_eq!(
        resized(&grid, "Virtual-1", 1440, 900),
        vec![
            ("Virtual-2".to_string(), 1440, 0),
            ("Virtual-3".to_string(), 0, 900),
            ("Virtual-4".to_string(), 1440, 900)
        ]
    );
    let far = Read {
        units: Units::Pixels,
        outputs: vec![
            raw("Virtual-1", i64::MAX - 10, 0, 1280, 800),
            raw("Virtual-2", i64::MAX - 5, 0, 1280, 800),
        ],
    };
    assert!(
        resized(&far, "Virtual-1", 1920, 1080).is_empty(),
        "coordinates past the desktop's range move nothing"
    );
}

const KSCREEN_MODES: &str = r#"{"outputs":[
    {"name":"Virtual-1","enabled":true,"connected":true,"pos":{"x":0,"y":0},"size":{"width":1600,"height":900},
     "scale":1,"rotation":1,"priority":1,"currentModeId":"13","preferredModes":["12"],
     "modes":[{"id":"12","name":"1600x900@60","refreshRate":59.978,"size":{"width":1600,"height":900}},
              {"id":"13","name":"1600x900@120","refreshRate":119.986,"size":{"width":1600,"height":900}},
              {"id":"15","name":"1920x1080@120","refreshRate":119.9,"size":{"width":1920,"height":1080}},
              {"id":"16","name":"1920x1080@60","refreshRate":60.0,"size":{"width":1920,"height":1080}}]},
    {"name":"Virtual-2","enabled":false,"connected":true,"modes":[]}]}"#;

#[test]
fn plasma_sets_a_mode_by_its_id() {
    assert_eq!(
        plasma_mode(KSCREEN_MODES, "Virtual-1", 1600, 900).unwrap(),
        Some("12".to_string()),
        "the preferred mode of the size"
    );
    assert_eq!(
        plasma_mode(KSCREEN_MODES, "Virtual-1", 1920, 1080).unwrap(),
        Some("16".to_string()),
        "else the one nearest 60 Hz"
    );
    assert_eq!(
        plasma_mode(KSCREEN_MODES, "Virtual-1", 2560, 1440).unwrap(),
        None
    );
    assert_eq!(
        plasma_mode(KSCREEN_MODES, "Virtual-9", 1600, 900).unwrap(),
        None
    );
    assert!(plasma_mode("not json", "Virtual-1", 1600, 900).is_err());
    assert_eq!(
        plasma_shown(KSCREEN_MODES, "Virtual-1").unwrap(),
        Some((1600, 900, 1.0))
    );
    assert_eq!(
        plasma_shown(KSCREEN_MODES, "Virtual-2").unwrap(),
        None,
        "an output turned off shows nothing"
    );
    assert_eq!(
        kscreen_set_arguments("Virtual-1", "16", 2, &[("Virtual-2".to_string(), 960, 0)]),
        [
            "output.Virtual-1.mode.16",
            "output.Virtual-1.scale.2",
            "output.Virtual-2.position.960,0"
        ]
    );
}

#[test]
fn a_gnome_request_refuses_unknown_fields() {
    let request = GnomeSet {
        connector: "Virtual-2".into(),
        width: 1920,
        height: 1080,
        scale: 1,
    };
    let text = serde_json::to_string(&request).unwrap();
    assert_eq!(serde_json::from_str::<GnomeSet>(&text).unwrap(), request);
    let mut extra: serde_json::Value = serde_json::from_str(&text).unwrap();
    extra["x"] = 1.into();
    assert!(serde_json::from_value::<GnomeSet>(extra).is_err());
}
