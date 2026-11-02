// A local caller's request to `osmates-agent host` (ADR-0131), apart from the queue so that the fuzz crate reads it.

use serde::{Deserialize, Serialize};

// One request a connection, at most this long, with no bytes beside it.
pub const MAX_REQUEST: usize = 16 * 1024;
pub const MAX_NAME: usize = 100;

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(
    tag = "action",
    content = "params",
    rename_all = "camelCase",
    deny_unknown_fields
)]
pub enum Action {
    Status,
    List,
    Snapshot(SnapshotParams),
    Revert(RevertParams),
    Restart,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct SnapshotParams {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(default)]
    pub memory: bool,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct RevertParams {
    pub snapshot: String,
}

// The bidirectional controls and the tag block, which can make a name read as another.
fn is_hidden(character: char) -> bool {
    character.is_control()
        || matches!(
            character,
            '\u{061C}' | '\u{200E}' | '\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2066}'..='\u{2069}'
        )
        || ('\u{E0000}'..='\u{E007F}').contains(&character)
}

pub fn check_name(name: &str, what: &str) -> Result<(), String> {
    let count = name.chars().count();
    if name.trim().is_empty() || count > MAX_NAME {
        return Err(format!("{what} has 1 to {MAX_NAME} characters"));
    }
    if name.chars().any(is_hidden) {
        return Err(format!(
            "{what} has no control, bidirectional or tag characters"
        ));
    }
    Ok(())
}

// A local caller's request, from its frame's JSON.
pub fn parse_request(json: &[u8]) -> Result<Action, String> {
    let action: Action = serde_json::from_slice(json).map_err(|error| error.to_string())?;
    match &action {
        Action::Snapshot(params) => {
            if let Some(name) = &params.name {
                check_name(name, "a snapshot's name")?;
            }
        }
        Action::Revert(params) => check_name(&params.snapshot, "a snapshot")?,
        Action::Status | Action::List | Action::Restart => {}
    }
    Ok(action)
}
