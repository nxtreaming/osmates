// A macOS guest's time zone and system language, set as root with systemsetup(8) and languagesetup(1), and the account's
// languages, region and keyboard, set and read in a new process of its session (ADR-0125). Every value is checked
// against the guest before anything changes; what the guest lacks is left and named. A Linux guest's are read only
// (ADR-0165).

#[cfg(any(target_os = "linux", test))]
pub mod linux;
#[cfg(target_os = "macos")]
pub mod macos;

use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

pub const MAX_LANGUAGES: usize = 16;
pub const MAX_LAYOUTS: usize = 8;
const LAYOUT_PREFIX: &str = "com.apple.keylayout.";
// systemsetup can return before /etc/localtime is linked again, and without the link CoreFoundation reads GMT.
const ZONE_WAIT: Duration = Duration::from_secs(10);
const ZONE_POLL: Duration = Duration::from_millis(250);

// What locale/get answers: the zone, and with a user signed in what the documented readers give in a new process.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct State {
    pub time_zone: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub user: Option<String>,
    #[serde(flatten)]
    pub session: Option<Session>,
}

// The account's part, which `osmates-agent session locale` prints.
#[derive(Debug, Clone, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Session {
    // CFLocaleCopyPreferredLanguages and CFLocaleCopyCurrent's identifier.
    pub languages: Vec<String>,
    pub locale: String,
    // The input source in use and its kind: layout, inputMethod or inputMode.
    pub input_source: String,
    pub input_source_kind: String,
    // The layout keys go through, also under an input method.
    pub layout: String,
    // LMGetKbdType, and KBGetLayoutType's kind: ansi, iso or jis.
    pub keyboard_type: u8,
    pub keyboard_kind: String,
    // locale --set: the layouts the guest lacks, which it left.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub missing: Vec<String>,
}

#[derive(Debug, Clone, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
#[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
pub struct SetParams {
    pub time_zone: String,
    // languagesetup's code.
    pub system_language: String,
    pub languages: Vec<String>,
    pub locale: String,
    pub keyboard_layouts: Vec<String>,
}

// What the session's child sets, on its standard input.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct SessionSet {
    pub languages: Vec<String>,
    pub locale: String,
    pub keyboard_layouts: Vec<String>,
}

#[derive(Debug, Clone, Default, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct NotSet {
    pub time_zone: Option<String>,
    pub system_language: Option<String>,
    pub keyboard_layouts: Vec<String>,
}

#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Answer {
    #[serde(flatten)]
    pub state: State,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub not_set: Option<NotSet>,
}

// What the agent asks of macOS, which the tests fake.
#[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
pub trait Guest {
    // The system's zone, read afresh.
    fn time_zone(&self) -> Result<String, RpcError>;
    // What systemsetup -listtimezones lists.
    fn time_zones(&self) -> Result<Vec<String>, RpcError>;
    // systemsetup -settimezone; an error carries the tool's output.
    fn set_time_zone(&self, zone: &str) -> Result<(), RpcError>;
    // languagesetup -langspec, and the system's AppleLanguages it leaves; an error is the tool's output.
    fn set_system_language(&self, code: &str) -> Result<(), String>;
    fn system_languages(&self) -> Vec<String>;
    // The signed-in account's name and its session's child, which sets what it is given first; None without one.
    fn session(&self, set: Option<&SessionSet>) -> Result<Option<(String, Session)>, RpcError>;
    // The account at the screen; None at the login window.
    fn user(&self) -> Option<String>;
    // The clock the zone's read-back waits on.
    fn now(&self) -> Instant;
    fn sleep(&self, duration: Duration);
}

#[cfg(target_os = "macos")]
pub fn read() -> Result<Answer, RpcError> {
    get(&macos::System)
}

#[cfg(target_os = "macos")]
pub fn write(params: SetParams) -> Result<Answer, RpcError> {
    set(&macos::System, params)
}

#[cfg(target_os = "linux")]
pub fn read() -> Result<linux::Reading, RpcError> {
    linux::read()
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
pub fn read() -> Result<Answer, RpcError> {
    Err(RpcError::unavailable(
        "the agent reads the locale in macOS and Linux guests only",
    ))
}

#[cfg(not(target_os = "macos"))]
pub fn write(_: SetParams) -> Result<Answer, RpcError> {
    Err(RpcError::unavailable(
        "the agent sets the locale in macOS guests only",
    ))
}

// The zone alone when nobody is signed in, and the zone and the user when the account's part cannot be read, which
// the host does not take for the login window.
#[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
pub fn get(guest: &impl Guest) -> Result<Answer, RpcError> {
    let time_zone = guest.time_zone()?;
    let (user, session) = match guest.session(None) {
        Ok(Some((user, session))) => (Some(user), Some(bounded(session))),
        Ok(None) => (None, None),
        Err(_) => (guest.user(), None),
    };
    Ok(Answer {
        state: State {
            time_zone,
            user,
            session,
        },
        not_set: None,
    })
}

#[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
pub fn set(guest: &impl Guest, params: SetParams) -> Result<Answer, RpcError> {
    validate(&params)?;
    let mut not_set = NotSet::default();
    let zones = guest.time_zones()?;
    if zones.contains(&params.time_zone) {
        guest.set_time_zone(&params.time_zone)?;
        let read = read_back(guest, &params.time_zone)?;
        if read != params.time_zone {
            return Err(RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!(
                    "systemsetup set {}, and the system's zone reads {read}",
                    params.time_zone
                ),
            ));
        }
    } else {
        not_set.time_zone = Some(params.time_zone.clone());
    }
    // languagesetup documents ISO 639 codes only: a form it does not take is left, as a value the guest lacks.
    let taken = match guest.set_system_language(&params.system_language) {
        Ok(()) => guest
            .system_languages()
            .first()
            .is_some_and(|first| takes(first, &params.system_language)),
        Err(output) => {
            eprintln!(
                "languagesetup did not take {}: {output}",
                params.system_language
            );
            false
        }
    };
    if !taken {
        not_set.system_language = Some(params.system_language.clone());
    }
    let wanted = SessionSet {
        languages: params.languages,
        locale: params.locale,
        keyboard_layouts: params.keyboard_layouts,
    };
    let Some((user, mut session)) = guest.session(Some(&wanted))? else {
        return Err(RpcError::not_signed_in(None));
    };
    not_set.keyboard_layouts = std::mem::take(&mut session.missing);
    Ok(Answer {
        state: State {
            time_zone: guest.time_zone()?,
            user: Some(user),
            session: Some(bounded(session)),
        },
        not_set: Some(not_set),
    })
}

// The zone once it reads as set, or what it reads after ZONE_WAIT.
fn read_back(guest: &impl Guest, zone: &str) -> Result<String, RpcError> {
    let deadline = guest.now() + ZONE_WAIT;
    loop {
        let read = guest.time_zone()?;
        if read == zone || guest.now() >= deadline {
            return Ok(read);
        }
        guest.sleep(ZONE_POLL);
    }
}

// Whether the system's first language is the one asked: a bare code matches any form of it, and a tag with a region
// or script needs each of its subtags, so en-GB is not en while zh-TW is zh-Hant-TW.
fn takes(read: &str, wanted: &str) -> bool {
    let subtags =
        |tag: &str| -> Vec<String> { tag.split(['-', '_']).map(str::to_ascii_lowercase).collect() };
    let (read, wanted) = (subtags(read), subtags(wanted));
    read.first() == wanted.first()
        && wanted
            .iter()
            .skip(1)
            .all(|subtag| read[1..].contains(subtag))
}

// The host closes the connection on more languages than it takes; the first are those that count.
fn bounded(mut session: Session) -> Session {
    session.languages.truncate(MAX_LANGUAGES);
    session
}

fn word(text: &str, maximum: usize, allowed: impl Fn(char) -> bool) -> bool {
    !text.is_empty() && text.len() <= maximum && text.chars().all(allowed)
}

fn tag_character(character: char) -> bool {
    character.is_ascii_alphanumeric() || character == '-' || character == '_'
}

// The host checked the values; the agent takes only what its tools and the session's child can take as they are.
fn validate(params: &SetParams) -> Result<(), RpcError> {
    let zone = |character: char| {
        character.is_ascii_alphanumeric() || matches!(character, '/' | '_' | '-' | '+')
    };
    if !word(&params.time_zone, 64, zone) {
        return Err(RpcError::invalid_params("timeZone is not a zone's name"));
    }
    if !word(&params.system_language, 35, tag_character) {
        return Err(RpcError::invalid_params(
            "systemLanguage is not a language tag",
        ));
    }
    if params.languages.is_empty()
        || params.languages.len() > MAX_LANGUAGES
        || !params
            .languages
            .iter()
            .all(|language| word(language, 35, tag_character))
    {
        return Err(RpcError::invalid_params(format!(
            "languages are 1 to {MAX_LANGUAGES} language tags"
        )));
    }
    let locale = |character: char| tag_character(character) || matches!(character, '@' | '=');
    if !word(&params.locale, 64, locale) {
        return Err(RpcError::invalid_params(
            "locale is not a locale's identifier",
        ));
    }
    let layout =
        |character: char| character.is_ascii_alphanumeric() || matches!(character, '.' | '_' | '-');
    if params.keyboard_layouts.is_empty()
        || params.keyboard_layouts.len() > MAX_LAYOUTS
        || !params.keyboard_layouts.iter().all(|id| {
            id.len() > LAYOUT_PREFIX.len() && id.starts_with(LAYOUT_PREFIX) && word(id, 128, layout)
        })
    {
        return Err(RpcError::invalid_params(format!(
            "keyboardLayouts are 1 to {MAX_LAYOUTS} of Apple's layouts"
        )));
    }
    Ok(())
}

// A tool's output for an error: printable, at most 1 KiB.
#[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
pub fn output(bytes: &[u8]) -> String {
    let text: String = String::from_utf8_lossy(bytes)
        .chars()
        .map(|character| {
            if character.is_control() {
                ' '
            } else {
                character
            }
        })
        .collect();
    let mut cut = text.trim().to_string();
    while cut.len() > 1024 {
        cut.pop();
    }
    cut
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};
    use std::sync::OnceLock;

    #[derive(Default)]
    struct Fake {
        zone: RefCell<String>,
        zones: Vec<String>,
        // What languagesetup leaves first, or its output when it fails.
        system_language: RefCell<Vec<String>>,
        refuses_language: Option<String>,
        // What languagesetup leaves first when it exits 0 without taking the form asked.
        leaves_language: Option<String>,
        reads_back: Option<String>,
        // What the zone reads, one each, before the zone set, as while /etc/localtime is missing.
        reads_first: RefCell<Vec<String>>,
        elapsed: Cell<Duration>,
        session_fails: bool,
        user: Option<String>,
        installed: Vec<String>,
        session: RefCell<Option<Session>>,
        calls: RefCell<Vec<String>>,
    }

    fn mac() -> Fake {
        Fake {
            zone: RefCell::new("America/Los_Angeles".into()),
            zones: vec![
                "America/Los_Angeles".into(),
                "Europe/London".into(),
                "Europe/Paris".into(),
            ],
            system_language: RefCell::new(vec!["en".into()]),
            user: Some("ana".into()),
            installed: vec![
                "com.apple.keylayout.US".into(),
                "com.apple.keylayout.ABC".into(),
                "com.apple.keylayout.Dvorak".into(),
                "com.apple.keylayout.French".into(),
            ],
            session: RefCell::new(Some(Session {
                languages: vec!["en-US".into()],
                locale: "en_US".into(),
                input_source: "com.apple.keylayout.US".into(),
                input_source_kind: "layout".into(),
                layout: "com.apple.keylayout.US".into(),
                keyboard_type: 40,
                keyboard_kind: "ansi".into(),
                missing: Vec::new(),
            })),
            ..Fake::default()
        }
    }

    impl Guest for Fake {
        fn time_zone(&self) -> Result<String, RpcError> {
            if !self.reads_first.borrow().is_empty() {
                return Ok(self.reads_first.borrow_mut().remove(0));
            }
            Ok(self
                .reads_back
                .clone()
                .unwrap_or_else(|| self.zone.borrow().clone()))
        }

        fn time_zones(&self) -> Result<Vec<String>, RpcError> {
            self.calls.borrow_mut().push("listtimezones".into());
            Ok(self.zones.clone())
        }

        fn set_time_zone(&self, zone: &str) -> Result<(), RpcError> {
            self.calls.borrow_mut().push(format!("settimezone {zone}"));
            *self.zone.borrow_mut() = zone.to_string();
            Ok(())
        }

        fn set_system_language(&self, code: &str) -> Result<(), String> {
            self.calls.borrow_mut().push(format!("langspec {code}"));
            if let Some(output) = &self.refuses_language {
                return Err(output.clone());
            }
            let left = self
                .leaves_language
                .clone()
                .unwrap_or_else(|| code.to_string());
            *self.system_language.borrow_mut() = vec![left];
            Ok(())
        }

        fn system_languages(&self) -> Vec<String> {
            self.system_language.borrow().clone()
        }

        fn session(&self, set: Option<&SessionSet>) -> Result<Option<(String, Session)>, RpcError> {
            let Some(user) = self.user.clone() else {
                return Ok(None);
            };
            if self.session_fails {
                return Err(RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    "the session helper of ana is not running",
                ));
            }
            if let Some(set) = set {
                self.calls.borrow_mut().push("session set".into());
                let (found, missing): (Vec<String>, Vec<String>) = set
                    .keyboard_layouts
                    .iter()
                    .cloned()
                    .partition(|id| self.installed.contains(id));
                let mut session = self.session.borrow_mut();
                let state = session.as_mut().unwrap();
                state.languages = set.languages.clone();
                state.locale = set.locale.clone();
                if let Some(first) = found.first() {
                    state.layout = first.clone();
                    state.input_source = first.clone();
                }
                let mut answer = state.clone();
                answer.missing = missing;
                return Ok(Some((user, answer)));
            }
            Ok(self.session.borrow().clone().map(|session| (user, session)))
        }

        fn user(&self) -> Option<String> {
            self.user.clone()
        }

        fn now(&self) -> Instant {
            static START: OnceLock<Instant> = OnceLock::new();
            *START.get_or_init(Instant::now) + self.elapsed.get()
        }

        fn sleep(&self, duration: Duration) {
            self.calls
                .borrow_mut()
                .push(format!("sleep {}", duration.as_millis()));
            self.elapsed.set(self.elapsed.get() + duration);
        }
    }

    fn params() -> SetParams {
        SetParams {
            time_zone: "Europe/London".into(),
            system_language: "en-GB".into(),
            languages: vec!["en-US".into(), "en-GB".into()],
            locale: "en_GB".into(),
            keyboard_layouts: vec!["com.apple.keylayout.Dvorak".into()],
        }
    }

    #[test]
    fn validates_params() {
        let refused = |change: fn(&mut SetParams)| {
            let mut params = params();
            change(&mut params);
            set(&mac(), params).unwrap_err().code
        };
        assert_eq!(
            refused(|p| p.time_zone = "Europe/London; rm -rf /".into()),
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            refused(|p| p.system_language = String::new()),
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            refused(|p| p.languages = vec!["en".into(); 17]),
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            refused(|p| p.locale = "en GB".into()),
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            refused(|p| p.keyboard_layouts = vec!["com.apple.inputmethod.Kotoeri".into()]),
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            refused(|p| p.keyboard_layouts = vec!["com.apple.keylayout.US".into(); 9]),
            RpcError::INVALID_PARAMS
        );
        let unknown = serde_json::from_value::<SetParams>(serde_json::json!({
            "timeZone": "Europe/London", "systemLanguage": "en", "languages": ["en"], "locale": "en_GB",
            "keyboardLayouts": ["com.apple.keylayout.US"], "shell": "x"
        }));
        assert!(unknown.is_err(), "an unknown field is refused");
    }

    #[test]
    fn checks_every_value_before_changing() {
        let guest = mac();
        set(&guest, params()).unwrap();
        assert_eq!(
            guest.calls.borrow().first().map(String::as_str),
            Some("listtimezones")
        );
        let refused = mac();
        let mut bad = params();
        bad.locale = "en\nGB".into();
        set(&refused, bad).unwrap_err();
        assert!(refused.calls.borrow().is_empty(), "nothing ran");
    }

    #[test]
    fn skips_what_the_guest_lacks() {
        let guest = mac();
        let mut params = params();
        params.time_zone = "Mars/Base".into();
        params.keyboard_layouts = vec![
            "com.apple.keylayout.Dvorak".into(),
            "com.apple.keylayout.Klingon".into(),
        ];
        let answer = set(&guest, params).unwrap();
        let not_set = answer.not_set.unwrap();
        assert_eq!(not_set.time_zone.as_deref(), Some("Mars/Base"));
        assert_eq!(not_set.keyboard_layouts, ["com.apple.keylayout.Klingon"]);
        assert_eq!(answer.state.time_zone, "America/Los_Angeles");
        assert!(
            !guest
                .calls
                .borrow()
                .iter()
                .any(|call| call.starts_with("settimezone"))
        );
        let session = answer.state.session.unwrap();
        assert_eq!(session.layout, "com.apple.keylayout.Dvorak");
        assert!(session.missing.is_empty(), "the answer names it once");
    }

    #[test]
    fn a_system_language_languagesetup_does_not_take_is_left() {
        let mut guest = mac();
        guest.refuses_language = Some("unknown language".into());
        let answer = set(&guest, params()).unwrap();
        assert_eq!(
            answer.not_set.unwrap().system_language.as_deref(),
            Some("en-GB")
        );
        let taken = set(&mac(), params()).unwrap();
        assert_eq!(taken.not_set.unwrap(), NotSet::default());
    }

    #[test]
    fn a_regional_language_languagesetup_leaves_plain_is_left() {
        let mut guest = mac();
        guest.leaves_language = Some("en".into());
        let answer = set(&guest, params()).unwrap();
        assert_eq!(
            answer.not_set.unwrap().system_language.as_deref(),
            Some("en-GB")
        );
        assert!(takes("zh-Hant-TW", "zh-TW") && takes("zh_TW", "zh-TW"));
        assert!(takes("en-US", "en") && takes("es-419", "es-419"));
        assert!(!takes("en", "en-GB") && !takes("pt-BR", "pt-PT") && !takes("fr", "en"));
    }

    #[test]
    fn answers_at_most_the_languages_the_host_takes() {
        let guest = mac();
        let many: Vec<String> = (0..20).map(|index| format!("x{index}")).collect();
        guest.session.borrow_mut().as_mut().unwrap().languages = many.clone();
        let read = get(&guest).unwrap().state.session.unwrap();
        assert_eq!(read.languages, many[..MAX_LANGUAGES]);
    }

    #[test]
    fn names_the_user_when_the_session_cannot_be_read() {
        let mut guest = mac();
        guest.session_fails = true;
        let answer = get(&guest).unwrap();
        assert_eq!(
            serde_json::to_value(&answer).unwrap(),
            serde_json::json!({ "timeZone": "America/Los_Angeles", "user": "ana" })
        );
    }

    #[test]
    fn runs_systemsetup_and_languagesetup_then_the_session() {
        let guest = mac();
        let answer = set(&guest, params()).unwrap();
        assert_eq!(
            *guest.calls.borrow(),
            [
                "listtimezones",
                "settimezone Europe/London",
                "langspec en-GB",
                "session set"
            ]
        );
        assert_eq!(answer.state.time_zone, "Europe/London");
        let json = serde_json::to_value(&answer).unwrap();
        assert_eq!(json["languages"], serde_json::json!(["en-US", "en-GB"]));
        assert_eq!(json["locale"], "en_GB");
        assert_eq!(json["user"], "ana");
        assert_eq!(json["notSet"]["keyboardLayouts"], serde_json::json!([]));
    }

    #[test]
    fn fails_when_the_zone_does_not_read_back() {
        let mut guest = mac();
        guest.reads_back = Some("America/Los_Angeles".into());
        let error = set(&guest, params()).unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(error.message.contains("America/Los_Angeles"));
        assert_eq!(
            guest.elapsed.get(),
            ZONE_WAIT,
            "it read again for 10 s first"
        );
    }

    #[test]
    fn reads_the_zone_again_while_it_reads_gmt() {
        let guest = mac();
        *guest.reads_first.borrow_mut() = vec!["GMT".into(), "GMT".into()];
        let answer = set(&guest, params()).unwrap();
        assert_eq!(answer.state.time_zone, "Europe/London");
        assert_eq!(
            *guest.calls.borrow(),
            [
                "listtimezones",
                "settimezone Europe/London",
                "sleep 250",
                "sleep 250",
                "langspec en-GB",
                "session set"
            ]
        );
    }

    #[test]
    fn needs_a_signed_in_user_to_set_and_answers_the_zone_alone_without_one() {
        let mut guest = mac();
        guest.user = None;
        assert_eq!(
            set(&guest, params()).unwrap_err().code,
            RpcError::NOT_SIGNED_IN
        );
        let answer = get(&guest).unwrap();
        assert_eq!(
            serde_json::to_value(&answer).unwrap(),
            serde_json::json!({ "timeZone": "Europe/London" })
        );
    }

    #[test]
    fn reads_the_session_with_a_user() {
        let answer = get(&mac()).unwrap();
        let json = serde_json::to_value(&answer).unwrap();
        assert_eq!(json["user"], "ana");
        assert_eq!(json["layout"], "com.apple.keylayout.US");
        assert_eq!(json["inputSourceKind"], "layout");
        assert_eq!(json["keyboardType"], 40);
        assert_eq!(json["keyboardKind"], "ansi");
        assert!(json.get("missing").is_none());
    }

    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    #[test]
    fn reads_nothing_off_macos_and_linux() {
        assert_eq!(read().unwrap_err().code, RpcError::UNAVAILABLE);
    }

    #[cfg(not(target_os = "macos"))]
    #[test]
    fn sets_nothing_off_macos() {
        assert_eq!(write(params()).unwrap_err().code, RpcError::UNAVAILABLE);
    }

    #[test]
    fn keeps_a_tools_output_printable_and_short() {
        assert_eq!(output(b"bad\x1b[2Jzone\n"), "bad [2Jzone");
        assert_eq!(output(&[b'a'; 4000]).len(), 1024);
    }
}
