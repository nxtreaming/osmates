// Where a Wayland desktop shows its windows, for the session helper (ADR-0146), each through the desktop's documented
// interface: Hyprland's IPC socket, a KWin script loaded through KWin's scripting D-Bus interface that reports back
// with callDBus, and the GNOME Shell extension OSMates' GNOME desktop installs. The tree's places.rs reads what they
// say.

use std::io::{Read as _, Write as _};
use std::os::unix::fs::OpenOptionsExt;
use std::os::unix::net::UnixStream;
use std::time::Duration;

use futures_lite::StreamExt;
use osmates_agent::display_wire;
use osmates_agent::tree::atspi::places::{self, Placed, Places};
use zbus::Connection;
use zbus::message::Type;

// Hyprland answers in milliseconds and holds every other client while a connection is open.
const SOCKET_WAIT: Duration = Duration::from_secs(2);
const BUS_WAIT: Duration = Duration::from_secs(2);
// More than any desktop's report of its windows.
const MOST_BYTES: u64 = 4 << 20;

const KWIN: &str = "org.kde.KWin";
const SCRIPTING_PATH: &str = "/Scripting";
const SCRIPTING: &str = "org.kde.kwin.Scripting";
const SCRIPT: &str = "org.kde.kwin.Script";
// The name, path and interface of the KWin script's report to the helper and of the GNOME Shell extension.
const PLACES: &str = "com.osmates.WindowPlaces";
const PLACES_PATH: &str = "/com/osmates/WindowPlaces";
const DBUS: &str = "org.freedesktop.DBus";
const DBUS_PATH: &str = "/org/freedesktop/DBus";

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Desktop {
    Hyprland,
    Plasma,
    Gnome,
    Other,
}

impl Desktop {
    // The session's desktop by the variables its compositor exports.
    pub fn of(wayland: bool) -> Desktop {
        let set = |name: &str| std::env::var(name).is_ok_and(|value| !value.is_empty());
        if !wayland {
            return Desktop::Other;
        }
        if set("HYPRLAND_INSTANCE_SIGNATURE") {
            return Desktop::Hyprland;
        }
        let current = std::env::var("XDG_CURRENT_DESKTOP")
            .unwrap_or_default()
            .to_ascii_uppercase();
        let names: Vec<&str> = current.split(':').collect();
        if names.contains(&"KDE") {
            Desktop::Plasma
        } else if names.contains(&"GNOME") {
            Desktop::Gnome
        } else {
            Desktop::Other
        }
    }
}

pub fn read(desktop: Desktop, session: &Connection) -> Result<Places, String> {
    match desktop {
        Desktop::Hyprland => hyprland(),
        Desktop::Plasma => {
            let (windows, read) = places::kwin(&async_io::block_on(kwin(session))?)?;
            Ok(Places::on(&read, &crate::display::ports(), windows))
        }
        Desktop::Gnome => {
            let (windows, state) = bounded(async {
                let windows = gnome_windows(session).await?;
                let state = crate::display::session::current_state(session).await?;
                Ok((windows, state))
            })?;
            let read = display_wire::gnome_read(&state);
            Ok(Places::on(
                &read,
                &crate::display::ports(),
                places::gnome(&windows)?,
            ))
        }
        Desktop::Other => Err("the desktop does not say where its windows are".to_string()),
    }
}

fn bounded<T>(future: impl Future<Output = Result<T, String>>) -> Result<T, String> {
    async_io::block_on(futures_lite::future::or(future, async {
        async_io::Timer::after(BUS_WAIT).await;
        Err("the desktop did not say where its windows are in 2 seconds".to_string())
    }))
}

// Hyprland's request socket: write the request, read the answer to its end, close.
fn hyprland_ask(socket: &str, request: &str) -> Result<String, String> {
    let failed = |error: std::io::Error| format!("Hyprland's socket: {error}");
    let mut stream = UnixStream::connect(socket).map_err(failed)?;
    stream.set_read_timeout(Some(SOCKET_WAIT)).map_err(failed)?;
    stream
        .set_write_timeout(Some(SOCKET_WAIT))
        .map_err(failed)?;
    stream.write_all(request.as_bytes()).map_err(failed)?;
    let mut answer = Vec::new();
    stream
        .take(MOST_BYTES)
        .read_to_end(&mut answer)
        .map_err(failed)?;
    String::from_utf8(answer).map_err(|_| "Hyprland's answer was not UTF-8".to_string())
}

fn hyprland() -> Result<Places, String> {
    let runtime =
        std::env::var("XDG_RUNTIME_DIR").map_err(|_| "the session has no XDG_RUNTIME_DIR")?;
    let signature = std::env::var("HYPRLAND_INSTANCE_SIGNATURE")
        .ok()
        .filter(|signature| !signature.is_empty() && !signature.contains('/') && signature != "..")
        .ok_or("the session has no Hyprland instance")?;
    let socket = format!("{runtime}/hypr/{signature}/.socket.sock");
    let clients = hyprland_ask(&socket, "j/clients")?;
    let monitors = hyprland_ask(&socket, "j/monitors")?;
    let windows: Vec<Placed> = places::hyprland(&clients, &monitors)?;
    let read = display_wire::hyprland(&monitors)?;
    Ok(Places::on(&read, &crate::display::ports(), windows))
}

// KWin's scripting API (develop.kde.org/docs/plasma/kwin/api): each window's client and buffer geometry, whether it
// shows on the current virtual desktop and activity, and each output, handed back to this helper with callDBus. A
// title leaves out what KWin adds to it, as a window's shortcut, where captionNormal names it (Plasma 6.2 on).
const KWIN_SCRIPT: &str = r#"const desktop = workspace.currentDesktop.id;
const activity = workspace.currentActivity;
const area = (rect) => [rect.x, rect.y, rect.width, rect.height];
callDBus(SERVICE, "/com/osmates/WindowPlaces", "com.osmates.WindowPlaces", "Report", JSON.stringify({
    windows: workspace.windowList().map((window) => ({
        pid: window.pid,
        title: window.captionNormal ?? window.caption,
        frame: area(window.clientGeometry),
        surface: area(window.bufferGeometry),
        shown: !window.minimized
            && (window.onAllDesktops || window.desktops.some((each) => each.id === desktop))
            && (activity === "" || window.activities.length === 0 || window.activities.includes(activity)),
    })),
    outputs: workspace.screens.map((output) => ({
        name: output.name,
        frame: area(output.geometry),
        scale: output.devicePixelRatio,
    })),
}));
"#;

fn nonce() -> u64 {
    use std::hash::{BuildHasher, Hasher, RandomState};
    RandomState::new().build_hasher().finish()
}

async fn owner(session: &Connection, name: &str) -> Result<String, String> {
    session
        .call_method(Some(DBUS), DBUS_PATH, Some(DBUS), "GetNameOwner", &(name,))
        .await
        .map_err(|error| format!("{name} is not on the session bus: {error}"))?
        .body()
        .deserialize::<String>()
        .map_err(|error| error.to_string())
}

// The script runs once, from a file only this user reads, and is unloaded after; only KWin's own call is answered.
async fn kwin(session: &Connection) -> Result<String, String> {
    let me = session
        .unique_name()
        .ok_or("the session bus gave no name")?
        .to_string();
    let kwin = owner(session, KWIN).await?;
    let runtime =
        std::env::var("XDG_RUNTIME_DIR").map_err(|_| "the session has no XDG_RUNTIME_DIR")?;
    let plugin = format!("osmates-window-places-{:016x}", nonce());
    let file = format!("{runtime}/{plugin}.js");
    let service = serde_json::to_string(&me).map_err(|error| error.to_string())?;
    std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&file)
        .and_then(|mut opened| {
            opened.write_all(KWIN_SCRIPT.replacen("SERVICE", &service, 1).as_bytes())
        })
        .map_err(|error| format!("cannot write KWin's script: {error}"))?;
    let mut stream = zbus::MessageStream::from(session);
    let report = async {
        let id: i32 = session
            .call_method(
                Some(KWIN),
                SCRIPTING_PATH,
                Some(SCRIPTING),
                "loadScript",
                &(file.as_str(), plugin.as_str()),
            )
            .await
            .map_err(|error| format!("KWin did not load the script: {error}"))?
            .body()
            .deserialize()
            .map_err(|error| error.to_string())?;
        if id < 0 {
            return Err("KWin did not load the script".to_string());
        }
        session
            .call_method(
                Some(KWIN),
                format!("/Scripting/Script{id}").as_str(),
                Some(SCRIPT),
                "run",
                &(),
            )
            .await
            .map_err(|error| format!("KWin did not run the script: {error}"))?;
        // KWin sends the script's call before its answer to run, so the stream holds it by now.
        while let Some(message) = stream.next().await {
            let message = message.map_err(|error| error.to_string())?;
            let header = message.header();
            if header.message_type() == Type::MethodCall
                && header
                    .path()
                    .is_some_and(|path| path.as_str() == PLACES_PATH)
                && header
                    .interface()
                    .is_some_and(|name| name.as_str() == PLACES)
                && header
                    .member()
                    .is_some_and(|name| name.as_str() == "Report")
                && header
                    .sender()
                    .is_some_and(|sender| sender.as_str() == kwin)
            {
                let text: String = message
                    .body()
                    .deserialize()
                    .map_err(|error| error.to_string())?;
                let _ = session.reply(&header, &()).await;
                return Ok(text);
            }
        }
        Err("the session bus closed".to_string())
    };
    let outcome = futures_lite::future::or(report, async {
        async_io::Timer::after(BUS_WAIT).await;
        Err("KWin's script did not report in 2 seconds".to_string())
    })
    .await;
    let unload = async {
        let _ = session
            .call_method(
                Some(KWIN),
                SCRIPTING_PATH,
                Some(SCRIPTING),
                "unloadScript",
                &(plugin.as_str(),),
            )
            .await;
    };
    futures_lite::future::or(unload, async {
        async_io::Timer::after(BUS_WAIT).await;
    })
    .await;
    let _ = std::fs::remove_file(&file);
    outcome
}

// The extension of OSMates' GNOME desktop; a GNOME machine without it answers ServiceUnknown.
async fn gnome_windows(session: &Connection) -> Result<String, String> {
    session
        .call_method(Some(PLACES), PLACES_PATH, Some(PLACES), "Windows", &())
        .await
        .map_err(|error| format!("the GNOME Shell extension did not answer: {error}"))?
        .body()
        .deserialize::<String>()
        .map_err(|error| error.to_string())
}
