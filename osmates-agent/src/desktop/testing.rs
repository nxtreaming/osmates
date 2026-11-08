use std::collections::BTreeMap;
use std::fs;
use std::os::unix::fs::PermissionsExt;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};

use super::{Screen, SessionType};
use crate::users::Account;

pub(crate) struct Tools {
    pub root: PathBuf,
    pub account: Account,
    pub environment: BTreeMap<String, String>,
    pub screen: Screen,
}

impl Tools {
    pub fn new(session_type: SessionType) -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let root = std::env::temp_dir().join(format!(
            "osmates-tools-{}-{}",
            std::process::id(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        fs::create_dir(&root).unwrap();
        let account = Account::current().unwrap();
        let environment = BTreeMap::from([
            ("PATH".into(), root.to_string_lossy().into_owned()),
            ("FIXTURE".into(), root.to_string_lossy().into_owned()),
            ("USER".into(), account.name.clone()),
            ("DISPLAY".into(), ":77".into()),
            ("WAYLAND_DISPLAY".into(), "wayland-7".into()),
            (
                "XDG_RUNTIME_DIR".into(),
                root.to_string_lossy().into_owned(),
            ),
            ("HYPRLAND_INSTANCE_SIGNATURE".into(), "test-instance".into()),
        ]);
        let screen = Screen {
            user: account.name.clone(),
            session_type,
            display: Some(":77".into()),
            session: "7".into(),
            locked: false,
        };
        Self {
            root,
            account,
            environment,
            screen,
        }
    }

    pub fn executable(&self, name: &str, body: &str) {
        let path = self.root.join(name);
        fs::write(&path, format!("#!/bin/sh\n{body}\n")).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
    }
}

impl Drop for Tools {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}
