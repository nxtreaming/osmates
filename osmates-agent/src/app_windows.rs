// The person's desktop windows for the apps-only view (ADR-0249), read, ordered and acted on by the resident helper.

use std::collections::HashSet;
use std::ops::RangeInclusive;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::protocol::RpcError;

#[cfg(any(windows, test))]
pub mod list;
#[cfg(windows)]
pub mod windows;

#[cfg(windows)]
pub use list::*;

pub const MAX_WAIT_MS: u64 = 10_000;
pub const MAX_ORDER: usize = 128;
// What no Windows coordinate passes either way.
pub const COORDINATES: RangeInclusive<i32> = -32_767..=32_767;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Frame {
    pub left: i32,
    pub top: i32,
    pub right: i32,
    pub bottom: i32,
}

impl Frame {
    pub fn is_empty(&self) -> bool {
        self.right <= self.left || self.bottom <= self.top
    }

    pub fn in_range(&self) -> bool {
        [self.left, self.top, self.right, self.bottom]
            .iter()
            .all(|coordinate| COORDINATES.contains(coordinate))
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WatchParams {
    #[serde(default)]
    pub after: Option<u64>,
    #[serde(default)]
    pub wait_ms: u64,
}

impl WatchParams {
    pub fn check(&self) -> Result<(), RpcError> {
        if self.wait_ms > MAX_WAIT_MS {
            return Err(RpcError::invalid_params(format!(
                "a wait lasts at most {MAX_WAIT_MS} ms"
            )));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ArrangeParams {
    pub order: Vec<u64>,
}

impl ArrangeParams {
    pub fn check(&self) -> Result<(), RpcError> {
        let mut seen = HashSet::new();
        if !(1..=MAX_ORDER).contains(&self.order.len())
            || self
                .order
                .iter()
                .any(|handle| *handle == 0 || !seen.insert(*handle))
        {
            return Err(RpcError::invalid_params(format!(
                "\"order\" names 1 to {MAX_ORDER} different windows"
            )));
        }
        Ok(())
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Action {
    Focus,
    Place,
    Minimize,
    Restore,
    Maximize,
    Close,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct ActParams {
    pub handle: u64,
    pub action: Action,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub outer: Option<Frame>,
}

impl ActParams {
    pub fn check(&self) -> Result<(), RpcError> {
        if self.handle == 0 {
            return Err(RpcError::invalid_params("\"handle\" names a window"));
        }
        match (self.action, self.outer) {
            (Action::Place, Some(outer)) if !outer.is_empty() && outer.in_range() => Ok(()),
            (Action::Place, _) => Err(RpcError::invalid_params(
                "\"place\" takes an \"outer\" frame on the screen",
            )),
            (_, Some(_)) => Err(RpcError::invalid_params(
                "only \"place\" takes an \"outer\" frame",
            )),
            (_, None) => Ok(()),
        }
    }
}

// The helper holds the call up to the wait, and the agent 2 seconds more.
pub fn watch(params: WatchParams) -> Result<Value, RpcError> {
    params.check()?;
    #[cfg(windows)]
    {
        let wait = std::time::Duration::from_millis(params.wait_ms + 2_000);
        ask("windows", &params, wait)
    }
    #[cfg(not(windows))]
    {
        Err(RpcError::unavailable(
            "only a Windows guest lists the windows of its desktop",
        ))
    }
}

pub fn arrange(params: ArrangeParams) -> Result<Value, RpcError> {
    params.check()?;
    #[cfg(windows)]
    {
        ask("arrange", &params, std::time::Duration::ZERO)
    }
    #[cfg(not(windows))]
    {
        Err(RpcError::unavailable(
            "only a Windows guest orders its windows",
        ))
    }
}

pub fn act(params: ActParams) -> Result<Value, RpcError> {
    params.check()?;
    #[cfg(windows)]
    {
        ask("window", &params, std::time::Duration::ZERO)
    }
    #[cfg(not(windows))]
    {
        Err(RpcError::unavailable(
            "only a Windows guest acts on its windows",
        ))
    }
}

#[cfg(windows)]
fn ask(
    method: &str,
    params: &impl Serialize,
    wait: std::time::Duration,
) -> Result<Value, RpcError> {
    crate::session::require_unlocked()?;
    crate::session::require_user_desktop()?;
    let (answer, _) = crate::helper::Resident::current()?.call(
        method,
        serde_json::to_value(params)?,
        &[],
        wait,
    )?;
    Ok(answer)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn a_watch_takes_a_generation_and_a_wait_of_ten_seconds_at_most() {
        let params: WatchParams =
            serde_json::from_value(json!({ "after": 7, "waitMs": MAX_WAIT_MS })).unwrap();
        assert!(params.check().is_ok());
        let none: WatchParams = serde_json::from_value(json!({})).unwrap();
        assert!(none.check().is_ok());
        let long: WatchParams =
            serde_json::from_value(json!({ "waitMs": MAX_WAIT_MS + 1 })).unwrap();
        assert_eq!(long.check().unwrap_err().code, RpcError::INVALID_PARAMS);
        for gone in [json!({ "process": "Notepad.exe" }), json!({ "pid": 4 })] {
            assert!(serde_json::from_value::<WatchParams>(gone).is_err());
        }
    }

    #[test]
    fn an_order_names_one_to_128_different_windows() {
        let order = |order: Vec<u64>| ArrangeParams { order }.check();
        assert!(order(vec![3, 1, 2]).is_ok());
        assert!(order((1..=128).collect()).is_ok());
        for refused in [vec![], (1..=129).collect(), vec![1, 0], vec![1, 2, 1]] {
            assert_eq!(order(refused).unwrap_err().code, RpcError::INVALID_PARAMS);
        }
        assert!(serde_json::from_value::<ArrangeParams>(json!({ "order": [1], "z": 0 })).is_err());
    }

    #[test]
    fn only_place_takes_an_outer_frame_on_the_screen() {
        let act = |value: Value| serde_json::from_value::<ActParams>(value).unwrap().check();
        let outer = json!({ "left": 92, "top": 80, "right": 1308, "bottom": 908 });
        assert!(act(json!({ "handle": 1, "action": "place", "outer": outer })).is_ok());
        for action in ["focus", "minimize", "restore", "maximize", "close"] {
            assert!(
                act(json!({ "handle": 1, "action": action })).is_ok(),
                "{action}"
            );
            assert!(
                act(json!({ "handle": 1, "action": action, "outer": outer })).is_err(),
                "{action}"
            );
        }
        let place = |left: i32, right: i32| {
            let outer = json!({ "left": left, "top": 0, "right": right, "bottom": 9 });
            json!({ "handle": 1, "action": "place", "outer": outer })
        };
        for refused in [
            json!({ "handle": 1, "action": "place" }),
            json!({ "handle": 0, "action": "focus" }),
            place(9, 9),
            place(-32768, 9),
        ] {
            assert_eq!(act(refused).unwrap_err().code, RpcError::INVALID_PARAMS);
        }
        let mut extra = place(0, 9);
        extra["outer"]["z"] = json!(0);
        for refused in [json!({ "handle": 1, "action": "hide" }), extra] {
            assert!(serde_json::from_value::<ActParams>(refused).is_err());
        }
    }

    #[cfg(not(windows))]
    #[test]
    fn only_windows_lists_orders_and_acts_on_windows() {
        let watch = watch(WatchParams {
            after: None,
            wait_ms: 0,
        });
        let arrange = arrange(ArrangeParams { order: vec![1] });
        let act = act(ActParams {
            handle: 1,
            action: Action::Focus,
            outer: None,
        });
        for outcome in [watch, arrange, act] {
            assert_eq!(outcome.unwrap_err().code, RpcError::UNAVAILABLE);
        }
    }
}
