// In the user's session, since no handle can be inherited across sessions (ADR-0041, ADR-0045).

use std::collections::BTreeMap;
use std::time::Duration;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::display;
use crate::dragdrop;
use crate::protocol::{MAX_MESSAGE, RpcError};

// Agent to a helper that serves one request.
#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(tag = "method", content = "params", rename_all = "lowercase")]
pub enum Request {
    Start(StartRequest),
    Display(display::Params),
    Drop(dragdrop::Params),
    Drag(dragdrop::TakeParams),
    // Sent after the agent has taken the program's handles, so the helper may exit and leave the job running.
    Done,
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StartRequest {
    pub argv: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    pub cwd: Option<String>,
    // The IMAGE_FILE_MACHINE word, or none to let the system choose.
    pub machine: Option<u16>,
    // Handle values valid in the helper; stdin none is NUL.
    pub stdin: Option<usize>,
    pub stdout: usize,
    pub stderr: usize,
}

// Helper to agent. The handle values are valid in the helper, which the agent duplicates from it.
#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StartReply {
    pub pid: u32,
    pub process: usize,
    pub job: usize,
}

impl StartReply {
    fn checked(self) -> Result<Self, RpcError> {
        if self.pid == 0 || self.process == 0 || self.job == 0 {
            return Err(RpcError::new(
                RpcError::INTERNAL_ERROR,
                "the session helper reported a zero handle",
            ));
        }
        Ok(self)
    }
}

#[derive(Debug, Serialize, Deserialize)]
struct Reply {
    #[serde(skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    error: Option<ReplyError>,
}

#[derive(Debug, Serialize, Deserialize)]
struct ReplyError {
    code: i64,
    message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    data: Option<Value>,
}

impl From<ReplyError> for RpcError {
    fn from(error: ReplyError) -> RpcError {
        RpcError {
            code: error.code,
            message: error.message,
            data: error.data,
        }
    }
}

impl From<&RpcError> for ReplyError {
    fn from(error: &RpcError) -> ReplyError {
        ReplyError {
            code: error.code,
            message: error.message.clone(),
            data: error.data.clone(),
        }
    }
}

fn reply(json: &[u8]) -> Result<Option<Value>, RpcError> {
    let reply: Reply = serde_json::from_slice(json)?;
    if let Some(error) = reply.error {
        return Err(error.into());
    }
    Ok(reply.result)
}

// The guest is untrusted, the helper too: it answers with the display it was asked for.
fn display_reply(json: &[u8], params: &display::Params) -> Result<display::Shown, RpcError> {
    let result = reply(json)?.ok_or_else(|| {
        RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the session helper sent no result",
        )
    })?;
    let shown: display::Shown = serde_json::from_value(result)?;
    if !shown.answers(params) {
        return Err(RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the session helper answered with another display",
        ));
    }
    Ok(shown)
}

fn drop_reply(json: &[u8]) -> Result<dragdrop::Dropped, RpcError> {
    let result = reply(json)?.ok_or_else(|| {
        RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the session helper sent no result",
        )
    })?;
    serde_json::from_value(result).map_err(RpcError::from)
}

// Absolute paths, as many as a drop takes.
fn drag_reply(json: &[u8]) -> Result<dragdrop::Taken, RpcError> {
    let result = reply(json)?.ok_or_else(|| {
        RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the session helper sent no result",
        )
    })?;
    let taken: dragdrop::Taken = serde_json::from_value(result)?;
    if taken.files.len() > dragdrop::MAX_PATHS
        || taken
            .files
            .iter()
            .any(|file| !dragdrop::is_absolute(&file.path))
    {
        return Err(RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the session helper took what is not a drag's files",
        ));
    }
    Ok(taken)
}

fn start_reply(json: &[u8]) -> Result<StartReply, RpcError> {
    let result = reply(json)?.ok_or_else(|| {
        RpcError::new(
            RpcError::INTERNAL_ERROR,
            "the session helper sent no result",
        )
    })?;
    serde_json::from_value::<StartReply>(result)
        .map_err(RpcError::from)?
        .checked()
}

// Agent to the resident helper, whose answers come in any order; bytes past one frame follow in frames of their own.
#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Call {
    pub id: u64,
    pub method: String,
    #[serde(default)]
    pub params: Value,
    #[serde(default)]
    pub bytes: u64,
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct More {
    id: u64,
}

#[cfg(windows)]
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Answer {
    id: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    error: Option<ReplyError>,
}

// The resident helper ends this long after its last call with no clipboard watch parked and no accessibility request
// waiting, and while it holds refs 10 minutes after its last accessibility request (ADR-0045, ADR-0058).
const IDLE: Duration = Duration::from_secs(60);

fn idles(
    since_call: Duration,
    parked: bool,
    busy: bool,
    holds_refs: bool,
    since_accessibility: Option<Duration>,
) -> bool {
    !parked
        && !busy
        && since_call >= IDLE
        && (!holds_refs
            || since_accessibility.is_none_or(|since| since >= crate::accessibility::walk::KEEP))
}

// The JSON and bytes of each frame that carries a call.
fn call_frames<'a>(
    id: u64,
    method: &str,
    params: Value,
    data: &'a [u8],
) -> Vec<(Vec<u8>, &'a [u8])> {
    let call = Call {
        id,
        method: method.to_string(),
        params,
        bytes: data.len() as u64,
    };
    let first = serde_json::to_vec(&call).expect("a call always serialises");
    let more = serde_json::to_vec(&More { id }).expect("a frame always serialises");
    let mut chunks = data.chunks(MAX_MESSAGE);
    let mut frames = vec![(first, chunks.next().unwrap_or_default())];
    frames.extend(chunks.map(|chunk| (more.clone(), chunk)));
    frames
}

// A frame's JSON and bytes.
type Frame = (Vec<u8>, Vec<u8>);

// Bytes from the pipe, cut into frames.
#[derive(Default)]
struct Inbox {
    bytes: Vec<u8>,
}

impl Inbox {
    fn push(&mut self, bytes: &[u8]) {
        self.bytes.extend_from_slice(bytes);
    }

    fn next(&mut self) -> Result<Option<Frame>, String> {
        let Some(header) = self.bytes.get(..8) else {
            return Ok(None);
        };
        let json = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
        let data = u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
        if json == 0 || json > MAX_MESSAGE || data > MAX_MESSAGE {
            return Err(format!("a frame of {json} and {data} bytes"));
        }
        if self.bytes.len() < 8 + json + data {
            return Ok(None);
        }
        let frame: Vec<u8> = self.bytes.drain(..8 + json + data).collect();
        Ok(Some((
            frame[8..8 + json].to_vec(),
            frame[8 + json..].to_vec(),
        )))
    }
}

// A call and all its bytes.
type Whole = (Call, Vec<u8>);

// Frames put together into calls with all their bytes.
#[derive(Default)]
struct Calls {
    open: Option<Whole>,
}

impl Calls {
    fn take(&mut self, json: &[u8], data: Vec<u8>) -> Result<Option<Whole>, String> {
        let (call, bytes) = match self.open.take() {
            Some((call, mut bytes)) => {
                let more: More = serde_json::from_slice(json).map_err(|error| error.to_string())?;
                if more.id != call.id {
                    return Err(format!("bytes of call {} within call {}", more.id, call.id));
                }
                bytes.extend_from_slice(&data);
                (call, bytes)
            }
            None => (
                serde_json::from_slice(json).map_err(|error| error.to_string())?,
                data,
            ),
        };
        if bytes.len() as u64 > call.bytes || call.bytes > crate::clipboard::MAX_STAGE {
            return Err(format!("call {} has more bytes than it says", call.id));
        }
        if (bytes.len() as u64) < call.bytes {
            self.open = Some((call, bytes));
            return Ok(None);
        }
        Ok(Some((call, bytes)))
    }

    fn is_open(&self) -> bool {
        self.open.is_some()
    }
}

#[cfg(windows)]
pub use windows::{Helper, Resident, serve, serve_resident};

#[cfg(windows)]
mod windows {
    use std::collections::BTreeMap;
    use std::io;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, IntoRawHandle, OwnedHandle};
    use std::ptr;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::mpsc::{self, RecvTimeoutError};
    use std::sync::{Arc, Mutex, MutexGuard};
    use std::thread;
    use std::time::{Duration, Instant};

    use serde_json::{Value, json};

    use windows_sys::Win32::Foundation::{
        CloseHandle, DUPLICATE_CLOSE_SOURCE, DUPLICATE_SAME_ACCESS, DuplicateHandle,
        ERROR_BROKEN_PIPE, ERROR_IO_PENDING, ERROR_NO_DATA, ERROR_PIPE_CONNECTED,
        ERROR_PIPE_NOT_CONNECTED, ERROR_TIMEOUT, GENERIC_ALL, GENERIC_READ, GENERIC_WRITE, HANDLE,
        INVALID_HANDLE_VALUE, STATUS_DLL_INIT_FAILED, WAIT_FAILED, WAIT_OBJECT_0, WAIT_TIMEOUT,
    };
    use windows_sys::Win32::Security::{
        ACL, ACL_REVISION, AddAccessAllowedAce, AddMandatoryAce, CreateWellKnownSid, InitializeAcl,
        InitializeSecurityDescriptor, PSID, SECURITY_ATTRIBUTES, SECURITY_DESCRIPTOR,
        SetSecurityDescriptorDacl, SetSecurityDescriptorSacl, WinLocalSystemSid, WinMediumLabelSid,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAG_OVERLAPPED, FlushFileBuffers,
        OPEN_EXISTING, PIPE_ACCESS_DUPLEX, ReadFile, SYNCHRONIZE, WriteFile,
    };
    use windows_sys::Win32::System::Environment::{
        CreateEnvironmentBlock, DestroyEnvironmentBlock,
    };
    use windows_sys::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
    use windows_sys::Win32::System::JobObjects::{IsProcessInJob, TerminateJobObject};
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, GetNamedPipeClientProcessId,
        PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PeekNamedPipe,
    };
    use windows_sys::Win32::System::SystemServices::{
        JOB_OBJECT_QUERY, JOB_OBJECT_SET_ATTRIBUTES, JOB_OBJECT_TERMINATE,
        SECURITY_DESCRIPTOR_REVISION, SYSTEM_MANDATORY_LABEL_NO_WRITE_UP,
    };
    use windows_sys::Win32::System::Threading::{
        CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, CreateEventW, CreateProcessAsUserW,
        GetCurrentProcess, GetExitCodeProcess, GetProcessId, INFINITE, PROCESS_INFORMATION,
        PROCESS_QUERY_LIMITED_INFORMATION, ResetEvent, STARTUPINFOW, SetEvent, TerminateProcess,
        WaitForMultipleObjects, WaitForSingleObject,
    };
    use windows_sys::Win32::UI::HiDpi::{
        DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        DispatchMessageW, MSG, MWMO_INPUTAVAILABLE, MsgWaitForMultipleObjectsEx, PM_REMOVE,
        PeekMessageW, QS_ALLINPUT, TranslateMessage,
    };

    use super::{
        Answer, Calls, IDLE, Inbox, Request, StartReply, StartRequest, call_frames, display_reply,
        drag_reply, drop_reply, idles, start_reply,
    };
    use crate::accessibility::queue::Queue;
    use crate::accessibility::walk::{Accessibility, Job};
    use crate::accessibility::{ActParams, TreeParams};
    use crate::clipboard::windows::Service;
    use crate::clipboard::{ReadParams, SetParams, WatchParams};
    use crate::display;
    use crate::dragdrop;
    use crate::process::windows::create;
    use crate::protocol::{MAX_MESSAGE, RpcError};
    use crate::service::wide;
    use crate::session;

    const DEADLINE: Duration = Duration::from_secs(10);
    // Windows scans a program it has not seen before it creates it, which took 24 seconds on Windows 11; the host
    // waits 90 for a start.
    const START_DEADLINE: Duration = Duration::from_secs(60);
    // A program that sets the clipboard and then flushes it, as OleFlushClipboard does, opens it twice, and the second
    // fails while the helper reads. A watch hears of a change once the clipboard has been still this long.
    const SETTLE: Duration = Duration::from_millis(300);
    const MAX_PARKED: usize = 64;
    const PIPE_BUFFER: u32 = 64 * 1024;
    const STILL_ACTIVE: u32 = 259;

    // How an overlapped operation on the pipe stopped short.
    enum Stop {
        TimedOut,
        Exited,
        Closed,
        Failed(io::Error),
    }

    impl From<io::Error> for Stop {
        fn from(error: io::Error) -> Stop {
            match error.raw_os_error().map(|code| code as u32) {
                Some(ERROR_BROKEN_PIPE | ERROR_NO_DATA | ERROR_PIPE_NOT_CONNECTED) => Stop::Closed,
                _ => Stop::Failed(error),
            }
        }
    }

    // One end of the pipe. A wait also ends when `process`, the helper, does, and at `deadline`.
    struct End {
        pipe: HANDLE,
        event: HANDLE,
        process: Option<HANDLE>,
    }

    impl End {
        fn operate(
            &self,
            deadline: Option<Instant>,
            start: impl FnOnce(*mut OVERLAPPED) -> i32,
        ) -> Result<u32, Stop> {
            let mut overlapped = OVERLAPPED {
                hEvent: self.event,
                ..Default::default()
            };
            if start(&mut overlapped) == 0 {
                let error = io::Error::last_os_error();
                if error.raw_os_error().map(|code| code as u32) != Some(ERROR_IO_PENDING) {
                    return Err(error.into());
                }
            }
            self.complete(&mut overlapped, deadline)
        }

        fn complete(
            &self,
            overlapped: &mut OVERLAPPED,
            deadline: Option<Instant>,
        ) -> Result<u32, Stop> {
            let handles = [self.event, self.process.unwrap_or(ptr::null_mut())];
            let count = if self.process.is_some() { 2 } else { 1 };
            let milliseconds = deadline.map_or(INFINITE, |deadline| {
                deadline
                    .saturating_duration_since(Instant::now())
                    .as_millis()
                    .min(u128::from(INFINITE - 1)) as u32
            });
            // SAFETY: the handles are open.
            let waited =
                unsafe { WaitForMultipleObjects(count, handles.as_ptr(), 0, milliseconds) };
            let mut transferred = 0;
            if waited == WAIT_OBJECT_0 {
                // SAFETY: the pipe is open and the operation has completed.
                if unsafe { GetOverlappedResult(self.pipe, overlapped, &mut transferred, 0) } == 0 {
                    return Err(io::Error::last_os_error().into());
                }
                return Ok(transferred);
            }
            let failure = io::Error::last_os_error();
            // The kernel writes to `overlapped` and its buffer until the cancelled operation completes.
            // SAFETY: the pipe is open, and the operation was started with `overlapped`.
            unsafe {
                CancelIoEx(self.pipe, overlapped);
                GetOverlappedResult(self.pipe, overlapped, &mut transferred, 1);
            }
            Err(match waited {
                WAIT_TIMEOUT => Stop::TimedOut,
                exited if exited == WAIT_OBJECT_0 + 1 => Stop::Exited,
                _ => Stop::Failed(failure),
            })
        }

        fn read_exact(&self, buffer: &mut [u8], deadline: Option<Instant>) -> Result<(), Stop> {
            let mut read = 0;
            while read < buffer.len() {
                let chunk = &mut buffer[read..];
                // SAFETY: the pipe is open; `chunk` stays valid until the operation completes.
                let count = self.operate(deadline, |overlapped| unsafe {
                    ReadFile(
                        self.pipe,
                        chunk.as_mut_ptr(),
                        chunk.len() as u32,
                        ptr::null_mut(),
                        overlapped,
                    )
                })?;
                if count == 0 {
                    return Err(Stop::Closed);
                }
                read += count as usize;
            }
            Ok(())
        }

        fn write_all(&self, bytes: &[u8], deadline: Option<Instant>) -> Result<(), Stop> {
            let mut written = 0;
            while written < bytes.len() {
                let chunk = &bytes[written..];
                // SAFETY: the pipe is open; `chunk` stays valid until the operation completes.
                written += self.operate(deadline, |overlapped| unsafe {
                    WriteFile(
                        self.pipe,
                        chunk.as_ptr(),
                        chunk.len() as u32,
                        ptr::null_mut(),
                        overlapped,
                    )
                })? as usize;
            }
            Ok(())
        }

        fn write_frame(
            &self,
            json: &[u8],
            data: &[u8],
            deadline: Option<Instant>,
        ) -> Result<(), Stop> {
            self.write_all(&header(json, data), deadline)?;
            self.write_all(json, deadline)?;
            self.write_all(data, deadline)
        }

        fn read_frame(&self, deadline: Option<Instant>) -> Result<(Vec<u8>, Vec<u8>), Stop> {
            let mut header = [0u8; 8];
            self.read_exact(&mut header, deadline)?;
            let json = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
            let data = u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
            if json == 0 || json > MAX_MESSAGE || data > MAX_MESSAGE {
                return Err(Stop::Failed(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "an oversized message",
                )));
            }
            let mut body = vec![0u8; json + data];
            self.read_exact(&mut body, deadline)?;
            let bytes = body.split_off(json);
            Ok((body, bytes))
        }
    }

    fn header(json: &[u8], data: &[u8]) -> [u8; 8] {
        let mut header = [0u8; 8];
        header[..4].copy_from_slice(&(json.len() as u32).to_be_bytes());
        header[4..].copy_from_slice(&(data.len() as u32).to_be_bytes());
        header
    }

    // What ended an exchange with the helper, which is then ended too.
    fn stopped(process: &OwnedHandle, stop: Stop, verb: &str) -> RpcError {
        let error = match stop {
            Stop::TimedOut => RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!("the agent could not {verb} the session helper in time"),
            ),
            // Windows cannot start a program on a desktop it is still making, as a user's right after a sign-in.
            Stop::Exited if exit_code(process) == Some(STATUS_DLL_INIT_FAILED as u32) => {
                RpcError::new(
                    RpcError::NOT_SIGNED_IN,
                    "the user's desktop does not take programs yet",
                )
            }
            Stop::Exited => RpcError::new(
                RpcError::SYSTEM_ERROR,
                format!(
                    "the session helper {} before the agent could {verb} it",
                    exit_reason(process)
                ),
            ),
            Stop::Closed => {
                RpcError::new(RpcError::SYSTEM_ERROR, "the session helper closed the pipe")
            }
            Stop::Failed(error) => {
                RpcError::system(&format!("cannot {verb} the session helper"), &error)
            }
        };
        terminate(process);
        error
    }

    fn terminate(process: &OwnedHandle) {
        // SAFETY: the helper handle is open; a helper that has exited is unaffected.
        unsafe { TerminateProcess(process.as_raw_handle(), 1) };
    }

    fn exit_code(process: &OwnedHandle) -> Option<u32> {
        let mut code = 0;
        // SAFETY: the helper handle is open.
        (unsafe { GetExitCodeProcess(process.as_raw_handle(), &mut code) } != 0).then_some(code)
    }

    fn exit_reason(process: &OwnedHandle) -> String {
        match exit_code(process) {
            None => "exited".to_string(),
            Some(code @ (0 | 1)) => format!("exited with code {code}"),
            // `session` exits with the system's code for what stopped it.
            Some(code) => format!("exited: {}", io::Error::from_raw_os_error(code as i32)),
        }
    }

    fn is_running(process: &OwnedHandle) -> bool {
        exit_code(process) == Some(STILL_ACTIVE)
    }

    // A manual-reset, unsignalled, unnamed event.
    fn event() -> io::Result<OwnedHandle> {
        // SAFETY: no memory requirements.
        let event = unsafe { CreateEventW(ptr::null(), 1, 0, ptr::null()) };
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: CreateEventW opened the handle.
        Ok(unsafe { OwnedHandle::from_raw_handle(event) })
    }

    // Starts a helper in the token's session and connects it: only that process may be the pipe's client.
    fn launch(
        token: &OwnedHandle,
        resident: bool,
        deadline: Instant,
    ) -> Result<(OwnedHandle, OwnedHandle), RpcError> {
        let name = pipe_name();
        let pipe = make_pipe(&name, token)
            .map_err(|error| RpcError::system("cannot make the helper pipe", &error))?;
        let process = spawn_helper(token, &name, resident)
            .map_err(|error| RpcError::system("cannot start the session helper", &error))?;
        let event = event().map_err(|error| RpcError::system("cannot make an event", &error))?;
        let end = End {
            pipe: pipe.as_raw_handle(),
            event: event.as_raw_handle(),
            process: Some(process.as_raw_handle()),
        };
        let mut overlapped = OVERLAPPED {
            hEvent: end.event,
            ..Default::default()
        };
        // SAFETY: the pipe and the overlapped's event are open.
        if unsafe { ConnectNamedPipe(end.pipe, &mut overlapped) } == 0 {
            let error = io::Error::last_os_error();
            match error.raw_os_error().map(|code| code as u32) {
                // The helper connected before the call.
                Some(ERROR_PIPE_CONNECTED) => {}
                Some(ERROR_IO_PENDING) => {
                    if let Err(stop) = end.complete(&mut overlapped, Some(deadline)) {
                        return Err(stopped(&process, stop, "connect to"));
                    }
                }
                _ => return Err(stopped(&process, Stop::Failed(error), "connect to")),
            }
        }
        let mut client = 0;
        // SAFETY: the pipe is open and connected.
        if unsafe { GetNamedPipeClientProcessId(pipe.as_raw_handle(), &mut client) } == 0 {
            let error = io::Error::last_os_error();
            return Err(stopped(&process, Stop::Failed(error), "read the pid of"));
        }
        // SAFETY: the helper handle is open.
        if client != unsafe { GetProcessId(process.as_raw_handle()) } {
            terminate(&process);
            return Err(RpcError::new(
                RpcError::SYSTEM_ERROR,
                "another process opened the helper pipe",
            ));
        }
        Ok((pipe, process))
    }

    // A helper that creates one desktop program or sets the display.
    pub struct Helper {
        process: OwnedHandle,
        pipe: OwnedHandle,
        event: OwnedHandle,
        deadline: Instant,
    }

    impl Helper {
        pub fn start(token: &OwnedHandle) -> Result<Helper, RpcError> {
            let deadline = Instant::now() + DEADLINE;
            let (pipe, process) = launch(token, false, deadline)?;
            let event =
                event().map_err(|error| RpcError::system("cannot make an event", &error))?;
            Ok(Helper {
                process,
                pipe,
                event,
                deadline,
            })
        }

        pub fn display(mut self, params: display::Params) -> Result<display::Shown, RpcError> {
            self.send(&Request::Display(params))?;
            let json = self.receive()?;
            display_reply(&json, &params)
        }

        pub fn drop(mut self, params: dragdrop::Params) -> Result<dragdrop::Dropped, RpcError> {
            self.send(&Request::Drop(params))?;
            let json = self.receive()?;
            drop_reply(&json)
        }

        pub fn drag(mut self, params: dragdrop::TakeParams) -> Result<dragdrop::Taken, RpcError> {
            self.send(&Request::Drag(params))?;
            let json = self.receive()?;
            drag_reply(&json)
        }

        #[expect(clippy::too_many_arguments)]
        pub fn start_program(
            mut self,
            argv: &[String],
            env: &BTreeMap<String, String>,
            cwd: Option<&str>,
            machine: Option<u16>,
            stdin: Option<OwnedHandle>,
            stdout: OwnedHandle,
            stderr: OwnedHandle,
        ) -> Result<(OwnedHandle, OwnedHandle, u32), RpcError> {
            let request = StartRequest {
                argv: argv.to_vec(),
                env: env.clone(),
                cwd: cwd.map(str::to_string),
                machine,
                stdin: stdin
                    .map(|handle| self.duplicate_into_helper(handle))
                    .transpose()?,
                stdout: self.duplicate_into_helper(stdout)?,
                stderr: self.duplicate_into_helper(stderr)?,
            };
            self.deadline = Instant::now() + START_DEADLINE;
            self.send(&Request::Start(request))?;
            let json = self.receive()?;
            let reply = start_reply(&json)?;
            let (process, job) = self.take(&reply)?;
            // Once the job is kept, nothing ends it but the agent.
            let handed_over = create::keep_after_close(&job)
                .map_err(|error| RpcError::system("cannot keep the program's job", &error))
                .and_then(|()| self.send(&Request::Done));
            if let Err(error) = handed_over {
                // SAFETY: the job handle is open.
                unsafe { TerminateJobObject(job.as_raw_handle(), 1) };
                return Err(error);
            }
            Ok((process, job, reply.pid))
        }

        fn take(&mut self, reply: &StartReply) -> Result<(OwnedHandle, OwnedHandle), RpcError> {
            let process = self.duplicate_from_helper(
                reply.process,
                PROCESS_QUERY_LIMITED_INFORMATION | SYNCHRONIZE,
            )?;
            let job = self.duplicate_from_helper(
                reply.job,
                JOB_OBJECT_TERMINATE | JOB_OBJECT_QUERY | JOB_OBJECT_SET_ATTRIBUTES,
            )?;
            // SAFETY: both handles are open.
            let same = unsafe { GetProcessId(process.as_raw_handle()) } == reply.pid;
            let mut in_job = 0;
            // SAFETY: both handles are open, `in_job` is valid.
            let checked = same
                && unsafe {
                    IsProcessInJob(process.as_raw_handle(), job.as_raw_handle(), &mut in_job)
                } != 0;
            if !checked || in_job == 0 {
                terminate(&self.process);
                return Err(RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    "the session helper's program did not check out",
                ));
            }
            Ok((process, job))
        }

        // Closes the agent's copy, so the parent's end sees EOF once the program exits.
        fn duplicate_into_helper(&self, handle: OwnedHandle) -> Result<usize, RpcError> {
            let source = handle.into_raw_handle();
            let mut duplicate: HANDLE = ptr::null_mut();
            // SAFETY: the source and the helper handles are open; the copy is closed by the helper.
            let copied = unsafe {
                DuplicateHandle(
                    GetCurrentProcess(),
                    source,
                    self.process.as_raw_handle(),
                    &mut duplicate,
                    0,
                    1,
                    DUPLICATE_CLOSE_SOURCE | DUPLICATE_SAME_ACCESS,
                )
            } != 0;
            if !copied {
                let error = io::Error::last_os_error();
                // The source was not closed on failure; close it so it does not leak.
                // SAFETY: `source` is still an open handle this process owns.
                unsafe { CloseHandle(source) };
                return Err(RpcError::system(
                    "cannot pass a handle to the helper",
                    &error,
                ));
            }
            Ok(duplicate as usize)
        }

        fn duplicate_from_helper(
            &self,
            handle: usize,
            access: u32,
        ) -> Result<OwnedHandle, RpcError> {
            let mut duplicate: HANDLE = ptr::null_mut();
            // SAFETY: the helper handle is open; `duplicate` is owned below.
            let copied = unsafe {
                DuplicateHandle(
                    self.process.as_raw_handle(),
                    handle as HANDLE,
                    GetCurrentProcess(),
                    &mut duplicate,
                    access,
                    0,
                    0,
                )
            } != 0;
            if !copied {
                let error = io::Error::last_os_error();
                return Err(RpcError::system(
                    "cannot take a handle from the helper",
                    &error,
                ));
            }
            // SAFETY: DuplicateHandle opened the handle.
            Ok(unsafe { OwnedHandle::from_raw_handle(duplicate) })
        }

        fn pipe_end(&self) -> End {
            End {
                pipe: self.pipe.as_raw_handle(),
                event: self.event.as_raw_handle(),
                process: Some(self.process.as_raw_handle()),
            }
        }

        fn send(&mut self, request: &Request) -> Result<(), RpcError> {
            let json = serde_json::to_vec(request).expect("a request always serialises");
            self.pipe_end()
                .write_frame(&json, &[], Some(self.deadline))
                .map_err(|stop| stopped(&self.process, stop, "write to"))
        }

        fn receive(&mut self) -> Result<Vec<u8>, RpcError> {
            let (json, _) = self
                .pipe_end()
                .read_frame(Some(self.deadline))
                .map_err(|stop| stopped(&self.process, stop, "read from"))?;
            Ok(json)
        }
    }

    impl Drop for Helper {
        fn drop(&mut self) {
            if is_running(&self.process) {
                terminate(&self.process);
                // SAFETY: the helper handle is open.
                unsafe { WaitForSingleObject(self.process.as_raw_handle(), 2000) };
            }
        }
    }

    // The resident helper of the console session's user, which the agent's clipboard and accessibility requests share.
    pub struct Resident {
        session: u32,
        sid: Vec<u8>,
        user: String,
        process: OwnedHandle,
        pipe: OwnedHandle,
        // Held while a call's frames go out, so that they follow each other on the pipe.
        writer: Mutex<OwnedHandle>,
        replies: Mutex<Replies>,
        next: AtomicU64,
    }

    type Outcome = Result<(Value, Vec<u8>), RpcError>;

    #[derive(Default)]
    struct Replies {
        waiting: BTreeMap<u64, mpsc::Sender<Outcome>>,
        ended: Option<String>,
    }

    static CURRENT: Mutex<Option<Arc<Resident>>> = Mutex::new(None);

    impl Resident {
        // A new helper when there is none, when it has ended, or when another session or user is at the screen.
        pub fn current() -> Result<Arc<Resident>, RpcError> {
            let (token, screen) = session::screen(None)?;
            let session =
                session::console_session().ok_or_else(|| RpcError::not_signed_in(None))?;
            let mut current = CURRENT.lock().expect("the helper lock is never poisoned");
            if let Some(resident) = current.as_ref() {
                if resident.is_serving()
                    && resident.session == session
                    && resident.sid == screen.sid
                {
                    return Ok(Arc::clone(resident));
                }
                resident.end("another user is at the screen");
            }
            let (pipe, process) = launch(&token, true, Instant::now() + DEADLINE)?;
            let events = event().and_then(|writer| Ok((writer, event()?)));
            let (writer, reader) =
                events.map_err(|error| RpcError::system("cannot make an event", &error))?;
            let resident = Arc::new(Resident {
                session,
                sid: screen.sid,
                user: screen.name,
                process,
                pipe,
                writer: Mutex::new(writer),
                replies: Mutex::new(Replies::default()),
                next: AtomicU64::new(1),
            });
            let receiver = Arc::clone(&resident);
            thread::spawn(move || receiver.receive(reader));
            *current = Some(Arc::clone(&resident));
            Ok(resident)
        }

        pub fn user(&self) -> &str {
            &self.user
        }

        // The helper may hold a call `wait` longer than an exchange's deadline, as it holds a watch.
        pub fn call(&self, method: &str, params: Value, data: &[u8], wait: Duration) -> Outcome {
            let id = self.next.fetch_add(1, Ordering::Relaxed);
            let (sender, answer) = mpsc::channel();
            {
                let mut replies = self.replies();
                if let Some(reason) = &replies.ended {
                    return Err(RpcError::new(RpcError::SYSTEM_ERROR, reason.clone()));
                }
                replies.waiting.insert(id, sender);
            }
            // A stage of 208 MiB takes a moment to cross the pipe and go on the clipboard.
            let deadline =
                Instant::now() + DEADLINE + wait + Duration::from_secs(data.len() as u64 >> 24);
            let sent = {
                let writer = self
                    .writer
                    .lock()
                    .expect("the writer lock is never poisoned");
                let end = End {
                    pipe: self.pipe.as_raw_handle(),
                    event: writer.as_raw_handle(),
                    process: Some(self.process.as_raw_handle()),
                };
                call_frames(id, method, params, data)
                    .iter()
                    .try_for_each(|(json, chunk)| end.write_frame(json, chunk, Some(deadline)))
            };
            if let Err(stop) = sent {
                return Err(self.stop(stop, "write to"));
            }
            match answer.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(outcome) => outcome,
                Err(RecvTimeoutError::Timeout) => Err(self.stop(Stop::TimedOut, "hear from")),
                Err(RecvTimeoutError::Disconnected) => Err(RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    "the session helper ended",
                )),
            }
        }

        // Answers go to their calls; one to a call given up on is dropped.
        fn receive(&self, event: OwnedHandle) {
            let end = End {
                pipe: self.pipe.as_raw_handle(),
                event: event.as_raw_handle(),
                process: Some(self.process.as_raw_handle()),
            };
            loop {
                let (json, data) = match end.read_frame(None) {
                    Ok(frame) => frame,
                    Err(stop) => {
                        self.stop(stop, "read from");
                        return;
                    }
                };
                let Ok(answer) = serde_json::from_slice::<Answer>(&json) else {
                    self.end("the session helper sent a message that answers nothing");
                    return;
                };
                let outcome = match (answer.result, answer.error) {
                    (_, Some(error)) => Err(error.into()),
                    (Some(result), None) => Ok((result, data)),
                    (None, None) => Err(RpcError::new(
                        RpcError::INTERNAL_ERROR,
                        "the session helper sent no result",
                    )),
                };
                if let Some(sender) = self.replies().waiting.remove(&answer.id) {
                    let _ = sender.send(outcome);
                }
            }
        }

        fn stop(&self, stop: Stop, verb: &str) -> RpcError {
            let error = stopped(&self.process, stop, verb);
            self.end(&error.message);
            error
        }

        fn end(&self, reason: &str) {
            terminate(&self.process);
            let waiting = {
                let mut replies = self.replies();
                replies.ended.get_or_insert_with(|| reason.to_string());
                std::mem::take(&mut replies.waiting)
            };
            for sender in waiting.values() {
                let _ = sender.send(Err(RpcError::new(RpcError::SYSTEM_ERROR, reason)));
            }
        }

        fn is_serving(&self) -> bool {
            self.replies().ended.is_none() && is_running(&self.process)
        }

        fn replies(&self) -> MutexGuard<'_, Replies> {
            self.replies
                .lock()
                .expect("the reply lock is never poisoned")
        }
    }

    fn pipe_name() -> Vec<u16> {
        use std::hash::{BuildHasher, Hasher, RandomState};
        let bits = || RandomState::new().build_hasher().finish();
        let name = format!("\\\\.\\pipe\\osmates-agent-{:016x}{:016x}", bits(), bits());
        wide(&name)
    }

    // One instance of the pipe, for LocalSystem and the token's user only, labelled medium so the helper can write.
    fn make_pipe(name: &[u16], token: &OwnedHandle) -> io::Result<OwnedHandle> {
        let mut security = PipeSecurity::build(token)?;
        let attributes = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: (&raw mut security.descriptor).cast(),
            bInheritHandle: 0,
        };
        // SAFETY: the name, the attributes and their descriptor outlive the call.
        let pipe = unsafe {
            CreateNamedPipeW(
                name.as_ptr(),
                PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | FILE_FLAG_FIRST_PIPE_INSTANCE,
                PIPE_TYPE_BYTE | PIPE_REJECT_REMOTE_CLIENTS,
                1,
                PIPE_BUFFER,
                PIPE_BUFFER,
                0,
                &attributes,
            )
        };
        if pipe == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: CreateNamedPipeW opened the handle.
        Ok(unsafe { OwnedHandle::from_raw_handle(pipe) })
    }

    // An absolute security descriptor, with its ACLs and SIDs kept alive beside it for CreateNamedPipeW.
    struct PipeSecurity {
        descriptor: SECURITY_DESCRIPTOR,
        _dacl: Vec<u8>,
        _sacl: Vec<u8>,
        _system: Vec<u8>,
        _medium: Vec<u8>,
        _user: Vec<u8>,
    }

    impl PipeSecurity {
        fn build(token: &OwnedHandle) -> io::Result<Box<PipeSecurity>> {
            let system = well_known_sid(WinLocalSystemSid)?;
            let medium = well_known_sid(WinMediumLabelSid)?;
            let (user_vec, _) = crate::session::token_user(token)?;
            let mut security = Box::new(PipeSecurity {
                descriptor: SECURITY_DESCRIPTOR::default(),
                _dacl: vec![0u8; 1024],
                _sacl: vec![0u8; 256],
                _system: system,
                _medium: medium,
                _user: user_vec,
            });
            // SAFETY: the descriptor is a valid SECURITY_DESCRIPTOR.
            if unsafe {
                InitializeSecurityDescriptor(
                    (&raw mut security.descriptor).cast(),
                    SECURITY_DESCRIPTOR_REVISION,
                )
            } == 0
            {
                return Err(io::Error::last_os_error());
            }
            let system = security._system.as_ptr() as PSID;
            let medium = security._medium.as_ptr() as PSID;
            let user = security._user.as_ptr() as PSID;
            let dacl = security._dacl.as_mut_ptr().cast::<ACL>();
            let sacl = security._sacl.as_mut_ptr().cast::<ACL>();
            // SAFETY: the ACL buffers are large enough for two and one ACEs.
            unsafe {
                if InitializeAcl(dacl, security._dacl.len() as u32, ACL_REVISION) == 0
                    || AddAccessAllowedAce(dacl, ACL_REVISION, GENERIC_ALL, system) == 0
                    || AddAccessAllowedAce(dacl, ACL_REVISION, GENERIC_READ | GENERIC_WRITE, user)
                        == 0
                    || InitializeAcl(sacl, security._sacl.len() as u32, ACL_REVISION) == 0
                    || AddMandatoryAce(
                        sacl,
                        ACL_REVISION,
                        0,
                        SYSTEM_MANDATORY_LABEL_NO_WRITE_UP,
                        medium,
                    ) == 0
                    || SetSecurityDescriptorDacl((&raw mut security.descriptor).cast(), 1, dacl, 0)
                        == 0
                    || SetSecurityDescriptorSacl((&raw mut security.descriptor).cast(), 1, sacl, 0)
                        == 0
                {
                    return Err(io::Error::last_os_error());
                }
            }
            Ok(security)
        }
    }

    fn well_known_sid(
        kind: windows_sys::Win32::Security::WELL_KNOWN_SID_TYPE,
    ) -> io::Result<Vec<u8>> {
        let mut size = 0;
        // SAFETY: a null buffer asks for the size.
        unsafe { CreateWellKnownSid(kind, ptr::null_mut(), ptr::null_mut(), &mut size) };
        if size == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut sid = vec![0u8; size as usize];
        // SAFETY: `sid` holds `size` bytes.
        if unsafe { CreateWellKnownSid(kind, ptr::null_mut(), sid.as_mut_ptr().cast(), &mut size) }
            == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(sid)
    }

    // Tests run from an executable of their own, beside which the agent's is put.
    fn helper_program() -> io::Result<std::path::PathBuf> {
        let program = std::env::current_exe()?;
        Ok(if cfg!(test) {
            program.with_file_name("osmates-agent.exe")
        } else {
            program
        })
    }

    fn spawn_helper(token: &OwnedHandle, name: &[u16], resident: bool) -> io::Result<OwnedHandle> {
        let program = helper_program()?;
        let path: String = program.display().to_string();
        let pipe_name = String::from_utf16_lossy(&name[..name.len() - 1]);
        let mode = if resident { " resident" } else { "" };
        let mut command_line = wide(&format!("\"{path}\" session {pipe_name}{mode}"));
        let mut desktop = wide("winsta0\\default");
        let info = STARTUPINFOW {
            cb: size_of::<STARTUPINFOW>() as u32,
            lpDesktop: desktop.as_mut_ptr(),
            ..Default::default()
        };
        let mut environment = ptr::null_mut();
        // SAFETY: the block is destroyed below.
        if unsafe { CreateEnvironmentBlock(&mut environment, token.as_raw_handle(), 0) } == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut process = PROCESS_INFORMATION::default();
        // SAFETY: the strings and the environment outlive the call; nothing is inherited.
        let created = unsafe {
            CreateProcessAsUserW(
                token.as_raw_handle(),
                ptr::null(),
                command_line.as_mut_ptr(),
                ptr::null(),
                ptr::null(),
                0,
                CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT,
                environment,
                ptr::null(),
                &info,
                &mut process,
            )
        } != 0;
        let error = io::Error::last_os_error();
        // SAFETY: the block came from CreateEnvironmentBlock and is destroyed once.
        unsafe { DestroyEnvironmentBlock(environment) };
        if !created {
            return Err(error);
        }
        // SAFETY: CreateProcessAsUserW opened both handles; the thread's is not needed.
        unsafe {
            CloseHandle(process.hThread);
            Ok(OwnedHandle::from_raw_handle(process.hProcess))
        }
    }

    fn open_pipe(name: &str, flags: u32) -> io::Result<OwnedHandle> {
        let wide = wide(name);
        // SAFETY: the name outlives the call.
        let pipe = unsafe {
            CreateFileW(
                wide.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                ptr::null(),
                OPEN_EXISTING,
                flags,
                ptr::null_mut(),
            )
        };
        if pipe == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: CreateFileW opened the handle.
        Ok(unsafe { OwnedHandle::from_raw_handle(pipe) })
    }

    fn frame(json: &[u8], data: &[u8]) -> Vec<u8> {
        let mut frame = Vec::with_capacity(8 + json.len() + data.len());
        frame.extend_from_slice(&header(json, data));
        frame.extend_from_slice(json);
        frame.extend_from_slice(data);
        frame
    }

    // A helper for one request, a start, the display, a drop or a drag, then exit.
    pub fn serve(name: &str) -> io::Result<()> {
        let mut channel = Channel {
            pipe: open_pipe(name, 0)?,
        };
        let json = channel.receive()?;
        let request: Request = match serde_json::from_slice(&json) {
            Ok(request) => request,
            Err(error) => {
                channel.answer(&Err(RpcError::invalid_params(error.to_string())))?;
                return Ok(());
            }
        };
        match request {
            Request::Display(params) => {
                let outcome = display::apply(params)
                    .map(|shown| serde_json::to_value(shown).expect("a reply always serialises"));
                channel.answer(&outcome)
            }
            Request::Drop(params) => {
                let outcome = dragdrop::apply(params).map(|dropped| {
                    serde_json::to_value(dropped).expect("a reply always serialises")
                });
                channel.answer(&outcome)
            }
            Request::Drag(params) => {
                let outcome = dragdrop::take_here(params)
                    .map(|taken| serde_json::to_value(taken).expect("a reply always serialises"));
                channel.answer(&outcome)
            }
            Request::Start(request) => channel.start(request),
            Request::Done => Ok(()),
        }
    }

    struct Channel {
        pipe: OwnedHandle,
    }

    impl Channel {
        fn start(&mut self, request: StartRequest) -> io::Result<()> {
            let created = match create::from_helper(&request) {
                Ok(created) => created,
                Err(error) => return self.answer(&Err(error)),
            };
            let reply = StartReply {
                pid: created.pid,
                process: created.process.as_raw_handle() as usize,
                job: created.job.as_raw_handle() as usize,
            };
            // A failed answer drops the job's last handle, which ends the program.
            self.answer(&Ok(
                serde_json::to_value(reply).expect("a reply always serialises")
            ))?;
            // The agent may have kept the job and then failed, so without `done` the job is ended here.
            match self.receive() {
                Ok(json) if matches!(serde_json::from_slice(&json), Ok(Request::Done)) => {}
                _ => {
                    // SAFETY: the job handle is open.
                    unsafe { TerminateJobObject(created.job.as_raw_handle(), 1) };
                }
            }
            Ok(())
        }

        fn answer(&mut self, outcome: &Result<Value, RpcError>) -> io::Result<()> {
            let json = match outcome {
                Ok(result) => json!({ "result": result }),
                Err(error) => json!({ "error": super::ReplyError::from(error) }),
            };
            let json = serde_json::to_vec(&json).expect("a reply always serialises");
            self.write(&frame(&json, &[]))
        }

        fn receive(&mut self) -> io::Result<Vec<u8>> {
            let mut header = [0u8; 8];
            self.read(&mut header)?;
            let json = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
            let data = u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
            if json == 0 || json > MAX_MESSAGE || data > MAX_MESSAGE {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "an oversized message",
                ));
            }
            let mut body = vec![0u8; json + data];
            self.read(&mut body)?;
            body.truncate(json);
            Ok(body)
        }

        fn read(&mut self, buffer: &mut [u8]) -> io::Result<()> {
            let mut read = 0;
            while read < buffer.len() {
                let mut count = 0;
                let chunk = &mut buffer[read..];
                // SAFETY: the pipe is open; `chunk` and `count` are valid.
                if unsafe {
                    ReadFile(
                        self.pipe.as_raw_handle(),
                        chunk.as_mut_ptr(),
                        chunk.len() as u32,
                        &mut count,
                        ptr::null_mut(),
                    )
                } == 0
                {
                    return Err(io::Error::last_os_error());
                }
                if count == 0 {
                    return Err(io::Error::new(
                        io::ErrorKind::UnexpectedEof,
                        "the pipe closed",
                    ));
                }
                read += count as usize;
            }
            Ok(())
        }

        fn write(&mut self, bytes: &[u8]) -> io::Result<()> {
            let mut written = 0;
            while written < bytes.len() {
                let mut count = 0;
                let chunk = &bytes[written..];
                // SAFETY: the pipe is open; `chunk` and `count` are valid.
                if unsafe {
                    WriteFile(
                        self.pipe.as_raw_handle(),
                        chunk.as_ptr(),
                        chunk.len() as u32,
                        &mut count,
                        ptr::null_mut(),
                    )
                } == 0
                {
                    return Err(io::Error::last_os_error());
                }
                written += count as usize;
            }
            Ok(())
        }
    }

    // A watch that waits for a generation other than `after`.
    struct Parked {
        id: u64,
        after: u64,
        until: Instant,
    }

    // One thread waits on the pipe, the window's messages and the UIA thread's answers together, so a parked watch or a
    // slow tree does not hold up the rest.
    pub fn serve_resident(name: &str) -> io::Result<()> {
        // Before any window: UI Automation takes and gives physical coordinates to a client that is aware from its start.
        // SAFETY: no memory requirements.
        unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
        let pipe = open_pipe(name, FILE_FLAG_OVERLAPPED)?;
        let (reading, writing) = (event()?, event()?);
        // Set by the UIA thread, which may still hold it as the helper ends.
        let answered = Arc::new(event()?);
        let writer = End {
            pipe: pipe.as_raw_handle(),
            event: writing.as_raw_handle(),
            process: None,
        };
        let answer = |id: u64, outcome: Result<(Value, Vec<u8>), RpcError>| -> io::Result<()> {
            let (json, data) = match outcome {
                Ok((result, data)) => (json!({ "id": id, "result": result }), data),
                Err(error) => (
                    json!({ "id": id, "error": super::ReplyError::from(&error) }),
                    Vec::new(),
                ),
            };
            let json = serde_json::to_vec(&json).expect("an answer always serialises");
            writer
                .write_frame(&json, &data, Some(Instant::now() + DEADLINE))
                .map_err(|stop| match stop {
                    Stop::Failed(error) => error,
                    _ => io::Error::new(io::ErrorKind::BrokenPipe, "the agent stopped reading"),
                })
        };
        let mut service = Service::new()?;
        let mut inbox = Inbox::default();
        let mut calls = Calls::default();
        let mut parked: Vec<Parked> = Vec::new();
        let mut settled = Instant::now();
        let mut last_call = Instant::now();
        // Started at the first accessibility request, so the clipboard alone does not start UI Automation.
        let mut accessibility: Option<Accessible> = None;
        let mut last_accessibility: Option<Instant> = None;
        let mut reader = Reader::new(&pipe, &reading);
        if !reader.start()? {
            return Ok(());
        }
        loop {
            let now = Instant::now();
            let until = parked
                .iter()
                .map(|parked| {
                    if now < parked.until {
                        parked.until
                    } else {
                        parked.until + SETTLE
                    }
                })
                .chain([last_call + IDLE])
                .chain((!parked.is_empty() && settled > now).then_some(settled))
                .chain(
                    accessibility
                        .as_ref()
                        .and_then(|uia| uia.queue.next_deadline()),
                )
                .chain(last_accessibility.map(|last| last + crate::accessibility::walk::KEEP))
                .min()
                .unwrap_or(now);
            let milliseconds = until.saturating_duration_since(now).as_millis().min(60_000) as u32;
            let handles = [reading.as_raw_handle(), answered.as_raw_handle()];
            // SAFETY: the events are open.
            let waited = unsafe {
                MsgWaitForMultipleObjectsEx(
                    2,
                    handles.as_ptr(),
                    milliseconds,
                    QS_ALLINPUT,
                    MWMO_INPUTAVAILABLE,
                )
            };
            if waited == WAIT_OBJECT_0 {
                let bytes = match reader.finish() {
                    Ok(bytes) if !bytes.is_empty() => bytes,
                    Ok(_) => return Ok(()),
                    Err(error) => return closed(error),
                };
                inbox.push(bytes);
                while let Some((json, data)) = inbox.next().map_err(io::Error::other)? {
                    last_call = Instant::now();
                    let Some((call, bytes)) = calls.take(&json, data).map_err(io::Error::other)?
                    else {
                        continue;
                    };
                    match call.method.as_str() {
                        "watch" => match serde_json::from_value::<WatchParams>(call.params) {
                            Ok(params) => {
                                notice(&mut service, &mut settled);
                                let settling = Instant::now() < settled;
                                if (params.after == Some(service.generation()) || settling)
                                    && params.wait_ms > 0
                                    && parked.len() < MAX_PARKED
                                {
                                    parked.push(Parked {
                                        id: call.id,
                                        after: service.generation(),
                                        until: Instant::now()
                                            + Duration::from_millis(params.wait_ms),
                                    });
                                } else {
                                    answer(
                                        call.id,
                                        service.describe().map(|state| (state, Vec::new())),
                                    )?;
                                }
                            }
                            Err(error) => answer(call.id, Err(error.into()))?,
                        },
                        "read" => {
                            let outcome = serde_json::from_value::<ReadParams>(call.params)
                                .map_err(RpcError::from)
                                .and_then(|params| service.read(&params));
                            answer(call.id, outcome)?;
                        }
                        "set" => {
                            let outcome = serde_json::from_value::<SetParams>(call.params)
                                .map_err(RpcError::from)
                                .and_then(|params| service.set(&params, &bytes))
                                .map(|result| (result, Vec::new()));
                            answer(call.id, outcome)?;
                        }
                        "tree" | "act" => {
                            let arrived = Instant::now();
                            last_accessibility = Some(arrived);
                            let submitted =
                                job(&call.method, call.params).and_then(|(job, timeout)| {
                                    if accessibility.is_none() {
                                        accessibility = Some(Accessible::start(&answered)?);
                                    }
                                    let uia = accessibility.as_ref().expect("started above");
                                    uia.queue.submit(call.id, job, arrived, timeout)
                                });
                            if let Err(error) = submitted {
                                answer(call.id, Err(error))?;
                            }
                        }
                        method => answer(
                            call.id,
                            Err(RpcError::new(
                                RpcError::METHOD_NOT_FOUND,
                                format!("the session helper has no method \"{method}\""),
                            )),
                        )?,
                    }
                }
                if !reader.start()? {
                    return Ok(());
                }
            } else if waited == WAIT_OBJECT_0 + 2 {
                let mut message = MSG::default();
                // SAFETY: `message` is valid; the window procedure is DefWindowProcW.
                while unsafe { PeekMessageW(&mut message, ptr::null_mut(), 0, 0, PM_REMOVE) } != 0 {
                    // SAFETY: as above.
                    unsafe {
                        TranslateMessage(&message);
                        DispatchMessageW(&message);
                    }
                }
            } else if waited == WAIT_FAILED {
                return Err(io::Error::last_os_error());
            }
            if let Some(uia) = &accessibility {
                // SAFETY: the event is open. Reset before the poll, so an answer after it sets it again.
                unsafe { ResetEvent(answered.as_raw_handle()) };
                for (id, outcome) in uia.queue.poll(Instant::now()) {
                    answer(id, outcome.map(|result| (result, Vec::new())))?;
                }
                if uia.queue.stuck(Instant::now()) {
                    let stuck = RpcError::new(
                        RpcError::SYSTEM_ERROR,
                        "a program in the guest is not answering UI Automation",
                    );
                    for id in uia.queue.abandon() {
                        let _ = answer(id, Err(stuck.clone()));
                    }
                    let state = service.describe();
                    for watch in parked.drain(..) {
                        let _ = answer(watch.id, state.clone().map(|state| (state, Vec::new())));
                    }
                    // A stuck COM call holds the UIA thread, and no DLL detach may run behind it; the agent starts
                    // another helper at its next call.
                    // SAFETY: the pipe is open; this process ends here.
                    unsafe {
                        FlushFileBuffers(pipe.as_raw_handle());
                        TerminateProcess(GetCurrentProcess(), ERROR_TIMEOUT);
                    }
                }
            }
            notice(&mut service, &mut settled);
            let now = Instant::now();
            let still = now >= settled;
            // At its time a watch still waits up to SETTLE for the clipboard to be still, as its answer reads it.
            let due = |parked: &Parked, generation: u64| {
                (still && parked.after != generation)
                    || (now >= parked.until && (still || now >= parked.until + SETTLE))
            };
            if parked
                .iter()
                .any(|parked| due(parked, service.generation()))
            {
                let state = service.describe();
                let generation = service.generation();
                let mut due_ids = Vec::new();
                parked.retain(|parked| {
                    let answered = due(parked, generation);
                    if answered {
                        due_ids.push(parked.id);
                    }
                    !answered
                });
                for id in due_ids {
                    answer(id, state.clone().map(|state| (state, Vec::new())))?;
                }
            }
            let holds_refs = accessibility.as_ref().is_some_and(Accessible::holds_refs);
            let busy = accessibility.as_ref().is_some_and(|uia| uia.queue.busy());
            // A call that came as the time ran out is served rather than lost.
            if !calls.is_open()
                && idles(
                    last_call.elapsed(),
                    !parked.is_empty(),
                    busy,
                    holds_refs,
                    last_accessibility.map(|last| last.elapsed()),
                )
            {
                if reader.cancel() {
                    continue;
                }
                if !reader.waiting() || !reader.start()? {
                    return Ok(());
                }
            }
        }
    }

    fn job(method: &str, params: Value) -> Result<(Job, Duration), RpcError> {
        Ok(if method == "tree" {
            let params: TreeParams = serde_json::from_value(params)?;
            let timeout = Duration::from_millis(params.timeout_ms);
            (Job::Tree(params), timeout)
        } else {
            let params: ActParams = serde_json::from_value(params)?;
            let timeout = Duration::from_millis(params.timeout_ms);
            (Job::Act(params), timeout)
        })
    }

    // The UIA thread and whether it holds refs, which keep the helper for 10 minutes.
    struct Accessible {
        queue: Queue<Job>,
        holds: Arc<AtomicBool>,
    }

    impl Accessible {
        fn start(answered: &Arc<OwnedHandle>) -> Result<Accessible, RpcError> {
            let event = Arc::clone(answered);
            let holds = Arc::new(AtomicBool::new(false));
            let held = Arc::clone(&holds);
            let queue = Queue::start(
                move || {
                    use std::hash::{BuildHasher, Hasher, RandomState};
                    let seed = RandomState::new().build_hasher().finish();
                    let mut started = crate::accessibility::windows::Uia::new()
                        .map(|uia| Accessibility::new(uia, seed));
                    move |job: Job, arrived: Instant| {
                        let outcome = match &mut started {
                            Ok(accessibility) => accessibility.serve(job, arrived),
                            Err(error) => Err(RpcError::new(
                                RpcError::SYSTEM_ERROR,
                                format!("cannot start UI Automation: {error}"),
                            )),
                        };
                        if let Ok(accessibility) = &started {
                            held.store(accessibility.refs.holds(), Ordering::Relaxed);
                        }
                        outcome
                    }
                },
                // SAFETY: the closure keeps the event open.
                move || unsafe {
                    SetEvent(event.as_raw_handle());
                },
            )
            .map_err(|error| RpcError::system("cannot start the UIA thread", &error))?;
            Ok(Accessible { queue, holds })
        }

        fn holds_refs(&self) -> bool {
            self.holds.load(Ordering::Relaxed)
        }
    }

    // A change another program made starts the time the clipboard must stay still for.
    fn notice(service: &mut Service, settled: &mut Instant) {
        let generation = service.generation();
        service.notice();
        if service.generation() != generation {
            *settled = Instant::now() + SETTLE;
        }
    }

    // The helper's one read of its pipe at a time. The kernel writes into the buffer and the OVERLAPPED until the read
    // ends, so they are boxed, and dropping the reader ends a read still going.
    struct Reader {
        pipe: HANDLE,
        buffer: Box<[u8]>,
        overlapped: Box<OVERLAPPED>,
        active: bool,
    }

    impl Reader {
        fn new(pipe: &OwnedHandle, event: &OwnedHandle) -> Reader {
            Reader {
                pipe: pipe.as_raw_handle(),
                buffer: vec![0u8; PIPE_BUFFER as usize].into_boxed_slice(),
                overlapped: Box::new(OVERLAPPED {
                    hEvent: event.as_raw_handle(),
                    ..Default::default()
                }),
                active: false,
            }
        }

        // False once the agent's end has closed, which ends the helper.
        fn start(&mut self) -> io::Result<bool> {
            // SAFETY: the pipe is open; the buffer and the OVERLAPPED stay in place until the read ends.
            let started = unsafe {
                ReadFile(
                    self.pipe,
                    self.buffer.as_mut_ptr(),
                    self.buffer.len() as u32,
                    ptr::null_mut(),
                    &mut *self.overlapped,
                )
            };
            if started == 0 {
                let error = io::Error::last_os_error();
                if error.raw_os_error().map(|code| code as u32) != Some(ERROR_IO_PENDING) {
                    return closed(error).map(|()| false);
                }
            }
            self.active = true;
            Ok(true)
        }

        // What a read whose event is set brought, none when the agent's end closed.
        fn finish(&mut self) -> io::Result<&[u8]> {
            let mut count = 0;
            // SAFETY: the read has ended, so the kernel no longer writes to the buffer.
            let finished =
                unsafe { GetOverlappedResult(self.pipe, &*self.overlapped, &mut count, 0) } != 0;
            self.active = false;
            if !finished {
                return Err(io::Error::last_os_error());
            }
            Ok(&self.buffer[..count as usize])
        }

        // True when the read ended with bytes before it could be cancelled; its event is then set.
        fn cancel(&mut self) -> bool {
            let mut count = 0;
            // SAFETY: the read was started with this OVERLAPPED; waiting lets the kernel finish with the buffer.
            let finished = unsafe {
                CancelIoEx(self.pipe, &*self.overlapped);
                GetOverlappedResult(self.pipe, &*self.overlapped, &mut count, 1) != 0
            };
            self.active = finished;
            finished
        }

        // Whether bytes wait in the pipe that no read has taken.
        fn waiting(&self) -> bool {
            let mut available = 0;
            // SAFETY: the pipe is open; only the count is asked for.
            let peeked = unsafe {
                PeekNamedPipe(
                    self.pipe,
                    ptr::null_mut(),
                    0,
                    ptr::null_mut(),
                    &mut available,
                    ptr::null_mut(),
                )
            };
            peeked != 0 && available > 0
        }
    }

    impl Drop for Reader {
        fn drop(&mut self) {
            if self.active {
                self.cancel();
            }
        }
    }

    fn closed(error: io::Error) -> io::Result<()> {
        match Stop::from(error) {
            Stop::Closed => Ok(()),
            Stop::Failed(error) => Err(error),
            Stop::TimedOut | Stop::Exited => Ok(()),
        }
    }

    // Windows only, as the clipboard's tests are.
    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn the_clipboard_helper_ends_with_its_pipe() {
            let _turn = crate::clipboard::windows::tests::turn();
            let (token, _) = session::screen(None).unwrap();
            let (pipe, process) = launch(&token, true, Instant::now() + DEADLINE).unwrap();
            assert!(is_running(&process));
            drop(pipe);
            // SAFETY: the helper handle is open.
            let waited = unsafe { WaitForSingleObject(process.as_raw_handle(), 2000) };
            assert_eq!(waited, WAIT_OBJECT_0, "the helper outlived its pipe");
        }

        // As LocalSystem: a tree of the user's screen, with the clipboard answered meanwhile on the same helper.
        #[test]
        fn the_resident_helper_serves_elements_beside_the_clipboard() {
            let _turn = crate::clipboard::windows::tests::turn();
            let resident = Resident::current().unwrap();
            let params = json!({
                "scope": "screen", "maxElements": 2000, "offscreen": true, "timeoutMs": 10000,
                "epoch": "0123456789abcdef"
            });
            let started = Instant::now();
            let reading = {
                let resident = Arc::clone(&resident);
                thread::spawn(move || {
                    let answer = resident.call("tree", params, &[], Duration::from_secs(13));
                    (answer, started.elapsed())
                })
            };
            // The tree's request reaches the helper first, and the watch comes while the UIA thread walks.
            thread::sleep(Duration::from_millis(50));
            let watch = resident.call("watch", json!({ "waitMs": 0 }), &[], Duration::ZERO);
            let watched = started.elapsed();
            let (tree, read) = reading.join().unwrap();
            let (state, _) = watch.unwrap();
            assert!(state["sequence"].is_u64(), "{state}");
            let (tree, _) = tree.unwrap();
            println!(
                "tree: walked {} listed {} in {} ms; the watch answered after {watched:?}, the tree after {read:?}",
                tree["walked"], tree["listed"], tree["elapsedMs"]
            );
            assert!(watched < read, "the watch waited for the tree");
            let elements = tree["elements"].as_array().unwrap();
            assert!(
                elements.iter().any(|element| element["depth"] == 0
                    && element["app"]
                        .as_str()
                        .is_some_and(|app| app.eq_ignore_ascii_case("explorer.exe"))),
                "no window of explorer.exe"
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn value(json: serde_json::Value) -> Vec<u8> {
        serde_json::to_vec(&json).unwrap()
    }

    #[test]
    fn refuses_malformed_messages() {
        let good = value(serde_json::json!({ "result": { "pid": 7, "process": 2, "job": 3 } }));
        assert_eq!(
            start_reply(&good).unwrap(),
            StartReply {
                pid: 7,
                process: 2,
                job: 3
            }
        );

        let zero = value(serde_json::json!({ "result": { "pid": 7, "process": 0, "job": 3 } }));
        assert_eq!(
            start_reply(&zero).unwrap_err().code,
            RpcError::INTERNAL_ERROR
        );

        let missing = value(serde_json::json!({ "result": { "pid": 7, "process": 2 } }));
        assert_eq!(
            start_reply(&missing).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );

        let unknown =
            value(serde_json::json!({ "result": { "pid": 7, "process": 2, "job": 3, "x": 1 } }));
        assert_eq!(
            start_reply(&unknown).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );

        let wrong = value(serde_json::json!({ "result": { "pid": "7", "process": 2, "job": 3 } }));
        assert_eq!(
            start_reply(&wrong).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );

        let failed = value(serde_json::json!({ "error": { "code": -32000, "message": "boom" } }));
        assert_eq!(
            start_reply(&failed).unwrap_err().code,
            RpcError::SYSTEM_ERROR
        );
    }

    #[test]
    fn a_start_request_refuses_unknown_fields() {
        let json = serde_json::json!({
            "method": "start",
            "params": { "argv": ["x"], "stdout": 1, "stderr": 2, "nope": true }
        });
        assert!(serde_json::from_value::<Request>(json).is_err());

        let request: Request = serde_json::from_value(serde_json::json!({
            "method": "start",
            "params": { "argv": ["x"], "stdout": 1, "stderr": 2 }
        }))
        .unwrap();
        assert!(matches!(request, Request::Start(_)));
        assert!(
            serde_json::from_value::<Request>(serde_json::json!({ "method": "clipboard" }))
                .is_err()
        );
    }

    #[test]
    fn a_drop_round_trips_and_its_reply_is_checked() {
        let params = crate::dragdrop::Params {
            paths: vec![r"Z:\work\a.txt".to_string()],
            x: 10,
            y: 20,
        };
        let json = serde_json::to_value(Request::Drop(params.clone())).unwrap();
        assert_eq!(
            json,
            serde_json::json!({ "method": "drop", "params": { "paths": [r"Z:\work\a.txt"], "x": 10, "y": 20 } })
        );
        assert_eq!(
            serde_json::from_value::<Request>(json).unwrap(),
            Request::Drop(params)
        );
        let value = |json: serde_json::Value| serde_json::to_vec(&json).unwrap();
        let dropped = drop_reply(&value(
            serde_json::json!({ "result": { "effect": "link" } }),
        ))
        .unwrap();
        assert_eq!(dropped.effect, crate::dragdrop::Effect::Link);
        for wrong in [
            serde_json::json!({ "result": { "effect": "delete" } }),
            serde_json::json!({ "result": { "effect": "copy", "files": 2 } }),
            serde_json::json!({}),
        ] {
            assert!(drop_reply(&value(wrong)).is_err());
        }
    }

    #[test]
    fn a_drag_round_trips_and_its_reply_is_checked() {
        let params = crate::dragdrop::TakeParams { x: 1599, y: 400 };
        let json = serde_json::to_value(Request::Drag(params)).unwrap();
        assert_eq!(
            json,
            serde_json::json!({ "method": "drag", "params": { "x": 1599, "y": 400 } })
        );
        assert_eq!(
            serde_json::from_value::<Request>(json).unwrap(),
            Request::Drag(params)
        );
        let file = |path: &str| serde_json::json!({ "path": path, "folder": false, "count": 1, "bytes": 7 });
        let taken = drag_reply(&value(
            serde_json::json!({ "result": { "files": [file(r"C:\Users\dat\a.txt")] } }),
        ))
        .unwrap();
        assert_eq!(taken.files[0].path, r"C:\Users\dat\a.txt");
        assert_eq!(taken.files[0].bytes, 7);
        let many = vec![file(r"C:\a"); crate::dragdrop::MAX_PATHS + 1];
        for wrong in [
            serde_json::json!({ "result": { "files": [file("a.txt")] } }),
            serde_json::json!({ "result": { "files": [file("/Users/dat/a.txt")] } }),
            serde_json::json!({ "result": { "files": many } }),
            serde_json::json!({ "result": { "files": [{ "path": r"C:\a", "folder": false, "count": 1, "bytes": 1, "link": true }] } }),
            serde_json::json!({ "result": null }),
        ] {
            assert!(drag_reply(&value(wrong)).is_err());
        }
    }

    #[test]
    fn helper_display_request_round_trips() {
        let params = display::Params {
            width: 2880,
            height: 1800,
            scale: 2,
        };
        let json = serde_json::to_value(Request::Display(params)).unwrap();
        assert_eq!(
            json,
            serde_json::json!({
                "method": "display", "params": { "width": 2880, "height": 1800, "scale": 2 }
            })
        );
        assert_eq!(
            serde_json::from_value::<Request>(json).unwrap(),
            Request::Display(params)
        );
        let unknown = serde_json::json!({
            "method": "display", "params": { "width": 2880, "height": 1800, "scale": 2, "x": 1 }
        });
        assert!(serde_json::from_value::<Request>(unknown).is_err());

        let answer = value(serde_json::json!({
            "result": { "width": 2880, "height": 1800, "dpi": 96, "scale": 2 }
        }));
        assert_eq!(display_reply(&answer, &params).unwrap().dpi, 96);
        let other = value(serde_json::json!({
            "result": { "width": 1920, "height": 1200, "dpi": 96, "scale": 2 }
        }));
        assert_eq!(
            display_reply(&other, &params).unwrap_err().code,
            RpcError::INTERNAL_ERROR
        );
        let refused = value(serde_json::json!({
            "error": { "code": -32008, "message": "a secure desktop shows" }
        }));
        assert_eq!(
            display_reply(&refused, &params).unwrap_err().code,
            RpcError::NOT_SIGNED_IN
        );
    }

    // A call's bytes go in frames of at most MAX_MESSAGE, which the helper puts back together.
    #[test]
    fn a_call_crosses_the_pipe_in_frames() {
        let data: Vec<u8> = (0..MAX_MESSAGE * 2 + 5).map(|byte| byte as u8).collect();
        let frames = call_frames(3, "set", serde_json::json!({ "origin": "mac" }), &data);
        assert_eq!(
            frames
                .iter()
                .map(|(_, chunk)| chunk.len())
                .collect::<Vec<_>>(),
            [MAX_MESSAGE, MAX_MESSAGE, 5]
        );
        let mut inbox = Inbox::default();
        for (json, chunk) in &frames {
            inbox.push(&(json.len() as u32).to_be_bytes());
            inbox.push(&(chunk.len() as u32).to_be_bytes());
            inbox.push(json);
            inbox.push(chunk);
        }
        let mut calls = Calls::default();
        let mut taken = Vec::new();
        while let Some((json, chunk)) = inbox.next().unwrap() {
            assert!(taken.is_empty());
            if let Some(call) = calls.take(&json, chunk).unwrap() {
                taken.push(call);
            } else {
                assert!(calls.is_open());
            }
        }
        let (call, bytes) = taken.pop().unwrap();
        assert_eq!(
            (call.id, call.method.as_str(), call.bytes),
            (3, "set", data.len() as u64)
        );
        assert_eq!(bytes, data);
        assert!(!calls.is_open());

        let frames = call_frames(4, "watch", serde_json::json!({ "waitMs": 10 }), &[]);
        assert_eq!(frames.len(), 1);
        let (call, bytes) = Calls::default()
            .take(&frames[0].0, Vec::new())
            .unwrap()
            .unwrap();
        assert_eq!((call.method.as_str(), bytes.len()), ("watch", 0));
    }

    #[test]
    fn the_resident_helper_keeps_its_refs_for_ten_minutes() {
        let minute = Duration::from_secs(60);
        assert!(idles(minute, false, false, false, None));
        assert!(!idles(
            minute - Duration::from_millis(1),
            false,
            false,
            false,
            None
        ));
        assert!(!idles(minute, true, false, false, None), "a parked watch");
        assert!(
            !idles(minute, false, true, false, None),
            "an accessibility request waits"
        );
        assert!(
            !idles(minute, false, false, true, Some(minute)),
            "refs held"
        );
        assert!(!idles(
            minute,
            false,
            false,
            true,
            Some(minute * 10 - Duration::from_millis(1))
        ));
        assert!(idles(minute, false, false, true, Some(minute * 10)));
        assert!(idles(minute, false, false, false, Some(minute)), "no refs");
    }

    // The helper answers a tree as one flat array, which the agent parses whatever its depth: serde_json stops at 128
    // nested levels, and the agent ends a helper whose answer it cannot parse.
    #[test]
    fn tree_and_act_cross_the_pipe_in_frames() {
        use crate::accessibility::walk::tests::{FakeSource, button, params, read, rect};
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
        let answer = serde_json::to_vec(&serde_json::json!({ "id": 9, "result": tree })).unwrap();
        let mut inbox = Inbox::default();
        inbox.push(&(answer.len() as u32).to_be_bytes());
        inbox.push(&0u32.to_be_bytes());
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

    #[test]
    fn refuses_frames_that_do_not_fit() {
        let mut inbox = Inbox::default();
        inbox.push(&[0, 0, 0, 0, 0, 0, 0, 0]);
        assert!(inbox.next().is_err());
        let mut inbox = Inbox::default();
        inbox.push(&[0, 0, 0, 2, 0, 0, 0, 1, b'{']);
        assert_eq!(inbox.next().unwrap(), None);

        let mut calls = Calls::default();
        let first =
            serde_json::to_vec(&serde_json::json!({ "id": 1, "method": "set", "bytes": 4 }))
                .unwrap();
        assert!(calls.take(&first, vec![1, 2]).unwrap().is_none());
        let other = serde_json::to_vec(&serde_json::json!({ "id": 2 })).unwrap();
        assert!(calls.take(&other, vec![3, 4]).is_err());
        let mut calls = Calls::default();
        assert!(calls.take(&first, vec![1, 2, 3, 4, 5]).is_err());
    }
}
