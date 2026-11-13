// One app's top-level windows for the app window spike (ADR-0202), read and long-polled by the resident helper.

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
const MAX_IMAGE_NAME: usize = 260;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WatchParams {
    #[serde(default)]
    pub process: Option<String>,
    #[serde(default)]
    pub pid: Option<u32>,
    #[serde(default)]
    pub after: Option<u64>,
    #[serde(default)]
    pub wait_ms: u64,
}

impl WatchParams {
    pub fn check(&self) -> Result<(), RpcError> {
        match (&self.process, self.pid) {
            (Some(_), Some(_)) | (None, None) => {
                return Err(RpcError::invalid_params(
                    "name exactly one of \"process\" and \"pid\"",
                ));
            }
            (Some(name), None) => {
                let units = name.encode_utf16().count();
                if units == 0 || units > MAX_IMAGE_NAME || name.contains(['\\', '/']) {
                    return Err(RpcError::invalid_params(
                        "\"process\" is an image name of 1 to 260 characters without a folder",
                    ));
                }
            }
            (None, Some(_)) => {}
        }
        if self.wait_ms > MAX_WAIT_MS {
            return Err(RpcError::invalid_params(format!(
                "a wait lasts at most {MAX_WAIT_MS} ms"
            )));
        }
        Ok(())
    }
}

// The helper holds the call up to the wait, and the agent 2 seconds more.
pub fn watch(params: WatchParams) -> Result<Value, RpcError> {
    params.check()?;
    #[cfg(windows)]
    {
        crate::session::require_unlocked()?;
        crate::session::require_user_desktop()?;
        let wait = std::time::Duration::from_millis(params.wait_ms + 2_000);
        let (answer, _) = crate::helper::Resident::current()?.call(
            "windows",
            serde_json::to_value(&params)?,
            &[],
            wait,
        )?;
        Ok(answer)
    }
    #[cfg(not(windows))]
    {
        Err(RpcError::unavailable(
            "only a Windows guest lists an app's windows",
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn params(process: &str) -> WatchParams {
        WatchParams {
            process: Some(process.into()),
            pid: None,
            after: None,
            wait_ms: 0,
        }
    }

    #[test]
    fn params_take_one_of_process_or_pid() {
        let both: WatchParams =
            serde_json::from_value(json!({ "process": "Notepad.exe", "pid": 4 })).unwrap();
        assert_eq!(both.check().unwrap_err().code, RpcError::INVALID_PARAMS);
        let neither: WatchParams = serde_json::from_value(json!({ "waitMs": 0 })).unwrap();
        assert_eq!(neither.check().unwrap_err().code, RpcError::INVALID_PARAMS);
        let empty: WatchParams = serde_json::from_value(json!({ "process": "" })).unwrap();
        assert!(empty.check().is_err());
        let long: WatchParams =
            serde_json::from_value(json!({ "process": "a".repeat(261) })).unwrap();
        assert!(long.check().is_err());
        let pid: WatchParams =
            serde_json::from_value(json!({ "pid": 4, "after": 7, "waitMs": 5000 })).unwrap();
        assert!(pid.check().is_ok());
        assert!(
            serde_json::from_value::<WatchParams>(json!({ "pid": 4, "windows": true })).is_err()
        );
    }

    #[test]
    fn wait_is_at_most_ten_seconds() {
        let mut params = params("Notepad.exe");
        params.wait_ms = MAX_WAIT_MS;
        assert!(params.check().is_ok());
        params.wait_ms = MAX_WAIT_MS + 1;
        assert_eq!(params.check().unwrap_err().code, RpcError::INVALID_PARAMS);
    }

    #[cfg(not(windows))]
    #[test]
    fn only_windows_lists_windows() {
        let error = watch(params("Notepad.exe")).unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
    }
}
