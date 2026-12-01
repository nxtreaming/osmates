// A view's capture in the console user's session (ADR-0174): the daemon sends the capture connection's descriptor to
// that user's helper, which starts OSMates Agent's `osmates-capture` with it as standard input and output and nothing
// else, so ScreenCaptureKit runs with OSMates Agent as its responsible code and under its Screen & System Audio
// Recording. The helper asks macOS for that permission once in its life, when a capture says it isn't allowed.

use super::*;

// osmates-capture's exit while Screen & System Audio Recording isn't allowed, having read and written nothing.
pub const NOT_ALLOWED: i32 = 77;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct CaptureStart {
    pub interval_ms: u64,
    pub max_pixels: u64,
    // What the agent read of the worker's while it held the connection.
    pub credits: u8,
    pub newest_full: u64,
}

// Beside the helper's own executable in OSMates Agent.app.
pub(super) fn capture_program(own: &Path) -> PathBuf {
    own.with_file_name("osmates-capture")
}

// In the helper's session and process group, so it ends with the session.
pub(super) fn spawn_capture(
    program: &Path,
    start: &CaptureStart,
    connection: OwnedFd,
) -> Result<std::process::Child, RpcError> {
    let output = connection
        .try_clone()
        .map_err(|error| RpcError::system("cannot use the capture connection", &error))?;
    Command::new(program)
        .args([
            start.interval_ms.to_string(),
            start.max_pixels.to_string(),
            start.credits.to_string(),
            start.newest_full.to_string(),
        ])
        .current_dir("/")
        .stdin(Stdio::from(connection))
        .stdout(Stdio::from(output))
        .stderr(Stdio::null())
        .spawn()
        .map_err(|error| RpcError::system(&format!("cannot run {}", program.display()), &error))
}

// macOS's own request, which shows the person where to allow it.
pub(super) fn ask_to_record() {
    if let Ok(frameworks) = crate::accessibility::macos::ffi::frameworks() {
        // SAFETY: takes nothing.
        unsafe { (frameworks.request_screen_capture)() };
    }
}

impl<H: Host> Session<H> {
    // The connection's descriptor came with the call.
    pub(super) fn capture(
        self: &Arc<Self>,
        connection: u64,
        call: Call,
        descriptor: Option<OwnedFd>,
    ) {
        let outcome = serde_json::from_value::<CaptureStart>(call.params)
            .map_err(RpcError::from)
            .and_then(|start| {
                let descriptor = descriptor.ok_or_else(|| {
                    RpcError::invalid_params("a capture comes with its connection's descriptor")
                })?;
                spawn_capture(&self.host.capture_program()?, &start, descriptor)
            })
            .map(|process| {
                let pid = process.id();
                self.children.lock().insert(
                    pid,
                    Child {
                        process,
                        exit: None,
                        released: false,
                    },
                );
                let session = Arc::clone(self);
                thread::spawn(move || {
                    let exit = crate::process::unix::wait_without_reaping(pid).unwrap_or_default();
                    if exit.code == Some(NOT_ALLOWED)
                        && !session.asked_to_record.swap(true, Ordering::SeqCst)
                    {
                        session.host.ask_to_record();
                    }
                    session.children.ended(pid, exit);
                });
                json!({ "pid": pid })
            });
        self.answer(connection, call.id, outcome);
    }
}

// The capture of the user at the screen, by that user's helper; the daemon follows and reaps it as a desktop program.
pub fn start_capture(
    console: &(String, u32),
    connection: RawFd,
    start: &CaptureStart,
) -> Result<Desktop, RpcError> {
    let helper = resident(registry(), Some(console.clone()), HELPER_WAIT)?;
    start_capture_through(registry(), &helper, connection, start)
}

pub(super) fn start_capture_through(
    registry: &Registry,
    helper: &Resident,
    connection: RawFd,
    start: &CaptureStart,
) -> Result<Desktop, RpcError> {
    let (answer, _) = registry.call_with(
        helper.uid,
        &helper.user,
        "capture",
        serde_json::to_value(start).expect("a capture's start always serialises"),
        &[],
        &[connection],
        START_WAIT,
    )?;
    let pid = answer
        .get("pid")
        .and_then(Value::as_u64)
        .and_then(|pid| u32::try_from(pid).ok())
        .filter(|&pid| pid > 1)
        .ok_or_else(|| {
            RpcError::failed(format!("the session helper of {} sent no pid", helper.user))
        })?;
    Ok(Desktop {
        uid: helper.uid,
        user: helper.user.clone(),
        pid,
    })
}
