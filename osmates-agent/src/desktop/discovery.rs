use std::collections::BTreeMap;
use std::fs;
use std::io::Read;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
use std::time::Instant;

use super::{Screen, is_name};

pub(super) fn session_environment(
    root: &Path,
    screen: &Screen,
    uid: u32,
    deadline: Instant,
) -> Option<BTreeMap<String, String>> {
    if screen.session.is_empty() {
        return None;
    }
    let mut found = None;
    for entry in fs::read_dir(root).ok()?.flatten() {
        if Instant::now() >= deadline {
            break;
        }
        if !entry
            .file_name()
            .to_string_lossy()
            .bytes()
            .all(|c| c.is_ascii_digit())
        {
            continue;
        }
        let path = entry.path().join("environ");
        if !fs::metadata(&path).is_ok_and(|metadata| metadata.uid() == uid) {
            continue;
        }
        let Ok(file) = fs::File::open(path) else {
            continue;
        };
        let mut bytes = Vec::new();
        if file.take(1 << 20).read_to_end(&mut bytes).is_err() {
            continue;
        }
        let environment: BTreeMap<String, String> = bytes
            .split(|byte| *byte == 0)
            .filter_map(|entry| {
                let (name, value) = std::str::from_utf8(entry).ok()?.split_once('=')?;
                is_name(name).then(|| (name.to_string(), value.to_string()))
            })
            .collect();
        if environment.get("XDG_SESSION_ID") != Some(&screen.session) {
            continue;
        }
        // A client started by Hyprland inherits the socket variables added after compositor startup.
        if super::is_hyprland(screen, &environment) && super::require_wayland(&environment).is_ok()
        {
            return Some(environment);
        }
        if environment.contains_key("WAYLAND_DISPLAY") || environment.contains_key("DISPLAY") {
            found = Some(environment);
        }
    }
    found
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::desktop::{
        AtScreen, SessionType, at_screen_of, environment, is_hyprland, testing::Tools,
    };
    use std::time::Duration;

    #[test]
    fn direct_hyprland_uses_a_client_environment_from_the_active_session() {
        let tools = Tools::new(SessionType::Wayland);
        let properties = format!(
            "Id=7\nName={}\nType=wayland\nClass=user\nState=active\nRemote=no\n",
            tools.account.name
        );
        let AtScreen::User(screen) = at_screen_of(&properties) else {
            panic!("no user")
        };
        for (pid, session, signature) in [("11", "other", "wrong"), ("12", "7", "direct-instance")]
        {
            fs::create_dir(tools.root.join(pid)).unwrap();
            fs::write(tools.root.join(pid).join("environ"), format!("XDG_SESSION_ID={session}\0WAYLAND_DISPLAY=wayland-9\0XDG_RUNTIME_DIR=/run/session-runtime\0HYPRLAND_INSTANCE_SIGNATURE={signature}\0")).unwrap();
        }
        let env = session_environment(
            &tools.root,
            &screen,
            tools.account.uid,
            Instant::now() + Duration::from_secs(1),
        )
        .unwrap();
        assert!(is_hyprland(&screen, &env));
        assert_eq!(env["HYPRLAND_INSTANCE_SIGNATURE"], "direct-instance");
        assert_eq!(env["WAYLAND_DISPLAY"], "wayland-9");
        assert_eq!(env["XDG_RUNTIME_DIR"], "/run/session-runtime");
        assert!(
            session_environment(
                &tools.root,
                &screen,
                tools.account.uid.wrapping_add(1),
                Instant::now() + Duration::from_secs(1)
            )
            .is_none()
        );
    }

    #[test]
    fn uwsm_exports_the_hyprland_environment_to_the_user_manager() {
        let tools = Tools::new(SessionType::Wayland);
        let manager = r#"{"type":"as","data":["XDG_CURRENT_DESKTOP=Hyprland","WAYLAND_DISPLAY=wayland-3","XDG_RUNTIME_DIR=/run/uwsm-user","HYPRLAND_INSTANCE_SIGNATURE=uwsm-instance"]}"#;
        let env = environment(
            &tools.screen,
            &tools.account,
            Some(manager),
            &|_| true,
            &BTreeMap::new(),
        );
        assert!(is_hyprland(&tools.screen, &env));
        assert_eq!(env["WAYLAND_DISPLAY"], "wayland-3");
        assert_eq!(env["XDG_RUNTIME_DIR"], "/run/uwsm-user");
        assert_eq!(env["HYPRLAND_INSTANCE_SIGNATURE"], "uwsm-instance");
        let missing = environment(
            &tools.screen,
            &tools.account,
            None,
            &|_| true,
            &BTreeMap::new(),
        );
        assert!(!is_hyprland(&tools.screen, &missing));
        assert!(super::super::require_wayland(&missing).is_err());
    }
}
