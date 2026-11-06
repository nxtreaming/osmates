// The login screen helper's wire, checked as guest data (ADR-0145, ADR-0115).

use serde::{Deserialize, Serialize};

use crate::helper_wire::Reply;
use crate::protocol::RpcError;

pub const MAX_WAIT_MS: u32 = 10_000;

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Params {
    pub wait_ms: u32,
}

impl Params {
    pub fn check(self) -> Result<Params, RpcError> {
        if self.wait_ms > MAX_WAIT_MS {
            return Err(RpcError::invalid_params(format!(
                "waitMs is at most {MAX_WAIT_MS}"
            )));
        }
        Ok(self)
    }
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Focus {
    PasswordBox,
    OtherControl,
    Nothing,
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Answer {
    pub focus: Focus,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct NoParams {}

// The helper runs as LocalSystem, so this is all it takes; a user's helper refuses it as a method it does not know.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(
    tag = "method",
    content = "params",
    rename_all = "lowercase",
    deny_unknown_fields
)]
pub enum Request {
    Focus(Params),
    Keyboard(NoParams),
}

// In the helper.
pub fn request(json: &[u8]) -> Result<Request, RpcError> {
    match serde_json::from_slice(json)? {
        Request::Focus(params) => params.check().map(Request::Focus),
        keyboard @ Request::Keyboard(_) => Ok(keyboard),
    }
}

// In the agent: the helper's result, which the caller reads as its own answer.
fn result(json: &[u8]) -> Result<serde_json::Value, RpcError> {
    let reply: Reply = serde_json::from_slice(json)?;
    if let Some(error) = reply.error {
        return Err(error.into());
    }
    reply.result.ok_or_else(|| {
        RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the login screen's helper sent no result",
        )
    })
}

// The layout, which keyboard/layout's caller checks as it does a session helper's.
pub fn keyboard_reply(json: &[u8]) -> Result<serde_json::Value, RpcError> {
    result(json)
}

pub fn reply(json: &[u8]) -> Result<Focus, RpcError> {
    let result = result(json)?;
    serde_json::from_value::<Answer>(result)
        .map(|answer| answer.focus)
        .map_err(|_| {
            RpcError::new(
                RpcError::INTERNAL_ERROR,
                "the login screen's helper answered something else",
            )
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn bytes(value: serde_json::Value) -> Vec<u8> {
        serde_json::to_vec(&value).unwrap()
    }

    #[test]
    fn login_focus_takes_waits_of_at_most_ten_seconds() {
        let params = |value: serde_json::Value| {
            serde_json::from_value::<Params>(value)
                .map_err(RpcError::from)
                .and_then(Params::check)
        };
        assert_eq!(params(json!({ "waitMs": 0 })), Ok(Params { wait_ms: 0 }));
        assert_eq!(
            params(json!({ "waitMs": 10000 })),
            Ok(Params { wait_ms: 10000 })
        );
        for refused in [
            json!({ "waitMs": 10001 }),
            json!({}),
            json!({ "waitMs": -1 }),
            json!({ "waitMs": 3000, "user": "dat" }),
        ] {
            assert_eq!(
                params(refused.clone()).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{refused}"
            );
        }
        assert_eq!(
            serde_json::to_value(Answer {
                focus: Focus::OtherControl
            })
            .unwrap(),
            json!({ "focus": "otherControl" })
        );
    }

    #[test]
    fn the_helper_takes_the_focus_and_the_keyboard_alone() {
        let focus = Request::Focus(Params { wait_ms: 3000 });
        assert_eq!(
            serde_json::to_value(focus).unwrap(),
            json!({ "method": "focus", "params": { "waitMs": 3000 } })
        );
        assert_eq!(request(&serde_json::to_vec(&focus).unwrap()), Ok(focus));
        let keyboard = Request::Keyboard(NoParams {});
        assert_eq!(
            serde_json::to_value(keyboard).unwrap(),
            json!({ "method": "keyboard", "params": {} })
        );
        assert_eq!(
            request(&serde_json::to_vec(&keyboard).unwrap()),
            Ok(keyboard)
        );
        for refused in [
            json!({ "method": "focus", "params": { "waitMs": 10001 } }),
            json!({ "method": "focus", "params": { "waitMs": 3000, "x": 1 } }),
            json!({ "method": "focus" }),
            json!({ "method": "keyboard", "params": { "layout": "0000040C" } }),
            json!({ "method": "keyboard" }),
            json!({ "method": "done" }),
            json!({ "method": "display", "params": { "width": 1920, "height": 1200, "scale": 1 } }),
            json!({ "id": 1, "method": "focus", "params": { "waitMs": 3000 } }),
        ] {
            assert_eq!(
                request(&bytes(refused.clone())).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{refused}"
            );
        }
        assert_eq!(request(b"{").unwrap_err().code, RpcError::INVALID_PARAMS);
    }

    #[test]
    fn the_login_screens_answer_is_checked() {
        for (focus, expected) in [
            ("passwordBox", Focus::PasswordBox),
            ("otherControl", Focus::OtherControl),
            ("nothing", Focus::Nothing),
        ] {
            assert_eq!(
                reply(&bytes(json!({ "result": { "focus": focus } }))),
                Ok(expected)
            );
        }
        for wrong in [
            json!({ "result": { "focus": "PasswordBox" } }),
            json!({ "result": { "focus": "passwordBox", "name": "Password" } }),
            json!({ "result": {} }),
            json!({}),
        ] {
            assert_eq!(
                reply(&bytes(wrong.clone())).unwrap_err().code,
                RpcError::INTERNAL_ERROR,
                "{wrong}"
            );
        }
        let failed = json!({ "error": { "code": -32000, "message": "UI Automation" } });
        assert_eq!(
            reply(&bytes(failed.clone())).unwrap_err().code,
            RpcError::SYSTEM_ERROR
        );
        assert_eq!(
            keyboard_reply(&bytes(failed)).unwrap_err().code,
            RpcError::SYSTEM_ERROR
        );
        let layout = json!({ "layout": "040C0409", "source": "system", "keys": [] });
        assert_eq!(
            keyboard_reply(&bytes(json!({ "result": layout.clone() }))),
            Ok(layout)
        );
        assert_eq!(
            keyboard_reply(&bytes(json!({}))).unwrap_err().code,
            RpcError::INTERNAL_ERROR
        );
    }
}
