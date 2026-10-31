use std::sync::mpsc;
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};

use serde_json::json;

use super::*;

struct ManualClock {
    start: Instant,
    offset: Mutex<Duration>,
}

impl Clock for Arc<ManualClock> {
    fn now(&self) -> Instant {
        self.start + *self.offset.lock().unwrap()
    }
}

struct Agent {
    host: Arc<Host>,
    clock: Arc<ManualClock>,
}

impl Agent {
    fn new() -> Agent {
        let clock = Arc::new(ManualClock {
            start: Instant::now(),
            offset: Mutex::new(Duration::ZERO),
        });
        Agent {
            host: Arc::new(Host::new(Box::new(Arc::clone(&clock)))),
            clock,
        }
    }

    fn advance(&self, by: Duration) {
        *self.clock.offset.lock().unwrap() += by;
        self.host.poke();
    }

    // A caller in a thread of its own: what it got back, and what was delivered to it.
    fn ask(
        &self,
        action: Action,
        delivers: bool,
    ) -> (JoinHandle<Option<Reply>>, mpsc::Receiver<Reply>) {
        let (sent, received) = mpsc::channel();
        let host = Arc::clone(&self.host);
        let caller = Caller::new("root", "0", 42, "agent-tool", true);
        let asking = thread::spawn(move || {
            let deliver = Box::new(move |reply: &Reply| {
                let _ = sent.send(reply.clone());
                delivers
            });
            host.ask(action, caller, deliver, || false)
        });
        (asking, received)
    }

    fn waiting(&self) -> usize {
        self.host.state().waiting()
    }

    fn wait_for(&self, done: impl Fn(&State) -> bool) {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !done(&self.host.state()) {
            assert!(Instant::now() < deadline, "the agent did not get there");
            thread::sleep(Duration::from_millis(5));
        }
    }
}

fn done(message: &str) -> HostAnswer {
    HostAnswer {
        status: AnswerStatus::Done,
        message: message.to_string(),
        result: None,
    }
}

fn notice(sequence: u64, revert: Value) -> Notice {
    Notice::parse(
        json!({ "sequence": sequence, "revert": revert, "message": format!("notice {sequence}") }),
    )
    .unwrap()
}

fn snapshot(name: &str) -> Action {
    Action::Snapshot(SnapshotParams {
        name: Some(name.to_string()),
        memory: false,
    })
}

fn finished(asking: JoinHandle<Option<Reply>>) -> Option<Reply> {
    joined(asking)
}

fn joined<T>(thread: JoinHandle<T>) -> T {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !thread.is_finished() {
        assert!(Instant::now() < deadline, "the thread still waits");
        thread::sleep(Duration::from_millis(5));
    }
    thread.join().unwrap()
}

#[test]
fn queue_keeps_eight_and_refuses_the_ninth() {
    let agent = Agent::new();
    let callers: Vec<_> = (0..MAX_WAITING)
        .map(|index| agent.ask(snapshot(&format!("s{index}")), true))
        .collect();
    agent.wait_for(|state| state.waiting() == MAX_WAITING);
    let refused = agent.host.ask(
        Action::Status,
        Caller::new("root", "0", 1, "sh", true),
        Box::new(|_| true),
        || false,
    );
    assert_eq!(refused, Some(Reply::new(REFUSED, QUEUE_FULL)));
    assert_eq!(agent.waiting(), MAX_WAITING);
    agent.advance(UNTAKEN);
    for (asking, _) in callers {
        assert_eq!(finished(asking).unwrap().code, UNAVAILABLE);
    }
}

#[test]
fn one_taken_at_a_time() {
    let agent = Agent::new();
    let (first, _) = agent.ask(snapshot("a"), true);
    agent.wait_for(|state| state.waiting() == 1);
    let (second, _) = agent.ask(snapshot("b"), true);
    agent.wait_for(|state| state.waiting() == 2);

    let call = agent.host.next(1, Duration::ZERO).unwrap();
    assert_eq!(call.action, snapshot("a"));
    assert_eq!(call.id.len(), 32);
    assert!(
        agent.host.next(1, Duration::ZERO).is_none(),
        "one taken at a time"
    );
    assert!(agent.host.answer(1, &call.id, done("taken")).unwrap());
    assert_eq!(finished(first), None);

    let next = agent.host.next(1, Duration::ZERO).unwrap();
    assert_eq!(next.action, snapshot("b"));
    assert_ne!(next.id, call.id);
    assert!(agent.host.answer(1, &next.id, done("taken")).unwrap());
    assert_eq!(finished(second), None);
}

#[test]
fn a_call_carries_its_caller_and_params() {
    let agent = Agent::new();
    let (_asking, _) = agent.ask(snapshot("before-tests"), true);
    agent.wait_for(|state| state.waiting() == 1);
    let call = agent.host.next(1, Duration::ZERO).unwrap();
    let wire = serde_json::to_value(&call).unwrap();
    assert_eq!(wire["action"], "snapshot");
    assert_eq!(
        wire["params"],
        json!({ "name": "before-tests", "memory": false })
    );
    assert_eq!(
        wire["caller"],
        json!({
            "account": "root", "accountId": "0", "process": { "pid": 42, "image": "agent-tool" },
            "administrator": true,
        })
    );
    assert!(agent.host.answer(1, &call.id, done("ok")).unwrap());
}

#[test]
fn untaken_for_30_s_without_a_poll_ends_with_69() {
    let agent = Agent::new();
    let (asking, _) = agent.ask(Action::Status, true);
    agent.wait_for(|state| state.waiting() == 1);
    agent.advance(UNTAKEN - Duration::from_secs(1));
    thread::sleep(Duration::from_millis(50));
    assert!(!asking.is_finished());
    agent.advance(Duration::from_secs(1));
    assert_eq!(finished(asking), Some(Reply::new(UNAVAILABLE, NOT_TAKEN)));
}

#[test]
fn a_held_poll_keeps_a_request_waiting() {
    let agent = Agent::new();
    agent.advance(Duration::from_secs(60));
    let host = Arc::clone(&agent.host);
    // A poll that finds nothing yet, then the request it takes.
    let polling = thread::spawn(move || host.next(1, MAX_WAIT));
    agent.wait_for(|state| state.polls == 1);
    let (asking, _) = agent.ask(Action::List, true);
    let call = polling.join().unwrap().unwrap();
    assert_eq!(call.action, Action::List);
    assert!(agent.host.answer(1, &call.id, done("listed")).unwrap());
    assert_eq!(finished(asking), None);
}

#[test]
fn a_request_behind_a_taken_call_keeps_waiting() {
    let agent = Agent::new();
    let (first, _) = agent.ask(
        Action::Snapshot(SnapshotParams {
            name: None,
            memory: true,
        }),
        true,
    );
    agent.wait_for(|state| state.waiting() == 1);
    let (second, _) = agent.ask(Action::Status, true);
    agent.wait_for(|state| state.waiting() == 2);
    let call = agent.host.next(1, Duration::ZERO).unwrap();

    agent.advance(Duration::from_secs(90));
    thread::sleep(Duration::from_millis(50));
    assert!(
        !second.is_finished(),
        "a long memory snapshot holds the next"
    );

    assert!(agent.host.answer(1, &call.id, done("saved")).unwrap());
    assert_eq!(finished(first), None);
    agent.advance(UNTAKEN);
    assert_eq!(finished(second).unwrap().code, UNAVAILABLE);
}

#[test]
fn a_closed_host_connection_holds_a_taken_request_for_a_notice() {
    let agent = Agent::new();
    agent
        .host
        .notice(notice(1, json!({ "at": "10:00", "booted": true })));
    let (asking, _) = agent.ask(
        Action::Snapshot(SnapshotParams {
            name: None,
            memory: true,
        }),
        true,
    );
    agent.wait_for(|state| state.waiting() == 1);
    let call = agent.host.next(1, Duration::ZERO).unwrap();
    agent.host.closed(1);
    assert!(agent.host.answer(1, &call.id, done("late")).is_err());
    agent.advance(ORPHANED - Duration::from_secs(1));
    agent
        .host
        .notice(notice(2, json!({ "at": "10:05", "booted": false })));
    let reply = finished(asking).unwrap();
    assert_eq!(reply.code, REVERTED);
    assert_eq!(reply.message, "notice 2");
    assert_eq!(reply.notice.unwrap()["sequence"], 2);

    let (orphaned, _) = agent.ask(Action::Restart, true);
    agent.wait_for(|state| state.waiting() == 1);
    agent.host.next(3, Duration::ZERO).unwrap();
    agent.host.closed(3);
    agent
        .host
        .notice(notice(3, json!({ "at": "10:05", "booted": false })));
    agent.advance(ORPHANED);
    assert_eq!(
        finished(orphaned),
        Some(Reply::new(REFUSED, CONNECTION_CLOSED))
    );
}

#[test]
fn a_host_next_still_waiting_for_a_closed_connection_takes_nothing() {
    let agent = Agent::new();
    let host = Arc::clone(&agent.host);
    let stale = thread::spawn(move || host.next(1, MAX_WAIT));
    agent.wait_for(|state| state.polls == 1);
    agent.host.closed(1);
    let (asking, _) = agent.ask(Action::Status, true);
    agent.wait_for(|state| state.waiting() == 1);

    assert_eq!(joined(stale), None);
    assert!(agent.host.next(1, Duration::ZERO).is_none());
    let call = agent
        .host
        .next(2, Duration::ZERO)
        .expect("the next connection takes it");
    assert!(agent.host.answer(2, &call.id, done("status")).unwrap());
    assert_eq!(finished(asking), None);
}

#[test]
fn the_first_memory_revert_after_the_notice_of_a_machine_never_reverted_ends_requests_with_3() {
    let agent = Agent::new();
    agent.host.notice(
        Notice::parse(json!({ "sequence": 0, "message": "OSMates reverted this machine." }))
            .unwrap(),
    );
    let (taken, _) = agent.ask(snapshot("m1"), true);
    agent.wait_for(|state| state.waiting() == 1);
    agent.host.next(1, Duration::ZERO).unwrap();
    let (waiting, _) = agent.ask(Action::Status, true);
    agent.wait_for(|state| state.waiting() == 1);

    let memory = json!({ "snapshot": "6f1c", "name": "m1", "at": "10:15", "booted": false });
    agent.host.notice(notice(1, memory.clone()));
    for asking in [taken, waiting] {
        let reply = finished(asking).unwrap();
        assert_eq!(reply.code, REVERTED);
        assert_eq!(reply.notice.as_ref().unwrap()["revert"], memory);
    }
}

#[test]
fn a_newer_memory_notice_ends_waiting_and_taken_requests_with_3() {
    let agent = Agent::new();
    agent
        .host
        .notice(notice(4, json!({ "at": "09:00", "booted": true })));
    let (taken, _) = agent.ask(snapshot("m1"), true);
    agent.wait_for(|state| state.waiting() == 1);
    agent.host.next(1, Duration::ZERO).unwrap();
    let (waiting, _) = agent.ask(Action::Status, true);
    agent.wait_for(|state| state.waiting() == 1);

    let memory = json!({ "snapshot": "6f1c", "name": "m1", "at": "10:15", "booted": false });
    agent.host.notice(notice(5, memory.clone()));
    for asking in [taken, waiting] {
        let reply = finished(asking).unwrap();
        assert_eq!(reply.code, REVERTED);
        assert_eq!(reply.notice.as_ref().unwrap()["revert"], memory);
    }
}

#[test]
fn a_booted_or_older_notice_only_keeps_it() {
    let agent = Agent::new();
    // The first notice an agent hears is kept: nothing is newer than nothing.
    agent
        .host
        .notice(notice(5, json!({ "at": "10:00", "booted": false })));
    let (asking, _) = agent.ask(Action::Status, true);
    agent.wait_for(|state| state.waiting() == 1);
    agent
        .host
        .notice(notice(4, json!({ "at": "11:00", "booted": false })));
    agent
        .host
        .notice(notice(6, json!({ "at": "11:00", "booted": true })));
    // A restart raises the sequence and leaves the revert as it was.
    agent
        .host
        .notice(notice(7, json!({ "at": "11:00", "booted": true })));
    thread::sleep(Duration::from_millis(50));
    assert!(!asking.is_finished());
    assert_eq!(agent.host.state().notice.as_ref().unwrap().sequence, 7);
    let call = agent.host.next(1, Duration::ZERO).unwrap();
    assert!(agent.host.answer(1, &call.id, done("status")).unwrap());
    assert_eq!(finished(asking), None);
}

#[test]
fn answer_reaches_the_caller_and_says_delivered() {
    let agent = Agent::new();
    let (asking, delivered) = agent.ask(Action::Restart, true);
    agent.wait_for(|state| state.waiting() == 1);
    let call = agent.host.next(7, Duration::ZERO).unwrap();
    assert!(
        agent.host.answer(8, &call.id, done("other")).is_err(),
        "only the taker answers"
    );
    let answer = HostAnswer {
        status: AnswerStatus::Refused,
        message: "dev is restarting".to_string(),
        result: Some(json!({ "state": "restarting" })),
    };
    assert!(agent.host.answer(7, &call.id, answer).unwrap());
    let reply = delivered.recv_timeout(Duration::from_secs(5)).unwrap();
    assert_eq!(reply.code, REFUSED);
    assert_eq!(reply.message, "dev is restarting");
    assert_eq!(reply.result, Some(json!({ "state": "restarting" })));
    assert_eq!(finished(asking), None);
    assert!(agent.host.answer(7, &call.id, done("again")).is_err());
}

#[test]
fn a_gone_caller_answers_not_delivered() {
    let agent = Agent::new();
    let (asking, _) = agent.ask(Action::List, false);
    agent.wait_for(|state| state.waiting() == 1);
    let call = agent.host.next(1, Duration::ZERO).unwrap();
    assert!(!agent.host.answer(1, &call.id, done("listed")).unwrap());
    assert_eq!(finished(asking), None);
}

#[test]
fn a_caller_that_left_before_it_was_taken_is_dropped() {
    let agent = Agent::new();
    let host = Arc::clone(&agent.host);
    let left = Arc::new(std::sync::atomic::AtomicBool::new(false));
    let leaving = Arc::clone(&left);
    let asking = thread::spawn(move || {
        host.ask(
            Action::Status,
            Caller::new("root", "0", 1, "sh", true),
            Box::new(|_| true),
            move || leaving.load(std::sync::atomic::Ordering::SeqCst),
        )
    });
    agent.wait_for(|state| state.waiting() == 1);
    left.store(true, std::sync::atomic::Ordering::SeqCst);
    agent.host.poke();
    assert_eq!(finished(asking), None);
    assert!(agent.host.next(1, Duration::ZERO).is_none());
}

#[test]
fn names_refuse_control_bidi_and_tag_characters() {
    let request = |name: &str| {
        serde_json::to_vec(&json!({ "action": "snapshot", "params": { "name": name } })).unwrap()
    };
    assert!(parse_request(&request("before-tests")).is_ok());
    assert!(parse_request(&request(&"é".repeat(100))).is_ok());
    for bad in [
        "",
        "   ",
        &"a".repeat(101),
        "tab\there",
        "line\nbreak",
        "bell\u{7}",
        "right\u{202E}left",
        "isolate\u{2066}x",
        "mark\u{200F}",
        "tag\u{E0041}",
        "arabic\u{061C}",
    ] {
        assert!(parse_request(&request(bad)).is_err(), "{bad:?}");
    }
    let revert = |snapshot: &str| {
        serde_json::to_vec(&json!({ "action": "revert", "params": { "snapshot": snapshot } }))
            .unwrap()
    };
    assert!(parse_request(&revert("6f1c0000-0000-0000-0000-000000000000")).is_ok());
    assert!(parse_request(&revert(&"x".repeat(101))).is_err());
    assert!(parse_request(&revert("a\u{202E}b")).is_err());
}

#[test]
fn unknown_fields_are_refused() {
    for request in [
        json!({ "action": "status", "extra": 1 }),
        json!({ "action": "snapshot", "params": { "name": "x", "size": 1 } }),
        json!({ "action": "revert", "params": { "snapshot": "x", "force": true } }),
        json!({ "action": "revert", "params": {} }),
        json!({ "action": "shutdown" }),
        json!({ "params": {} }),
        json!(["status"]),
    ] {
        assert!(
            parse_request(&serde_json::to_vec(&request).unwrap()).is_err(),
            "{request}"
        );
    }
    for request in [
        json!({ "action": "status" }),
        json!({ "action": "list" }),
        json!({ "action": "restart" }),
        json!({ "action": "snapshot", "params": {} }),
        json!({ "action": "snapshot", "params": { "memory": true } }),
    ] {
        assert!(
            parse_request(&serde_json::to_vec(&request).unwrap()).is_ok(),
            "{request}"
        );
    }
}

#[test]
fn the_host_methods_check_their_params() {
    let agent = Agent::new();
    let params = |value: Value| serde_json::from_value(value);
    assert!(next(&agent.host, 1, params(json!({ "waitMs": 10_001 })).unwrap()).is_err());
    let none = next(&agent.host, 1, params(json!({ "waitMs": 0 })).unwrap()).unwrap();
    assert_eq!(serde_json::to_value(none).unwrap(), json!({}));
    assert!(serde_json::from_value::<NextParams>(json!({ "waitMs": 0, "more": 1 })).is_err());
    let short = serde_json::from_value(json!({
        "id": "abc", "answer": { "status": "done", "message": "x" },
    }))
    .unwrap();
    assert!(answer(&agent.host, 1, short).is_err());
    assert!(
        serde_json::from_value::<AnswerParams>(json!({
            "id": "0".repeat(32), "answer": { "status": "maybe", "message": "x" },
        }))
        .is_err()
    );
    for wrong in [
        json!({ "notice": { "sequence": 1, "revert": 3 } }),
        json!({ "notice": { "sequence": "one" } }),
    ] {
        assert!(crate::host::notice(&agent.host, serde_json::from_value(wrong).unwrap()).is_err());
    }
}

// osmates-agent/tests/fixtures/host-requests: each verb, oversize headers and bad names, read as a local caller's
// frame (ADR-0103 point 7, agent_host_request).
#[test]
fn replays_the_host_request_corpus() {
    let corpus =
        std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/host-requests");
    let mut seen = 0;
    for entry in std::fs::read_dir(&corpus).unwrap() {
        let path = entry.unwrap().path();
        let bytes = std::fs::read(&path).unwrap();
        let expected = path
            .file_name()
            .unwrap()
            .to_string_lossy()
            .starts_with("ok-");
        let parsed = crate::protocol::read_message_within(&mut bytes.as_slice(), MAX_REQUEST, 0)
            .ok()
            .flatten()
            .ok_or_else(|| "frame".to_string())
            .and_then(|message| parse_request(&message.json));
        assert_eq!(parsed.is_ok(), expected, "{}", path.display());
        seen += 1;
    }
    assert!(seen >= 10, "{seen} seeds");
}
