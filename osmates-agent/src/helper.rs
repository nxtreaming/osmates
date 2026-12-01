// The session helper, in the user's session: in Windows, since no handle can be inherited across sessions (ADR-0041,
// ADR-0045), and as LocalSystem on the Winlogon desktop for the login screen's focus and layout and for the display's
// mode there (ADR-0145, ADR-0190); in macOS, the LaunchAgent that AX allows (ADR-0081); in Linux, a process of the user
// at the screen, whose session bus admits only that user (ADR-0146).

#[cfg(any(target_os = "linux", all(test, unix)))]
pub mod linux;

#[cfg(target_os = "macos")]
pub mod macos;
#[cfg(target_os = "macos")]
pub use macos::{Resident, listen, report_locale, report_trust, serve_session};
// The macOS integration base pins helper/macos.rs, which imports this as super::wire.
#[cfg(target_os = "macos")]
pub use osmates_agent::helper_wire as wire;

#[cfg(any(windows, test))]
mod windows;
#[cfg(windows)]
pub use windows::{
    Helper, Resident, StartRequest, read_login_focus, read_login_keyboard, serve, serve_logon,
    serve_resident, set_login_display,
};

// The macOS integration base pins helper/macos.rs, which calls this.
#[cfg(target_os = "macos")]
fn failed(message: String) -> crate::protocol::RpcError {
    crate::protocol::RpcError::failed(message)
}

#[cfg(unix)]
fn write_frame(
    stream: &mut std::os::unix::net::UnixStream,
    json: &[u8],
    data: &[u8],
) -> std::io::Result<()> {
    use std::io::Write;
    stream.write_all(&osmates_agent::helper_wire::frame(json, data))
}

#[cfg(test)]
mod tests {
    use osmates_agent::helper_wire::{Answer, Calls, Inbox, call_frames, header};

    // The helper answers a tree as one flat array, which the agent parses whatever its depth: serde_json stops at 128
    // nested levels, and the agent ends a helper whose answer it cannot parse.
    #[test]
    fn tree_and_act_cross_the_pipe_in_frames() {
        use crate::accessibility::walk_tests::{FakeSource, button, params, read, rect};
        use crate::accessibility::{Scope, TreeParams};

        let params_json =
            serde_json::json!({ "scope": "screen", "maxDepth": 100, "epoch": "0123456789abcdef" });
        let frames = call_frames(9, "tree", params_json.clone(), &[]);
        let (call, bytes) = Calls::default()
            .take(&frames[0].0, Vec::new())
            .unwrap()
            .unwrap();
        assert_eq!((call.id, call.method.as_str(), bytes.len()), (9, "tree", 0));
        let taken: TreeParams = serde_json::from_value(call.params).unwrap();
        assert_eq!((taken.scope, taken.max_depth), (Scope::Screen, 100));
        let act = serde_json::json!({ "ref": "kqzxw41", "action": "setValue", "value": "x", "epoch": "0123456789abcdef" });
        let frames = call_frames(10, "act", act, &[]);
        let (call, _) = Calls::default()
            .take(&frames[0].0, Vec::new())
            .unwrap()
            .unwrap();
        assert!(serde_json::from_value::<crate::accessibility::ActParams>(call.params).is_ok());

        let mut source = FakeSource::new(std::time::Instant::now());
        let mut parent = source.window(1, 10, "deep", rect(0, 0, 100, 100));
        for level in 0..150 {
            parent = source.add(Some(parent), button(&format!("{level}"), 10));
        }
        let mut refs = crate::accessibility::refs::Refs::new(1);
        let mut deep = params(Scope::Screen);
        deep.max_depth = 100;
        let tree = read(&mut source, &mut refs, &deep);
        let answer =
            serde_json::to_vec(&Answer::new(9, &Ok(serde_json::to_value(tree).unwrap()))).unwrap();
        let mut inbox = Inbox::default();
        inbox.push(&header(&answer, &[]));
        inbox.push(&answer);
        let (json, _) = inbox.next().unwrap().unwrap();
        let parsed: serde_json::Value = serde_json::from_slice(&json).unwrap();
        assert_eq!(parsed["result"]["elements"].as_array().unwrap().len(), 101);

        let nested = format!("{}{}", "[".repeat(150), "]".repeat(150));
        assert!(
            serde_json::from_str::<serde_json::Value>(&nested).is_err(),
            "a nested tree would not parse"
        );
    }
}
