// The display where the user's helper is refused: the login screen, and a UAC prompt or the welcome screen on the
// Winlogon desktop. A LocalSystem helper on that desktop sets the mode while it has the input, and the user's helper
// still writes the user's scale; the lock screen and the user's desktop keep the user's helper (ADR-0044, ADR-0190).

use std::io;
use std::time::{Duration, Instant};

use osmates_agent::logon_wire::{self, Mode};

use super::{Params, Shown};
use crate::protocol::RpcError;

// What the console shows: a signed-in user's session, the login screen with nobody signed in, or neither, as while
// Windows starts or one user switches to another.
#[derive(Debug, Clone, Copy, PartialEq)]
pub enum AtConsole {
    User,
    LoginScreen,
    Nobody,
}

// The two helpers a change can take, which tests replace.
pub trait Desktops {
    // The user's helper on their desktop: the mode, then the scale.
    fn user(&mut self, params: Params) -> Result<Shown, RpcError>;
    // The LocalSystem helper on Winlogon: the mode alone.
    fn winlogon(&mut self, mode: Mode) -> Result<logon_wire::Shown, RpcError>;
}

const SECURE_DESKTOP: &str = "no user's desktop is on the screen: a secure desktop shows";
const NOT_THE_INPUT: &str = "the Winlogon desktop does not have the input";
const REFUSED: &str = "Windows refuses the mode on the Winlogon desktop";

// The user's helper's answer when Windows refuses it the mode because another desktop has the input.
pub fn secure_desktop() -> RpcError {
    RpcError::new(RpcError::NOT_SIGNED_IN, SECURE_DESKTOP)
}

fn is_secure_desktop(error: &RpcError) -> bool {
    error.code == RpcError::NOT_SIGNED_IN && error.message == SECURE_DESKTOP
}

// A Winlogon helper that is refused or fails leaves the change waiting for a desktop, as before there was one: a plain
// -32008 with its reason for the worker's log.
fn waits(error: RpcError) -> RpcError {
    let message = if error.code == RpcError::NOT_SIGNED_IN {
        error.message
    } else {
        format!("the Winlogon desktop's helper failed: {}", error.message)
    };
    RpcError::new(RpcError::NOT_SIGNED_IN, message)
}

pub fn set_on(
    at: AtConsole,
    desktops: &mut impl Desktops,
    params: Params,
) -> Result<Shown, RpcError> {
    let mode = Mode {
        width: params.width,
        height: params.height,
    };
    match at {
        AtConsole::Nobody => Err(RpcError::not_signed_in(None)),
        // No account's scale to write: the next sign-in's display/set gives it the scale asked for.
        AtConsole::LoginScreen => desktops
            .winlogon(mode)
            .map(|shown| Shown {
                width: shown.width,
                height: shown.height,
                dpi: shown.dpi,
                scale: params.scale,
            })
            .map_err(waits),
        AtConsole::User => match desktops.user(params) {
            Err(error) if is_secure_desktop(&error) => {
                desktops.winlogon(mode).map_err(waits)?;
                // The mode is shown now, so the user's helper writes the scale and reads the session's DPI.
                desktops.user(params)
            }
            answered => answered,
        },
    }
}

// What the Winlogon helper sees and does, which tests replace.
pub trait Screen {
    // The helper's own desktop and the input desktop, each none when it cannot be read, as while the input changes.
    fn desktops(&mut self) -> (Option<String>, Option<String>);
    // The size of the GPU's source mode while its path is the only active one.
    fn shown(&mut self) -> io::Result<Option<(u32, u32)>>;
    fn try_set(&mut self, mode: Mode) -> io::Result<()>;
    fn now(&self) -> Instant;
    fn sleep(&mut self, duration: Duration);
}

// As on the user's desktop: the driver's mode list takes a new size during the call, which may take a retry.
const PATIENCE: Duration = Duration::from_secs(2);
const EVERY: Duration = Duration::from_millis(100);
// ERROR_ACCESS_DENIED, which SetDisplayConfig answers a caller without the input desktop.
const ACCESS_DENIED: i32 = 5;

pub fn takes_the_input(own: Option<&str>, input: Option<&str>) -> bool {
    match (own, input) {
        (Some(own), Some(input)) => {
            own.eq_ignore_ascii_case("Winlogon") && input.eq_ignore_ascii_case(own)
        }
        _ => false,
    }
}

// Each round first checks that Winlogon still has the input, and stops at once when it does not.
pub fn set_mode(screen: &mut impl Screen, mode: Mode) -> Result<(u32, u32), RpcError> {
    let wanted = (mode.width, mode.height);
    let deadline = screen.now() + PATIENCE;
    let mut failure: Option<(&str, io::Error)> = None;
    loop {
        let (own, input) = screen.desktops();
        if !takes_the_input(own.as_deref(), input.as_deref()) {
            return Err(RpcError::new(RpcError::NOT_SIGNED_IN, NOT_THE_INPUT));
        }
        match screen.shown() {
            Ok(Some(shown)) if shown == wanted => return Ok(wanted),
            Ok(_) => {}
            Err(error) => failure = Some(("cannot read the displays", error)),
        }
        if screen.now() >= deadline {
            return Err(match failure {
                Some((context, error)) => RpcError::system(context, &error),
                None => RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    format!("Windows does not show {} x {}", mode.width, mode.height),
                ),
            });
        }
        match screen.try_set(mode) {
            Err(error) if error.raw_os_error() == Some(ACCESS_DENIED) => {
                return Err(RpcError::new(RpcError::NOT_SIGNED_IN, REFUSED));
            }
            Err(error) => failure = Some(("cannot set the display's mode", error)),
            Ok(()) => failure = None,
        }
        screen.sleep(EVERY);
    }
}

// In the Winlogon helper, whose request checked the mode.
#[cfg(windows)]
pub fn apply(mode: Mode) -> Result<logon_wire::Shown, RpcError> {
    use windows_sys::Win32::System::Power::{ES_DISPLAY_REQUIRED, SetThreadExecutionState};
    // A display that the power plan turned off shows no new mode until it is on again, at the login screen too.
    // SAFETY: no memory requirements.
    unsafe { SetThreadExecutionState(ES_DISPLAY_REQUIRED) };
    let (width, height) = set_mode(&mut WinlogonScreen, mode)?;
    Ok(logon_wire::Shown {
        width,
        height,
        dpi: super::windows::system_dpi(),
    })
}

#[cfg(windows)]
struct WinlogonScreen;

#[cfg(windows)]
impl Screen for WinlogonScreen {
    fn desktops(&mut self) -> (Option<String>, Option<String>) {
        (crate::logon::own_desktop(), crate::logon::input_desktop())
    }

    fn shown(&mut self) -> io::Result<Option<(u32, u32)>> {
        super::windows::gpu_alone()
    }

    fn try_set(&mut self, mode: Mode) -> io::Result<()> {
        super::windows::try_set_mode(mode.width, mode.height)
    }

    fn now(&self) -> Instant {
        Instant::now()
    }

    fn sleep(&mut self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

// In the agent, for display/set.
#[cfg(windows)]
pub fn set(params: Params) -> Result<Shown, RpcError> {
    let Some(session) = crate::session::console_session() else {
        return Err(RpcError::not_signed_in(None));
    };
    let (at, token) = match crate::session::screen(None) {
        Ok((token, _)) => (AtConsole::User, Some(token)),
        Err(error) if error.code == RpcError::NOT_SIGNED_IN => {
            if crate::session::login_screen_shows(session)? {
                (AtConsole::LoginScreen, None)
            } else {
                (AtConsole::Nobody, None)
            }
        }
        Err(error) => return Err(error),
    };
    set_on(at, &mut Helpers { session, token }, params)
}

#[cfg(windows)]
struct Helpers {
    session: u32,
    token: Option<std::os::windows::io::OwnedHandle>,
}

#[cfg(windows)]
impl Desktops for Helpers {
    fn user(&mut self, params: Params) -> Result<Shown, RpcError> {
        let token = self
            .token
            .as_ref()
            .ok_or_else(|| RpcError::not_signed_in(None))?;
        crate::helper::Helper::start(token)?.display(params)
    }

    fn winlogon(&mut self, mode: Mode) -> Result<logon_wire::Shown, RpcError> {
        let _turn = crate::logon::Turn::change()?;
        crate::helper::set_login_display(self.session, mode)
    }
}

#[cfg(test)]
mod tests {
    use std::collections::VecDeque;

    use super::*;

    #[derive(Debug, Clone, Copy, PartialEq)]
    enum Call {
        User,
        Winlogon(Mode),
    }

    #[derive(Default)]
    struct FakeDesktops {
        calls: Vec<Call>,
        user: VecDeque<Result<Shown, RpcError>>,
        winlogon: VecDeque<Result<logon_wire::Shown, RpcError>>,
    }

    impl Desktops for FakeDesktops {
        fn user(&mut self, _: Params) -> Result<Shown, RpcError> {
            self.calls.push(Call::User);
            self.user
                .pop_front()
                .expect("an answer for the user's helper")
        }

        fn winlogon(&mut self, mode: Mode) -> Result<logon_wire::Shown, RpcError> {
            self.calls.push(Call::Winlogon(mode));
            self.winlogon
                .pop_front()
                .expect("an answer for the Winlogon helper")
        }
    }

    const PARAMS: Params = Params {
        width: 2880,
        height: 1800,
        scale: 2,
    };
    const MODE: Mode = Mode {
        width: 2880,
        height: 1800,
    };

    fn at_users(dpi: u32) -> Shown {
        Shown {
            width: 2880,
            height: 1800,
            dpi,
            scale: 2,
        }
    }

    fn on_winlogon(dpi: u32) -> logon_wire::Shown {
        logon_wire::Shown {
            width: 2880,
            height: 1800,
            dpi,
        }
    }

    #[test]
    fn the_users_desktop_takes_the_users_helper_alone() {
        let mut desktops = FakeDesktops {
            user: VecDeque::from([Ok(at_users(192))]),
            ..Default::default()
        };
        assert_eq!(
            set_on(AtConsole::User, &mut desktops, PARAMS),
            Ok(at_users(192))
        );
        assert_eq!(desktops.calls, [Call::User]);
    }

    #[test]
    fn another_desktop_with_the_input_brings_the_winlogon_helper_then_the_users_again() {
        let mut desktops = FakeDesktops {
            user: VecDeque::from([Err(secure_desktop()), Ok(at_users(192))]),
            winlogon: VecDeque::from([Ok(on_winlogon(192))]),
            ..Default::default()
        };
        assert_eq!(
            set_on(AtConsole::User, &mut desktops, PARAMS),
            Ok(at_users(192)),
            "the user's session's DPI and scale"
        );
        assert_eq!(
            desktops.calls,
            [Call::User, Call::Winlogon(MODE), Call::User]
        );
    }

    #[test]
    fn other_answers_of_the_users_helper_stand() {
        for answer in [
            RpcError::new(
                RpcError::NOT_SIGNED_IN,
                "the user's desktop does not take programs yet",
            ),
            RpcError::not_signed_in(None),
            RpcError::new(RpcError::SYSTEM_ERROR, "cannot set the display's mode"),
            RpcError::new(RpcError::SYSTEM_ERROR, SECURE_DESKTOP),
        ] {
            let mut desktops = FakeDesktops {
                user: VecDeque::from([Err(answer.clone())]),
                ..Default::default()
            };
            assert_eq!(
                set_on(AtConsole::User, &mut desktops, PARAMS),
                Err(answer.clone())
            );
            assert_eq!(desktops.calls, [Call::User], "{answer:?}");
        }
    }

    #[test]
    fn a_refusal_on_winlogon_or_again_on_the_users_desktop_waits_for_a_desktop() {
        let not_the_input = RpcError::new(RpcError::NOT_SIGNED_IN, NOT_THE_INPUT);
        let mut desktops = FakeDesktops {
            user: VecDeque::from([Err(secure_desktop())]),
            winlogon: VecDeque::from([Err(not_the_input.clone())]),
            ..Default::default()
        };
        assert_eq!(
            set_on(AtConsole::User, &mut desktops, PARAMS),
            Err(not_the_input)
        );
        assert_eq!(desktops.calls, [Call::User, Call::Winlogon(MODE)]);

        let mut desktops = FakeDesktops {
            user: VecDeque::from([Err(secure_desktop()), Err(secure_desktop())]),
            winlogon: VecDeque::from([Ok(on_winlogon(192))]),
            ..Default::default()
        };
        let again = set_on(AtConsole::User, &mut desktops, PARAMS).unwrap_err();
        assert_eq!(again.code, RpcError::NOT_SIGNED_IN);
        assert_eq!(desktops.calls.len(), 3, "no second round");
    }

    #[test]
    fn a_winlogon_helper_that_fails_leaves_the_change_waiting() {
        for at in [AtConsole::User, AtConsole::LoginScreen] {
            for failure in [
                RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    "the agent could not read from the session helper in time",
                ),
                RpcError::new(
                    RpcError::BUSY,
                    "another display change on the Winlogon desktop is running",
                ),
                RpcError {
                    code: RpcError::NOT_SIGNED_IN,
                    message: REFUSED.to_string(),
                    data: Some(serde_json::json!({ "prompt": "elevation" })),
                },
            ] {
                let mut desktops = FakeDesktops {
                    user: VecDeque::from([Err(secure_desktop())]),
                    winlogon: VecDeque::from([Err(failure.clone())]),
                    ..Default::default()
                };
                let error = set_on(at, &mut desktops, PARAMS).unwrap_err();
                assert_eq!(
                    (error.code, error.data),
                    (RpcError::NOT_SIGNED_IN, None),
                    "{at:?} {failure:?}"
                );
                assert!(
                    error.message.ends_with(&failure.message),
                    "{}",
                    error.message
                );
                assert_eq!(
                    desktops.calls.last(),
                    Some(&Call::Winlogon(MODE)),
                    "no user's helper after a failure"
                );
            }
        }
    }

    #[test]
    fn the_login_screen_takes_the_winlogon_helper_alone() {
        let mut desktops = FakeDesktops {
            winlogon: VecDeque::from([Ok(on_winlogon(96))]),
            ..Default::default()
        };
        assert_eq!(
            set_on(AtConsole::LoginScreen, &mut desktops, PARAMS),
            Ok(at_users(96)),
            "the login screen's DPI, and the scale the next sign-in writes"
        );
        assert_eq!(desktops.calls, [Call::Winlogon(MODE)]);

        let refused = RpcError::new(RpcError::NOT_SIGNED_IN, REFUSED);
        let mut desktops = FakeDesktops {
            winlogon: VecDeque::from([Err(refused.clone())]),
            ..Default::default()
        };
        assert_eq!(
            set_on(AtConsole::LoginScreen, &mut desktops, PARAMS),
            Err(refused)
        );
    }

    #[test]
    fn nobody_at_the_console_starts_no_helper() {
        let mut desktops = FakeDesktops::default();
        let error = set_on(AtConsole::Nobody, &mut desktops, PARAMS).unwrap_err();
        assert_eq!(
            (error.code, error.data),
            (RpcError::NOT_SIGNED_IN, None),
            "a plain -32008, which the host waits on"
        );
        assert!(desktops.calls.is_empty());
    }

    #[test]
    fn winlogon_has_the_input_only_when_it_is_the_helpers_desktop_and_the_input_desktop() {
        assert!(takes_the_input(Some("Winlogon"), Some("Winlogon")));
        assert!(takes_the_input(Some("winlogon"), Some("WINLOGON")));
        for (own, input) in [
            (Some("Winlogon"), Some("Default")),
            (Some("Default"), Some("Default")),
            (Some("Default"), Some("Winlogon")),
            (Some("Winlogon"), None),
            (None, Some("Winlogon")),
            (None, None),
        ] {
            assert!(!takes_the_input(own, input), "{own:?} {input:?}");
        }
    }

    // A clock that moves only when the helper sleeps or calls Windows, and a mode Windows reads back after a number
    // of sets.
    struct FakeScreen {
        start: Instant,
        now: Instant,
        input: Box<dyn FnMut(Duration) -> Option<String>>,
        shown: (u32, u32),
        takes_after: Option<usize>,
        set_error: Option<i32>,
        sets: Vec<Duration>,
        reads: usize,
    }

    impl FakeScreen {
        fn new(shown: (u32, u32), takes_after: Option<usize>) -> FakeScreen {
            let start = Instant::now();
            FakeScreen {
                start,
                now: start,
                input: Box::new(|_| Some("Winlogon".to_string())),
                shown,
                takes_after,
                set_error: None,
                sets: Vec::new(),
                reads: 0,
            }
        }

        fn tick(&mut self) {
            self.now += Duration::from_millis(5);
        }
    }

    impl Screen for FakeScreen {
        fn desktops(&mut self) -> (Option<String>, Option<String>) {
            self.tick();
            let elapsed = self.now - self.start;
            (Some("Winlogon".to_string()), (self.input)(elapsed))
        }

        fn shown(&mut self) -> io::Result<Option<(u32, u32)>> {
            self.tick();
            self.reads += 1;
            Ok(Some(self.shown))
        }

        fn try_set(&mut self, mode: Mode) -> io::Result<()> {
            self.tick();
            self.sets.push(self.now - self.start);
            if let Some(code) = self.set_error {
                return Err(io::Error::from_raw_os_error(code));
            }
            if self
                .takes_after
                .is_some_and(|after| self.sets.len() >= after)
            {
                self.shown = (mode.width, mode.height);
            }
            Ok(())
        }

        fn now(&self) -> Instant {
            self.now
        }

        fn sleep(&mut self, duration: Duration) {
            self.now += duration;
        }
    }

    #[test]
    fn the_mode_is_set_and_read_back() {
        let mut screen = FakeScreen::new((1920, 1200), Some(1));
        assert_eq!(set_mode(&mut screen, MODE), Ok((2880, 1800)));
        assert_eq!(screen.sets.len(), 1);
        let mut late = FakeScreen::new((1920, 1200), Some(3));
        assert_eq!(set_mode(&mut late, MODE), Ok((2880, 1800)));
        assert_eq!(late.sets.len(), 3, "the driver's list took the size late");
    }

    #[test]
    fn a_mode_already_shown_is_not_set_again() {
        let mut screen = FakeScreen::new((2880, 1800), None);
        assert_eq!(set_mode(&mut screen, MODE), Ok((2880, 1800)));
        assert!(screen.sets.is_empty());
    }

    #[test]
    fn nothing_is_set_while_another_desktop_has_the_input() {
        for input in [Some("Default"), None] {
            let mut screen = FakeScreen::new((1920, 1200), Some(1));
            screen.input = Box::new(move |_| input.map(str::to_string));
            let error = set_mode(&mut screen, MODE).unwrap_err();
            assert_eq!(
                (error.code, error.message.as_str()),
                (RpcError::NOT_SIGNED_IN, NOT_THE_INPUT)
            );
            assert!(screen.sets.is_empty() && screen.reads == 0, "{input:?}");
        }
    }

    #[test]
    fn the_change_stops_once_winlogon_loses_the_input() {
        // The prompt closes 50 ms in, while the driver has not taken the size yet.
        let mut screen = FakeScreen::new((1920, 1200), None);
        screen.input = Box::new(|elapsed| {
            let input = if elapsed < Duration::from_millis(50) {
                "Winlogon"
            } else {
                "Default"
            };
            Some(input.to_string())
        });
        let error = set_mode(&mut screen, MODE).unwrap_err();
        assert_eq!(
            (error.code, error.message.as_str()),
            (RpcError::NOT_SIGNED_IN, NOT_THE_INPUT)
        );
        assert_eq!(screen.sets.len(), 1, "no set after the input moved");
        assert!(screen.now - screen.start < Duration::from_millis(200));
    }

    #[test]
    fn a_refusal_of_the_mode_waits_for_a_desktop() {
        let mut screen = FakeScreen::new((1920, 1200), Some(1));
        screen.set_error = Some(ACCESS_DENIED);
        let error = set_mode(&mut screen, MODE).unwrap_err();
        assert_eq!(
            (error.code, error.message.as_str()),
            (RpcError::NOT_SIGNED_IN, REFUSED)
        );
        assert_eq!(screen.sets.len(), 1);
    }

    #[test]
    fn a_mode_never_read_back_fails_after_two_seconds() {
        let mut screen = FakeScreen::new((1920, 1200), None);
        let error = set_mode(&mut screen, MODE).unwrap_err();
        assert_eq!(
            (error.code, error.message.as_str()),
            (RpcError::SYSTEM_ERROR, "Windows does not show 2880 x 1800")
        );
        let last = *screen.sets.last().unwrap();
        assert!(last < PATIENCE, "{last:?}");
        assert!(
            screen.now - screen.start < PATIENCE + EVERY + Duration::from_millis(50),
            "{:?}",
            screen.now - screen.start
        );
        assert!(
            (15..=21).contains(&screen.sets.len()),
            "{}",
            screen.sets.len()
        );

        let mut failing = FakeScreen::new((1920, 1200), None);
        failing.set_error = Some(87);
        let error = set_mode(&mut failing, MODE).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(
            error.message.starts_with("cannot set the display's mode: "),
            "{}",
            error.message
        );
        assert_eq!(error.data, Some(serde_json::json!({ "errno": 87 })));
    }
}
