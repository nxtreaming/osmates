// The Start menu's apps for the apps-only view (ADR-0249 point 5), listed, drawn and opened by the shell thread.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::protocol::RpcError;

#[cfg(any(windows, test))]
mod list;
#[cfg(windows)]
pub mod windows;

#[cfg(windows)]
pub use list::*;

pub const MAX_WAIT_MS: u64 = 10_000;
pub const MAX_ID_UNITS: usize = 512;
pub const ICON_SIDE: u32 = 256;
#[cfg(any(windows, test))]
pub const ICON_BYTES: usize = (ICON_SIDE * ICON_SIDE * 4) as usize;

fn check_id(id: &str) -> Result<(), RpcError> {
    if !(1..=MAX_ID_UNITS).contains(&id.encode_utf16().count()) {
        return Err(RpcError::invalid_params(format!(
            "\"id\" is 1 to {MAX_ID_UNITS} UTF-16 units"
        )));
    }
    Ok(())
}

// SHA-256 in lowercase hexadecimal, as the agent writes digests.
pub fn is_digest(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ListParams {
    #[serde(default)]
    pub after: Option<String>,
    #[serde(default)]
    pub wait_ms: u64,
}

impl ListParams {
    pub fn check(&self) -> Result<(), RpcError> {
        if self.wait_ms > MAX_WAIT_MS {
            return Err(RpcError::invalid_params(format!(
                "a wait lasts at most {MAX_WAIT_MS} ms"
            )));
        }
        if self.after.as_deref().is_some_and(|after| !is_digest(after)) {
            return Err(RpcError::invalid_params(
                "\"after\" is a digest of 64 lowercase hexadecimal digits",
            ));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct IconParams {
    pub id: String,
    pub size: u32,
}

impl IconParams {
    pub fn check(&self) -> Result<(), RpcError> {
        check_id(&self.id)?;
        if self.size != ICON_SIDE {
            return Err(RpcError::invalid_params(format!(
                "an icon is {ICON_SIDE} pixels a side"
            )));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenParams {
    pub id: String,
}

impl OpenParams {
    pub fn check(&self) -> Result<(), RpcError> {
        check_id(&self.id)
    }
}

// The helper may hold a first read 8 seconds past the wait; the agent waits 2 seconds more than its usual exchange.
pub fn list(params: ListParams) -> Result<Value, RpcError> {
    params.check()?;
    #[cfg(windows)]
    {
        let wait = std::time::Duration::from_millis(params.wait_ms + 2_000);
        let (answer, _) = crate::helper::Resident::current()?.call(
            "apps",
            serde_json::to_value(&params)?,
            &[],
            wait,
        )?;
        Ok(answer)
    }
    #[cfg(not(windows))]
    {
        Err(RpcError::unavailable(
            "only a Windows guest lists the apps of its Start menu",
        ))
    }
}

// The pixels go beside the answer, as a file's bytes do.
pub fn icon(params: IconParams) -> Result<(Value, Vec<u8>), RpcError> {
    params.check()?;
    #[cfg(windows)]
    {
        let (answer, pixels) = crate::helper::Resident::current()?.call(
            "icon",
            serde_json::to_value(&params)?,
            &[],
            std::time::Duration::from_secs(5),
        )?;
        if pixels.len() != ICON_BYTES {
            return Err(RpcError::failed(format!(
                "the session helper drew an icon of {} bytes",
                pixels.len()
            )));
        }
        Ok((answer, pixels))
    }
    #[cfg(not(windows))]
    {
        Err(RpcError::unavailable(
            "only a Windows guest draws the icons of its apps",
        ))
    }
}

// An app opens on the person's desktop, not behind the lock screen or the elevation prompt.
pub fn open(params: OpenParams) -> Result<(), RpcError> {
    params.check()?;
    #[cfg(windows)]
    {
        crate::session::require_unlocked()?;
        crate::session::require_user_desktop()?;
        crate::helper::Resident::current()?.call(
            "open",
            serde_json::to_value(&params)?,
            &[],
            std::time::Duration::from_secs(10),
        )?;
        Ok(())
    }
    #[cfg(not(windows))]
    {
        Err(RpcError::unavailable("only a Windows guest opens its apps"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const DIGEST: &str = "d56f6359d240f69e4164425b599d08869574fc013b9e5727951048914db12c5b";

    #[test]
    fn a_list_waits_ten_seconds_at_most_after_a_digest() {
        let list = |value| serde_json::from_value::<ListParams>(value).unwrap().check();
        assert!(list(json!({})).is_ok());
        assert!(list(json!({ "after": DIGEST, "waitMs": MAX_WAIT_MS })).is_ok());
        for refused in [
            json!({ "waitMs": MAX_WAIT_MS + 1 }),
            json!({ "after": DIGEST.to_uppercase() }),
            json!({ "after": &DIGEST[1..] }),
            json!({ "after": "" }),
        ] {
            assert_eq!(list(refused).unwrap_err().code, RpcError::INVALID_PARAMS);
        }
        assert!(serde_json::from_value::<ListParams>(json!({ "after": DIGEST, "z": 1 })).is_err());
    }

    #[test]
    fn an_icon_is_of_one_id_at_256_pixels() {
        let icon = |value| serde_json::from_value::<IconParams>(value).unwrap().check();
        assert!(
            icon(json!({ "id": "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", "size": 256 }))
                .is_ok()
        );
        assert!(icon(json!({ "id": "a".repeat(512), "size": 256 })).is_ok());
        for refused in [
            json!({ "id": "", "size": 256 }),
            json!({ "id": "a".repeat(513), "size": 256 }),
            json!({ "id": "a", "size": 128 }),
        ] {
            assert_eq!(icon(refused).unwrap_err().code, RpcError::INVALID_PARAMS);
        }
        assert!(serde_json::from_value::<IconParams>(json!({ "id": "a" })).is_err());
        let open = |value| serde_json::from_value::<OpenParams>(value).unwrap().check();
        assert!(open(json!({ "id": r"{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\cmd.exe" })).is_ok());
        assert!(open(json!({ "id": "" })).is_err());
        assert!(
            serde_json::from_value::<OpenParams>(json!({ "id": "a", "verb": "runas" })).is_err()
        );
        assert_eq!(ICON_BYTES, 262_144);
    }

    #[cfg(not(windows))]
    #[test]
    fn only_windows_lists_draws_and_opens_apps() {
        let id = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App".to_string();
        assert_eq!(
            list(ListParams {
                after: None,
                wait_ms: 0
            })
            .unwrap_err()
            .code,
            RpcError::UNAVAILABLE
        );
        assert_eq!(
            icon(IconParams {
                id: id.clone(),
                size: ICON_SIDE
            })
            .unwrap_err()
            .code,
            RpcError::UNAVAILABLE
        );
        assert_eq!(
            open(OpenParams { id }).unwrap_err().code,
            RpcError::UNAVAILABLE
        );
    }
}
