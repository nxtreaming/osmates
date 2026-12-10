mod accessibility;
mod app_windows;
mod apps;
#[cfg(any(windows, target_os = "macos", test))]
mod archive;
mod bitlocker;
#[cfg(unix)]
mod capture;
#[cfg(target_os = "macos")]
mod cf;
mod clipboard;
mod clock;
#[cfg(any(target_os = "linux", all(test, unix)))]
mod desktop;
mod device;
mod disks;
mod display;
#[cfg(target_os = "linux")]
mod dns;
mod dragdrop;
mod files;
mod grow;
mod helper;
mod host;
mod identity;
mod info;
#[cfg(target_os = "linux")]
mod input;
#[cfg(any(windows, test))]
mod install;
mod keyboard;
#[cfg(target_os = "macos")]
mod library;
#[cfg(unix)]
mod local_folder;
mod locale;
mod logon;
mod network;
#[cfg(target_os = "macos")]
mod objc;
mod power;
#[cfg(windows)]
mod privilege;
mod process;
mod rosetta;
#[cfg(windows)]
mod serial;
mod server;
#[cfg(windows)]
mod service;
mod session;
#[cfg(target_os = "macos")]
mod setup;
mod share;
mod stream;
mod trust;
mod tunnel;
mod update;
mod usb;
#[cfg(unix)]
mod users;
#[cfg(unix)]
mod vsock;
mod workspace;

use std::process::ExitCode;

use osmates_agent::{gitignore, protocol};

// Without an argument it serves on vsock; `workspace changes <root>` lists a workspace's changes for the host
// (ADR-0082), and `host` asks OSMates for the machine's snapshots, reverts and restarts (ADR-0131). In Linux, `rosetta`
// registers Rosetta once for the boot unit (ADR-0134), and the agent runs `session x11|wayland` as the user at the
// screen to read the accessibility tree over AT-SPI (ADR-0146), `session capture <interval>` to send the X server's
// screen to a view, and `session display ...` to read and arrange the desktop's displays (ADR-0226); `capture console
// <interval>` sends the text console's on standard input and output, as the root
// agent does inline for the host (ADR-0174). In macOS, `setup` serves the host once on port 1024 as the
// account while a new machine is created (ADR-0080), the LaunchAgent runs `session` in each user's session for the
// accessibility tree, the clipboard and a view's capture (ADR-0174), and that helper runs `session trusted` to learn
// whether a new process of its code is trusted (ADR-0081), and `session locale [--set]` to read and set the account's
// languages, region and keyboard in a new process (ADR-0125); the host runs `archive` on the desktop for the
// clipboard's files (ADR-0045).
#[cfg(unix)]
fn main() -> ExitCode {
    #[cfg(feature = "build-variant")]
    std::hint::black_box(&protocol::BUILD_VARIANT);
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    match mode(&arguments) {
        Some(Mode::Serve) => serve(),
        #[cfg(target_os = "linux")]
        Some(Mode::Rosetta) => rosetta::run(),
        #[cfg(target_os = "linux")]
        Some(Mode::Session { wayland }) => ExitCode::from(helper::linux::serve_session(wayland)),
        #[cfg(target_os = "linux")]
        Some(Mode::Capture(interval)) => ExitCode::from(capture::x11::serve_session(interval)),
        #[cfg(target_os = "linux")]
        Some(Mode::Screencast(interval)) => {
            ExitCode::from(capture::screencast::serve_session(interval))
        }
        #[cfg(target_os = "linux")]
        Some(Mode::Display(rest)) => ExitCode::from(display::session::serve(rest)),
        #[cfg(target_os = "linux")]
        Some(Mode::Console(interval)) => {
            ExitCode::from(capture::console::serve_standard_input(interval))
        }
        #[cfg(target_os = "macos")]
        Some(Mode::SetUp) => setup::run(),
        #[cfg(target_os = "macos")]
        Some(Mode::Session) => ExitCode::from(helper::serve_session()),
        #[cfg(target_os = "macos")]
        Some(Mode::Trusted) => ExitCode::from(helper::report_trust()),
        Some(Mode::Host(rest)) => host::command::run(rest),
        #[cfg(target_os = "macos")]
        Some(Mode::Locale { set }) => ExitCode::from(helper::report_locale(set)),
        #[cfg(target_os = "macos")]
        Some(Mode::Archive(rest)) => match archive::run(rest) {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                eprintln!("{error}");
                ExitCode::FAILURE
            }
        },
        Some(Mode::Workspace(rest)) => match workspace::run(rest) {
            Ok(()) => ExitCode::SUCCESS,
            Err(error) => {
                eprintln!("{error}");
                ExitCode::FAILURE
            }
        },
        None => {
            eprintln!("usage: {USAGE}");
            ExitCode::from(64)
        }
    }
}

#[cfg(unix)]
#[derive(Debug, PartialEq)]
enum Mode<'a> {
    Serve,
    #[cfg(target_os = "linux")]
    Rosetta,
    #[cfg(target_os = "linux")]
    Session {
        wayland: bool,
    },
    #[cfg(target_os = "linux")]
    Capture(&'a str),
    #[cfg(target_os = "linux")]
    Screencast(&'a str),
    #[cfg(target_os = "linux")]
    Display(&'a [&'a str]),
    #[cfg(target_os = "linux")]
    Console(&'a str),
    #[cfg(target_os = "macos")]
    SetUp,
    #[cfg(target_os = "macos")]
    Session,
    #[cfg(target_os = "macos")]
    Trusted,
    Host(&'a [&'a str]),
    #[cfg(target_os = "macos")]
    Locale {
        set: bool,
    },
    #[cfg(target_os = "macos")]
    Archive(&'a [&'a str]),
    Workspace(&'a [&'a str]),
}

#[cfg(unix)]
fn mode<'a>(arguments: &'a [&'a str]) -> Option<Mode<'a>> {
    match arguments {
        [] => Some(Mode::Serve),
        #[cfg(target_os = "linux")]
        ["rosetta"] => Some(Mode::Rosetta),
        #[cfg(target_os = "linux")]
        ["session", "x11"] => Some(Mode::Session { wayland: false }),
        #[cfg(target_os = "linux")]
        ["session", "wayland"] => Some(Mode::Session { wayland: true }),
        #[cfg(target_os = "linux")]
        ["session", "capture", interval] => Some(Mode::Capture(interval)),
        #[cfg(target_os = "linux")]
        ["session", "screencast", interval] => Some(Mode::Screencast(interval)),
        #[cfg(target_os = "linux")]
        ["session", "display", rest @ ..] => Some(Mode::Display(rest)),
        #[cfg(target_os = "linux")]
        ["capture", "console", interval] => Some(Mode::Console(interval)),
        #[cfg(target_os = "macos")]
        ["setup"] => Some(Mode::SetUp),
        #[cfg(target_os = "macos")]
        ["session"] => Some(Mode::Session),
        #[cfg(target_os = "macos")]
        ["session", "trusted"] => Some(Mode::Trusted),
        ["host", rest @ ..] => Some(Mode::Host(rest)),
        #[cfg(target_os = "macos")]
        ["session", "locale"] => Some(Mode::Locale { set: false }),
        #[cfg(target_os = "macos")]
        ["session", "locale", "--set"] => Some(Mode::Locale { set: true }),
        #[cfg(target_os = "macos")]
        ["archive", rest @ ..] => Some(Mode::Archive(rest)),
        ["workspace", rest @ ..] => Some(Mode::Workspace(rest)),
        _ => None,
    }
}

#[cfg(target_os = "macos")]
const USAGE: &str = "osmates-agent [setup | session [trusted | locale [--set]] | archive ... | host <status | list | snapshot | revert | restart> | workspace changes <root>]";
#[cfg(all(unix, not(target_os = "macos")))]
const USAGE: &str = "osmates-agent [rosetta | session <x11 | wayland | capture <interval> | screencast <interval> | display ...> | capture console <interval> | host <status | list | snapshot | revert | restart> | workspace changes <root>]";

#[cfg(unix)]
fn serve() -> ExitCode {
    local_sockets();
    #[cfg(target_os = "linux")]
    dns::init();
    let updates = update::this_agent();
    let listener = match vsock::Listener::bind(protocol::PORT) {
        Ok(listener) => listener,
        Err(error) => {
            eprintln!("Cannot listen on vsock port {}: {error}", protocol::PORT);
            return ExitCode::FAILURE;
        }
    };
    let identity = updates.identity();
    eprintln!(
        "osmates-agent {} ({}) is listening on vsock port {}",
        identity.version,
        &identity.build[..8],
        protocol::PORT
    );
    loop {
        let connection = match listener.accept() {
            Ok(connection) => connection,
            Err(error) => {
                eprintln!("Cannot accept a connection: {error}");
                return ExitCode::FAILURE;
            }
        };
        let (writer, hang_up) = match (connection.try_clone(), vsock::hang_up(&connection)) {
            (Ok(writer), Ok(hang_up)) => (writer, hang_up),
            (Err(error), _) | (_, Err(error)) => {
                eprintln!("Cannot use a connection: {error}");
                continue;
            }
        };
        std::thread::spawn(move || {
            server::serve_vsock(updates, connection, writer, Box::new(hang_up))
        });
    }
}

// The macOS session helpers' socket (ADR-0081) and `osmates-agent host`'s (ADR-0131) share one folder, which this
// thread makes before either binds in it, then serves the host's callers.
#[cfg(unix)]
fn local_sockets() {
    let started = std::thread::Builder::new()
        .name("host requests".into())
        .spawn(|| {
            let folder = std::sync::Arc::new(host::listen_unix::folder());
            #[cfg(target_os = "macos")]
            helper::listen(std::sync::Arc::clone(&folder));
            host::listen_unix::listen(&folder);
        });
    if let Err(error) = started {
        eprintln!("Cannot start the host requests' thread: {error}");
    }
}

// `install` puts the agent in Program Files and starts it as a service, which runs it with `service`; `display`
// makes the virtio GPU's display the only one, at the scale `--scale` gives, 1 or 2; the service runs `session <pipe>`
// in the user's session for a desktop program and the display, `session <pipe> resident` for the clipboard and
// the accessibility tree, and `session <pipe> logon` as LocalSystem on the Winlogon desktop for what has the login
// screen's keyboard and for the display's mode while that desktop has the input (ADR-0145, ADR-0190); the host runs
// `archive` on the desktop for the clipboard's files and for a workspace's copy, and `workspace` for its changes;
// programs run `host` to ask OSMates for the machine's snapshots, reverts and restarts (ADR-0131). Without an argument
// it serves from the console.
#[cfg(windows)]
fn main() -> ExitCode {
    #[cfg(feature = "build-variant")]
    std::hint::black_box(&protocol::BUILD_VARIANT);
    let arguments: Vec<String> = std::env::args().skip(1).collect();
    let arguments: Vec<&str> = arguments.iter().map(String::as_str).collect();
    let outcome = match arguments.as_slice() {
        ["install"] => service::install(),
        ["display", rest @ ..] => match display_scale(rest) {
            Some(scale) => display::show_only_gpu(scale),
            None => {
                eprintln!("usage: osmates-agent display [--scale 1|2]");
                return ExitCode::from(64);
            }
        },
        ["archive", rest @ ..] => archive::run(rest),
        ["workspace", rest @ ..] => workspace::run(rest),
        ["host", rest @ ..] => return host::command::run(rest),
        ["service"] => service::dispatch(),
        ["session", pipe, mode @ ..] if matches!(mode, [] | ["resident"] | ["logon"]) => {
            let served = match mode {
                [] => helper::serve(pipe),
                ["resident"] => helper::serve_resident(pipe),
                _ => helper::serve_logon(pipe),
            };
            // The agent reads why the helper stopped from its exit code.
            match served {
                Ok(()) => return ExitCode::SUCCESS,
                Err(error) => std::process::exit(error.raw_os_error().unwrap_or(1)),
            }
        }
        [] => serial::run(update::this_agent()),
        _ => {
            eprintln!(
                "usage: osmates-agent [install | service | display [--scale 1|2] | session <pipe> [resident | logon] | archive ... | workspace changes <root> | host <status | list | snapshot | revert | restart>]"
            );
            return ExitCode::from(64);
        }
    };
    match outcome {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("{error}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(any(windows, test))]
fn display_scale(arguments: &[&str]) -> Option<u32> {
    match arguments {
        [] => Some(1),
        ["--scale", scale] => scale
            .parse()
            .ok()
            .filter(|scale| display::SCALES.contains(scale)),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(unix)]
    #[test]
    fn main_takes_setup_and_session_on_macos_only() {
        assert_eq!(mode(&[]), Some(Mode::Serve));
        #[cfg(target_os = "macos")]
        assert_eq!(mode(&["setup"]), Some(Mode::SetUp));
        #[cfg(target_os = "macos")]
        assert_eq!(mode(&["session"]), Some(Mode::Session));
        #[cfg(target_os = "macos")]
        assert_eq!(mode(&["session", "trusted"]), Some(Mode::Trusted));
        #[cfg(target_os = "macos")]
        assert_eq!(
            mode(&["session", "locale"]),
            Some(Mode::Locale { set: false })
        );
        #[cfg(target_os = "macos")]
        assert_eq!(
            mode(&["session", "locale", "--set"]),
            Some(Mode::Locale { set: true })
        );
        assert_eq!(mode(&["session", "locale", "--get"]), None);
        #[cfg(not(target_os = "macos"))]
        assert_eq!(mode(&["setup"]), None);
        #[cfg(not(target_os = "macos"))]
        assert_eq!(mode(&["session"]), None);
        #[cfg(not(target_os = "macos"))]
        assert_eq!(mode(&["session", "trusted"]), None);
        #[cfg(target_os = "linux")]
        assert_eq!(mode(&["rosetta"]), Some(Mode::Rosetta));
        #[cfg(not(target_os = "linux"))]
        assert_eq!(mode(&["rosetta"]), None);
        assert_eq!(mode(&["rosetta", "again"]), None);
        assert_eq!(mode(&["setup", "now"]), None);
        assert_eq!(mode(&["session", "now"]), None);
        assert_eq!(mode(&["install"]), None);
        assert_eq!(mode(&["serve"]), None);
    }

    #[cfg(unix)]
    #[test]
    fn main_takes_session_with_its_kind_on_linux() {
        #[cfg(target_os = "linux")]
        {
            assert_eq!(
                mode(&["session", "x11"]),
                Some(Mode::Session { wayland: false })
            );
            assert_eq!(
                mode(&["session", "wayland"]),
                Some(Mode::Session { wayland: true })
            );
        }
        #[cfg(not(target_os = "linux"))]
        {
            assert_eq!(mode(&["session", "x11"]), None);
            assert_eq!(mode(&["session", "wayland"]), None);
        }
        assert_eq!(mode(&["session", "mir"]), None);
        assert_eq!(mode(&["session", "x11", "now"]), None);
    }

    #[cfg(unix)]
    #[test]
    fn main_takes_the_captures_on_linux() {
        #[cfg(target_os = "linux")]
        {
            assert_eq!(
                mode(&["session", "capture", "33"]),
                Some(Mode::Capture("33"))
            );
            assert_eq!(
                mode(&["session", "screencast", "33"]),
                Some(Mode::Screencast("33"))
            );
            assert_eq!(
                mode(&["capture", "console", "33"]),
                Some(Mode::Console("33"))
            );
        }
        #[cfg(not(target_os = "linux"))]
        {
            assert_eq!(mode(&["session", "capture", "33"]), None);
            assert_eq!(mode(&["session", "screencast", "33"]), None);
            assert_eq!(mode(&["capture", "console", "33"]), None);
        }
        assert_eq!(mode(&["session", "capture"]), None);
        assert_eq!(mode(&["capture", "x11", "33"]), None);
    }

    #[cfg(unix)]
    #[test]
    fn main_takes_host_verbs() {
        assert_eq!(mode(&["host", "status"]), Some(Mode::Host(&["status"])));
        assert_eq!(
            mode(&["host", "snapshot", "--name", "t1", "--json"]),
            Some(Mode::Host(&["snapshot", "--name", "t1", "--json"]))
        );
        assert_eq!(mode(&["host"]), Some(Mode::Host(&[])));
    }

    #[test]
    fn display_takes_a_scale() {
        let arguments = |text: &'static str| text.split_whitespace().collect::<Vec<_>>();
        assert_eq!(display_scale(&arguments("")), Some(1));
        assert_eq!(display_scale(&arguments("--scale 2")), Some(2));
        assert_eq!(display_scale(&arguments("--scale 3")), None);
        assert_eq!(display_scale(&arguments("--size 2")), None);
    }
}
