use std::collections::BTreeMap;
use std::fs;
use std::io::Write;
use std::path::PathBuf;
use std::process::{Command, Stdio};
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

    // Written by a child of its own: while this process held a script open for writing, a child another test forked
    // meanwhile held it too, and running the script failed with ETXTBSY until that child exec'd.
    pub fn executable(&self, name: &str, body: &str) {
        let mut writer = Command::new("/bin/sh")
            .args(["-c", "/bin/cat > \"$1\" && /bin/chmod 755 \"$1\"", "sh"])
            .arg(self.root.join(name))
            .stdin(Stdio::piped())
            .spawn()
            .unwrap();
        let mut input = writer.stdin.take().unwrap();
        input
            .write_all(format!("#!/bin/sh\n{body}\n").as_bytes())
            .unwrap();
        drop(input);
        assert!(writer.wait().unwrap().success());
    }
}

impl Drop for Tools {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.root);
    }
}
