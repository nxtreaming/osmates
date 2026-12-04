use super::*;
use crate::desktop::testing::Tools;
use std::fs;

thread_local! {
    pub(super) static SESSION: std::cell::RefCell<Option<Session>> = const { std::cell::RefCell::new(None) };
}

fn session(tools: &Tools) -> Session {
    Session {
        screen: tools.screen.clone(),
        account: tools.account.clone(),
        environment: tools.environment.clone(),
    }
}

fn fake(kind: SessionType) -> Tools {
    let tools = Tools::new(kind);
    tools.executable(
        "wl-copy",
        r#"
[ "$WAYLAND_DISPLAY" = wayland-7 ] || exit 2
[ "$XDG_RUNTIME_DIR" = "$FIXTURE" ] || exit 2
[ "$(/usr/bin/id -un)" = "$USER" ] || exit 2
if [ "$1" = --clear ]; then /bin/rm -f "$FIXTURE/text"; else
    [ "$1 $2" = '--type text/plain' ] || exit 2
    /bin/cat > "$FIXTURE/text"
fi
"#,
    );
    tools.executable(
        "wl-paste",
        r#"
[ "$WAYLAND_DISPLAY" = wayland-7 ] || exit 2
[ "$XDG_RUNTIME_DIR" = "$FIXTURE" ] || exit 2
if [ "$*" = --list-types ]; then
    [ -f "$FIXTURE/text" ] || { printf 'Nothing is copied\n' >&2; exit 1; }
    printf 'text/plain;charset=utf-8\ntext/plain\n'
    [ ! -f "$FIXTURE/types" ] || /bin/cat "$FIXTURE/types"
    exit 0
fi
[ "$1 $2 $3" = '--no-newline --type text/plain' ] || exit 2
[ "$LC_ALL" = C ] || exit 2
[ -f "$FIXTURE/text" ] || { printf 'Nothing is copied\n' >&2; exit 1; }
/bin/cat "$FIXTURE/text"
"#,
    );
    tools.executable(
        "xclip",
        r#"
[ "$DISPLAY" = :77 ] || exit 2
[ "$(/usr/bin/id -un)" = "$USER" ] || exit 2
if [ "$*" = '-selection clipboard -out -target TARGETS' ]; then
    [ -f "$FIXTURE/text" ] || { printf 'Error: target TARGETS not available\n' >&2; exit 1; }
    printf 'TARGETS\nUTF8_STRING\nSTRING\n'
    [ ! -f "$FIXTURE/types" ] || /bin/cat "$FIXTURE/types"
    exit 0
fi
[ "$1 $2 $4 $5" = '-selection clipboard -target UTF8_STRING' ] || exit 2
if [ "$3" = -in ]; then /bin/cat > "$FIXTURE/text"; else
    [ -f "$FIXTURE/text" ] || { printf 'Error: target STRING not available\n' >&2; exit 1; }
    /bin/cat "$FIXTURE/text"
fi
"#,
    );
    tools
}

#[test]
fn standard_tools_round_trip_unicode_and_newlines_on_both_desktops() {
    for kind in [SessionType::Wayland, SessionType::X11] {
        let tools = fake(kind);
        let session = session(&tools);
        let text = "Xin chào\nsecond line\n".as_bytes();
        let deadline = Instant::now() + Duration::from_secs(2);
        assert_eq!(session.write(Some(text), deadline).unwrap().unwrap(), text);
        assert_eq!(session.read(deadline).unwrap().unwrap(), text);
        session.write(None, deadline).unwrap();
        assert!(
            session
                .read(deadline)
                .unwrap()
                .is_none_or(|bytes| bytes.is_empty())
        );
    }
}

#[test]
fn missing_tools_name_the_executable() {
    for (kind, read, name) in [
        (SessionType::Wayland, true, "wl-paste"),
        (SessionType::Wayland, false, "wl-copy"),
        (SessionType::X11, true, "xclip"),
        (SessionType::X11, false, "xclip"),
    ] {
        let tools = Tools::new(kind);
        let session = session(&tools);
        let deadline = Instant::now() + Duration::from_secs(1);
        let error = if read {
            session.read(deadline).unwrap_err()
        } else {
            session.write(Some(b"text"), deadline).unwrap_err()
        };
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        assert!(error.message.contains(name));
    }
}

#[test]
fn text_changes_invalidate_reads_and_host_writes_do_not_echo() {
    let tools = fake(SessionType::Wayland);
    let session = session(&tools);
    let mut state = State::new();
    let deadline = Instant::now() + Duration::from_secs(2);
    let text = session.write(Some(b"from Mac"), deadline).unwrap();
    state.record(&session, text, Origin::Mac, true);
    let sequence = state.sequence;
    state.refresh(&session, deadline).unwrap();
    assert_eq!(state.sequence, sequence);
    assert_eq!(state.describe(&session)["origin"], "mac");
    assert_eq!(state.describe(&session)["concealed"], true);
    let params = ReadParams {
        sequence,
        part: Part::Text,
        offset: 5,
        length: 10,
    };
    let (metadata, bytes) = state.chunk(&params).unwrap();
    assert_eq!(bytes, b"Mac");
    assert_eq!(metadata["total"], 8);
    assert_eq!(
        metadata["sha256"],
        crate::identity::hex(&Sha256::digest(b"from Mac"))
    );
    fs::write(tools.root.join("text"), b"guest copy").unwrap();
    state.refresh(&session, deadline).unwrap();
    assert_eq!(state.origin, Origin::Guest);
    assert!(!state.concealed);
    assert_eq!(
        state.chunk(&params).unwrap_err().code,
        RpcError::clipboard_changed(sequence).code
    );
    let mut other = session;
    other.screen.session = "new-login".into();
    let sequence = state.sequence;
    state.refresh(&other, deadline).unwrap();
    assert_ne!(state.sequence, sequence);
}

#[test]
fn a_password_managers_hint_conceals_a_guest_copy_on_both_desktops() {
    for kind in [SessionType::Wayland, SessionType::X11] {
        let tools = fake(kind);
        let session = session(&tools);
        let mut state = State::new();
        let deadline = Instant::now() + Duration::from_secs(2);
        fs::write(tools.root.join("text"), b"hunter2").unwrap();
        fs::write(tools.root.join("types"), b"x-kde-passwordManagerHint\n").unwrap();
        state.refresh(&session, deadline).unwrap();
        let concealed = state.describe(&session);
        assert_eq!(concealed["origin"], "guest");
        assert_eq!(concealed["concealed"], true);
        assert_eq!(concealed["text"]["bytes"], 7);

        fs::remove_file(tools.root.join("types")).unwrap();
        fs::write(tools.root.join("text"), b"a note").unwrap();
        state.refresh(&session, deadline).unwrap();
        assert_ne!(state.sequence, concealed["sequence"].as_u64().unwrap());
        assert_eq!(state.describe(&session)["concealed"], false);
    }
}

#[test]
fn a_copy_whose_types_cannot_be_tied_to_it_is_concealed() {
    let tools = fake(SessionType::Wayland);
    let session = session(&tools);
    let deadline = Instant::now() + Duration::from_secs(2);
    fs::write(tools.root.join("text"), b"guest copy").unwrap();
    tools.executable(
        "wl-paste",
        "[ \"$1\" != --list-types ] || { printf 'connection failed\\n' >&2; exit 1; }\n/bin/cat \"$FIXTURE/text\"",
    );
    let mut state = State::new();
    state.refresh(&session, deadline).unwrap();
    assert_eq!(state.text.as_deref(), Some(b"guest copy".as_slice()));
    assert!(state.concealed);

    tools.executable(
        "wl-paste",
        r#"
[ "$1" != --list-types ] || exit 0
n=$(/bin/cat "$FIXTURE/count" 2>/dev/null || echo 0)
echo $((n + 1)) > "$FIXTURE/count"
printf 'copy %s' "$n"
"#,
    );
    let mut state = State::new();
    state.refresh(&session, deadline).unwrap();
    assert_eq!(state.text.as_deref(), Some(b"copy 0".as_slice()));
    assert!(
        state.concealed,
        "the text changed after its types were listed"
    );
}

#[test]
fn stalled_readers_and_writers_are_bounded() {
    for (name, read) in [
        ("wl-paste", true),
        ("wl-copy", false),
        ("xclip", true),
        ("xclip", false),
    ] {
        let kind = if name == "xclip" {
            SessionType::X11
        } else {
            SessionType::Wayland
        };
        let tools = fake(kind);
        tools.executable(name, "exec /bin/sleep 5");
        let session = session(&tools);
        let start = Instant::now();
        let deadline = start + Duration::from_millis(80);
        let error = if read {
            session.read(deadline).unwrap_err()
        } else {
            session
                .write(Some(&vec![b'x'; 1 << 20]), deadline)
                .unwrap_err()
        };
        assert!(error.message.contains("in time"));
        assert!(start.elapsed() < Duration::from_secs(1));
    }
}

#[test]
fn rejects_invalid_text_and_failed_tools() {
    let tools = fake(SessionType::Wayland);
    let session = session(&tools);
    let deadline = Instant::now() + Duration::from_secs(1);
    fs::write(tools.root.join("text"), [0xff]).unwrap();
    assert!(
        session
            .read(deadline)
            .unwrap_err()
            .message
            .contains("UTF-8")
    );
    tools.executable("wl-paste", "exit 2");
    assert!(
        session
            .read(deadline)
            .unwrap_err()
            .message
            .contains("failed")
    );
}

#[test]
fn status_one_only_clears_cached_marks_for_confirmed_absence() {
    for (kind, tool, diagnostic, absent) in [
        (SessionType::Wayland, "wl-paste", "Nothing is copied", true),
        (
            SessionType::Wayland,
            "wl-paste",
            "Clipboard content is not available as requested type \"text/plain\"\nUse \"wl-paste --list-types\" to view available types.",
            true,
        ),
        (
            SessionType::Wayland,
            "wl-paste",
            "Failed to connect to a Wayland server: No such file or directory",
            false,
        ),
        (
            SessionType::Wayland,
            "wl-paste",
            "The compositor does not seem to implement wl_data_device_manager, which is required for wl-clipboard to work",
            false,
        ),
        (SessionType::Wayland, "wl-paste", "", false),
        (
            SessionType::Wayland,
            "wl-paste",
            "Nothing is copied\nconnection failed",
            false,
        ),
        (
            SessionType::X11,
            "xclip",
            "Error: target STRING not available",
            true,
        ),
        (
            SessionType::X11,
            "xclip",
            "Error: Can't open display: :77",
            false,
        ),
    ] {
        let tools = fake(kind);
        let session = session(&tools);
        let mut state = State::new();
        state.record(&session, Some(b"from Mac".to_vec()), Origin::Mac, true);
        let before = state.describe(&session);
        fs::write(tools.root.join("diagnostic"), diagnostic).unwrap();
        tools.executable(
            tool,
            "[ \"$LC_ALL\" = C ] || exit 2\n/bin/cat \"$FIXTURE/diagnostic\" >&2\nexit 1",
        );
        let result = state.refresh(&session, Instant::now() + Duration::from_secs(1));
        if absent {
            result.unwrap();
            assert!(state.text.is_none());
            assert_ne!(state.describe(&session)["sequence"], before["sequence"]);
            assert_eq!(state.origin, Origin::Guest);
            assert!(!state.concealed);
        } else {
            assert_eq!(result.unwrap_err().code, RpcError::SYSTEM_ERROR);
            assert_eq!(state.describe(&session), before);
            assert_eq!(state.text.as_deref(), Some(b"from Mac".as_slice()));
        }
    }
}

#[test]
fn excessive_diagnostics_fail_within_the_read_deadline_and_keep_marks() {
    let tools = fake(SessionType::Wayland);
    let session = session(&tools);
    let mut state = State::new();
    state.record(&session, Some(b"from Mac".to_vec()), Origin::Mac, true);
    let before = state.describe(&session);
    tools.executable(
        "wl-paste",
        "while :; do printf 'connection failed\\n' >&2; done",
    );
    let start = Instant::now();
    let error = state
        .refresh(&session, start + Duration::from_secs(1))
        .unwrap_err();
    assert!(error.message.contains("too much diagnostic"));
    assert!(start.elapsed() < Duration::from_secs(2));
    assert_eq!(state.describe(&session), before);
}

#[test]
fn public_set_keeps_empty_text_without_a_stage_distinct_from_clear() {
    struct ResetSession;
    impl Drop for ResetSession {
        fn drop(&mut self) {
            SESSION.with(|session| *session.borrow_mut() = None);
        }
    }
    let tools = fake(SessionType::Wayland);
    SESSION.with(|current| *current.borrow_mut() = Some(session(&tools)));
    let _reset = ResetSession;
    let empty = serde_json::from_value(json!({
        "text": { "offset": 0, "length": 0 }, "origin": "mac", "concealed": true
    }))
    .unwrap();
    let written = crate::clipboard::set(0, empty).unwrap();
    assert_eq!(fs::read(tools.root.join("text")).unwrap(), b"");
    let current = crate::clipboard::watch(WatchParams {
        after: None,
        wait_ms: 0,
    })
    .unwrap();
    assert_eq!(current["sequence"], written["sequence"]);
    assert_eq!(current["origin"], "mac");
    assert_eq!(current["concealed"], true);
    assert_eq!(current["text"]["bytes"], 0);
    assert_eq!(
        current["text"]["sha256"],
        crate::identity::hex(&Sha256::digest(b""))
    );
    let (metadata, bytes) = crate::clipboard::read(ReadParams {
        sequence: written["sequence"].as_u64().unwrap(),
        part: Part::Text,
        offset: 0,
        length: 1,
    })
    .unwrap();
    assert_eq!(metadata["total"], 0);
    assert!(bytes.is_empty());

    let clear = serde_json::from_value(json!({ "origin": "mac" })).unwrap();
    let cleared = crate::clipboard::set(0, clear).unwrap();
    assert!(!tools.root.join("text").exists());
    assert_ne!(cleared["sequence"], written["sequence"]);
    let current = crate::clipboard::watch(WatchParams {
        after: None,
        wait_ms: 0,
    })
    .unwrap();
    assert_eq!(current["sequence"], cleared["sequence"]);
    assert!(current.get("text").is_none());
    assert_eq!(
        crate::clipboard::read(ReadParams {
            sequence: cleared["sequence"].as_u64().unwrap(),
            part: Part::Text,
            offset: 0,
            length: 1,
        })
        .unwrap_err()
        .code,
        RpcError::INVALID_PARAMS
    );
}

#[test]
fn oversized_text_has_no_digest_and_cannot_be_read() {
    let tools = fake(SessionType::X11);
    let session = session(&tools);
    fs::write(tools.root.join("text"), vec![b'x'; MAX_TEXT as usize + 100]).unwrap();
    let mut state = State::new();
    state
        .refresh(&session, Instant::now() + Duration::from_secs(2))
        .unwrap();
    let description = state.describe(&session);
    assert!(description["text"]["bytes"].as_u64().unwrap() > MAX_TEXT);
    assert!(description["text"]["sha256"].is_null());
    assert!(
        state
            .chunk(&ReadParams {
                sequence: state.sequence,
                part: Part::Text,
                offset: 0,
                length: 10
            })
            .is_err()
    );
}

#[test]
fn watch_polls_for_changes_and_finishes_an_unchanged_wait() {
    let tools = fake(SessionType::Wayland);
    let state = Mutex::new(State::new());
    let first = watch_with(
        &state,
        WatchParams {
            after: None,
            wait_ms: 0,
        },
        |_| Ok(session(&tools)),
    )
    .unwrap();
    assert!(first.get("text").is_none());
    let mut samples = 0;
    let start = Instant::now();
    let changed = watch_with(
        &state,
        WatchParams {
            after: first["sequence"].as_u64(),
            wait_ms: 1000,
        },
        |_| {
            samples += 1;
            if samples == 2 {
                fs::write(tools.root.join("text"), b"new copy").unwrap();
            }
            Ok(session(&tools))
        },
    )
    .unwrap();
    assert_ne!(changed["sequence"], first["sequence"]);
    assert_eq!(changed["text"]["bytes"], 8);
    assert!(start.elapsed() < Duration::from_secs(2));
    let start = Instant::now();
    let unchanged = watch_with(
        &state,
        WatchParams {
            after: changed["sequence"].as_u64(),
            wait_ms: 350,
        },
        |_| Ok(session(&tools)),
    )
    .unwrap();
    assert_eq!(unchanged, changed);
    assert!(start.elapsed() < Duration::from_secs(1));
}

fn keeping(tools: &Tools) -> Option<Kept> {
    SESSION.with(|current| *current.borrow_mut() = Some(session(tools)));
    let kept = Kept::take();
    SESSION.with(|current| *current.borrow_mut() = None);
    kept
}

#[test]
fn a_copy_that_goes_with_its_owner_comes_back_on_both_desktops() {
    for kind in [SessionType::Wayland, SessionType::X11] {
        let tools = fake(kind);
        fs::write(tools.root.join("text"), b"copied by xclip").unwrap();
        let kept = keeping(&tools).expect("the copy is taken");
        fs::remove_file(tools.root.join("text")).unwrap();
        kept.restore();
        assert_eq!(
            fs::read(tools.root.join("text")).unwrap(),
            b"copied by xclip"
        );
    }
}

#[test]
fn a_copy_another_program_holds_stays_as_it_is() {
    let tools = fake(SessionType::X11);
    fs::write(tools.root.join("text"), b"before").unwrap();
    let kept = keeping(&tools).expect("the copy is taken");
    fs::write(tools.root.join("text"), b"another program's").unwrap();
    kept.restore();
    assert_eq!(
        fs::read(tools.root.join("text")).unwrap(),
        b"another program's"
    );
}

#[test]
fn a_concealed_or_empty_clipboard_is_not_kept() {
    let tools = fake(SessionType::X11);
    assert!(keeping(&tools).is_none());
    fs::write(tools.root.join("text"), b"hunter2").unwrap();
    fs::write(tools.root.join("types"), b"x-kde-passwordManagerHint\n").unwrap();
    assert!(keeping(&tools).is_none());
}
