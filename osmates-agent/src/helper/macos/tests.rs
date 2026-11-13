use std::io::{Read, Write};
use std::process::{Command, Stdio};
use std::sync::atomic::AtomicUsize;

use super::desktop::start_through;
use super::*;
use crate::accessibility::walk::Accessibility;
use crate::accessibility::walk::tests::{FakeSource, button, rect};
use crate::clipboard::macos::tests::{Board, FakePasteboard, guest};
use crate::helper::macos::drags::Event;
use crate::helper::macos::drags::tests::{FakeSurface, QUICK};
use crate::helper::wire::header;
use crate::local_folder::prepare;

const EPOCH: &str = "0123456789abcdef";
const CHECKS: TrustChecks = TrustChecks {
    every: Duration::from_millis(20),
    until: Duration::from_secs(2),
    recheck: Duration::from_millis(300),
};

fn me() -> u32 {
    // SAFETY: no memory requirements.
    unsafe { libc::getuid() }
}

fn folder(name: &str) -> PathBuf {
    let folder = std::env::temp_dir().join(format!("osmates-helper-{name}-{}", std::process::id()));
    let _ = fs::remove_dir_all(&folder);
    let _ = fs::remove_file(&folder);
    folder
}

#[derive(Default)]
struct Fake {
    trusted: AtomicBool,
    // A grant that only a process started after it reads, as on macOS 27.2.
    anew: AtomicBool,
    checks: AtomicUsize,
    // How long that new process takes to answer.
    check_takes: Mutex<Duration>,
    // What trusted() answers when AX does not load.
    broken: Mutex<Option<RpcError>>,
    asks: AtomicUsize,
    restarts: AtomicUsize,
    // What the next restart does, as the next process would.
    restarted: Mutex<Option<Box<dyn FnOnce() + Send>>>,
    ended: Mutex<Option<i32>>,
    // How long each of the AX thread's calls takes.
    hangs: Arc<Mutex<Duration>>,
    jobs: Arc<AtomicUsize>,
    forgets: Arc<AtomicUsize>,
    // What each `session locale` child was given, and how long it takes once started.
    locales: Mutex<Vec<Option<Value>>>,
    locale_takes: Mutex<Duration>,
    locale_started: AtomicBool,
    board: Arc<Mutex<Board>>,
    // What pasteboard() answers when AppKit does not load.
    no_appkit: Mutex<Option<RpcError>>,
    locked: AtomicBool,
    staging: Mutex<Option<PathBuf>>,
    surface: Arc<FakeSurface>,
    // The program a capture runs, and how often one ran and macOS was asked to let it record.
    capture: Mutex<Option<PathBuf>>,
    captures: AtomicUsize,
    record_asks: AtomicUsize,
}

impl Host for Arc<Fake> {
    fn trusted(&self) -> Result<bool, RpcError> {
        match self.broken.lock().unwrap().clone() {
            Some(error) => Err(error),
            None => Ok(self.trusted.load(Ordering::SeqCst)),
        }
    }

    fn trusted_in_a_new_process(&self) -> bool {
        let takes = *self.check_takes.lock().unwrap();
        thread::sleep(takes);
        self.checks.fetch_add(1, Ordering::SeqCst);
        self.anew.load(Ordering::SeqCst) || self.trusted.load(Ordering::SeqCst)
    }

    fn ask(&self) {
        self.asks.fetch_add(1, Ordering::SeqCst);
    }

    fn restart(&self) {
        self.restarts.fetch_add(1, Ordering::SeqCst);
        let next = self.restarted.lock().unwrap().take();
        if let Some(next) = next {
            next();
        }
    }

    fn end(&self, code: i32) {
        *self.ended.lock().unwrap() = Some(code);
    }

    fn locale(&self, set: Option<Value>) -> Result<Value, RpcError> {
        self.locale_started.store(true, Ordering::SeqCst);
        let takes = *self.locale_takes.lock().unwrap();
        thread::sleep(takes);
        self.locales.lock().unwrap().push(set.clone());
        Ok(json!({ "layout": "com.apple.keylayout.Dvorak", "set": set }))
    }

    fn pasteboard(&self) -> Result<Box<dyn Pasteboard>, RpcError> {
        match self.no_appkit.lock().unwrap().clone() {
            Some(error) => Err(error),
            None => Ok(Box::new(FakePasteboard(Arc::clone(&self.board)))),
        }
    }

    fn staging_folder(&self) -> io::Result<PathBuf> {
        let mut staging = self.staging.lock().unwrap();
        let folder = staging
            .get_or_insert_with(|| folder(&format!("staging-{:p}", Arc::as_ptr(&self.board))))
            .clone();
        fs::create_dir_all(&folder)?;
        Ok(folder)
    }

    fn require_unlocked(&self) -> Result<(), RpcError> {
        if self.locked.load(Ordering::SeqCst) {
            return Err(RpcError::screen_locked("dat"));
        }
        Ok(())
    }

    fn surface(&self) -> Result<Arc<dyn Surface>, RpcError> {
        Ok(Arc::new(Arc::clone(&self.surface)))
    }

    fn drag_timing(&self) -> Timing {
        QUICK
    }

    fn capture_program(&self) -> Result<PathBuf, RpcError> {
        self.captures.fetch_add(1, Ordering::SeqCst);
        self.capture
            .lock()
            .unwrap()
            .clone()
            .ok_or_else(|| failed("no capture program".into()))
    }

    fn ask_to_record(&self) {
        self.record_asks.fetch_add(1, Ordering::SeqCst);
    }

    fn accessibility(&self) -> Worker {
        let hangs = Arc::clone(&self.hangs);
        let jobs = Arc::clone(&self.jobs);
        let forgets = Arc::clone(&self.forgets);
        let mut source = FakeSource::new(Instant::now());
        let window = source.window(1, 10, "Finder", rect(0, 0, 400, 300));
        source.add(Some(window), button("OK", 10));
        let mut accessibility = Accessibility::new(source, 7);
        Box::new(move |job, arrived| {
            if matches!(job, Job::Forget) {
                forgets.fetch_add(1, Ordering::SeqCst);
            } else {
                jobs.fetch_add(1, Ordering::SeqCst);
            }
            let hangs = *hangs.lock().unwrap();
            thread::sleep(hangs);
            accessibility.serve(job, arrived)
        })
    }
}

fn fake(trusted: bool) -> Arc<Fake> {
    let fake = Arc::new(Fake::default());
    fake.trusted.store(trusted, Ordering::SeqCst);
    fake
}

fn tree_params() -> Value {
    json!({ "scope": "screen", "timeoutMs": 500, "epoch": EPOCH })
}

fn own() -> PathBuf {
    PathBuf::from(
        "/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-agent",
    )
}

fn ours(uid: u32) -> Facts {
    Facts {
        uid,
        signed: true,
        path: Some(own()),
    }
}

// A helper's end of a socket pair, which says hello as the session helper does.
fn hello(stream: &mut UnixStream, allowed: bool) -> Reader {
    let hello = json!({ "build": "ab12cd34".repeat(8), "allowed": allowed });
    write_call(stream, HELLO_ID, "hello", hello, &[]).unwrap();
    let mut reader = Reader::with_descriptors(stream.try_clone().unwrap());
    let (json, _) = reader.next().unwrap();
    match message(&json).unwrap() {
        Message::Answer(answer) => {
            assert_eq!(answer.id, HELLO_ID);
            assert_eq!(answer.outcome().unwrap(), json!({}));
        }
        Message::Call(_) => panic!("the daemon answers hello"),
    }
    reader
}

// The daemon's end of a pair taken by the registry, whose helper end is returned.
fn connected(registry: &Arc<Registry>, facts: Facts) -> UnixStream {
    let (helper, daemon) = UnixStream::pair().unwrap();
    let registry = Arc::clone(registry);
    thread::spawn(move || registry.accept(daemon, |_| Ok(facts), &own()));
    helper
}

fn wait_until(mut done: impl FnMut() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(5);
    while !done() {
        assert!(Instant::now() < deadline, "timed out");
        thread::sleep(Duration::from_millis(5));
    }
}

// A Session served over a socket pair the registry took; the helper's end comes back.
fn serve_on(registry: &Arc<Registry>, uid: u32, session: &Arc<Session<Arc<Fake>>>) -> UnixStream {
    let mut stream = connected(registry, ours(uid));
    let reader = hello(&mut stream, matches!(session.host.trusted(), Ok(true)));
    let serving = Arc::clone(session);
    thread::spawn(move || serving.serve(reader));
    wait_until(|| registry.connected(uid).is_some());
    stream
}

fn served(registry: &Arc<Registry>, uid: u32, host: Arc<Fake>) -> Arc<Session<Arc<Fake>>> {
    let session = Session::timed(host, CHECKS, KEEP);
    serve_on(registry, uid, &session);
    session
}

fn call(registry: &Registry, uid: u32, method: &str, params: Value) -> Outcome {
    registry.call(uid, "dat", method, params, &[], Duration::from_secs(5))
}

#[test]
fn the_daemon_takes_a_helper_of_its_own_code_and_a_user() {
    assert_eq!(admit(&ours(501), &own()), Ok(()));
    let registry = Arc::new(Registry::default());
    let mut stream = connected(&registry, ours(501));
    hello(&mut stream, true);
    wait_until(|| registry.connected(501).is_some());
    assert!(registry.connected(502).is_none());
}

#[test]
fn root_and_foreign_code_are_refused() {
    let root = Facts { uid: 0, ..ours(0) };
    assert_eq!(admit(&root, &own()), Err("it runs as root"));
    let unsigned = Facts {
        signed: false,
        ..ours(501)
    };
    assert_eq!(
        admit(&unsigned, &own()),
        Err("its code fails this agent's signature check")
    );
    let elsewhere = Facts {
        path: Some(PathBuf::from("/tmp/osmates-agent")),
        ..ours(501)
    };
    assert_eq!(
        admit(&elsewhere, &own()),
        Err("it is not this agent's code")
    );
    let unknown = Facts {
        path: None,
        ..ours(501)
    };
    assert!(admit(&unknown, &own()).is_err());

    let registry = Arc::new(Registry::default());
    for facts in [root, unsigned, elsewhere] {
        let mut stream = connected(&registry, facts);
        let _ = write_call(
            &mut stream,
            HELLO_ID,
            "hello",
            json!({ "build": "", "allowed": true }),
            &[],
        );
        let mut byte = [0u8; 1];
        assert_eq!(
            stream.read(&mut byte).unwrap_or(0),
            0,
            "closed without an answer"
        );
    }
    assert!(registry.state().connections.is_empty());
    assert!(!registry.first_refusal(0), "logged once per user");
}

#[test]
fn the_daemon_reads_its_peers_code_through_the_socket() {
    let own = super::own().expect("the test binary is signed");
    let (mine, _other) = UnixStream::pair().unwrap();
    assert_eq!(
        facts(&mine).unwrap(),
        Facts {
            uid: me(),
            signed: true,
            path: Some(own.path.clone()),
        }
    );

    // A program of Apple's connects.
    let folder = folder("peer");
    let listener = prepare(&folder, me()).unwrap().bind(SOCKET, 0o666).unwrap();
    let mut client = Command::new("/usr/bin/nc")
        .arg("-U")
        .arg(folder.join(SOCKET))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let (stream, _) = listener.accept().unwrap();
    let theirs = facts(&stream).unwrap();
    assert_eq!((theirs.uid, theirs.signed), (me(), false));
    assert!(theirs.path.is_some_and(|path| path != own.path));
    let registry = Registry::default();
    registry.accept(stream, facts, &own.path);
    assert!(registry.state().connections.is_empty());
    let _ = client.kill();
    let mut said = Vec::new();
    client
        .stdout
        .take()
        .unwrap()
        .read_to_end(&mut said)
        .unwrap();
    let _ = client.wait();
    assert!(said.is_empty(), "refused without an answer");
    fs::remove_dir_all(&folder).unwrap();
}

#[test]
fn a_newer_helper_of_a_user_replaces_the_older() {
    let registry = Arc::new(Registry::default());
    let mut older = connected(&registry, ours(501));
    hello(&mut older, true);
    wait_until(|| registry.connected(501).is_some());
    let first = registry.connected(501).unwrap().generation;
    let mut newer = connected(&registry, ours(501));
    hello(&mut newer, true);
    wait_until(|| {
        registry
            .connected(501)
            .is_some_and(|connection| connection.generation != first)
    });
    let mut byte = [0u8; 1];
    assert_eq!(older.read(&mut byte).unwrap_or(0), 0, "the older is closed");
    wait_until(|| registry.connected(501).is_some());
    assert_eq!(registry.state().connections.len(), 1);
}

#[test]
fn requests_go_to_the_console_users_helper() {
    let registry = Arc::new(Registry::default());
    let theirs = fake(true);
    let mine = fake(true);
    served(&registry, 502, Arc::clone(&theirs));
    served(&registry, 501, Arc::clone(&mine));
    let resident = resident(&registry, Some(("dat".into(), 501)), Duration::from_secs(1)).unwrap();
    assert_eq!((resident.uid, resident.user.as_str()), (501, "dat"));
    let (tree, _) = call(&registry, resident.uid, "tree", tree_params()).unwrap();
    assert_eq!(tree["elements"][0]["name"], "Finder");
    assert_eq!(mine.jobs.load(Ordering::SeqCst), 1);
    assert_eq!(theirs.jobs.load(Ordering::SeqCst), 0);
}

#[test]
fn no_helper_within_the_wait_says_it_is_not_running() {
    let registry = Registry::default();
    let started = Instant::now();
    let error = resident(
        &registry,
        Some(("dat".into(), 501)),
        Duration::from_millis(200),
    )
    .err()
    .unwrap();
    assert!(
        started.elapsed() < Duration::from_secs(1),
        "the request's time, when shorter"
    );
    assert_eq!(
        (error.code, error.message.as_str()),
        (
            RpcError::SYSTEM_ERROR,
            "the session helper of dat is not running"
        )
    );
    assert_eq!(
        registry
            .call(
                501,
                "dat",
                "tree",
                tree_params(),
                &[],
                Duration::from_secs(1)
            )
            .unwrap_err(),
        not_running("dat")
    );
}

#[test]
fn nobody_at_the_screen_is_32008() {
    let error = resident(&Registry::default(), None, Duration::from_secs(1))
        .err()
        .unwrap();
    assert_eq!(error, RpcError::not_signed_in(None));
}

#[test]
fn an_untrusted_helper_asks_once_and_answers_32011() {
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    served(&registry, 501, Arc::clone(&host));
    let (state, _) = call(&registry, 501, "state", json!({})).unwrap();
    assert_eq!(state, json!({ "allowed": false }));
    assert_eq!(host.asks.load(Ordering::SeqCst), 0, "no request, no prompt");
    for _ in 0..2 {
        let error = call(&registry, 501, "tree", tree_params()).unwrap_err();
        assert_eq!(error, RpcError::permission_missing());
    }
    let act = json!({ "ref": "kqzxw41", "action": "invoke", "epoch": EPOCH });
    assert_eq!(
        call(&registry, 501, "act", act).unwrap_err().code,
        RpcError::PERMISSION
    );
    assert_eq!(host.asks.load(Ordering::SeqCst), 1);
    assert_eq!(host.jobs.load(Ordering::SeqCst), 0, "AX never ran");
}

#[test]
fn ax_that_does_not_load_answers_what_is_missing() {
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    let missing = RpcError::new(
        RpcError::SYSTEM_ERROR,
        "ApplicationServices has no AXIsProcessTrusted",
    );
    *host.broken.lock().unwrap() = Some(missing.clone());
    served(&registry, 501, Arc::clone(&host));
    assert_eq!(
        call(&registry, 501, "tree", tree_params()).unwrap_err(),
        missing
    );
    assert_eq!(
        call(&registry, 501, "state", json!({})).unwrap_err(),
        missing
    );
    assert_eq!(
        read_allowed(&registry, 501, "dat"),
        None,
        "session/state leaves the permission out"
    );
    assert_eq!(host.asks.load(Ordering::SeqCst), 0, "no prompt");
    assert_eq!(host.jobs.load(Ordering::SeqCst), 0);
}

#[test]
fn a_grant_seen_at_any_check_restarts_the_helper_before_ax() {
    // At a read, which the helper the restart starts answers.
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    let session = Session::timed(Arc::clone(&host), CHECKS, KEEP);
    let first = serve_on(&registry, 501, &session);
    let next = fake(true);
    *host.restarted.lock().unwrap() = Some(Box::new({
        let registry = Arc::clone(&registry);
        let next = Arc::clone(&next);
        move || {
            wait_until(|| !registry.state().restarting.is_empty());
            first.shutdown(std::net::Shutdown::Both).unwrap();
            served(&registry, 501, next);
        }
    }));
    host.trusted.store(true, Ordering::SeqCst);
    let (tree, _) = call(&registry, 501, "tree", tree_params()).unwrap();
    assert_eq!(tree["elements"][0]["name"], "Finder");
    assert_eq!(host.restarts.load(Ordering::SeqCst), 1);
    assert_eq!(host.jobs.load(Ordering::SeqCst), 0);
    assert_eq!(next.jobs.load(Ordering::SeqCst), 1);

    // At a state read, which is answered first.
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    served(&registry, 501, Arc::clone(&host));
    host.trusted.store(true, Ordering::SeqCst);
    let (state, _) = call(&registry, 501, "state", json!({})).unwrap();
    assert_eq!(state, json!({ "allowed": true }));
    wait_until(|| host.restarts.load(Ordering::SeqCst) == 1);

    // At the poll after asking.
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    served(&registry, 501, Arc::clone(&host));
    assert!(call(&registry, 501, "tree", tree_params()).is_err());
    assert_eq!(host.restarts.load(Ordering::SeqCst), 0);
    host.trusted.store(true, Ordering::SeqCst);
    wait_until(|| host.restarts.load(Ordering::SeqCst) == 1);

    // A helper trusted from its start does not restart.
    let registry = Arc::new(Registry::default());
    let host = fake(true);
    served(&registry, 501, Arc::clone(&host));
    assert!(call(&registry, 501, "tree", tree_params()).is_ok());
    assert_eq!(host.restarts.load(Ordering::SeqCst), 0);
}

// macOS 27.2 keeps a process's first answer, so only a new process of the helper's code reads the grant.
#[test]
fn a_grant_only_a_new_process_sees_restarts_the_helper() {
    // At a read, which the next helper answers.
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    let session = Session::timed(Arc::clone(&host), CHECKS, KEEP);
    let first = serve_on(&registry, 501, &session);
    let next = fake(true);
    *host.restarted.lock().unwrap() = Some(Box::new({
        let registry = Arc::clone(&registry);
        let next = Arc::clone(&next);
        move || {
            wait_until(|| !registry.state().restarting.is_empty());
            first.shutdown(std::net::Shutdown::Both).unwrap();
            served(&registry, 501, next);
        }
    }));
    host.anew.store(true, Ordering::SeqCst);
    let (tree, _) = call(&registry, 501, "tree", tree_params()).unwrap();
    assert_eq!(tree["elements"][0]["name"], "Finder");
    assert_eq!(host.restarts.load(Ordering::SeqCst), 1);
    assert_eq!(
        host.asks.load(Ordering::SeqCst),
        0,
        "no request once allowed"
    );
    assert_eq!(host.jobs.load(Ordering::SeqCst), 0);
    assert_eq!(next.jobs.load(Ordering::SeqCst), 1);

    // At a state read, which answers within the daemon's wait however long the new process takes.
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    *host.check_takes.lock().unwrap() = STATE_WAIT * 2;
    host.anew.store(true, Ordering::SeqCst);
    let checks = TrustChecks {
        recheck: Duration::ZERO,
        ..CHECKS
    };
    let session = Session::timed(Arc::clone(&host), checks, KEEP);
    serve_on(&registry, 501, &session);
    assert_eq!(read_allowed(&registry, 501, "dat"), Some(false));
    wait_until(|| host.restarts.load(Ordering::SeqCst) == 1);
    assert_eq!(host.checks.load(Ordering::SeqCst), 1);

    // State reads within the recheck's time start no process.
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    let checks = TrustChecks {
        recheck: Duration::from_secs(60),
        ..CHECKS
    };
    let session = Session::timed(Arc::clone(&host), checks, KEEP);
    serve_on(&registry, 501, &session);
    assert_eq!(read_allowed(&registry, 501, "dat"), Some(false));
    wait_until(|| host.checks.load(Ordering::SeqCst) == 1);
    let first = *session.checked.lock().unwrap();
    host.anew.store(true, Ordering::SeqCst);
    // Each read is served after the one before it decided, so all but the last decided by the end.
    for _ in 0..3 {
        assert_eq!(read_allowed(&registry, 501, "dat"), Some(false));
    }
    assert_eq!(*session.checked.lock().unwrap(), first);
    assert_eq!(host.restarts.load(Ordering::SeqCst), 0);

    // At the poll after asking.
    let registry = Arc::new(Registry::default());
    let host = fake(false);
    served(&registry, 501, Arc::clone(&host));
    assert!(call(&registry, 501, "tree", tree_params()).is_err());
    assert_eq!(host.asks.load(Ordering::SeqCst), 1);
    host.anew.store(true, Ordering::SeqCst);
    wait_until(|| host.restarts.load(Ordering::SeqCst) == 1);

    // A helper trusted from its start starts no process.
    let registry = Arc::new(Registry::default());
    let host = fake(true);
    served(&registry, 501, Arc::clone(&host));
    assert!(call(&registry, 501, "state", json!({})).is_ok());
    assert!(call(&registry, 501, "tree", tree_params()).is_ok());
    assert_eq!(host.checks.load(Ordering::SeqCst), 0);
}

#[test]
fn calls_pending_at_a_restart_go_to_the_next_helper() {
    let registry = Arc::new(Registry::default());
    let mut first = connected(&registry, ours(501));
    let mut reader = hello(&mut first, false);
    wait_until(|| registry.connected(501).is_some());
    let pending = {
        let registry = Arc::clone(&registry);
        thread::spawn(move || call(&registry, 501, "tree", tree_params()))
    };
    let (json, data) = reader.next().unwrap();
    let (asked, _) = Calls::default().take(&json, data).unwrap().unwrap();
    assert_eq!(asked.method, "tree");
    write_call(&mut first, RESTART_ID, "restart", json!({}), &[]).unwrap();
    drop(reader);
    first.shutdown(std::net::Shutdown::Both).unwrap();
    wait_until(|| registry.connected(501).is_none());

    let mut next = connected(&registry, ours(501));
    let mut reader = hello(&mut next, true);
    let (json, data) = reader.next().unwrap();
    let (again, _) = Calls::default().take(&json, data).unwrap().unwrap();
    assert_eq!((again.id, again.method.as_str()), (asked.id, "tree"));
    write_answer(&mut next, again.id, &Ok(json!({ "elements": [] }))).unwrap();
    let (answer, _) = pending.join().unwrap().unwrap();
    assert_eq!(answer, json!({ "elements": [] }));

    // A helper that ends without restart fails what it owed.
    let pending = {
        let registry = Arc::clone(&registry);
        thread::spawn(move || call(&registry, 501, "tree", tree_params()))
    };
    reader.next().unwrap();
    next.shutdown(std::net::Shutdown::Both).unwrap();
    let error = pending.join().unwrap().unwrap_err();
    assert_eq!(
        error.message,
        format!("the session helper of {} ended", user_name(501))
    );
}

#[test]
fn answers_go_back_only_on_the_connection_that_asked() {
    let host = fake(true);
    *host.hangs.lock().unwrap() = Duration::from_millis(600);
    let session = Session::timed(Arc::clone(&host), CHECKS, KEEP);
    let first = Arc::new(Registry::default());
    let stream = serve_on(&first, 501, &session);
    let pending = {
        let first = Arc::clone(&first);
        thread::spawn(move || call(&first, 501, "tree", tree_params()))
    };
    wait_until(|| host.jobs.load(Ordering::SeqCst) == 1);
    stream.shutdown(std::net::Shutdown::Both).unwrap();
    assert!(
        pending.join().unwrap().is_err(),
        "the daemon that asked is gone"
    );

    // The daemon starts again and numbers its calls from the same id.
    let second = Arc::new(Registry::default());
    serve_on(&second, 501, &session);
    let act = json!({ "ref": "kqzxw41", "action": "invoke", "epoch": EPOCH, "timeoutMs": 3000 });
    let error = call(&second, 501, "act", act).unwrap_err();
    assert_eq!(error.code, RpcError::STALE, "{error:?}");
    assert_eq!(host.jobs.load(Ordering::SeqCst), 2);
}

#[test]
fn state_reads_the_permission_live() {
    let registry = Arc::new(Registry::default());
    assert_eq!(read_allowed(&registry, 501, "dat"), None, "no helper");
    let host = fake(true);
    served(&registry, 501, Arc::clone(&host));
    assert_eq!(read_allowed(&registry, 501, "dat"), Some(true));
    host.trusted.store(false, Ordering::SeqCst);
    assert_eq!(read_allowed(&registry, 501, "dat"), Some(false));
}

#[test]
fn a_helper_whose_executable_changed_ends_before_it_connects() {
    let folder = folder("identity");
    fs::create_dir_all(&folder).unwrap();
    let executable = folder.join("osmates-agent");
    fs::write(&executable, b"old").unwrap();
    let identity = file_identity(&executable);
    assert!(identity.is_some());
    fs::write(folder.join("new"), b"new").unwrap();
    fs::rename(folder.join("new"), &executable).unwrap();
    assert_ne!(
        file_identity(&executable),
        identity,
        "a package replaces the file"
    );
    fs::remove_dir_all(&folder).unwrap();

    let (mut connects, mut serves) = (0, 0);
    let changed = std::cell::Cell::new(false);
    let code = keep_connected(
        || changed.get(),
        || {
            connects += 1;
            Ok(())
        },
        |_| panic!("no wait after a connection"),
        |()| {
            serves += 1;
            changed.set(true);
        },
    );
    assert_eq!((code, connects, serves), (0, 1, 1));
}

#[test]
fn a_refused_helper_backs_off_and_stays() {
    let mut waits = Vec::new();
    let tries = std::cell::Cell::new(0);
    let code = keep_connected(
        || tries.get() == 9,
        || -> Result<(), String> {
            tries.set(tries.get() + 1);
            Err("refused".into())
        },
        |wait| waits.push(wait.as_secs()),
        |()| unreachable!(),
    );
    assert_eq!(code, 0);
    assert_eq!(waits, [1, 2, 4, 8, 16, 30, 30, 30, 30]);
}

#[test]
fn the_daemon_logs_each_helpers_build_and_permission() {
    assert_eq!(
        hello_line("dat", &"ab12cd34ef".repeat(6), true),
        "The session helper of dat: build ab12cd34, accessibility allowed"
    );
    assert_eq!(
        hello_line("dat", "\u{1b}[31mzz", false),
        "The session helper of dat: build 31, accessibility not allowed",
        "only the build's hex digits"
    );
    let registry = Arc::new(Registry::default());
    let mut stream = connected(&registry, ours(501));
    write_call(&mut stream, 5, "tree", tree_params(), &[]).unwrap();
    let mut byte = [0u8; 1];
    assert_eq!(stream.read(&mut byte).unwrap_or(0), 0, "hello comes first");
    let mut stream = connected(&registry, ours(501));
    write_call(
        &mut stream,
        HELLO_ID,
        "hello",
        json!({ "build": "x", "allowed": true, "more": 1 }),
        &[],
    )
    .unwrap();
    assert_eq!(
        stream.read(&mut byte).unwrap_or(0),
        0,
        "a hello of other fields"
    );
}

#[test]
fn tree_and_act_cross_the_socket_in_the_residents_frames() {
    let registry = Arc::new(Registry::default());
    served(&registry, 501, fake(true));
    let (tree, _) = call(&registry, 501, "tree", tree_params()).unwrap();
    let elements = tree["elements"].as_array().unwrap();
    assert_eq!(elements.len(), 2);
    let button = elements[1]["ref"].as_str().unwrap().to_string();
    let act = json!({ "ref": button, "action": "invoke", "epoch": EPOCH });
    let (result, _) = call(&registry, 501, "act", act).unwrap();
    assert_eq!(
        (result["pattern"].as_str(), result["answered"].as_bool()),
        (Some("Invoke"), Some(true))
    );
    let wrong = call(
        &registry,
        501,
        "tree",
        json!({ "epoch": EPOCH, "maxDepth": 0 }),
    )
    .unwrap_err();
    assert_eq!(wrong.code, RpcError::INVALID_PARAMS);
    let unknown = call(&registry, 501, "clipboard/read", json!({})).unwrap_err();
    assert_eq!(unknown.code, RpcError::METHOD_NOT_FOUND);
}

#[test]
fn a_stuck_ax_call_answers_then_ends_the_helper() {
    let registry = Arc::new(Registry::default());
    let host = fake(true);
    served(&registry, 501, Arc::clone(&host));
    assert!(call(&registry, 501, "tree", tree_params()).is_ok());

    *host.hangs.lock().unwrap() = Duration::from_secs(4);
    let started = Instant::now();
    let running = {
        let registry = Arc::clone(&registry);
        thread::spawn(move || call(&registry, 501, "tree", tree_params()))
    };
    wait_until(|| host.jobs.load(Ordering::SeqCst) == 2);
    // Queued past the running call's deadline plus 2 seconds.
    let queued = json!({ "scope": "screen", "timeoutMs": 4000, "epoch": EPOCH });
    let queued = call(&registry, 501, "tree", queued).unwrap_err();
    let running = running.join().unwrap().unwrap_err();
    for error in [running, queued] {
        assert_eq!(error.message, "an app in the guest is not answering AX");
    }
    assert!(
        started.elapsed() >= Duration::from_millis(2500),
        "2 s past its deadline"
    );
    wait_until(|| *host.ended.lock().unwrap() == Some(1));
}

#[test]
fn refs_are_dropped_a_keep_after_the_last_request() {
    let registry = Arc::new(Registry::default());
    let host = fake(true);
    let keep = Duration::from_millis(300);
    let session = Session::timed(Arc::clone(&host), CHECKS, keep);
    serve_on(&registry, 501, &session);
    let started = Instant::now();
    assert!(call(&registry, 501, "tree", tree_params()).is_ok());
    wait_until(|| host.forgets.load(Ordering::SeqCst) == 1);
    assert!(started.elapsed() >= keep);
    thread::sleep(keep * 2);
    assert_eq!(
        host.forgets.load(Ordering::SeqCst),
        1,
        "once per quiet spell"
    );
    assert!(call(&registry, 501, "tree", tree_params()).is_ok());
    wait_until(|| host.forgets.load(Ordering::SeqCst) == 2);
}

#[test]
fn the_helper_refuses_a_server_that_is_not_root() {
    let folder = folder("server");
    let session = Session::timed(fake(true), CHECKS, KEEP);
    let prepared = prepare(&folder, me()).unwrap();
    let _listener = prepared.bind("refused", 0o666).unwrap();
    let error = session
        .connect(&folder.join("refused"), 0, "build")
        .err()
        .unwrap();
    assert_eq!(
        error,
        format!("the socket is uid {}'s, not the agent's", me())
    );

    let socket = folder.join(SOCKET);
    let listener = prepared.bind(SOCKET, 0o666).unwrap();
    let answering = thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let (json, _) = Reader::new(stream.try_clone().unwrap()).next().unwrap();
        assert!(matches!(message(&json), Ok(Message::Call(call)) if call.method == "hello"));
        let answer = serde_json::to_vec(&Answer::new(HELLO_ID, &Ok(json!({})))).unwrap();
        let state = call_frames(2, "state", json!({}), &[]);
        let mut both = header(&answer, &[]).to_vec();
        both.extend_from_slice(&answer);
        both.extend_from_slice(&header(&state[0].0, &[]));
        both.extend_from_slice(&state[0].0);
        stream.write_all(&both).unwrap();
        stream
    });
    let mut reader = session.connect(&socket, me(), "build").unwrap();
    let (json, _) = reader.next().unwrap();
    assert!(
        matches!(message(&json), Ok(Message::Call(call)) if call.method == "state"),
        "what came with hello's answer is kept"
    );
    drop(answering.join().unwrap());
    fs::remove_dir_all(&folder).unwrap();
}

// The child runs off the connection's thread, so a state read is answered while it works (ADR-0125).
#[test]
fn set_locale_runs_the_child() {
    let registry = Arc::new(Registry::default());
    let host = fake(true);
    *host.locale_takes.lock().unwrap() = Duration::from_secs(2);
    served(&registry, 501, Arc::clone(&host));
    let values = json!({ "languages": ["en-GB"], "locale": "en_GB", "keyboardLayouts": ["com.apple.keylayout.Dvorak"] });
    let setting = {
        let registry = Arc::clone(&registry);
        let values = values.clone();
        thread::spawn(move || call(&registry, 501, "setLocale", values))
    };
    wait_until(|| host.locale_started.load(Ordering::SeqCst));
    assert!(call(&registry, 501, "state", json!({})).is_ok());
    assert!(
        host.locales.lock().unwrap().is_empty(),
        "the state read waited for the child"
    );
    *host.locale_takes.lock().unwrap() = Duration::ZERO;
    let (answer, _) = setting.join().unwrap().unwrap();
    assert_eq!(answer["set"], values);
    let (read, _) = call(&registry, 501, "locale", json!({})).unwrap();
    assert_eq!(read["set"], Value::Null);
    assert_eq!(*host.locales.lock().unwrap(), [Some(values), None]);
}

#[test]
fn a_child_past_its_limit_fails() {
    let late = crate::locale::macos::run("/bin/sleep", &["5"], None, Duration::from_millis(100));
    assert_eq!(late.unwrap_err().code, RpcError::SYSTEM_ERROR);
}

fn call_with_data(registry: &Registry, method: &str, params: Value, data: &[u8]) -> Outcome {
    registry.call(501, "dat", method, params, data, Duration::from_secs(5))
}

#[test]
fn a_set_is_on_the_pasteboard_before_it_is_answered() {
    let host = fake(true);
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    let text = "Xin chào Việt Nam";
    let (answer, _) = call_with_data(
        &registry,
        "set",
        json!({ "stage": 1, "text": { "offset": 0, "length": text.len() }, "origin": "host" }),
        text.as_bytes(),
    )
    .unwrap();
    let puts = host.board.lock().unwrap().puts.clone();
    assert_eq!(puts.len(), 1);
    assert_eq!(puts[0].text.as_deref(), Some(text.as_bytes()));
    let (state, _) = call(&registry, 501, "watch", json!({ "waitMs": 0 })).unwrap();
    assert_eq!(state["sequence"], answer["sequence"]);
    assert_eq!(state["origin"], json!("host"));
    assert_eq!(
        host.board.lock().unwrap().reads,
        0,
        "the helper never reads back its set"
    );
}

#[test]
fn a_set_on_a_locked_screen_is_refused_and_writes_nothing() {
    let host = fake(true);
    host.locked.store(true, Ordering::SeqCst);
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    let error = call_with_data(&registry, "set", json!({ "origin": "host" }), &[]).unwrap_err();
    assert_eq!(error.code, RpcError::NOT_SIGNED_IN);
    assert_eq!(error.data, Some(json!({ "user": "dat", "locked": true })));
    assert!(host.board.lock().unwrap().puts.is_empty());
}

#[test]
fn a_watch_hears_of_another_programs_copy_once_it_is_still() {
    let host = fake(true);
    host.board.lock().unwrap().copy(guest(Some("before")));
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    let (state, _) = call(&registry, 501, "watch", json!({ "waitMs": 0 })).unwrap();
    let sequence = state["sequence"].as_u64().unwrap();
    let watching = {
        let registry = Arc::clone(&registry);
        thread::spawn(move || {
            let started = Instant::now();
            let state = call(
                &registry,
                501,
                "watch",
                json!({ "after": sequence, "waitMs": 5000 }),
            );
            (state, started.elapsed())
        })
    };
    thread::sleep(Duration::from_millis(200));
    host.board.lock().unwrap().copy(guest(Some("after")));
    let (state, took) = watching.join().unwrap();
    let (state, _) = state.unwrap();
    assert_eq!(state["sequence"].as_u64(), Some(sequence + 1));
    assert_eq!(state["text"]["bytes"], json!(5));
    assert!(took >= Duration::from_millis(200) + SETTLE, "{took:?}");
    assert!(took < Duration::from_secs(2), "{took:?}");

    // At its time a watch answers what is there.
    let started = Instant::now();
    let (state, _) = call(
        &registry,
        501,
        "watch",
        json!({ "after": sequence + 1, "waitMs": 300 }),
    )
    .unwrap();
    assert_eq!(state["sequence"].as_u64(), Some(sequence + 1));
    assert!(started.elapsed() >= Duration::from_millis(300));
}

#[test]
fn a_read_answers_a_chunk_with_its_bytes() {
    let host = fake(true);
    host.board.lock().unwrap().copy(guest(Some("Ghi chú")));
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    let (state, _) = call(&registry, 501, "watch", json!({ "waitMs": 0 })).unwrap();
    let (answer, bytes) = call(
        &registry,
        501,
        "read",
        json!({ "sequence": state["sequence"], "part": "text", "offset": 4, "length": 100 }),
    )
    .unwrap();
    assert_eq!(answer["total"], json!("Ghi chú".len()));
    assert_eq!(bytes, &"Ghi chú".as_bytes()[4..]);
}

#[test]
fn a_pasteboard_that_does_not_load_answers_why_and_ax_goes_on() {
    let host = fake(true);
    *host.no_appkit.lock().unwrap() = Some(RpcError::new(
        RpcError::SYSTEM_ERROR,
        "AppKit has no NSPasteboard",
    ));
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    let error = call(&registry, 501, "watch", json!({ "waitMs": 0 })).unwrap_err();
    assert_eq!(error.message, "AppKit has no NSPasteboard");
    let (state, _) = call(&registry, 501, "state", json!({})).unwrap();
    assert_eq!(state["allowed"], json!(true));
    call(&registry, 501, "tree", tree_params()).unwrap();
}

#[test]
fn hello_waits_for_the_pasteboard_to_load() {
    let session = Session::timed(fake(true), CHECKS, KEEP);
    let reported = session.start_pasteboard().unwrap();
    reported.recv_timeout(Duration::from_secs(5)).unwrap();
    assert!(
        session.start_pasteboard().is_none(),
        "one pasteboard thread"
    );
}

fn desktop_params(argv: &[&str], stdin: bool) -> StartParams {
    serde_json::from_value(json!({
        "id": crate::process::test_id(),
        "argv": argv,
        "stdin": stdin,
        "desktop": true,
        "env": { "OSMATES_TEST": "desktop" },
    }))
    .unwrap()
}

fn resident_501() -> Resident {
    Resident {
        uid: 501,
        user: "dat".into(),
    }
}

#[test]
fn a_desktop_program_runs_on_the_pipes_the_daemon_sent() {
    let registry = Arc::new(Registry::default());
    served(&registry, 501, fake(true));
    let started = start_through(
        &registry,
        &resident_501(),
        &desktop_params(
            &[
                "/bin/sh",
                "-c",
                "read line; echo \"$line $OSMATES_TEST $USER\"; echo to-stderr >&2; exit 3",
            ],
            true,
        ),
    )
    .unwrap();
    let mut stdin = started.stdin.unwrap();
    stdin.write_all(b"hello\n").unwrap();
    drop(stdin);
    let mut output = String::new();
    { started.stdout }.read_to_string(&mut output).unwrap();
    let mut errors = String::new();
    { started.stderr }.read_to_string(&mut errors).unwrap();
    let user = Account::current().unwrap().name;
    assert_eq!(output, format!("hello desktop {user}\n"));
    assert_eq!(errors, "to-stderr\n");
    let exit = started.desktop.wait_through(&registry);
    assert_eq!(
        exit,
        Exit {
            code: Some(3),
            signal: None
        }
    );
}

// None of the helper's own variables: only the account's, the user's TMPDIR and the request's.
#[test]
fn a_desktop_program_gets_the_accounts_environment_in_its_home() {
    let registry = Arc::new(Registry::default());
    served(&registry, 501, fake(true));
    let output = |argv: &[&str]| {
        let started =
            start_through(&registry, &resident_501(), &desktop_params(argv, false)).unwrap();
        let mut output = String::new();
        { started.stdout }.read_to_string(&mut output).unwrap();
        assert_eq!(
            started.desktop.wait_through(&registry),
            Exit {
                code: Some(0),
                signal: None
            }
        );
        output
    };
    let account = Account::current().unwrap();
    let mut expected = crate::process::unix::account_environment(&account);
    expected.insert(
        "TMPDIR".to_string(),
        crate::clipboard::macos::user_temporary_folder().unwrap(),
    );
    expected.insert("OSMATES_TEST".to_string(), "desktop".to_string());
    let environment: std::collections::BTreeMap<String, String> = output(&["/usr/bin/env"])
        .lines()
        .filter_map(|line| line.split_once('='))
        .map(|(name, value)| (name.to_string(), value.to_string()))
        .collect();
    assert_eq!(environment, expected);
    let home = if Path::new(&account.home).is_dir() {
        account.home.as_str()
    } else {
        "/"
    };
    assert_eq!(output(&["/bin/pwd"]), format!("{home}\n"));
}

#[test]
fn a_desktop_program_killed_by_a_signal_says_so() {
    let registry = Arc::new(Registry::default());
    served(&registry, 501, fake(true));
    let started = start_through(
        &registry,
        &resident_501(),
        &desktop_params(&["/bin/sleep", "30"], false),
    )
    .unwrap();
    assert!(started.stdin.is_none());
    // The daemon signals the program's group as root does.
    // SAFETY: no memory requirements; the group is the program's own.
    assert_eq!(
        unsafe { libc::kill(-(started.pid as libc::pid_t), libc::SIGTERM) },
        0
    );
    let exit = started.desktop.wait_through(&registry);
    assert_eq!(
        exit,
        Exit {
            code: None,
            signal: Some(libc::SIGTERM)
        }
    );
}

#[test]
fn a_start_needs_its_descriptors_and_a_program() {
    let registry = Arc::new(Registry::default());
    served(&registry, 501, fake(true));
    let start = json!({ "argv": ["/usr/bin/true"], "env": {}, "cwd": null });
    let error = call(&registry, 501, "start", start).unwrap_err();
    assert_eq!(error.code, RpcError::INVALID_PARAMS);
    let error = start_through(
        &registry,
        &resident_501(),
        &desktop_params(&["/no/such/program"], false),
    )
    .err()
    .unwrap();
    assert_eq!(error.code, RpcError::SYSTEM_ERROR);
    let error = call(&registry, 501, "wait", json!({ "pid": 1, "waitMs": 0 })).unwrap_err();
    assert_eq!(error.code, RpcError::INVALID_PARAMS);
}

#[test]
fn a_start_is_not_sent_again_to_the_next_helper() {
    let registry = Arc::new(Registry::default());
    let mut first = connected(&registry, ours(501));
    let mut reader = hello(&mut first, true);
    wait_until(|| registry.connected(501).is_some());
    let pending = {
        let registry = Arc::clone(&registry);
        thread::spawn(move || {
            start_through(
                &registry,
                &resident_501(),
                &desktop_params(&["/usr/bin/true"], false),
            )
            .map(|started| started.pid)
        })
    };
    let (json, data) = reader.next().unwrap();
    let (asked, _) = Calls::default().take(&json, data).unwrap().unwrap();
    assert_eq!(asked.method, "start");
    assert!(
        reader.take_descriptors().is_some(),
        "the descriptors came with the call"
    );
    write_call(&mut first, RESTART_ID, "restart", json!({}), &[]).unwrap();
    drop(reader);
    first.shutdown(std::net::Shutdown::Both).unwrap();
    wait_until(|| registry.connected(501).is_none());
    let mut next = connected(&registry, ours(501));
    hello(&mut next, true);
    let error = pending.join().unwrap().unwrap_err();
    assert_eq!(
        error.message,
        format!(
            "the session helper of {} restarted before it answered",
            user_name(501)
        )
    );
}

// The daemon's drop reaches the helper's window, and its answer comes once the drag that the host's press began ended.
#[test]
fn a_drop_crosses_to_the_helpers_window_and_back() {
    let host = fake(true);
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    let file = folder("dropped");
    fs::write(&file, "x").unwrap();
    let path = file.to_string_lossy().into_owned();
    let dropping = {
        let registry = Arc::clone(&registry);
        let path = path.clone();
        thread::spawn(move || {
            call(
                &registry,
                501,
                "drop",
                json!({ "paths": [path], "x": 10, "y": 20 }),
            )
        })
    };
    let (ready, _) = call(&registry, 501, "ready", json!({})).unwrap();
    assert_eq!(ready, json!({}));
    host.surface.report(Event::Began);
    host.surface
        .report(Event::Ended(crate::dragdrop::Effect::Link));
    let (dropped, _) = dropping.join().unwrap().unwrap();
    assert_eq!(dropped, json!({ "effect": "link" }));
    assert_eq!(
        host.surface.shown.lock().unwrap()[0].1,
        Some(vec![path]),
        "the window holds the staged files"
    );
    let _ = fs::remove_file(file);
}

// The files go to the host at once; the window stays for the host's release.
#[test]
fn a_take_answers_its_files_before_its_window_goes() {
    let host = fake(true);
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    let file = folder("taken");
    fs::write(&file, "abc").unwrap();
    let path = file.to_string_lossy().into_owned();
    let taking = {
        let registry = Arc::clone(&registry);
        thread::spawn(move || call(&registry, 501, "drag", json!({ "x": 0, "y": 5 })))
    };
    call(&registry, 501, "ready", json!({})).unwrap();
    host.surface.report(Event::Entered(vec![path.clone()]));
    let (taken, _) = taking.join().unwrap().unwrap();
    assert_eq!(
        taken,
        json!({ "files": [{ "path": path, "folder": false, "count": 1, "bytes": 3 }] })
    );
    assert!(host.surface.closed.lock().unwrap().is_empty());
    host.surface.report(Event::Done);
    wait_until(|| host.surface.closed.lock().unwrap().len() == 1);
    let _ = fs::remove_file(file);
}

#[test]
fn a_locked_screen_takes_no_drop_or_drag() {
    let host = fake(true);
    host.locked.store(true, Ordering::SeqCst);
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    for (method, params) in [
        ("drop", json!({ "paths": ["/tmp"], "x": 1, "y": 1 })),
        ("drag", json!({ "x": 1, "y": 1 })),
        ("ready", json!({})),
    ] {
        let error = call(&registry, 501, method, params).unwrap_err();
        assert_eq!(error.code, RpcError::NOT_SIGNED_IN, "{method}");
        assert_eq!(error.data, Some(json!({ "user": "dat", "locked": true })));
    }
    assert!(host.surface.shown.lock().unwrap().is_empty());
}

#[test]
fn drag_calls_refuse_unknown_fields() {
    let host = fake(true);
    let registry = Arc::new(Registry::default());
    served(&registry, 501, Arc::clone(&host));
    for (method, params) in [
        (
            "drop",
            json!({ "paths": ["/tmp"], "x": 1, "y": 1, "effect": "move" }),
        ),
        ("drag", json!({ "x": 1, "y": 1, "button": "left" })),
        ("ready", json!({ "now": true })),
    ] {
        let error = call(&registry, 501, method, params).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS, "{method}");
    }
}

// A capture program that says what it was given on the connection, then exits with `code`.
fn capture_script(name: &str, code: i32) -> PathBuf {
    let script = folder(&format!("capture-{name}"));
    fs::write(
        &script,
        format!("#!/bin/sh\necho \"captured $*\"\nexit {code}\n"),
    )
    .unwrap();
    fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
    script
}

fn capture_start() -> CaptureStart {
    CaptureStart {
        interval_ms: 33,
        max_pixels: 5_184_000,
        credits: 1,
        newest_full: 2,
    }
}

#[test]
fn the_capture_child_is_the_bundles_own_executable() {
    assert_eq!(
        capture::capture_program(&own()),
        PathBuf::from(
            "/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-capture"
        )
    );
}

#[test]
fn the_capture_descriptor_goes_only_to_the_console_users_helper() {
    let registry = Arc::new(Registry::default());
    let theirs = fake(true);
    let mine = fake(true);
    *theirs.capture.lock().unwrap() = Some(capture_script("theirs", 0));
    *mine.capture.lock().unwrap() = Some(capture_script("mine", 0));
    served(&registry, 502, Arc::clone(&theirs));
    served(&registry, 501, Arc::clone(&mine));
    let console = resident(&registry, Some(("dat".into(), 501)), Duration::from_secs(1)).unwrap();
    let (mut ours, connection) = UnixStream::pair().unwrap();
    let capture = capture::start_capture_through(
        &registry,
        &console,
        connection.as_raw_fd(),
        &capture_start(),
    )
    .unwrap();
    drop(connection);
    let mut said = String::new();
    ours.read_to_string(&mut said).unwrap();
    assert_eq!(said, "captured 33 5184000 1 2\n");
    assert_eq!(
        capture.wait_through(&registry),
        Exit {
            code: Some(0),
            signal: None
        }
    );
    assert_eq!(mine.captures.load(Ordering::SeqCst), 1);
    assert_eq!(theirs.captures.load(Ordering::SeqCst), 0);
}

#[test]
fn the_request_for_screen_recording_is_made_once_per_helper_life_and_never_at_login() {
    let registry = Arc::new(Registry::default());
    let host = fake(true);
    *host.capture.lock().unwrap() = Some(capture_script("not-allowed", NOT_ALLOWED));
    served(&registry, 501, Arc::clone(&host));
    assert_eq!(host.record_asks.load(Ordering::SeqCst), 0);
    for _ in 0..2 {
        let (_ours, connection) = UnixStream::pair().unwrap();
        let capture = capture::start_capture_through(
            &registry,
            &resident_501(),
            connection.as_raw_fd(),
            &capture_start(),
        )
        .unwrap();
        assert_eq!(capture.wait_through(&registry).code, Some(NOT_ALLOWED));
    }
    assert_eq!(host.record_asks.load(Ordering::SeqCst), 1);
}

#[test]
fn a_capture_comes_with_its_connection() {
    let registry = Arc::new(Registry::default());
    let host = fake(true);
    *host.capture.lock().unwrap() = Some(capture_script("no-connection", 0));
    served(&registry, 501, Arc::clone(&host));
    let start = serde_json::to_value(capture_start()).unwrap();
    let error = call(&registry, 501, "capture", start).unwrap_err();
    assert_eq!(error.code, RpcError::INVALID_PARAMS);
    let error = call(&registry, 501, "capture", json!({ "intervalMs": 33 })).unwrap_err();
    assert_eq!(error.code, RpcError::INVALID_PARAMS);
    assert_eq!(host.captures.load(Ordering::SeqCst), 0);
}
