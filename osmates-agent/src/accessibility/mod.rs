// The controls of the user's windows, through the session helper: UI Automation in Windows (ADR-0058) and AX in macOS
// (ADR-0081). `accessibility/tree` lists them in one flat preorder array, each with a ref; `accessibility/act` acts on
// a ref.

#[cfg(any(target_os = "macos", test))]
pub mod ax;
#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(any(windows, target_os = "macos", test))]
pub mod queue;
#[cfg(any(windows, target_os = "macos", test))]
pub mod refs;
#[cfg(any(windows, test))]
pub mod uia;
#[cfg(any(windows, target_os = "macos", test))]
pub mod walk;
#[cfg(windows)]
pub mod windows;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::protocol::RpcError;

pub const MAX_DEPTH: u32 = 100;
pub const MAX_ELEMENTS: u32 = 2000;
pub const TIMEOUTS_MS: std::ops::RangeInclusive<u64> = 500..=20_000;
pub const MAX_SET_VALUE: usize = 256 * 1024;
const DEFAULT_DEPTH: u32 = 30;
const DEFAULT_ELEMENTS: u32 = 500;
const DEFAULT_TIMEOUT_MS: u64 = 5000;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Scope {
    #[default]
    Focused,
    Screen,
    Element,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct TreeParams {
    #[serde(default)]
    pub scope: Scope,
    #[serde(default, rename = "ref", skip_serializing_if = "Option::is_none")]
    pub reference: Option<String>,
    #[serde(default = "default_depth")]
    pub max_depth: u32,
    #[serde(default = "default_elements")]
    pub max_elements: u32,
    #[serde(default)]
    pub offscreen: bool,
    #[serde(default = "default_timeout")]
    pub timeout_ms: u64,
    // The worker's, renewed at each connection and each restore of the machine's memory.
    pub epoch: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Action {
    Invoke,
    Toggle,
    Expand,
    Collapse,
    Select,
    SetValue,
    Focus,
    ScrollIntoView,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ActParams {
    #[serde(rename = "ref")]
    pub reference: String,
    pub action: Action,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub value: Option<String>,
    #[serde(default = "default_timeout")]
    pub timeout_ms: u64,
    pub epoch: String,
}

fn default_depth() -> u32 {
    DEFAULT_DEPTH
}

fn default_elements() -> u32 {
    DEFAULT_ELEMENTS
}

fn default_timeout() -> u64 {
    DEFAULT_TIMEOUT_MS
}

// Five lowercase letters, the helper's tag, and a number.
pub fn is_ref(text: &str) -> bool {
    let bytes = text.as_bytes();
    (6..=15).contains(&bytes.len())
        && bytes[..5].iter().all(u8::is_ascii_lowercase)
        && bytes[5..].iter().all(u8::is_ascii_digit)
}

fn check_epoch(epoch: &str) -> Result<u64, RpcError> {
    if epoch.len() != 16 || !epoch.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return Err(RpcError::invalid_params("epoch is 16 hex digits"));
    }
    u64::from_str_radix(epoch, 16).map_err(|_| RpcError::invalid_params("epoch is 16 hex digits"))
}

fn check_timeout(timeout_ms: u64) -> Result<(), RpcError> {
    if !TIMEOUTS_MS.contains(&timeout_ms) {
        return Err(RpcError::invalid_params(format!(
            "timeoutMs is {} to {}",
            TIMEOUTS_MS.start(),
            TIMEOUTS_MS.end()
        )));
    }
    Ok(())
}

fn check_ref(reference: &str) -> Result<(), RpcError> {
    if !is_ref(reference) {
        return Err(RpcError::invalid_params(format!(
            "{reference:?} is not a ref: five lowercase letters and a number"
        )));
    }
    Ok(())
}

impl TreeParams {
    pub fn check(&self) -> Result<u64, RpcError> {
        if !(1..=MAX_DEPTH).contains(&self.max_depth) {
            return Err(RpcError::invalid_params(format!(
                "maxDepth is 1 to {MAX_DEPTH}"
            )));
        }
        if !(1..=MAX_ELEMENTS).contains(&self.max_elements) {
            return Err(RpcError::invalid_params(format!(
                "maxElements is 1 to {MAX_ELEMENTS}"
            )));
        }
        check_timeout(self.timeout_ms)?;
        match (&self.scope, &self.reference) {
            (Scope::Element, Some(reference)) => check_ref(reference)?,
            (Scope::Element, None) => {
                return Err(RpcError::invalid_params("scope element takes a ref"));
            }
            (_, Some(_)) => {
                return Err(RpcError::invalid_params("a ref goes with scope element"));
            }
            (_, None) => {}
        }
        check_epoch(&self.epoch)
    }
}

impl ActParams {
    pub fn check(&self) -> Result<u64, RpcError> {
        check_ref(&self.reference)?;
        check_timeout(self.timeout_ms)?;
        match (self.action, &self.value) {
            (Action::SetValue, None) => {
                return Err(RpcError::invalid_params("setValue takes a value"));
            }
            (Action::SetValue, Some(value)) if value.len() > MAX_SET_VALUE => {
                return Err(RpcError::invalid_params(format!(
                    "a value is at most {MAX_SET_VALUE} bytes"
                )));
            }
            (Action::SetValue, Some(_)) => {}
            (_, Some(_)) => {
                return Err(RpcError::invalid_params("only setValue takes a value"));
            }
            (_, None) => {}
        }
        check_epoch(&self.epoch)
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

// Linux reads AT-SPI in LX-05, with the same two methods.
pub fn refusal(system: System) -> Option<RpcError> {
    match system {
        System::Windows | System::MacOS => None,
        System::Linux => Some(RpcError::unavailable(
            "the agent cannot read the accessibility tree in Linux guests",
        )),
    }
}

pub fn tree(params: TreeParams) -> Result<Value, RpcError> {
    params.check()?;
    if let Some(refused) = refusal(SYSTEM) {
        return Err(refused);
    }
    #[cfg(any(windows, target_os = "macos"))]
    {
        let timeout = params.timeout_ms;
        ask("tree", serde_json::to_value(&params)?, timeout)
    }
    #[cfg(target_os = "linux")]
    unreachable!("Linux's agent does not read the accessibility tree")
}

pub fn act(params: ActParams) -> Result<Value, RpcError> {
    params.check()?;
    if let Some(refused) = refusal(SYSTEM) {
        return Err(refused);
    }
    #[cfg(any(windows, target_os = "macos"))]
    {
        let timeout = params.timeout_ms;
        ask("act", serde_json::to_value(&params)?, timeout)
    }
    #[cfg(target_os = "linux")]
    unreachable!("Linux's agent does not act on accessibility elements")
}

// A lock or a prompt keeps the refs the helper holds: in Windows the request answers -32008 before it reaches the
// helper, and in macOS the helper answers it, since no public API tells a daemon the screen is locked.
#[cfg(windows)]
fn ask(method: &str, params: Value, timeout_ms: u64) -> Result<Value, RpcError> {
    crate::session::require_unlocked()?;
    crate::session::require_user_desktop()?;
    let wait = helper_wait(timeout_ms);
    match crate::helper::Resident::current()?.call(method, params, &[], wait) {
        Ok((result, _)) => Ok(result),
        Err(error) if error.code == RpcError::SYSTEM_ERROR => {
            crate::session::require_unlocked()?;
            crate::session::require_user_desktop()?;
            Err(error)
        }
        Err(error) => Err(error),
    }
}

#[cfg(target_os = "macos")]
fn ask(method: &str, params: Value, timeout_ms: u64) -> Result<Value, RpcError> {
    let wait = helper_wait(timeout_ms);
    let (result, _) = crate::helper::Resident::current(wait)?.call(method, params, &[], wait)?;
    Ok(result)
}

#[cfg(any(windows, target_os = "macos"))]
fn helper_wait(timeout_ms: u64) -> std::time::Duration {
    std::time::Duration::from_millis(timeout_ms) + std::time::Duration::from_secs(3)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn tree_params(json: Value) -> Result<TreeParams, RpcError> {
        let params: TreeParams = serde_json::from_value(json)?;
        params.check()?;
        Ok(params)
    }

    fn act_params(json: Value) -> Result<ActParams, RpcError> {
        let params: ActParams = serde_json::from_value(json)?;
        params.check()?;
        Ok(params)
    }

    const EPOCH: &str = "00ff00ff00ff00ff";

    #[test]
    fn tree_params_have_defaults_and_bounds() {
        let params = tree_params(json!({ "epoch": EPOCH })).unwrap();
        assert_eq!(
            params,
            TreeParams {
                scope: Scope::Focused,
                reference: None,
                max_depth: 30,
                max_elements: 500,
                offscreen: false,
                timeout_ms: 5000,
                epoch: EPOCH.into(),
            }
        );
        for wrong in [
            json!({ "epoch": EPOCH, "maxDepth": 0 }),
            json!({ "epoch": EPOCH, "maxDepth": 101 }),
            json!({ "epoch": EPOCH, "maxElements": 0 }),
            json!({ "epoch": EPOCH, "maxElements": 2001 }),
            json!({ "epoch": EPOCH, "timeoutMs": 499 }),
            json!({ "epoch": EPOCH, "timeoutMs": 20001 }),
            json!({ "epoch": EPOCH, "scope": "element" }),
            json!({ "epoch": EPOCH, "scope": "element", "ref": "abc1" }),
            json!({ "epoch": EPOCH, "scope": "screen", "ref": "kqzxw41" }),
            json!({ "epoch": EPOCH, "ref": "kqzxw41" }),
            json!({ "epoch": "00ff" }),
            json!({ "epoch": "00ff00ff00ff00fg" }),
            json!({}),
            json!({ "epoch": EPOCH, "scope": "window" }),
            json!({ "epoch": EPOCH, "depth": 3 }),
        ] {
            assert_eq!(
                tree_params(wrong.clone()).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{wrong}"
            );
        }
        let element =
            tree_params(json!({ "epoch": EPOCH, "scope": "element", "ref": "kqzxw41" })).unwrap();
        assert_eq!(element.reference.as_deref(), Some("kqzxw41"));
        assert_eq!(check_epoch(EPOCH).unwrap(), 0x00ff_00ff_00ff_00ff);
    }

    #[test]
    fn act_params_take_a_value_only_for_set_value() {
        let params = act_params(
            json!({ "ref": "kqzxw41", "action": "setValue", "value": "Xin chào", "epoch": EPOCH }),
        )
        .unwrap();
        assert_eq!(params.action, Action::SetValue);
        assert_eq!(params.timeout_ms, 5000);
        assert!(
            act_params(json!({ "ref": "kqzxw41", "action": "scrollIntoView", "epoch": EPOCH }))
                .is_ok()
        );
        let long = "x".repeat(MAX_SET_VALUE + 1);
        for wrong in [
            json!({ "ref": "kqzxw41", "action": "setValue", "epoch": EPOCH }),
            json!({ "ref": "kqzxw41", "action": "invoke", "value": "x", "epoch": EPOCH }),
            json!({ "ref": "kqzxw41", "action": "setValue", "value": long, "epoch": EPOCH }),
            json!({ "ref": "KQZXW41", "action": "invoke", "epoch": EPOCH }),
            json!({ "ref": "kqzxw", "action": "invoke", "epoch": EPOCH }),
            json!({ "ref": "kqzxw41", "action": "press", "epoch": EPOCH }),
            json!({ "ref": "kqzxw41", "action": "invoke" }),
            json!({ "ref": "kqzxw41", "action": "invoke", "epoch": EPOCH, "x": 1 }),
            json!({ "ref": "kqzxw41", "action": "invoke", "epoch": EPOCH, "timeoutMs": 100 }),
        ] {
            assert_eq!(
                act_params(wrong.clone()).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{wrong}"
            );
        }
    }

    #[test]
    fn refs_are_a_tag_and_a_number() {
        assert!(is_ref("kqzxw41"));
        assert!(is_ref("abcde1234567890"));
        for wrong in [
            "kqzxw",
            "kqzx41",
            "kqzxW41",
            "kqzxw4a",
            "kqzxw12345678901",
            "kqzxw-1",
        ] {
            assert!(!is_ref(wrong), "{wrong}");
        }
    }

    #[test]
    fn linux_cannot_read_the_tree() {
        assert!(refusal(System::Windows).is_none());
        assert!(refusal(System::MacOS).is_none());
        let linux = refusal(System::Linux).unwrap();
        assert_eq!(linux.code, RpcError::UNAVAILABLE);
        assert_eq!(
            linux.message,
            "the agent cannot read the accessibility tree in Linux guests"
        );
    }
}
