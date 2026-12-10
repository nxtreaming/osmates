// Which apps folder items `apps/list` lists, in what order, its digest, and icon pixels as the host takes them.

use std::collections::HashSet;

use serde::Serialize;
use sha2::{Digest, Sha256};

use super::{ICON_BYTES, ICON_SIDE, MAX_ID_UNITS};
use crate::identity::hex;

pub const MAX_APPS: usize = 512;
pub const MAX_NAME_UNITS: usize = 128;
const SIDE: usize = ICON_SIDE as usize;

// Fields in the order of their names, so the digest is of JSON with sorted keys and no spaces.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct App {
    pub icon: String,
    pub id: String,
    pub name: String,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct AppList {
    pub digest: String,
    pub apps: Vec<App>,
    // The program each shortcut that carries its own id points at, with that id, for the windows of its process.
    #[serde(skip)]
    pub targets: Vec<(String, String)>,
}

impl AppList {
    pub fn new(apps: Vec<App>, targets: Vec<(String, String)>) -> AppList {
        let canonical = serde_json::to_vec(&apps).expect("apps always serialise");
        AppList {
            digest: hex(&Sha256::digest(canonical)),
            apps,
            targets,
        }
    }

    pub fn has(&self, id: &str) -> bool {
        self.apps.iter().any(|app| app.id == id)
    }
}

// An item of the apps folder, with what draws its icon.
#[derive(Debug, Clone)]
pub struct Found<T> {
    pub id: String,
    pub name: String,
    pub item: T,
    // The program of a shortcut that carries its own id.
    pub target: Option<String>,
}

// A package family (a name, `_` and a 13-character publisher id), `!` and the app's id in the package.
pub fn is_packaged(id: &str) -> bool {
    let Some((family, app)) = id.split_once('!') else {
        return false;
    };
    let Some((name, publisher)) = family.rsplit_once('_') else {
        return false;
    };
    !name.is_empty()
        && !app.is_empty()
        && publisher.len() == 13
        && publisher
            .bytes()
            .all(|byte| byte.is_ascii_digit() || byte.is_ascii_lowercase())
}

fn is_program(path: &str) -> bool {
    let bytes = path.as_bytes();
    bytes.len() > 4 && bytes[bytes.len() - 4..].eq_ignore_ascii_case(b".exe")
}

// File Explorer's item names the shell location it opens first (`::{52205FD8-...}`) as its target, not a program, and
// its windows carry no AppUserModelID of their own: its program is explorer.exe in the Windows folder.
pub const FILE_EXPLORER: &str = "Microsoft.Windows.Explorer";

// A shortcut with its own AppUserModelID hides its target behind the id, so `target` reads it only then.
pub fn launches(id: &str, target: impl FnOnce() -> Option<String>) -> bool {
    is_packaged(id)
        || is_program(id)
        || id == FILE_EXPLORER
        || target().is_some_and(|target| is_program(&target))
}

// Each id once, at most 512 units, names cut to 128, by name without case; at most 512.
pub fn kept<T>(found: Vec<Found<T>>) -> Vec<Found<T>> {
    let mut seen = HashSet::new();
    let mut kept: Vec<(String, Found<T>)> = found
        .into_iter()
        .filter(|found| {
            (1..=MAX_ID_UNITS).contains(&found.id.encode_utf16().count())
                && seen.insert(found.id.clone())
        })
        .map(|mut found| {
            found.name = crate::app_windows::list::cut_text(&found.name, MAX_NAME_UNITS);
            (found.name.to_lowercase(), found)
        })
        .collect();
    kept.sort_by(|(a_key, a), (b_key, b)| {
        a_key
            .cmp(b_key)
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.id.cmp(&b.id))
    });
    kept.truncate(MAX_APPS);
    kept.into_iter().map(|(_, found)| found).collect()
}

pub fn icon_hash(pixels: &[u8]) -> String {
    hex(&Sha256::digest(pixels))
}

// All-zero alpha means none, so opaque; a colour above its alpha means straight alpha, premultiplied here.
pub fn fitted_icon(pixels: &[u8], width: usize, height: usize) -> Vec<u8> {
    let mut icon = vec![0u8; ICON_BYTES];
    if width == 0 || height == 0 || pixels.len() < width * height * 4 {
        return icon;
    }
    let source = &pixels[..width * height * 4];
    let (colours, _) = source.as_chunks::<4>();
    let opaque = colours.iter().all(|pixel| pixel[3] == 0);
    let straight = !opaque
        && colours
            .iter()
            .any(|pixel| pixel[..3].iter().any(|colour| *colour > pixel[3]));
    let (wide, high) = (width.min(SIDE), height.min(SIDE));
    let (from_x, from_y) = ((width - wide) / 2, (height - high) / 2);
    let (to_x, to_y) = ((SIDE - wide) / 2, (SIDE - high) / 2);
    for row in 0..high {
        let from = ((from_y + row) * width + from_x) * 4;
        let to = ((to_y + row) * SIDE + to_x) * 4;
        let line = &mut icon[to..to + wide * 4];
        line.copy_from_slice(&source[from..from + wide * 4]);
        for pixel in line.as_chunks_mut::<4>().0 {
            if opaque {
                pixel[3] = 255;
            } else if straight {
                let alpha = u16::from(pixel[3]);
                for colour in &mut pixel[..3] {
                    *colour = ((u16::from(*colour) * alpha + 127) / 255) as u8;
                }
            }
        }
    }
    icon
}

#[cfg(test)]
mod tests {
    use super::*;

    fn found(id: &str, name: &str) -> Found<String> {
        Found {
            id: id.into(),
            name: name.into(),
            item: id.into(),
            target: None,
        }
    }

    #[test]
    fn packaged_apps_and_programs_are_apps() {
        let never =
            || -> Option<String> { panic!("the target is read only for a shortcut's own id") };
        assert!(launches(
            "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App",
            never
        ));
        assert!(launches(
            r"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\cmd.exe",
            never
        ));
        assert!(launches(
            r"{6D809377-6AF0-444B-8957-A3773F02200E}\Paint\PAINT.EXE",
            never
        ));
        // Windows 11 gives File Explorer's item the target `::{52205FD8-5DFB-447D-801A-D0B52F2E83E1}`.
        assert!(launches(FILE_EXPLORER, never));
        assert!(!launches("Microsoft.Windows.ControlPanel", || None));
        assert!(!launches(
            r"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\compmgmt.msc",
            || { Some(r"C:\Windows\system32\compmgmt.msc".into()) }
        ));
        assert!(!launches("https://example.com/", || None));
        assert!(!launches(".exe", || None));
        for id in [
            "Microsoft.WindowsNotepad_8WEKYB3D8BBWE!App",
            "Microsoft.WindowsNotepad_8wekyb3d8bbw!App",
            "Microsoft.WindowsNotepad_8wekyb3d8bbwe!",
            "_8wekyb3d8bbwe!App",
            "Notepad!App",
        ] {
            assert!(!is_packaged(id), "{id}");
        }
    }

    #[test]
    fn apps_are_listed_once_by_name_and_cut_to_the_hosts_limits() {
        let long = "n".repeat(130);
        let kept = kept(vec![
            found("b", "paint"),
            found("a", "Notepad"),
            found("c", "Paint"),
            found("a", "Notepad again"),
            found("", "No id"),
            found(&"x".repeat(513), "Too long"),
            found("d", &long),
        ]);
        assert_eq!(
            kept.iter()
                .map(|found| (found.id.as_str(), found.name.encode_utf16().count()))
                .collect::<Vec<_>>(),
            [("d", 128), ("a", 7), ("c", 5), ("b", 5)]
        );
        assert!(kept.iter().all(|found| found.item == found.id));
        let mut shortcut = found("com.squirrel.slack.slack", "Slack");
        shortcut.target = Some(r"C:\Users\person\AppData\Local\slack\slack.exe".into());
        assert_eq!(
            super::kept(vec![shortcut.clone()])[0].target,
            shortcut.target
        );
        let many = (0..600).map(|index| found(&format!("{index:03}"), &format!("{index:03}")));
        let kept = super::kept(many.collect());
        assert_eq!(kept.len(), MAX_APPS);
        assert_eq!(kept.last().unwrap().id, "511");
    }

    #[test]
    fn the_digest_is_of_the_apps_canonical_json() {
        let apps = vec![App {
            icon: icon_hash(&[0; 4]),
            id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App".into(),
            name: "Notepad".into(),
        }];
        let list = AppList::new(apps.clone(), vec![(r"C:\x.exe".into(), "x".into())]);
        let canonical = format!(
            r#"[{{"icon":"{}","id":"Microsoft.WindowsNotepad_8wekyb3d8bbwe!App","name":"Notepad"}}]"#,
            apps[0].icon
        );
        assert_eq!(list.digest, hex(&Sha256::digest(canonical.as_bytes())));
        assert!(super::super::is_digest(&list.digest));
        assert!(list.has("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"));
        assert!(!list.has("Notepad"));
        let mut renamed = apps;
        renamed[0].name = "Editor".into();
        assert_ne!(AppList::new(renamed, Vec::new()).digest, list.digest);
        assert_eq!(
            serde_json::to_value(&list).unwrap()["apps"][0]["icon"],
            serde_json::json!(list.apps[0].icon)
        );
        let answer = serde_json::to_value(&list).unwrap();
        assert_eq!(
            answer.as_object().unwrap().keys().collect::<Vec<_>>(),
            ["apps", "digest"]
        );
    }

    fn pixel(icon: &[u8], x: usize, y: usize) -> [u8; 4] {
        let at = (y * SIDE + x) * 4;
        icon[at..at + 4].try_into().unwrap()
    }

    #[test]
    fn an_icon_is_256_premultiplied_pixels_a_side() {
        let premultiplied: Vec<u8> = [10, 20, 30, 128].repeat(SIDE * SIDE);
        assert_eq!(fitted_icon(&premultiplied, SIDE, SIDE), premultiplied);
        let straight: Vec<u8> = [255, 128, 0, 128].repeat(SIDE * SIDE);
        assert_eq!(
            pixel(&fitted_icon(&straight, SIDE, SIDE), 9, 9),
            [128, 64, 0, 128]
        );
        let unalpha: Vec<u8> = [40, 50, 60, 0].repeat(SIDE * SIDE);
        assert_eq!(
            pixel(&fitted_icon(&unalpha, SIDE, SIDE), 0, 0),
            [40, 50, 60, 255]
        );
        assert_eq!(fitted_icon(&[], 0, 0), vec![0; ICON_BYTES]);
        assert_eq!(fitted_icon(&[1, 2, 3], 1, 1), vec![0; ICON_BYTES]);
    }

    #[test]
    fn a_smaller_icon_is_centred_and_a_larger_one_cut_around_its_centre() {
        let small: Vec<u8> = [1, 2, 3, 255].repeat(48 * 48);
        let icon = fitted_icon(&small, 48, 48);
        assert_eq!(icon.len(), ICON_BYTES);
        assert_eq!(pixel(&icon, 104, 104), [1, 2, 3, 255]);
        assert_eq!(pixel(&icon, 151, 151), [1, 2, 3, 255]);
        assert_eq!(pixel(&icon, 103, 104), [0; 4]);
        assert_eq!(pixel(&icon, 152, 151), [0; 4]);
        let mut large = vec![0u8; 258 * 260 * 4];
        for (index, pixel) in large.as_chunks_mut::<4>().0.iter_mut().enumerate() {
            let (x, y) = (index % 258, index / 258);
            pixel.copy_from_slice(&[x as u8, y as u8, 0, 255]);
        }
        let icon = fitted_icon(&large, 258, 260);
        assert_eq!(pixel(&icon, 0, 0), [1, 2, 0, 255]);
        assert_eq!(pixel(&icon, 255, 255), [0, 1, 0, 255]);
        assert_eq!(icon_hash(&icon).len(), 64);
    }
}
