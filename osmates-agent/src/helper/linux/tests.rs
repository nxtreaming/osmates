use std::sync::atomic::AtomicUsize;

use serde_json::json;

use super::*;

const EPOCH: &str = "0123456789abcdef";

fn screen(session: &str, user: &str) -> Screen {
    Screen {
        user: user.into(),
        session_type: SessionType::X11,
        display: Some(":0".into()),
        session: session.into(),
        locked: false,
    }
}

fn account() -> Account {
    Account {
        name: "dat".into(),
        uid: 501,
        gid: 1000,
        home: "/home/dat".into(),
        shell: "/bin/bash".into(),
    }
}

// Helpers that a thread plays: each answers a call with its own number, and closes after `answers` of them.
#[derive(Default)]
struct FakeLaunch {
    launched: Arc<AtomicUsize>,
    closed: Arc<AtomicUsize>,
    answers: Option<usize>,
}

impl Launch for FakeLaunch {
    fn launch(&self, _: &Screen) -> Result<Launched, RpcError> {
        let (ours, mut theirs) = UnixStream::pair().unwrap();
        let number = self.launched.fetch_add(1, Ordering::SeqCst) + 1;
        let (closed, answers) = (Arc::clone(&self.closed), self.answers);
        thread::spawn(move || {
            let mut inbox = Inbox::default();
            let mut calls = Calls::default();
            let mut buffer = [0u8; 4096];
            let mut answered = 0;
            loop {
                while let Ok(Some((json, data))) = inbox.next() {
                    if let Ok(Some((call, _))) = calls.take(&json, data) {
                        let answer = serde_json::to_vec(&Answer::new(
                            call.id,
                            &Ok(json!({ "helper": number })),
                        ))
                        .unwrap();
                        write_frame(&mut theirs, &answer, &[]).unwrap();
                        answered += 1;
                        if answers == Some(answered) {
                            closed.fetch_add(1, Ordering::SeqCst);
                            return;
                        }
                    }
                }
                match theirs.read(&mut buffer) {
                    Ok(0) | Err(_) => {
                        closed.fetch_add(1, Ordering::SeqCst);
                        return;
                    }
                    Ok(read) => inbox.push(&buffer[..read]),
                }
            }
        });
        Ok(Launched {
            stream: ours,
            #[cfg(target_os = "linux")]
            child: None,
        })
    }
}

fn wait_for(what: impl Fn() -> bool) -> bool {
    let until = Instant::now() + Duration::from_secs(5);
    while Instant::now() < until {
        if what() {
            return true;
        }
        thread::sleep(Duration::from_millis(5));
    }
    false
}

fn helper_of(outcome: Outcome) -> u64 {
    outcome.unwrap().0["helper"].as_u64().unwrap()
}

const WAIT: Duration = Duration::from_secs(5);

#[test]
fn the_helper_runs_as_the_screens_user_with_its_session_environment() {
    let environment = crate::desktop::environment(
        &screen("2", "dat"),
        &account(),
        Some(r#"{"type":"as","data":["XAUTHORITY=/home/dat/.Xauthority","LANG=vi_VN.UTF-8"]}"#),
        &|_| true,
        &BTreeMap::new(),
    );
    let x11 = plan(
        "/usr/local/bin/osmates-agent",
        &screen("2", "dat"),
        &account(),
        environment.clone(),
        true,
    );
    assert_eq!(x11.program, "/usr/local/bin/osmates-agent");
    assert_eq!(x11.arguments, ["session", "x11"]);
    assert_eq!((x11.account.uid, x11.account.gid), (501, 1000));
    assert_eq!(x11.directory, "/home/dat");
    assert_eq!(x11.environment["DISPLAY"], ":0");
    assert_eq!(x11.environment["XDG_RUNTIME_DIR"], "/run/user/501");
    assert_eq!(
        x11.environment["DBUS_SESSION_BUS_ADDRESS"],
        "unix:path=/run/user/501/bus"
    );
    assert_eq!(x11.environment["LANG"], "vi_VN.UTF-8");
    let wayland = Screen {
        session_type: SessionType::Wayland,
        ..screen("2", "dat")
    };
    let on_wayland = plan(
        "/usr/local/bin/osmates-agent",
        &wayland,
        &account(),
        environment,
        false,
    );
    assert_eq!(on_wayland.arguments, ["session", "wayland"]);
    assert_eq!(on_wayland.directory, "/");
}

#[test]
fn a_new_session_or_user_ends_the_old_helper() {
    let launch = FakeLaunch::default();
    let (launched, closed) = (Arc::clone(&launch.launched), Arc::clone(&launch.closed));
    let helpers = Helpers::new(launch);
    let first = screen("2", "dat");
    assert_eq!(helper_of(helpers.call(&first, "tree", json!({}), WAIT)), 1);
    assert_eq!(helper_of(helpers.call(&first, "tree", json!({}), WAIT)), 1);
    helpers.keep_only(&first);
    assert!(helpers.running());

    let signed_in_again = screen("3", "dat");
    helpers.keep_only(&signed_in_again);
    assert!(!helpers.running());
    assert!(
        wait_for(|| closed.load(Ordering::SeqCst) == 1),
        "the old helper's socket closed"
    );
    assert_eq!(
        helper_of(helpers.call(&signed_in_again, "tree", json!({}), WAIT)),
        2
    );

    let another = screen("3", "lan");
    assert_eq!(
        helper_of(helpers.call(&another, "tree", json!({}), WAIT)),
        3
    );
    assert_eq!(launched.load(Ordering::SeqCst), 3);
}

// A locked screen answers before the helper and leaves it running, with its refs.
#[test]
fn a_locked_linux_screen_is_32008_locked_and_keeps_the_helper() {
    let launch = FakeLaunch::default();
    let launched = Arc::clone(&launch.launched);
    let helpers = Helpers::new(launch);
    let unlocked = screen("2", "dat");
    let locked = Screen {
        locked: true,
        ..unlocked.clone()
    };
    let refused = |helpers: &Helpers<FakeLaunch>| {
        let error = helpers.ask(&locked, "tree", json!({}), WAIT).unwrap_err();
        assert_eq!(error.code, RpcError::NOT_SIGNED_IN);
        assert_eq!(
            error.data.unwrap(),
            json!({ "user": "dat", "locked": true })
        );
    };
    refused(&helpers);
    assert_eq!(launched.load(Ordering::SeqCst), 0);
    assert_eq!(
        helper_of(helpers.ask(&unlocked, "tree", json!({}), WAIT)),
        1
    );
    refused(&helpers);
    assert!(helpers.running());
    assert_eq!(
        helper_of(helpers.ask(&unlocked, "tree", json!({}), WAIT)),
        1
    );
    assert_eq!(launched.load(Ordering::SeqCst), 1);
}

#[test]
fn a_closed_helper_is_started_again_at_the_next_call() {
    let launch = FakeLaunch {
        answers: Some(1),
        ..FakeLaunch::default()
    };
    let launched = Arc::clone(&launch.launched);
    let helpers = Helpers::new(launch);
    let at = screen("2", "dat");
    assert_eq!(helper_of(helpers.call(&at, "tree", json!({}), WAIT)), 1);
    assert!(
        wait_for(|| !helpers.running()),
        "the reader saw the socket close"
    );
    assert_eq!(helper_of(helpers.call(&at, "tree", json!({}), WAIT)), 2);
    assert_eq!(launched.load(Ordering::SeqCst), 2);
}

#[test]
fn an_idle_helper_ends_after_ten_minutes() {
    let start = Instant::now();
    assert!(!idle(
        start,
        start + KEEP_FOR_TESTS - Duration::from_secs(1),
        KEEP_FOR_TESTS
    ));
    assert!(idle(start, start + KEEP_FOR_TESTS, KEEP_FOR_TESTS));
    assert_eq!(KEEP_FOR_TESTS, Duration::from_secs(600));

    let (_agent, helper) = UnixStream::pair().unwrap();
    let (sender, ended) = mpsc::channel();
    thread::spawn(move || {
        let served = serve(
            helper,
            || |_: Job, _: Instant| Ok(Value::Null),
            Duration::from_millis(200),
        );
        let _ = sender.send(served.unwrap());
    });
    assert_eq!(ended.recv_timeout(Duration::from_secs(5)), Ok(0));
}

const KEEP_FOR_TESTS: Duration = crate::accessibility::walk::KEEP;

#[test]
fn frames_cross_the_socket_pair() {
    let (agent, helper) = UnixStream::pair().unwrap();
    let jobs = Arc::new(AtomicUsize::new(0));
    let counted = Arc::clone(&jobs);
    thread::spawn(move || {
        let _ = serve(
            helper,
            move || {
                move |job: Job, _: Instant| {
                    counted.fetch_add(1, Ordering::SeqCst);
                    Ok(match job {
                        Job::Tree(params) => json!({ "scope": params.scope, "elements": [] }),
                        Job::Act(params) => json!({ "acted": params.reference }),
                        Job::Forget => Value::Null,
                    })
                }
            },
            Duration::from_secs(60),
        );
    });
    let started = Helper::start(
        &screen("2", "dat"),
        Launched {
            stream: agent,
            #[cfg(target_os = "linux")]
            child: None,
        },
    )
    .unwrap();
    let (tree, _) = started
        .call("tree", json!({ "scope": "screen", "epoch": EPOCH }), WAIT)
        .unwrap();
    assert_eq!(tree["scope"], "screen");
    let (acted, _) = started
        .call(
            "act",
            json!({ "ref": "kqzxw41", "action": "invoke", "epoch": EPOCH }),
            WAIT,
        )
        .unwrap();
    assert_eq!(acted["acted"], "kqzxw41");
    let refused = started.call("clipboard", json!({}), WAIT).unwrap_err();
    assert_eq!(refused.code, RpcError::METHOD_NOT_FOUND);
    let wrong = started
        .call("tree", json!({ "depth": 3 }), WAIT)
        .unwrap_err();
    assert_eq!(wrong.code, RpcError::INVALID_PARAMS);
    assert_eq!(jobs.load(Ordering::SeqCst), 2);
    started.end();
    let ended = started
        .call("tree", json!({ "epoch": EPOCH }), WAIT)
        .unwrap_err();
    assert!(ended.message.ends_with("ended"), "{}", ended.message);
}
