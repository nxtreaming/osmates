use super::*;
use crate::desktop::{SessionType, testing::Tools};
use std::fs;
use std::time::Duration;

const BEFORE: &str = r#"[{"name":"Virtual-1","width":800,"height":600,"refreshRate":59.94,"scale":1,"focused":true}]"#;
const AFTER: &str = r#"[{"name":"Virtual-1","width":1600,"height":900,"refreshRate":59.94,"scale":1,"focused":true}]"#;
const RULE: &str =
    r#"hl.monitor({output="Virtual-1",mode="1600x900@59.94",position="auto",scale=1})"#;

fn params() -> Params {
    Params {
        width: 1600,
        height: 900,
        scale: 1,
        display: 0,
    }
}

fn fake() -> Tools {
    let tools = Tools::new(SessionType::Wayland);
    fs::write(tools.root.join("before"), BEFORE).unwrap();
    fs::write(tools.root.join("after"), AFTER).unwrap();
    fs::write(tools.root.join("expected-rule"), RULE).unwrap();
    tools.executable(
        "hyprctl",
        r#"
[ "$WAYLAND_DISPLAY" = wayland-7 ] || exit 2
[ "$HYPRLAND_INSTANCE_SIGNATURE" = test-instance ] || exit 2
[ "$XDG_RUNTIME_DIR" = "$FIXTURE" ] || exit 2
[ "$(/usr/bin/id -un)" = "$USER" ] || exit 2
[ "$#" = 2 ] || exit 2
if [ "$1" = eval ]; then
    [ "$2" = "$(/bin/cat "$FIXTURE/expected-rule")" ] || exit 2
    printf '%s' "$2" > "$FIXTURE/rule"
    printf ok
else
    [ "$1 $2" = '-j monitors' ] || exit 2
    if [ -f "$FIXTURE/rule" ]; then /bin/cat "$FIXTURE/after"; else /bin/cat "$FIXTURE/before"; fi
fi
"#,
    );
    tools
}

#[test]
fn sets_and_verifies_the_active_monitor_as_the_session_user() {
    let tools = fake();
    let shown = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        Instant::now() + Duration::from_secs(1),
    )
    .unwrap();
    assert_eq!((shown.width, shown.height, shown.scale), (1600, 900, 1));
    assert_eq!(fs::read_to_string(tools.root.join("rule")).unwrap(), RULE);
}

#[test]
fn quotes_the_output_name_as_lua_data_in_one_argument() {
    let tools = fake();
    let name = r#"Virtual-"\é');os.exit()--$(false)"#;
    for (file, monitors) in [("before", BEFORE), ("after", AFTER)] {
        let mut monitors: serde_json::Value = serde_json::from_str(monitors).unwrap();
        monitors[0]["name"] = name.into();
        fs::write(tools.root.join(file), monitors.to_string()).unwrap();
    }
    let rule = r#"hl.monitor({output="Virtual-\"\\é');os.exit()--$(false)",mode="1600x900@59.94",position="auto",scale=1})"#;
    fs::write(tools.root.join("expected-rule"), rule).unwrap();
    let shown = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        Instant::now() + Duration::from_secs(1),
    )
    .unwrap();
    assert_eq!((shown.width, shown.height), (1600, 900));
    assert_eq!(fs::read_to_string(tools.root.join("rule")).unwrap(), rule);
}

#[test]
fn an_eval_error_does_not_report_a_successful_resize() {
    let tools = fake();
    tools.executable(
        "hyprctl",
        r#"
if [ "$1 $2" = '-j monitors' ]; then /bin/cat "$FIXTURE/before"; else
    [ "$1" = eval ] || exit 2
    printf 'Lua error: rejected monitor mode'
fi
"#,
    );
    let error = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        Instant::now() + Duration::from_secs(1),
    )
    .unwrap_err();
    assert!(error.message.contains("refused"));
}

#[test]
fn reports_the_mode_kept_when_verification_times_out() {
    let tools = fake();
    fs::write(tools.root.join("after"), BEFORE).unwrap();
    let start = Instant::now();
    let shown = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        start + Duration::from_millis(350),
    )
    .unwrap();
    assert_eq!((shown.width, shown.height), (800, 600));
    assert!(start.elapsed() < Duration::from_secs(1));
}

#[test]
fn a_hung_hyprctl_is_bounded_and_a_missing_one_is_named() {
    let tools = Tools::new(SessionType::Wayland);
    let error = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        Instant::now() + Duration::from_secs(1),
    )
    .unwrap_err();
    assert_eq!(error.code, RpcError::UNAVAILABLE);
    assert!(error.message.contains("hyprctl"));
    tools.executable("hyprctl", "exec /bin/sleep 5");
    let start = Instant::now();
    let error = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        start + Duration::from_millis(80),
    )
    .unwrap_err();
    assert!(error.message.contains("in time"));
    assert!(start.elapsed() < Duration::from_secs(1));
}

#[test]
fn other_wayland_compositors_are_unavailable() {
    let mut tools = fake();
    tools.environment.remove("HYPRLAND_INSTANCE_SIGNATURE");
    assert_eq!(
        set(
            &tools.screen,
            &tools.account,
            &tools.environment,
            params(),
            Instant::now() + Duration::from_secs(1)
        )
        .unwrap_err()
        .code,
        RpcError::UNAVAILABLE
    );
    assert!(!tools.root.join("rule").exists());
}

#[test]
fn selects_the_focused_monitor_and_rejects_a_missing_or_malformed_monitor() {
    let tools = fake();
    let initial = format!(
        "[{{\"name\":\"Other\",\"width\":640,\"height\":480,\"refreshRate\":60,\"scale\":1}},{}]",
        &BEFORE[1..BEFORE.len() - 1]
    );
    fs::write(tools.root.join("before"), initial).unwrap();
    set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        Instant::now() + Duration::from_secs(1),
    )
    .unwrap();
    for invalid in [
        "not json",
        "[]",
        r#"[{"name":"bad,rule","width":800,"height":600,"refreshRate":60,"scale":1}]"#,
    ] {
        fs::remove_file(tools.root.join("rule")).ok();
        fs::write(tools.root.join("before"), invalid).unwrap();
        assert!(
            set(
                &tools.screen,
                &tools.account,
                &tools.environment,
                params(),
                Instant::now() + Duration::from_secs(1)
            )
            .is_err()
        );
    }
}

#[test]
fn applies_the_machines_scale_and_answers_with_it() {
    let tools = fake();
    let rule = r#"hl.monitor({output="Virtual-1",mode="2880x1800@59.94",position="auto",scale=2})"#;
    fs::write(tools.root.join("expected-rule"), rule).unwrap();
    fs::write(
        tools.root.join("after"),
        r#"[{"name":"Virtual-1","width":2880,"height":1800,"refreshRate":59.94,"scale":2,"focused":true}]"#,
    )
    .unwrap();
    let shown = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        Params {
            width: 2880,
            height: 1800,
            scale: 2,
            display: 0,
        },
        Instant::now() + Duration::from_secs(1),
    )
    .unwrap();
    assert_eq!(
        (shown.width, shown.height, shown.dpi, shown.scale),
        (2880, 1800, 192, 2)
    );
    assert_eq!(fs::read_to_string(tools.root.join("rule")).unwrap(), rule);
}

#[test]
fn a_scale_between_whole_ones_is_not_an_answer() {
    let tools = fake();
    fs::write(
        tools.root.join("after"),
        r#"[{"name":"Virtual-1","width":1600,"height":900,"refreshRate":59.94,"scale":1.5,"focused":true}]"#,
    )
    .unwrap();
    let error = set(
        &tools.screen,
        &tools.account,
        &tools.environment,
        params(),
        Instant::now() + Duration::from_millis(350),
    )
    .unwrap_err();
    assert!(error.message.contains("scale 1 or 2"));
}
