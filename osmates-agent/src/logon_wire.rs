// The login screen helper's wire, checked as guest data (ADR-0145, ADR-0115, ADR-0190).

use std::ops::RangeInclusive;

use serde::{Deserialize, Serialize};

use crate::helper_wire::Reply;
use crate::protocol::RpcError;

pub const MAX_WAIT_MS: u32 = 10_000;

// display/set's sizes in Windows, which the agent checks before either helper gets them.
pub const WIDTHS: RangeInclusive<u32> = 640..=8192;
pub const HEIGHTS: RangeInclusive<u32> = 480..=8192;
// 100% to 500%, what LogPixels can ask for.
pub const DPIS: RangeInclusive<u32> = 96..=480;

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

// The mode alone: the login screen and the prompts keep their own scale, and the user's helper writes the user's.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Mode {
    pub width: u32,
    pub height: u32,
}

impl Mode {
    pub fn check(self) -> Result<Mode, RpcError> {
        if WIDTHS.contains(&self.width) && HEIGHTS.contains(&self.height) {
            return Ok(self);
        }
        Err(RpcError::invalid_params(format!(
            "a display is {} to {} pixels wide and {} to {} high, not {} x {}",
            WIDTHS.start(),
            WIDTHS.end(),
            HEIGHTS.start(),
            HEIGHTS.end(),
            self.width,
            self.height
        )))
    }
}

// The mode Windows shows and the system DPI of the helper's session.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Shown {
    pub width: u32,
    pub height: u32,
    pub dpi: u32,
}

// The helper runs as LocalSystem, so this is all it takes; a user's helper refuses it as a method it does not know,
// or for the display, as params without a scale.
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
    Display(Mode),
}

// In the helper.
pub fn request(json: &[u8]) -> Result<Request, RpcError> {
    match serde_json::from_slice(json)? {
        Request::Focus(params) => params.check().map(Request::Focus),
        keyboard @ Request::Keyboard(_) => Ok(keyboard),
        Request::Display(mode) => mode.check().map(Request::Display),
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
        .map_err(|_| answered_something_else())
}

// The helper is guest code too: it answers with the mode it was asked for, at a DPI Windows can have.
pub fn display_reply(json: &[u8], asked: &Mode) -> Result<Shown, RpcError> {
    let shown: Shown =
        serde_json::from_value(result(json)?).map_err(|_| answered_something_else())?;
    if (shown.width, shown.height) != (asked.width, asked.height) || !DPIS.contains(&shown.dpi) {
        return Err(RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the login screen's helper answered with another display",
        ));
    }
    Ok(shown)
}

fn answered_something_else() -> RpcError {
    RpcError::new(
        RpcError::INTERNAL_ERROR,
        "the login screen's helper answered something else",
    )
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
    fn the_display_request_takes_a_mode_of_the_rule_and_nothing_else() {
        let display = Request::Display(Mode {
            width: 2880,
            height: 1800,
        });
        assert_eq!(
            serde_json::to_value(display).unwrap(),
            json!({ "method": "display", "params": { "width": 2880, "height": 1800 } })
        );
        assert_eq!(request(&serde_json::to_vec(&display).unwrap()), Ok(display));
        for (width, height) in [(640, 480), (8192, 8192), (1603, 901)] {
            let edge = Request::Display(Mode { width, height });
            assert_eq!(request(&serde_json::to_vec(&edge).unwrap()), Ok(edge));
        }
        for refused in [
            json!({ "method": "display", "params": { "width": 639, "height": 1800 } }),
            json!({ "method": "display", "params": { "width": 2880, "height": 479 } }),
            json!({ "method": "display", "params": { "width": 8193, "height": 1800 } }),
            json!({ "method": "display", "params": { "width": 2880, "height": 8193 } }),
            json!({ "method": "display", "params": { "width": 2880, "height": 1800, "scale": 2 } }),
            json!({ "method": "display", "params": { "width": 2880 } }),
            json!({ "method": "display", "params": { "width": -1, "height": 1800 } }),
            json!({ "method": "display", "params": { "width": "2880", "height": 1800 } }),
            json!({ "method": "display" }),
        ] {
            assert_eq!(
                request(&bytes(refused.clone())).unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{refused}"
            );
        }
    }

    #[test]
    fn the_display_answer_is_the_mode_asked_for() {
        let asked = Mode {
            width: 2880,
            height: 1800,
        };
        for dpi in [96, 480] {
            assert_eq!(
                display_reply(
                    &bytes(json!({ "result": { "width": 2880, "height": 1800, "dpi": dpi } })),
                    &asked
                ),
                Ok(Shown {
                    width: 2880,
                    height: 1800,
                    dpi
                })
            );
        }
        for wrong in [
            json!({ "result": { "width": 1920, "height": 1200, "dpi": 96 } }),
            json!({ "result": { "width": 2880, "height": 1800, "dpi": 95 } }),
            json!({ "result": { "width": 2880, "height": 1800, "dpi": 481 } }),
            json!({ "result": { "width": 2880, "height": 1800, "dpi": 96, "scale": 2 } }),
            json!({ "result": { "width": 2880, "height": 1800 } }),
            json!({ "result": { "focus": "passwordBox" } }),
            json!({}),
        ] {
            assert_eq!(
                display_reply(&bytes(wrong.clone()), &asked)
                    .unwrap_err()
                    .code,
                RpcError::INTERNAL_ERROR,
                "{wrong}"
            );
        }
        let refused = display_reply(
            &bytes(json!({ "error": { "code": -32008, "message": "the Winlogon desktop does not have the input" } })),
            &asked,
        )
        .unwrap_err();
        assert_eq!(
            (refused.code, refused.message.as_str()),
            (
                RpcError::NOT_SIGNED_IN,
                "the Winlogon desktop does not have the input"
            )
        );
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
