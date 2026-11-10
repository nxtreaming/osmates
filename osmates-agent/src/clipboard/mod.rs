// The user's clipboard (ADR-0045): the session helper serves it in Windows and macOS, the session's tools in Linux.

#[cfg(windows)]
pub use osmates_agent::clipboard_formats as formats;
pub use osmates_agent::clipboard_limits::{
    MAX_PIXELS, MAX_PNG, MAX_SIDE, MAX_STAGE, MAX_TEXT, fits,
};
#[cfg(target_os = "linux")]
mod linux;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(windows)]
pub mod windows;

use std::collections::BTreeMap;
use std::sync::Mutex;
#[cfg(any(windows, target_os = "macos"))]
use std::time::Duration;
#[cfg(target_os = "macos")]
use std::time::Instant;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::protocol::RpcError;

pub const MAX_FILES: usize = 1000;
#[cfg_attr(target_os = "linux", expect(dead_code))]
pub const MAX_FILE_BYTES: u64 = 1 << 30;
pub const MAX_CHUNK: usize = 512 * 1024;
pub const MAX_WAIT_MS: u64 = 10_000;
// What the macOS helper takes to describe or read the pasteboard, past a watch's own wait.
#[cfg(target_os = "macos")]
const EXCHANGE: Duration = Duration::from_secs(15);
// A set's wait from when the daemon hands it to the helper, within the host's 60 seconds; a set that outlasts it
// still lands, and no paste shortcut follows it.
#[cfg(target_os = "macos")]
const SET_WAIT: Duration = Duration::from_secs(50);
const PNG_SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1A, b'\n'];

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Part {
    Text,
    Image,
    Files,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Origin {
    Guest,
    Host,
    Mac,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WatchParams {
    #[serde(default)]
    pub after: Option<u64>,
    #[serde(default)]
    pub wait_ms: u64,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReadParams {
    pub sequence: u64,
    pub part: Part,
    pub offset: u64,
    pub length: usize,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WriteParams {
    pub stage: u64,
    pub offset: u64,
    pub total: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Range {
    pub offset: u64,
    pub length: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ImageRange {
    pub offset: u64,
    pub length: u64,
    pub width: u32,
    pub height: u32,
}

// The ranges are of the stage's bytes, which the session helper gets as they are.
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SetParams {
    #[serde(default)]
    pub stage: Option<u64>,
    #[serde(default)]
    pub text: Option<Range>,
    #[serde(default)]
    pub png: Option<Range>,
    #[serde(default)]
    pub image: Option<ImageRange>,
    #[serde(default)]
    pub files: Option<Vec<String>>,
    pub origin: Origin,
    #[serde(default)]
    pub concealed: bool,
}

impl ImageRange {
    pub fn range(&self) -> Range {
        Range {
            offset: self.offset,
            length: self.length,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
#[cfg_attr(not(test), expect(dead_code))]
pub enum System {
    Linux,
    MacOS,
    Windows,
}

#[cfg(target_os = "linux")]
const SYSTEM: System = System::Linux;
#[cfg(target_os = "macos")]
const SYSTEM: System = System::MacOS;
#[cfg(windows)]
const SYSTEM: System = System::Windows;

// Linux transfers plain text.
pub fn refusal(system: System, _method: &str, set: Option<&SetParams>) -> Option<RpcError> {
    match system {
        System::Windows | System::MacOS => None,
        System::Linux => {
            if set
                .is_some_and(|set| set.image.is_some() || set.png.is_some() || set.files.is_some())
            {
                Some(RpcError::unavailable(
                    "the agent shares only plain text on the Linux clipboard",
                ))
            } else {
                None
            }
        }
    }
}

fn refuse(method: &str, set: Option<&SetParams>) -> Result<(), RpcError> {
    refusal(SYSTEM, method, set).map_or(Ok(()), Err)
}

pub fn watch(params: WatchParams) -> Result<Value, RpcError> {
    if params.wait_ms > MAX_WAIT_MS {
        return Err(RpcError::invalid_params(format!(
            "a wait lasts at most {MAX_WAIT_MS} ms"
        )));
    }
    refuse("clipboard/watch", None)?;
    #[cfg(windows)]
    {
        let helper = resident()?;
        let wait = Duration::from_millis(params.wait_ms);
        let (mut state, _) =
            named_lock(helper.call("watch", serde_json::to_value(&params)?, &[], wait))?;
        let Some(fields) = state.as_object_mut() else {
            return Err(RpcError::new(
                RpcError::INTERNAL_ERROR,
                "the session helper sent no state",
            ));
        };
        fields.insert("user".into(), Value::from(helper.user()));
        Ok(state)
    }
    #[cfg(target_os = "linux")]
    {
        linux::watch(params)
    }
    #[cfg(target_os = "macos")]
    {
        let helper = crate::helper::Resident::current(EXCHANGE)?;
        let wait = Duration::from_millis(params.wait_ms) + EXCHANGE;
        let (mut state, _) = helper.call("watch", serde_json::to_value(&params)?, &[], wait)?;
        let Some(fields) = state.as_object_mut() else {
            return Err(RpcError::new(
                RpcError::INTERNAL_ERROR,
                "the session helper sent no state",
            ));
        };
        fields.insert("user".into(), Value::from(helper.user()));
        Ok(state)
    }
}

pub fn read(params: ReadParams) -> Result<(Value, Vec<u8>), RpcError> {
    if params.length == 0 || params.length > MAX_CHUNK {
        return Err(RpcError::invalid_params(format!(
            "a read asks for 1 to {MAX_CHUNK} bytes"
        )));
    }
    refuse("clipboard/read", None)?;
    #[cfg(windows)]
    {
        let helper = resident()?;
        named_lock(helper.call("read", serde_json::to_value(&params)?, &[], Duration::ZERO))
    }
    #[cfg(target_os = "linux")]
    {
        linux::read(params)
    }
    #[cfg(target_os = "macos")]
    {
        let helper = crate::helper::Resident::current(EXCHANGE)?;
        helper.call("read", serde_json::to_value(&params)?, &[], EXCHANGE)
    }
}

pub fn write(connection: u64, params: WriteParams, data: &[u8]) -> Result<(), RpcError> {
    refuse("clipboard/write", None)?;
    STAGES.write(connection, &params, data)
}

pub fn set(connection: u64, params: SetParams) -> Result<Value, RpcError> {
    refuse("clipboard/set", Some(&params))?;
    let stage = params
        .stage
        .map(|number| STAGES.take(connection, number))
        .transpose()?;
    check_set(&params, stage.as_ref())?;
    #[cfg(windows)]
    {
        let data = stage.as_ref().map_or(&[][..], |stage| &stage.data[..]);
        let helper = resident()?;
        let (result, _) =
            named_lock(helper.call("set", serde_json::to_value(&params)?, data, Duration::ZERO))?;
        Ok(result)
    }
    // A paste starts no process in the guest: the helper holds the pasteboard (ADR-0045 point 12).
    #[cfg(target_os = "macos")]
    {
        let data = stage.as_ref().map_or(&[][..], |stage| &stage.data[..]);
        let helper = crate::helper::Resident::current(SET_WAIT)?;
        let started = Instant::now();
        let outcome = helper.call("set", serde_json::to_value(&params)?, data, SET_WAIT);
        let took = started.elapsed();
        if took >= Duration::from_secs(1) {
            eprintln!(
                "A clipboard set for {} took {} ms: {}",
                helper.user(),
                took.as_millis(),
                outcome
                    .as_ref()
                    .map_or_else(|error| error.message.as_str(), |_| "set")
            );
        }
        outcome.map(|(result, _)| result)
    }
    #[cfg(target_os = "linux")]
    {
        let text = params.text.map(|range| {
            if range.length == 0 {
                &[][..]
            } else {
                stage
                    .as_ref()
                    .expect("nonempty text has a stage")
                    .bytes(range)
            }
        });
        linux::set(&params, text)
    }
}

#[cfg(windows)]
fn resident() -> Result<std::sync::Arc<crate::helper::Resident>, RpcError> {
    crate::session::require_unlocked()?;
    crate::helper::Resident::current()
}

// A lock that came while the helper waited for the clipboard fails the call as a lock, not as the system's error.
#[cfg(windows)]
fn named_lock<T>(outcome: Result<T, RpcError>) -> Result<T, RpcError> {
    match outcome {
        Err(error) if error.code == RpcError::SYSTEM_ERROR => {
            crate::session::require_unlocked()?;
            Err(error)
        }
        outcome => outcome,
    }
}

pub fn check_set(params: &SetParams, stage: Option<&Stage>) -> Result<(), RpcError> {
    check_set_on(SYSTEM, params, stage)
}

pub fn check_set_on(
    system: System,
    params: &SetParams,
    stage: Option<&Stage>,
) -> Result<(), RpcError> {
    if params.origin == Origin::Guest {
        return Err(RpcError::invalid_params(
            "the host's content is of origin host or mac",
        ));
    }
    let ranges = [
        params.text,
        params.png,
        params.image.map(|image| image.range()),
    ];
    for range in ranges.iter().flatten().filter(|range| range.length > 0) {
        let Some(stage) = stage else {
            return Err(RpcError::invalid_params("the set names bytes but no stage"));
        };
        if range
            .offset
            .checked_add(range.length)
            .is_none_or(|end| end > stage.total())
        {
            return Err(RpcError::invalid_params(
                "a range runs past the end of the stage",
            ));
        }
    }
    if let Some(stage) = stage
        && !stage.is_complete()
    {
        return Err(RpcError::invalid_params("the stage has gaps"));
    }
    if let Some(text) = params.text {
        if text.length > MAX_TEXT {
            return Err(RpcError::invalid_params(format!(
                "text is at most {MAX_TEXT} bytes"
            )));
        }
        if let Some(stage) = stage
            && std::str::from_utf8(stage.bytes(text)).is_err()
        {
            return Err(RpcError::invalid_params("the text is not UTF-8"));
        }
    }
    if let Some(image) = params.image {
        if !fits(image.width, image.height) {
            return Err(RpcError::invalid_params(format!(
                "an image is at most {MAX_SIDE} pixels a side and {MAX_PIXELS} bytes"
            )));
        }
        if image.length != u64::from(image.width) * u64::from(image.height) * 4 {
            return Err(RpcError::invalid_params(
                "the image's bytes do not match its width and height",
            ));
        }
    }
    if let Some(png) = params.png {
        if params.image.is_none() {
            return Err(RpcError::invalid_params(
                "a PNG goes with the image it encodes",
            ));
        }
        if png.length > MAX_PNG {
            return Err(RpcError::invalid_params(format!(
                "a PNG is at most {MAX_PNG} bytes"
            )));
        }
        if !stage.is_some_and(|stage| stage.bytes(png).starts_with(&PNG_SIGNATURE)) {
            return Err(RpcError::invalid_params("the PNG has no PNG signature"));
        }
    }
    if let Some(files) = &params.files {
        if files.len() > MAX_FILES {
            return Err(RpcError::invalid_params(format!(
                "at most {MAX_FILES} files"
            )));
        }
        files.iter().try_for_each(|path| check_path(system, path))?;
    }
    Ok(())
}

// In macOS an absolute path; in Windows C:\ or C:/, or \\server\share; neither with a control character.
fn check_path(system: System, path: &str) -> Result<(), RpcError> {
    if system == System::MacOS {
        if !path.starts_with('/') || path.chars().any(char::is_control) {
            return Err(RpcError::invalid_params(format!(
                "{path:?} is not an absolute macOS path"
            )));
        }
        return Ok(());
    }
    let bytes = path.as_bytes();
    let drive = bytes.len() >= 3
        && bytes[0].is_ascii_alphabetic()
        && bytes[1] == b':'
        && matches!(bytes[2], b'\\' | b'/');
    let share = bytes.len() > 2 && path.starts_with("\\\\");
    if !drive && !share {
        return Err(RpcError::invalid_params(format!(
            "{path:?} is not an absolute Windows path"
        )));
    }
    if path.chars().any(char::is_control) || path.encode_utf16().count() > 32767 {
        return Err(RpcError::invalid_params(format!(
            "{path:?} is not a path Windows takes"
        )));
    }
    Ok(())
}

// The bytes a connection puts together for its next set, written in chunks at their offsets in any order.
pub struct Stage {
    number: u64,
    data: Vec<u8>,
    // Start to end of each range written.
    filled: BTreeMap<u64, u64>,
    filled_bytes: u64,
}

impl Stage {
    fn new(number: u64, total: u64) -> Stage {
        Stage {
            number,
            data: vec![0; total as usize],
            filled: BTreeMap::new(),
            filled_bytes: 0,
        }
    }

    pub fn total(&self) -> u64 {
        self.data.len() as u64
    }

    pub fn is_complete(&self) -> bool {
        self.filled_bytes == self.total()
    }

    // A range check_set has found inside the stage.
    pub fn bytes(&self, range: Range) -> &[u8] {
        &self.data[range.offset as usize..(range.offset + range.length) as usize]
    }

    fn write(&mut self, offset: u64, bytes: &[u8]) -> Result<(), RpcError> {
        let invalid = RpcError::invalid_params;
        if bytes.is_empty() {
            return Err(invalid("a write to a stage carries bytes"));
        }
        let end = offset
            .checked_add(bytes.len() as u64)
            .filter(|&end| end <= self.total())
            .ok_or_else(|| invalid("the write runs past the stage's total"))?;
        let before = self.filled.range(..=offset).next_back();
        let after = self.filled.range(offset..).next();
        if before.is_some_and(|(_, &before_end)| before_end > offset)
            || after.is_some_and(|(&after_start, _)| after_start < end)
        {
            return Err(invalid("the write overlaps one before it"));
        }
        self.data[offset as usize..end as usize].copy_from_slice(bytes);
        self.filled.insert(offset, end);
        self.filled_bytes += end - offset;
        Ok(())
    }
}

// Each open connection's stage; a stage goes with its connection.
pub struct Stages {
    connections: Mutex<BTreeMap<u64, Option<Stage>>>,
}

pub static STAGES: Stages = Stages::new();

impl Stages {
    const fn new() -> Stages {
        Stages {
            connections: Mutex::new(BTreeMap::new()),
        }
    }

    pub fn open(&self, connection: u64) {
        self.lock().insert(connection, None);
    }

    pub fn close(&self, connection: u64) {
        self.lock().remove(&connection);
    }

    fn lock(&self) -> std::sync::MutexGuard<'_, BTreeMap<u64, Option<Stage>>> {
        self.connections
            .lock()
            .expect("the stage lock is never poisoned")
    }

    // A new stage number replaces the connection's stage.
    pub fn write(
        &self,
        connection: u64,
        params: &WriteParams,
        data: &[u8],
    ) -> Result<(), RpcError> {
        if params.total > MAX_STAGE {
            return Err(RpcError::invalid_params(format!(
                "a stage is at most {MAX_STAGE} bytes"
            )));
        }
        if data.len() > MAX_CHUNK {
            return Err(RpcError::invalid_params(format!(
                "a chunk is at most {MAX_CHUNK} bytes"
            )));
        }
        let mut connections = self.lock();
        let Some(slot) = connections.get_mut(&connection) else {
            return Err(RpcError::invalid_params("the connection is closed"));
        };
        match slot {
            Some(stage) if stage.number == params.stage => {
                if stage.total() != params.total {
                    return Err(RpcError::invalid_params(format!(
                        "stage {} is {} bytes, not {}",
                        params.stage,
                        stage.total(),
                        params.total
                    )));
                }
            }
            _ => *slot = Some(Stage::new(params.stage, params.total)),
        }
        slot.as_mut()
            .expect("the slot holds a stage")
            .write(params.offset, data)
    }

    pub fn take(&self, connection: u64, number: u64) -> Result<Stage, RpcError> {
        let mut connections = self.lock();
        connections
            .get_mut(&connection)
            .and_then(|slot| slot.take_if(|stage| stage.number == number))
            .ok_or_else(|| RpcError::invalid_params(format!("there is no stage {number}")))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn params(stage: u64, offset: u64, total: u64) -> WriteParams {
        WriteParams {
            stage,
            offset,
            total,
        }
    }

    fn stages(connection: u64) -> Stages {
        let stages = Stages::new();
        stages.open(connection);
        stages
    }

    #[test]
    fn a_stage_fills_ranges_in_any_order() {
        let stages = stages(1);
        for (offset, bytes) in [(6, b"gh"), (2, b"cd"), (0, b"ab"), (4, b"ef")] {
            stages.write(1, &params(7, offset, 8), bytes).unwrap();
        }
        let stage = stages.take(1, 7).unwrap();
        assert!(stage.is_complete());
        assert_eq!(stage.data, b"abcdefgh");

        let stages = self::stages(1);
        stages.write(1, &params(7, 2, 8), b"cd").unwrap();
        for (offset, bytes) in [(3, &b"x"[..]), (1, b"xy"), (2, b"c"), (7, b"xy"), (0, b"")] {
            let error = stages.write(1, &params(7, offset, 8), bytes).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{offset}");
        }
        let other_total = stages.write(1, &params(7, 0, 9), b"ab").unwrap_err();
        assert_eq!(other_total.code, RpcError::INVALID_PARAMS);
        assert!(!stages.take(1, 7).unwrap().is_complete());

        stages.write(1, &params(7, 0, 2), b"ab").unwrap();
        stages.write(1, &params(8, 0, 2), b"zz").unwrap();
        assert!(stages.take(1, 7).is_err());
        stages.write(1, &params(9, 0, 1), b"q").unwrap();
        assert_eq!(stages.take(1, 9).unwrap().data, b"q");
    }

    #[test]
    fn a_stage_stops_at_its_limit() {
        let stages = stages(1);
        let error = stages
            .write(1, &params(1, 0, MAX_STAGE + 1), b"a")
            .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        let chunk = vec![0; MAX_CHUNK + 1];
        let error = stages
            .write(1, &params(1, 0, MAX_STAGE), &chunk)
            .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        stages.write(1, &params(1, 0, MAX_STAGE), b"a").unwrap();
    }

    #[test]
    fn the_stage_goes_with_its_connection() {
        let stages = stages(1);
        stages.open(2);
        stages.write(1, &params(1, 0, 1), b"a").unwrap();
        stages.write(2, &params(1, 0, 1), b"b").unwrap();
        stages.close(1);
        assert!(stages.take(1, 1).is_err());
        assert!(stages.write(1, &params(1, 0, 1), b"a").is_err());
        assert_eq!(stages.take(2, 1).unwrap().data, b"b");
    }

    fn staged(bytes: &[u8]) -> Stage {
        let mut stage = Stage::new(1, bytes.len() as u64);
        if !bytes.is_empty() {
            stage.write(0, bytes).unwrap();
        }
        stage
    }

    fn set(json: serde_json::Value) -> SetParams {
        serde_json::from_value(json).unwrap()
    }

    #[test]
    fn set_refuses_a_stage_with_gaps() {
        let mut stage = Stage::new(1, 4);
        stage.write(0, b"ab").unwrap();
        let params = set(serde_json::json!({
            "stage": 1, "text": { "offset": 0, "length": 2 }, "origin": "host"
        }));
        assert_eq!(
            check_set(&params, Some(&stage)).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
        stage.write(2, b"cd").unwrap();
        check_set(&params, Some(&stage)).unwrap();
        assert!(check_set(&params, None).is_err());
    }

    #[test]
    fn set_refuses_ranges_outside_the_stage() {
        let stage = staged(b"abcd");
        for range in [
            serde_json::json!({ "offset": 2, "length": 3 }),
            serde_json::json!({ "offset": u64::MAX, "length": 2 }),
        ] {
            let params = set(serde_json::json!({ "stage": 1, "text": range, "origin": "host" }));
            assert!(check_set(&params, Some(&stage)).is_err(), "{range}");
        }
        let guest = set(serde_json::json!({ "origin": "guest" }));
        assert!(check_set(&guest, None).is_err());
        check_set(&set(serde_json::json!({ "origin": "mac" })), None).unwrap();
    }

    #[test]
    fn set_checks_images_and_files() {
        let png: Vec<u8> = PNG_SIGNATURE.iter().copied().chain([0; 8]).collect();
        let mut bytes = vec![0u8; 16];
        bytes.extend_from_slice(&png);
        let stage = staged(&bytes);
        let image = |length: u64, width: u32| serde_json::json!({ "offset": 0, "length": length, "width": width, "height": 2 });
        let pixels =
            set(serde_json::json!({ "stage": 1, "image": image(16, 2), "origin": "host" }));
        check_set_on(System::Windows, &pixels, Some(&stage)).unwrap();
        let mismatch =
            set(serde_json::json!({ "stage": 1, "image": image(16, 3), "origin": "host" }));
        assert!(check_set_on(System::Windows, &mismatch, Some(&stage)).is_err());
        let wide =
            set(serde_json::json!({ "stage": 1, "image": image(16, 16385), "origin": "host" }));
        assert!(check_set_on(System::Windows, &wide, Some(&stage)).is_err());
        let both = set(serde_json::json!({
            "stage": 1, "image": image(16, 2), "png": { "offset": 16, "length": 16 }, "origin": "mac"
        }));
        check_set_on(System::Windows, &both, Some(&stage)).unwrap();
        let alone = set(
            serde_json::json!({ "stage": 1, "png": { "offset": 16, "length": 16 }, "origin": "mac" }),
        );
        assert!(check_set_on(System::Windows, &alone, Some(&stage)).is_err());
        let not_png = set(serde_json::json!({
            "stage": 1, "image": image(16, 2), "png": { "offset": 0, "length": 16 }, "origin": "mac"
        }));
        assert!(check_set_on(System::Windows, &not_png, Some(&stage)).is_err());

        let files =
            |paths: Vec<String>| set(serde_json::json!({ "files": paths, "origin": "mac" }));
        check_set_on(
            System::Windows,
            &files(vec![
                "C:\\Users\\dat\\a.txt".into(),
                "\\\\server\\share\\b".into(),
            ]),
            None,
        )
        .unwrap();
        for path in ["a.txt", "\\a.txt", "C:a.txt", "C:\\a\nb", "C:\\a\u{7}"] {
            assert!(
                check_set_on(System::Windows, &files(vec![path.into()]), None).is_err(),
                "{path:?}"
            );
        }
        assert!(
            check_set_on(
                System::Windows,
                &files(vec!["C:\\a".into(); MAX_FILES + 1]),
                None
            )
            .is_err()
        );
        assert!(
            check_set_on(
                System::Windows,
                &files(vec!["C:\\a".into(); MAX_FILES]),
                None
            )
            .is_ok()
        );
        let invalid_text = staged(&[0xFF, 0xFE]);
        let text = set(
            serde_json::json!({ "stage": 1, "text": { "offset": 0, "length": 2 }, "origin": "host" }),
        );
        assert!(check_set_on(System::Windows, &text, Some(&invalid_text)).is_err());
    }

    #[test]
    fn linux_shares_text_only() {
        let text = set(serde_json::json!({ "origin": "host" }));
        for method in [
            "clipboard/watch",
            "clipboard/read",
            "clipboard/write",
            "clipboard/set",
        ] {
            assert!(
                refusal(System::Linux, method, Some(&text)).is_none(),
                "{method}"
            );
        }
    }

    #[test]
    fn linux_refuses_images_and_files() {
        for json in [
            serde_json::json!({ "png": { "offset": 0, "length": 8 }, "origin": "host" }),
            serde_json::json!({ "files": ["/tmp/file"], "origin": "host" }),
        ] {
            let params = set(json);
            assert_eq!(
                refusal(System::Linux, "clipboard/set", Some(&params))
                    .unwrap()
                    .code,
                RpcError::UNAVAILABLE
            );
        }
    }

    #[test]
    fn macos_shares_text_images_and_files() {
        for json in [
            serde_json::json!({ "stage": 1, "text": { "offset": 0, "length": 1 }, "origin": "host" }),
            serde_json::json!({ "image": { "offset": 0, "length": 4, "width": 1, "height": 1 }, "origin": "mac" }),
            serde_json::json!({ "files": ["/Users/dat/a"], "origin": "mac" }),
        ] {
            let params = set(json);
            for method in [
                "clipboard/watch",
                "clipboard/read",
                "clipboard/write",
                "clipboard/set",
            ] {
                assert!(refusal(System::MacOS, method, Some(&params)).is_none());
            }
        }
        let files = |paths: &[&str]| set(serde_json::json!({ "files": paths, "origin": "mac" }));
        check_set_on(
            System::MacOS,
            &files(&[
                "/private/var/folders/x/T/OSMates Clipboard/a1/Ghi chú.txt",
                "/Volumes/My Shared Files/b",
            ]),
            None,
        )
        .unwrap();
        for path in ["a.txt", "C:\\a.txt", "/tmp/a\nb", "~/a"] {
            assert!(
                check_set_on(System::MacOS, &files(&[path]), None).is_err(),
                "{path:?}"
            );
        }
        assert!(check_set_on(System::Windows, &files(&["/Users/dat/a"]), None).is_err());
    }

    #[test]
    fn clipboard_methods_refuse_unknown_fields() {
        assert!(
            serde_json::from_value::<WatchParams>(serde_json::json!({ "waitMs": 1, "a": 1 }))
                .is_err()
        );
        assert!(
            serde_json::from_value::<ReadParams>(serde_json::json!({
                "sequence": 1, "part": "text", "offset": 0, "length": 1, "a": 1
            }))
            .is_err()
        );
        assert!(
            serde_json::from_value::<WriteParams>(serde_json::json!({
                "stage": 1, "offset": 0, "total": 1, "a": 1
            }))
            .is_err()
        );
        for json in [
            serde_json::json!({ "origin": "host", "a": 1 }),
            serde_json::json!({ "origin": "host", "text": { "offset": 0, "length": 0, "a": 1 } }),
            serde_json::json!({ "origin": "host", "image": { "offset": 0, "length": 4, "width": 1, "height": 1, "a": 1 } }),
        ] {
            assert!(
                serde_json::from_value::<SetParams>(json.clone()).is_err(),
                "{json}"
            );
        }
        assert!(
            serde_json::from_value::<ReadParams>(serde_json::json!({
                "sequence": 1, "part": "html", "offset": 0, "length": 1
            }))
            .is_err()
        );
        let watch: WatchParams = serde_json::from_value(serde_json::json!({})).unwrap();
        assert_eq!((watch.after, watch.wait_ms), (None, 0));
    }
}
