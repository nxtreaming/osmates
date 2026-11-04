// The tools and frameworks behind locale/get and locale/set. The daemon runs systemsetup and languagesetup with argv
// and reads the zone through CFTimeZone; the account's part runs in `osmates-agent session locale`, a child of the
// session helper, which loads HIToolbox with dlopen as the helper loads AX (ADR-0081, ADR-0125).

use std::ffi::{CStr, c_void};
use std::io::{Read, Write};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::OnceLock;
use std::thread;
use std::time::{Duration, Instant};

use super::{Guest, Session, SessionSet};
use crate::cf::{self, Cf, Raw};
use crate::protocol::RpcError;

const SYSTEMSETUP: &str = "/usr/sbin/systemsetup";
const LANGUAGESETUP: &str = "/usr/sbin/languagesetup";
const TOOL_LIMIT: Duration = Duration::from_secs(60);
// How long the session helper's child may take, and the daemon waits for the helper's answer.
pub const CHILD_LIMIT: Duration = Duration::from_secs(10);
const SET_WAIT: Duration = Duration::from_secs(12);
const GET_WAIT: Duration = Duration::from_secs(2);
const HITOOLBOX: &CStr =
    c"/System/Library/Frameworks/Carbon.framework/Frameworks/HIToolbox.framework/HIToolbox";

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFTimeZoneResetSystem();
    fn CFTimeZoneCopySystem() -> Raw;
    fn CFTimeZoneGetName(zone: Raw) -> Raw;
    fn CFPreferencesSetValue(key: Raw, value: Raw, application: Raw, user: Raw, host: Raw);
    fn CFPreferencesSynchronize(application: Raw, user: Raw, host: Raw) -> u8;
    fn CFPreferencesCopyValue(key: Raw, application: Raw, user: Raw, host: Raw) -> Raw;
    fn CFLocaleCopyPreferredLanguages() -> Raw;
    fn CFLocaleCopyCurrent() -> Raw;
    fn CFLocaleGetIdentifier(locale: Raw) -> Raw;
    fn CFRunLoopRunInMode(mode: Raw, seconds: f64, once: u8) -> i32;
    static kCFPreferencesAnyApplication: Raw;
    static kCFPreferencesCurrentUser: Raw;
    static kCFPreferencesAnyUser: Raw;
    static kCFPreferencesAnyHost: Raw;
    static kCFRunLoopDefaultMode: Raw;
}

// What a program printed and how it ended.
#[derive(Debug)]
pub struct Ran {
    pub status: ExitStatus,
    pub output: Vec<u8>,
    pub errors: Vec<u8>,
}

// Runs a program with argv and no shell, giving it `input`, and kills it at `limit`.
pub fn run(
    program: &str,
    arguments: &[&str],
    input: Option<Vec<u8>>,
    limit: Duration,
) -> Result<Ran, RpcError> {
    let mut child = Command::new(program)
        .args(arguments)
        .stdin(if input.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|error| RpcError::system(&format!("cannot run {program}"), &error))?;
    if let (Some(mut stdin), Some(input)) = (child.stdin.take(), input) {
        thread::spawn(move || {
            let _ = stdin.write_all(&input);
        });
    }
    let reader = |stream: Option<Box<dyn Read + Send>>| {
        thread::spawn(move || {
            let mut bytes = Vec::new();
            if let Some(mut stream) = stream {
                let _ = stream.by_ref().take(64 * 1024).read_to_end(&mut bytes);
            }
            bytes
        })
    };
    let output = reader(
        child
            .stdout
            .take()
            .map(|out| Box::new(out) as Box<dyn Read + Send>),
    );
    let errors = reader(
        child
            .stderr
            .take()
            .map(|err| Box::new(err) as Box<dyn Read + Send>),
    );
    let deadline = Instant::now() + limit;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    format!(
                        "{program} did not finish within {} seconds",
                        limit.as_secs()
                    ),
                ));
            }
            Err(error) => {
                return Err(RpcError::system(
                    &format!("cannot wait for {program}"),
                    &error,
                ));
            }
        }
    };
    Ok(Ran {
        status,
        output: output.join().unwrap_or_default(),
        errors: errors.join().unwrap_or_default(),
    })
}

fn tool_failed(program: &str, ran: &Ran) -> RpcError {
    let mut both = ran.errors.clone();
    both.extend_from_slice(&ran.output);
    RpcError::new(
        RpcError::SYSTEM_ERROR,
        format!("{program} {}: {}", ran.status, super::output(&both)),
    )
}

// The guest as root sees it.
pub struct System;

impl Guest for System {
    fn time_zone(&self) -> Result<String, RpcError> {
        // SAFETY: resets CoreFoundation's cache; the zone comes back owned and its name is valid while it lives.
        unsafe {
            CFTimeZoneResetSystem();
            let zone = Cf::owned(CFTimeZoneCopySystem()).ok_or_else(|| {
                RpcError::new(RpcError::SYSTEM_ERROR, "the system has no time zone")
            })?;
            Cf::retained(CFTimeZoneGetName(zone.raw()))
                .and_then(|name| name.text())
                .ok_or_else(|| RpcError::new(RpcError::SYSTEM_ERROR, "the time zone has no name"))
        }
    }

    fn time_zones(&self) -> Result<Vec<String>, RpcError> {
        let ran = run(SYSTEMSETUP, &["-listtimezones"], None, TOOL_LIMIT)?;
        if !ran.status.success() {
            return Err(tool_failed(SYSTEMSETUP, &ran));
        }
        Ok(String::from_utf8_lossy(&ran.output)
            .lines()
            .map(str::trim)
            .filter(|line| !line.is_empty() && !line.ends_with(':'))
            .map(str::to_string)
            .collect())
    }

    fn set_time_zone(&self, zone: &str) -> Result<(), RpcError> {
        let ran = run(SYSTEMSETUP, &["-settimezone", zone], None, TOOL_LIMIT)?;
        if !ran.status.success() {
            return Err(tool_failed(SYSTEMSETUP, &ran));
        }
        Ok(())
    }

    fn set_system_language(&self, code: &str) -> Result<(), String> {
        match run(LANGUAGESETUP, &["-langspec", code], None, TOOL_LIMIT) {
            Ok(ran) if ran.status.success() => Ok(()),
            Ok(ran) => Err(super::output(&[ran.errors, ran.output].concat())),
            Err(error) => Err(error.message),
        }
    }

    // The system's AppleLanguages in /Library/Preferences, which languagesetup writes.
    fn system_languages(&self) -> Vec<String> {
        let key = cf::string("AppleLanguages");
        // SAFETY: the constants belong to CoreFoundation; the value comes back owned.
        let value = unsafe {
            Cf::owned(CFPreferencesCopyValue(
                key.raw(),
                kCFPreferencesAnyApplication,
                kCFPreferencesAnyUser,
                kCFPreferencesAnyHost,
            ))
        };
        value
            .and_then(|value| value.items())
            .map(|items| items.iter().filter_map(Cf::text).collect())
            .unwrap_or_default()
    }

    fn session(&self, set: Option<&SessionSet>) -> Result<Option<(String, Session)>, RpcError> {
        let resident =
            match crate::helper::Resident::current(if set.is_some() { SET_WAIT } else { GET_WAIT })
            {
                Ok(resident) => resident,
                Err(error) if set.is_none() && error.code == RpcError::NOT_SIGNED_IN => {
                    return Ok(None);
                }
                Err(error) => return Err(error),
            };
        let (method, params, wait) = match set {
            Some(set) => (
                "setLocale",
                serde_json::to_value(set).expect("a session set always serialises"),
                SET_WAIT,
            ),
            None => ("locale", serde_json::json!({}), GET_WAIT),
        };
        let (answer, _) = resident.call(method, params, &[], wait)?;
        let session: Session = serde_json::from_value(answer).map_err(|error| {
            RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!("the session's child answered {error}"),
            )
        })?;
        Ok(Some((resident.user().to_string(), session)))
    }

    fn user(&self) -> Option<String> {
        crate::session::console_user().map(|(name, _)| name)
    }

    fn now(&self) -> Instant {
        Instant::now()
    }

    fn sleep(&self, duration: Duration) {
        thread::sleep(duration);
    }
}

// HIToolbox's Text Input Sources and keyboard type, loaded only in the child: no daemon-safe framework (TN2083).
struct Toolbox {
    create_list: unsafe extern "C" fn(Raw, u8) -> Raw,
    property: unsafe extern "C" fn(Raw, Raw) -> Raw,
    enable: unsafe extern "C" fn(Raw) -> i32,
    select: unsafe extern "C" fn(Raw) -> i32,
    disable: unsafe extern "C" fn(Raw) -> i32,
    current: unsafe extern "C" fn() -> Raw,
    current_layout: unsafe extern "C" fn() -> Raw,
    keyboard_type: unsafe extern "C" fn() -> u8,
    layout_type: unsafe extern "C" fn(i16) -> u32,
    id: Raw,
    source_type: Raw,
    type_layout: Raw,
    type_mode: Raw,
}

// SAFETY: the functions and CFString constants belong to a framework that stays loaded for the process's life.
unsafe impl Send for Toolbox {}
// SAFETY: as above; the child is one thread.
unsafe impl Sync for Toolbox {}

struct Library(*mut c_void);

impl Library {
    fn symbol(&self, name: &CStr) -> Result<*mut c_void, String> {
        // SAFETY: the handle is open and the name NUL-terminated.
        let symbol = unsafe { libc::dlsym(self.0, name.as_ptr()) };
        if symbol.is_null() {
            return Err(format!("HIToolbox has no {}", name.to_string_lossy()));
        }
        Ok(symbol)
    }

    // SAFETY: `T` is the function pointer type of the symbol's C declaration.
    unsafe fn function<T: Copy>(&self, name: &CStr) -> Result<T, String> {
        let symbol = self.symbol(name)?;
        // SAFETY: a function's address, as the caller's type says.
        Ok(unsafe { std::mem::transmute_copy::<*mut c_void, T>(&symbol) })
    }

    // The value of an `extern const CFStringRef`.
    fn constant(&self, name: &CStr) -> Result<Raw, String> {
        let symbol = self.symbol(name)?;
        // SAFETY: the symbol is the address of a CFStringRef variable.
        Ok(unsafe { *(symbol as *const Raw) })
    }
}

fn load() -> Result<Toolbox, String> {
    // SAFETY: a NUL-terminated path; the library is never closed.
    let handle = unsafe { libc::dlopen(HITOOLBOX.as_ptr(), libc::RTLD_LAZY | libc::RTLD_LOCAL) };
    if handle.is_null() {
        return Err("cannot load HIToolbox".to_string());
    }
    let library = Library(handle);
    // SAFETY: each type is the function's declaration in TextInputSources.h, Events.h and Keyboards.h.
    unsafe {
        Ok(Toolbox {
            create_list: library.function(c"TISCreateInputSourceList")?,
            property: library.function(c"TISGetInputSourceProperty")?,
            enable: library.function(c"TISEnableInputSource")?,
            select: library.function(c"TISSelectInputSource")?,
            disable: library.function(c"TISDisableInputSource")?,
            current: library.function(c"TISCopyCurrentKeyboardInputSource")?,
            current_layout: library.function(c"TISCopyCurrentKeyboardLayoutInputSource")?,
            keyboard_type: library.function(c"LMGetKbdType")?,
            layout_type: library.function(c"KBGetLayoutType")?,
            id: library.constant(c"kTISPropertyInputSourceID")?,
            source_type: library.constant(c"kTISPropertyInputSourceType")?,
            type_layout: library.constant(c"kTISTypeKeyboardLayout")?,
            type_mode: library.constant(c"kTISTypeKeyboardInputMode")?,
        })
    }
}

fn toolbox() -> Result<&'static Toolbox, RpcError> {
    static TOOLBOX: OnceLock<Result<Toolbox, String>> = OnceLock::new();
    TOOLBOX
        .get_or_init(load)
        .as_ref()
        .map_err(|error| RpcError::new(RpcError::SYSTEM_ERROR, error.clone()))
}

impl Toolbox {
    fn text(&self, source: &Cf, key: Raw) -> Option<String> {
        // SAFETY: a valid input source and one of the framework's keys; the value follows the get rule.
        unsafe { Cf::retained((self.property)(source.raw(), key)) }?.text()
    }

    // Input sources whose ID is `id`, among every installed one, or the enabled keyboard layouts without one.
    fn sources(&self, id: Option<&str>) -> Vec<Cf> {
        let filter = match id {
            Some(id) => cf::dictionary(&[(self.id, cf::string(id).raw())]),
            None => cf::dictionary(&[(self.source_type, self.type_layout)]),
        };
        // SAFETY: a dictionary of the framework's keys; the list comes back owned.
        unsafe { Cf::owned((self.create_list)(filter.raw(), u8::from(id.is_some()))) }
            .and_then(|list| list.items())
            .unwrap_or_default()
    }

    fn kind(&self, source: &Cf) -> &'static str {
        let kind = self.text(source, self.source_type);
        // SAFETY: the framework's constants.
        let (layout, mode) =
            unsafe { (Cf::retained(self.type_layout), Cf::retained(self.type_mode)) };
        let named = |constant: Option<Cf>| constant.and_then(|constant| constant.text());
        if kind == named(layout) {
            "layout"
        } else if kind == named(mode) {
            "inputMode"
        } else {
            "inputMethod"
        }
    }

    fn keyboard_kind(&self, keyboard_type: u8) -> &'static str {
        // SAFETY: takes a keyboard type and only reads.
        match unsafe { (self.layout_type)(i16::from(keyboard_type)) } {
            0x4953_4F20 => "iso",
            0x4A49_5320 => "jis",
            _ => "ansi",
        }
    }
}

fn preference(key: &str, value: Raw) {
    let key = cf::string(key);
    // SAFETY: valid property list values and CoreFoundation's constants: the account's global domain.
    unsafe {
        CFPreferencesSetValue(
            key.raw(),
            value,
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost,
        );
    }
}

// The account's languages and region through CFPreferences, an ADR-0002 grey area with the base's canary; then the
// layouts: each enabled, the first selected, every other enabled layout disabled. A layout the Mac lacks is left.
fn apply(toolbox: &Toolbox, set: &SessionSet) -> Result<Vec<String>, RpcError> {
    let mut found = Vec::new();
    let mut missing = Vec::new();
    for id in &set.keyboard_layouts {
        match toolbox.sources(Some(id)).into_iter().next() {
            Some(source) => found.push((id.clone(), source)),
            None => missing.push(id.clone()),
        }
    }
    let languages: Vec<Cf> = set
        .languages
        .iter()
        .map(|language| cf::string(language))
        .collect();
    let raw: Vec<Raw> = languages.iter().map(Cf::raw).collect();
    preference("AppleLanguages", cf::array(&raw).raw());
    preference("AppleLocale", cf::string(&set.locale).raw());
    // SAFETY: CoreFoundation's constants.
    let synchronized = unsafe {
        CFPreferencesSynchronize(
            kCFPreferencesAnyApplication,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost,
        )
    };
    if synchronized == 0 {
        return Err(RpcError::new(
            RpcError::SYSTEM_ERROR,
            "cfprefsd did not write the account's languages and region",
        ));
    }
    for (id, source) in &found {
        // SAFETY: a valid input source.
        let status = unsafe { (toolbox.enable)(source.raw()) };
        if status != 0 {
            return Err(RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!("TISEnableInputSource({id}) returned {status}"),
            ));
        }
    }
    if let Some((id, first)) = found.first() {
        // SAFETY: a valid, enabled input source.
        let status = unsafe { (toolbox.select)(first.raw()) };
        if status != 0 {
            return Err(RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!("TISSelectInputSource({id}) returned {status}"),
            ));
        }
        for enabled in toolbox.sources(None) {
            let keep = toolbox
                .text(&enabled, toolbox.id)
                .is_some_and(|id| found.iter().any(|(wanted, _)| *wanted == id));
            if !keep {
                // SAFETY: a valid, enabled input source.
                unsafe { (toolbox.disable)(enabled.raw()) };
            }
        }
        // One turn of the run loop lets the text input server take the selection before the process ends.
        // SAFETY: CoreFoundation's constant; the current thread's run loop.
        unsafe { CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.1, 0) };
    }
    Ok(missing)
}

// The documented readers, in this new process.
fn read(toolbox: &Toolbox) -> Result<Session, RpcError> {
    // SAFETY: each comes back owned; the identifier follows the get rule.
    let (languages, locale) = unsafe {
        let languages = Cf::owned(CFLocaleCopyPreferredLanguages())
            .and_then(|list| list.items())
            .map(|items| items.iter().filter_map(Cf::text).collect())
            .unwrap_or_default();
        let locale = Cf::owned(CFLocaleCopyCurrent())
            .and_then(|locale| Cf::retained(CFLocaleGetIdentifier(locale.raw())))
            .and_then(|identifier| identifier.text())
            .unwrap_or_default();
        (languages, locale)
    };
    // SAFETY: both come back owned.
    let (current, layout) = unsafe {
        (
            Cf::owned((toolbox.current)()),
            Cf::owned((toolbox.current_layout)()),
        )
    };
    let failed = || {
        RpcError::new(
            RpcError::SYSTEM_ERROR,
            "macOS names no keyboard input source",
        )
    };
    let current = current.ok_or_else(failed)?;
    let layout = layout.ok_or_else(failed)?;
    // SAFETY: takes nothing.
    let keyboard_type = unsafe { (toolbox.keyboard_type)() };
    Ok(Session {
        languages,
        locale,
        input_source: toolbox.text(&current, toolbox.id).unwrap_or_default(),
        input_source_kind: toolbox.kind(&current).to_string(),
        layout: toolbox.text(&layout, toolbox.id).unwrap_or_default(),
        keyboard_type,
        keyboard_kind: toolbox.keyboard_kind(keyboard_type).to_string(),
        missing: Vec::new(),
    })
}

// `osmates-agent session locale [--set]`: one line of JSON, the values set first with --set from standard input.
pub fn child(setting: bool) -> u8 {
    let outcome = (|| {
        let toolbox = toolbox()?;
        let mut missing = Vec::new();
        if setting {
            let mut input = Vec::new();
            std::io::stdin()
                .take(64 * 1024)
                .read_to_end(&mut input)
                .map_err(|error| RpcError::system("cannot read the values", &error))?;
            let set: SessionSet = serde_json::from_slice(&input)?;
            missing = apply(toolbox, &set)?;
        }
        let mut session = read(toolbox)?;
        session.missing = missing;
        Ok::<_, RpcError>(session)
    })();
    match outcome {
        Ok(session) => {
            println!(
                "{}",
                serde_json::to_string(&session).expect("a session always serialises")
            );
            0
        }
        Err(error) => {
            eprintln!("{}", error.message);
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // Loads every symbol on this Mac and changes nothing.
    #[test]
    fn every_symbol_loads_and_reads() {
        let toolbox = toolbox().unwrap();
        assert!(
            !toolbox.sources(None).is_empty(),
            "this Mac has an enabled layout"
        );
        let abc = toolbox.sources(Some("com.apple.keylayout.ABC"));
        assert_eq!(abc.len(), 1);
        assert_eq!(toolbox.kind(&abc[0]), "layout");
        assert!(
            toolbox
                .sources(Some("com.apple.keylayout.Klingon"))
                .is_empty()
        );
        let session = read(toolbox).unwrap();
        assert!(!session.languages.is_empty() && !session.locale.is_empty());
        assert!(session.layout.starts_with("com.apple.keylayout."));
        assert!(["ansi", "iso", "jis"].contains(&session.keyboard_kind.as_str()));
        assert!(!System.time_zone().unwrap().is_empty());
    }

    #[test]
    fn runs_with_argv_and_a_limit() {
        let ran = run(
            "/bin/cat",
            &[],
            Some(b"Europe/London; rm".to_vec()),
            Duration::from_secs(5),
        )
        .unwrap();
        assert!(ran.status.success());
        assert_eq!(ran.output, b"Europe/London; rm");
        let late = run("/bin/sleep", &["5"], None, Duration::from_millis(200));
        assert!(late.unwrap_err().message.contains("did not finish"));
    }
}
