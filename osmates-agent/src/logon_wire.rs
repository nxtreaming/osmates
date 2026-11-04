// The login screen's helper's wire: one request and one answer, which the agent checks as guest data (ADR-0145).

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

// The helper runs as LocalSystem, so this is all it takes; a user's helper refuses it as a method it does not know.
#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(
    tag = "method",
    content = "params",
    rename_all = "lowercase",
    deny_unknown_fields
)]
pub enum Request {
    Focus(Params),
}

// In the helper.
pub fn request(json: &[u8]) -> Result<Params, RpcError> {
    let Request::Focus(params) = serde_json::from_slice(json)?;
    params.check()
}

// In the agent.
pub fn reply(json: &[u8]) -> Result<Focus, RpcError> {
    let reply: Reply = serde_json::from_slice(json)?;
    if let Some(error) = reply.error {
        return Err(error.into());
    }
    let result = reply.result.ok_or_else(|| {
        RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the login screen's helper sent no result",
        )
    })?;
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
    fn the_helper_takes_the_focus_alone() {
        let focus = Request::Focus(Params { wait_ms: 3000 });
        assert_eq!(
            serde_json::to_value(&focus).unwrap(),
            json!({ "method": "focus", "params": { "waitMs": 3000 } })
        );
        assert_eq!(
            request(&serde_json::to_vec(&focus).unwrap()),
            Ok(Params { wait_ms: 3000 })
        );
        for refused in [
            json!({ "method": "focus", "params": { "waitMs": 10001 } }),
            json!({ "method": "focus", "params": { "waitMs": 3000, "x": 1 } }),
            json!({ "method": "focus" }),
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
            reply(&bytes(failed)).unwrap_err().code,
            RpcError::SYSTEM_ERROR
        );
    }
}
