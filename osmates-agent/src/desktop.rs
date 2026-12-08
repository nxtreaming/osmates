// The desktop of the user at a Linux guest's screen (ADR-0041, ADR-0136): logind names seat0's active session, its
// user, type and X11 display, and the user's systemd manager holds the variables the desktop imported at its start,
// which D-Bus gives as JSON. The agent is a static build, so it runs loginctl and busctl rather than linking them, as
// the session's user for busctl, each within a deadline. Accessibility reads use the same session (ADR-0146).

use std::collections::BTreeMap;
#[cfg(target_os = "linux")]
use std::path::Path;
#[cfg(target_os = "linux")]
use std::process::{Command, Stdio};
#[cfg(target_os = "linux")]
use std::time::{Duration, Instant};

use serde::Deserialize;

use crate::protocol::RpcError;
use crate::users::Account;

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum SessionType {
    X11,
    Wayland,
}

// A local graphical session of a user, active on seat0.
#[derive(Debug, Clone, PartialEq)]
pub struct Screen {
    pub user: String,
    pub session_type: SessionType,
    // logind's Display, an X11 session's, such as ":0".
    pub display: Option<String>,
    // logind's Id, which the accessibility helper is started for (ADR-0146).
    pub session: String,
    pub locked: bool,
}

#[derive(Debug, Clone, PartialEq)]
pub enum AtScreen {
    User(Screen),
    // A display manager's greeter, as LightDM's after a Log Out.
    Greeter,
    // No session, or one that is not a local user's graphical session.
    Nobody,
}

pub const LOGIN_SCREEN: &str =
    "the login screen shows; a Linux desktop signs in by itself at its next start";

// A greeter at seat0, which the host tells from nobody yet before the autologin by `loginScreen` (ADR-0146).
pub fn login_screen() -> RpcError {
    RpcError {
        code: RpcError::NOT_SIGNED_IN,
        message: LOGIN_SCREEN.to_string(),
        data: Some(serde_json::json!({ "loginScreen": true })),
    }
}

// `loginctl show-session` with Id, Name, Class, Type, State, Remote, Display and LockedHint.
pub fn at_screen_of(properties: &str) -> AtScreen {
    let property = |name: &str| {
        properties
            .lines()
            .find_map(|line| line.strip_prefix(name)?.strip_prefix('='))
    };
    let session_type = match property("Type") {
        Some("x11") => SessionType::X11,
        Some("wayland") => SessionType::Wayland,
        _ => return AtScreen::Nobody,
    };
    let local = property("Remote") != Some("yes");
    let active = property("State") == Some("active");
    match property("Class") {
        Some("greeter") if local && active => AtScreen::Greeter,
        Some("user") if local && active => match property("Name") {
            Some(user) if !user.is_empty() => AtScreen::User(Screen {
                user: user.to_string(),
                session_type,
                display: property("Display")
                    .filter(|display| !display.is_empty())
                    .map(str::to_string),
                session: property("Id").unwrap_or_default().to_string(),
                locked: property("LockedHint") == Some("yes"),
            }),
            _ => AtScreen::Nobody,
        },
        _ => AtScreen::Nobody,
    }
}

// The screen's user, as the account `expected` names when it names one: nobody or another user is -32008.
pub fn expect<'a>(at_screen: &'a AtScreen, expected: Option<&str>) -> Result<&'a Screen, RpcError> {
    match at_screen {
        AtScreen::User(screen) => match expected {
            Some(name) if name != screen.user => Err(RpcError::not_signed_in(Some(&screen.user))),
            _ => Ok(screen),
        },
        AtScreen::Greeter => Err(login_screen()),
        AtScreen::Nobody => Err(RpcError::not_signed_in(None)),
    }
}

// The session's environment, each later part over the earlier: the account's, the user's systemd manager's, the
// session's display where the manager has none, then the request's.
pub fn environment(
    screen: &Screen,
    account: &Account,
    manager: Option<&str>,
    exists: &dyn Fn(&str) -> bool,
    request: &BTreeMap<String, String>,
) -> BTreeMap<String, String> {
    let runtime = runtime_directory(account);
    let mut environment = crate::process::unix::account_environment(account);
    if screen.session_type == SessionType::X11 {
        environment.insert("XDG_RUNTIME_DIR".to_string(), runtime.clone());
    }
    let bus = format!("{runtime}/bus");
    if exists(&bus) {
        environment.insert(
            "DBUS_SESSION_BUS_ADDRESS".to_string(),
            format!("unix:path={bus}"),
        );
    }
    environment.extend(manager.map(manager_environment).unwrap_or_default());
    match screen.session_type {
        SessionType::X11 => {
            if let Some(display) = &screen.display {
                environment
                    .entry("DISPLAY".to_string())
                    .or_insert_with(|| display.clone());
            }
            let authority = format!("{}/.Xauthority", account.home);
            if !environment.contains_key("XAUTHORITY") && exists(&authority) {
                environment.insert("XAUTHORITY".to_string(), authority);
            }
        }
        SessionType::Wayland => {}
    }
    environment.extend(request.clone());
    environment
}

pub fn runtime_directory(account: &Account) -> String {
    format!("/run/user/{}", account.uid)
}

#[derive(Deserialize)]
struct Property {
    #[serde(rename = "type")]
    kind: String,
    data: Vec<String>,
}

// busctl's JSON of the manager's Environment, an array of NAME=value strings; an entry without `=` or with a name the
// shell would not take is left out.
pub fn manager_environment(json: &str) -> BTreeMap<String, String> {
    let Ok(property) = serde_json::from_str::<Property>(json) else {
        return BTreeMap::new();
    };
    if property.kind != "as" {
        return BTreeMap::new();
    }
    property
        .data
        .iter()
        .filter_map(|entry| {
            let (name, value) = entry.split_once('=')?;
            is_name(name).then(|| (name.to_string(), value.to_string()))
        })
        .collect()
}

// WAYLAND_SOCKET is a descriptor of that process alone, which libwayland and Qt would take over WAYLAND_DISPLAY.
pub fn process_environment(bytes: &[u8]) -> BTreeMap<String, String> {
    bytes
        .split(|byte| *byte == 0)
        .filter_map(|entry| {
            let (name, value) = std::str::from_utf8(entry).ok()?.split_once('=')?;
            (is_name(name) && name != "WAYLAND_SOCKET")
                .then(|| (name.to_string(), value.to_string()))
        })
        .collect()
}

fn is_name(name: &str) -> bool {
    let mut characters = name.chars();
    characters
        .next()
        .is_some_and(|first| first == '_' || first.is_ascii_alphabetic())
        && characters.all(|character| character == '_' || character.is_ascii_alphanumeric())
}

#[cfg(target_os = "linux")]
pub use platform::{
    account_and_environment, display_manager_enabled, run_as, run_within, screen, session,
};

#[cfg(target_os = "linux")]
pub mod command;
#[cfg(target_os = "linux")]
mod discovery;

#[cfg(target_os = "linux")]
pub fn is_hyprland(screen: &Screen, environment: &BTreeMap<String, String>) -> bool {
    screen.session_type == SessionType::Wayland
        && environment
            .get("HYPRLAND_INSTANCE_SIGNATURE")
            .is_some_and(|value| !value.is_empty())
}

#[cfg(any(target_os = "linux", all(test, unix)))]
pub fn require_wayland(environment: &BTreeMap<String, String>) -> Result<(), RpcError> {
    for name in ["WAYLAND_DISPLAY", "XDG_RUNTIME_DIR"] {
        if !environment.get(name).is_some_and(|value| !value.is_empty()) {
            return Err(RpcError::unavailable(format!(
                "the desktop session has no {name}"
            )));
        }
    }
    Ok(())
}

#[cfg(target_os = "linux")]
mod platform {
    use super::*;
    use crate::process::deadline::{Kill, read_at_most, wait_until};

    // Read as the user, within its share of the deadline.
    const MANAGER_WAIT: Duration = Duration::from_secs(2);
    const PROGRAM_WAIT: Duration = Duration::from_secs(5);
    // What a helper's answer may hold.
    const MAXIMUM_OUTPUT: u64 = 1 << 20;

    // A system without logind cannot say who is at the screen.
    pub fn screen(deadline: Instant) -> Result<AtScreen, RpcError> {
        let Some(session) = crate::session::loginctl(
            &["show-seat", "seat0", "-p", "ActiveSession", "--value"],
            deadline,
        ) else {
            return if command_exists("loginctl") {
                Ok(AtScreen::Nobody)
            } else {
                Err(RpcError::unavailable(
                    "the agent finds the desktop with systemd-logind or elogind",
                ))
            };
        };
        if session.is_empty() {
            return Ok(AtScreen::Nobody);
        }
        let properties = crate::session::loginctl(
            &[
                "show-session",
                &session,
                "-p",
                "Id",
                "-p",
                "Name",
                "-p",
                "Class",
                "-p",
                "Type",
                "-p",
                "State",
                "-p",
                "Remote",
                "-p",
                "Display",
                "-p",
                "LockedHint",
            ],
            deadline,
        )
        .unwrap_or_default();
        Ok(at_screen_of(&properties))
    }

    fn command_exists(program: &str) -> bool {
        crate::process::unix::DEFAULT_PATH
            .split(':')
            .any(|folder| Path::new(folder).join(program).is_file())
    }

    // The name is an alias of the display manager's own unit, for which is-enabled prints `alias` and exits 0.
    pub fn display_manager_enabled(deadline: Instant) -> bool {
        run_within(
            &[
                "systemctl",
                "is-enabled",
                "--quiet",
                "display-manager.service",
            ],
            deadline,
        )
        .is_ok()
    }

    pub fn account_and_environment(
        expected: Option<&str>,
        request: &BTreeMap<String, String>,
    ) -> Result<(Account, BTreeMap<String, String>), RpcError> {
        let deadline = Instant::now() + PROGRAM_WAIT;
        let at_screen = screen(deadline)?;
        let screen = expect(&at_screen, expected)?;
        session(screen, request, deadline)
    }

    // The screen's account and its session's environment; a manager that does not answer by `deadline`, or within its
    // own wait, leaves its variables out.
    pub fn session(
        screen: &Screen,
        request: &BTreeMap<String, String>,
        deadline: Instant,
    ) -> Result<(Account, BTreeMap<String, String>), RpcError> {
        let account = Account::named(&screen.user)
            .map_err(|error| RpcError::system("cannot read the account database", &error))?
            .ok_or_else(|| {
                RpcError::failed(format!(
                    "the account \"{}\" at the screen has no entry",
                    screen.user
                ))
            })?;
        let process = if screen.session_type == SessionType::Wayland {
            discovery::session_environment(Path::new("/proc"), screen, account.uid, deadline)
        } else {
            None
        };
        let exists = |path: &str| Path::new(path).exists();
        let mut base = environment(screen, &account, None, &exists, &BTreeMap::new());
        // The standard runtime path locates the manager, never the Wayland socket.
        base.insert("XDG_RUNTIME_DIR".into(), runtime_directory(&account));
        let manager = if process.as_ref().is_some_and(|environment| {
            is_hyprland(screen, environment) && require_wayland(environment).is_ok()
        }) {
            None
        } else {
            run_as(
                &account,
                &base,
                &[
                    "busctl",
                    "--user",
                    "--json=short",
                    "get-property",
                    "org.freedesktop.systemd1",
                    "/org/freedesktop/systemd1",
                    "org.freedesktop.systemd1.Manager",
                    "Environment",
                ],
                (Instant::now() + MANAGER_WAIT).min(deadline),
            )
            .ok()
        };
        let mut environment = environment(
            screen,
            &account,
            manager.as_deref(),
            &exists,
            &BTreeMap::new(),
        );
        if let Some(process) = process {
            environment.extend(process);
        }
        environment.extend(request.clone());
        Ok((account, environment))
    }

    // Runs a helper as the agent and kills it once `deadline` passes: what it wrote on standard output when it exits
    // with 0.
    pub fn run_within(argv: &[&str], deadline: Instant) -> Result<String, RpcError> {
        let mut command = Command::new(argv[0]);
        command.args(&argv[1..]);
        finish(command, argv[0], deadline)
    }

    // The same as `account`, in its home, with exactly `environment`.
    pub fn run_as(
        account: &Account,
        environment: &BTreeMap<String, String>,
        argv: &[&str],
        deadline: Instant,
    ) -> Result<String, RpcError> {
        super::command::text(account, environment, argv, deadline)
    }

    fn finish(mut command: Command, program: &str, deadline: Instant) -> Result<String, RpcError> {
        command
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let mut child = command
            .spawn()
            .map_err(|error| RpcError::system(&format!("cannot run {program}"), &error))?;
        let stdout = child.stdout.take().expect("stdout is piped");
        let reader = read_at_most(stdout, MAXIMUM_OUTPUT);
        let status = match wait_until(&mut child, deadline, Duration::from_millis(10), Kill::Child)
        {
            Ok(Some(status)) => status,
            Ok(None) => {
                return Err(RpcError::failed(format!(
                    "{program} did not answer in time"
                )));
            }
            Err(error) => {
                return Err(RpcError::system(
                    &format!("cannot wait for {program}"),
                    &error,
                ));
            }
        };
        let output = reader.join().unwrap_or_default();
        if !status.success() {
            return Err(RpcError::failed(format!("{program} failed: {status}")));
        }
        Ok(String::from_utf8_lossy(&output).into_owned())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn account() -> Account {
        Account {
            name: "me".into(),
            uid: 501,
            gid: 1000,
            home: "/home/me".into(),
            shell: "/bin/bash".into(),
        }
    }

    fn x11() -> Screen {
        Screen {
            user: "me".into(),
            session_type: SessionType::X11,
            display: Some(":0".into()),
            session: "2".into(),
            locked: false,
        }
    }

    const XFCE: &str =
        "Id=2\nName=me\nClass=user\nType=x11\nState=active\nRemote=no\nDisplay=:0\nLockedHint=no\n";

    #[test]
    fn parses_a_session() {
        assert_eq!(at_screen_of(XFCE), AtScreen::User(x11()));
        let wayland = XFCE
            .replace("Type=x11", "Type=wayland")
            .replace("Display=:0", "Display=");
        assert_eq!(
            at_screen_of(&wayland),
            AtScreen::User(Screen {
                user: "me".into(),
                session_type: SessionType::Wayland,
                display: None,
                session: "2".into(),
                locked: false,
            })
        );
        let locked = XFCE.replace("LockedHint=no", "LockedHint=yes");
        assert_eq!(
            at_screen_of(&locked),
            AtScreen::User(Screen {
                locked: true,
                ..x11()
            })
        );
    }

    #[test]
    fn only_an_active_local_user_session_is_at_the_screen() {
        let greeter =
            "Name=lightdm\nClass=greeter\nType=x11\nState=active\nRemote=no\nDisplay=:0\n";
        assert_eq!(at_screen_of(greeter), AtScreen::Greeter);
        for other in [
            XFCE.replace("Type=x11", "Type=tty"),
            XFCE.replace("Remote=no", "Remote=yes"),
            XFCE.replace("State=active", "State=closing"),
            XFCE.replace("Class=user", "Class=background"),
            XFCE.replace("Name=me", "Name="),
            String::new(),
        ] {
            assert_eq!(at_screen_of(&other), AtScreen::Nobody, "{other}");
        }
    }

    #[test]
    fn another_user_is_32008_with_the_user() {
        let at_screen = AtScreen::User(x11());
        assert_eq!(expect(&at_screen, Some("me")).unwrap(), &x11());
        assert_eq!(expect(&at_screen, None).unwrap(), &x11());
        let error = expect(&at_screen, Some("root")).unwrap_err();
        assert_eq!(error.code, RpcError::NOT_SIGNED_IN);
        assert_eq!(error.data.unwrap()["user"], "me");
        let nobody = expect(&AtScreen::Nobody, None).unwrap_err();
        assert_eq!((nobody.code, nobody.data), (RpcError::NOT_SIGNED_IN, None));
    }

    #[test]
    fn the_greeter_is_32008_with_the_login_screen_reason() {
        let error = expect(&AtScreen::Greeter, Some("me")).unwrap_err();
        assert_eq!(error.code, RpcError::NOT_SIGNED_IN);
        assert_eq!(error.message, LOGIN_SCREEN);
        assert_eq!(error.data, Some(serde_json::json!({ "loginScreen": true })));
    }

    #[test]
    fn merges_the_environment_in_order() {
        let manager = r#"{"type":"as","data":["PATH=/usr/bin","LANG=en_GB.UTF-8","DISPLAY=:1","XAUTHORITY=/tmp/x"]}"#;
        let request = BTreeMap::from([("LANG".to_string(), "fr_FR.UTF-8".to_string())]);
        let all = |_: &str| true;
        let environment = environment(&x11(), &account(), Some(manager), &all, &request);
        assert_eq!(environment["HOME"], "/home/me");
        assert_eq!(environment["SHELL"], "/bin/bash");
        assert_eq!(environment["XDG_RUNTIME_DIR"], "/run/user/501");
        assert_eq!(
            environment["DBUS_SESSION_BUS_ADDRESS"],
            "unix:path=/run/user/501/bus"
        );
        assert_eq!(
            environment["PATH"], "/usr/bin",
            "the manager's over the agent's"
        );
        assert_eq!(environment["DISPLAY"], ":1", "the manager's over logind's");
        assert_eq!(environment["XAUTHORITY"], "/tmp/x");
        assert_eq!(environment["LANG"], "fr_FR.UTF-8", "the request's last");

        let none = |_: &str| false;
        let bare = super::environment(&x11(), &account(), None, &none, &BTreeMap::new());
        assert_eq!(bare["PATH"], crate::process::unix::DEFAULT_PATH);
        assert_eq!(bare["LANG"], "C.UTF-8");
        assert!(!bare.contains_key("DBUS_SESSION_BUS_ADDRESS"));
    }

    // An AT-SPI client finds the accessibility bus over the session bus, and on X11 also on the root window.
    #[test]
    fn a_desktop_program_reaches_the_session_bus_on_either_session_type() {
        let files = |path: &str| path == "/run/user/501/bus" || path == "/home/me/.Xauthority";
        let bus = "unix:path=/run/user/501/bus";
        let on_x11 = environment(&x11(), &account(), None, &files, &BTreeMap::new());
        assert_eq!(on_x11["DBUS_SESSION_BUS_ADDRESS"], bus);
        assert_eq!(on_x11["XDG_RUNTIME_DIR"], "/run/user/501");
        assert_eq!(on_x11["DISPLAY"], ":0");
        assert_eq!(on_x11["XAUTHORITY"], "/home/me/.Xauthority");

        // Part of a Debian 13 Xfce session's user manager environment, as one was recorded.
        let xfce = r#"{"type":"as","data":["HOME=/home/me","LANG=C.UTF-8","XDG_RUNTIME_DIR=/run/user/501","QT_ACCESSIBILITY=1","DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/501/bus","DISPLAY=:0","XAUTHORITY=/home/me/.Xauthority","XDG_CURRENT_DESKTOP=XFCE","XDG_SESSION_TYPE=x11"]}"#;
        let managed = environment(&x11(), &account(), Some(xfce), &files, &BTreeMap::new());
        assert_eq!(managed["DBUS_SESSION_BUS_ADDRESS"], bus);
        assert_eq!(managed["DISPLAY"], ":0");
        assert_eq!(managed["XDG_SESSION_TYPE"], "x11");
        assert_eq!(managed["QT_ACCESSIBILITY"], "1");

        let wayland = Screen {
            session_type: SessionType::Wayland,
            display: None,
            ..x11()
        };
        let on_wayland = environment(&wayland, &account(), None, &files, &BTreeMap::new());
        assert_eq!(on_wayland["DBUS_SESSION_BUS_ADDRESS"], bus);
        let manager =
            r#"{"type":"as","data":["WAYLAND_DISPLAY=wayland-0","XDG_RUNTIME_DIR=/run/user/501"]}"#;
        let managed = environment(
            &wayland,
            &account(),
            Some(manager),
            &files,
            &BTreeMap::new(),
        );
        assert_eq!(managed["DBUS_SESSION_BUS_ADDRESS"], bus);
        assert_eq!(managed["WAYLAND_DISPLAY"], "wayland-0");
        assert_eq!(managed["XDG_RUNTIME_DIR"], "/run/user/501");
    }

    #[test]
    fn parses_the_managers_environment_json() {
        let json = r#"{"type":"as","data":["A=it's \"quoted\"","B=two words","C=$HOME","D=line\nbreak","E==x","no-equals","1X=bad","BAD-NAME=x","_OK=1"]}"#;
        let parsed = manager_environment(json);
        assert_eq!(parsed["A"], "it's \"quoted\"");
        assert_eq!(parsed["B"], "two words");
        assert_eq!(parsed["C"], "$HOME");
        assert_eq!(parsed["D"], "line\nbreak");
        assert_eq!(parsed["E"], "=x");
        assert_eq!(parsed["_OK"], "1");
        assert_eq!(parsed.len(), 6);
        assert!(manager_environment(r#"{"type":"s","data":"A=1"}"#).is_empty());
        assert!(manager_environment("not json").is_empty());
    }

    #[test]
    fn a_process_environment_leaves_out_its_own_wayland_socket() {
        let parsed = process_environment(
            b"XDG_SESSION_ID=1\0WAYLAND_DISPLAY=wayland-1\0WAYLAND_SOCKET=81\0DISPLAY=:0\0no-equals\0BAD-NAME=x\0",
        );
        assert_eq!(parsed["XDG_SESSION_ID"], "1");
        assert_eq!(parsed["WAYLAND_DISPLAY"], "wayland-1");
        assert_eq!(parsed["DISPLAY"], ":0");
        assert!(!parsed.contains_key("WAYLAND_SOCKET"));
        assert_eq!(parsed.len(), 3);
    }

    #[test]
    fn x11_fallbacks_only_for_x11() {
        let home_only =
            |path: &str| path == "/home/me/.Xauthority" || path == "/run/user/501/wayland-0";
        let on_x11 = environment(&x11(), &account(), None, &home_only, &BTreeMap::new());
        assert_eq!(on_x11["DISPLAY"], ":0");
        assert_eq!(on_x11["XAUTHORITY"], "/home/me/.Xauthority");
        assert!(!on_x11.contains_key("WAYLAND_DISPLAY"));
        let wayland = Screen {
            session_type: SessionType::Wayland,
            ..x11()
        };
        let on_wayland = environment(&wayland, &account(), None, &home_only, &BTreeMap::new());
        assert!(!on_wayland.contains_key("DISPLAY") && !on_wayland.contains_key("XAUTHORITY"));
    }

    #[test]
    fn wayland_variables_are_never_guessed() {
        let wayland = Screen {
            user: "me".into(),
            session_type: SessionType::Wayland,
            display: None,
            session: "2".into(),
            locked: false,
        };
        let socket = |path: &str| path == "/run/user/501/wayland-0";
        let with = environment(&wayland, &account(), None, &socket, &BTreeMap::new());
        assert!(!with.contains_key("WAYLAND_DISPLAY"));
        assert!(!with.contains_key("XDG_RUNTIME_DIR"));
        let without = environment(&wayland, &account(), None, &|_| false, &BTreeMap::new());
        assert!(!without.contains_key("WAYLAND_DISPLAY"));
        let manager = r#"{"type":"as","data":["WAYLAND_DISPLAY=wayland-1"]}"#;
        let kept = environment(
            &wayland,
            &account(),
            Some(manager),
            &socket,
            &BTreeMap::new(),
        );
        assert_eq!(kept["WAYLAND_DISPLAY"], "wayland-1");
    }
}

#[cfg(all(test, target_os = "linux"))]
pub(crate) mod testing;
