// Windows' session helpers (ADR-0041, ADR-0045, ADR-0058, ADR-0145); their wire builds in every system's tests.

use std::collections::BTreeMap;
use std::time::Duration;

use osmates_agent::helper_wire::Reply;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::display;
use crate::dragdrop;
use crate::protocol::RpcError;

// Agent to a user's helper that serves one request. The login screen's helper takes logon_wire's request alone.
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

#[derive(Debug, Clone, Copy)]
enum Mode {
    One,
    Resident,
    Logon,
}

impl Mode {
    fn argument(self) -> &'static str {
        match self {
            Mode::One => "",
            Mode::Resident => " resident",
            Mode::Logon => " logon",
        }
    }

    fn desktop(self) -> &'static str {
        match self {
            Mode::Logon => "winsta0\\winlogon",
            Mode::One | Mode::Resident => "winsta0\\default",
        }
    }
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

// Counted from the last call while nothing is parked; held refs keep the helper 10 minutes (ADR-0058).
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
            || since_accessibility.is_none_or(|since| since >= osmates_agent::tree::walk::KEEP))
}

#[cfg(windows)]
pub use pipe::{
    Helper, Resident, read_login_focus, read_login_keyboard, serve, serve_logon, serve_resident,
    set_login_display,
};

#[cfg(windows)]
mod pipe {
    use std::collections::BTreeMap;
    use std::io;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, IntoRawHandle, OwnedHandle};
    use std::ptr;
    use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
    use std::sync::mpsc::{self, RecvTimeoutError};
    use std::sync::{Arc, Mutex, MutexGuard};
    use std::thread;
    use std::time::{Duration, Instant};

    use osmates_agent::helper_wire::{
        Answer, Calls, Inbox, ReplyError, call_frames, frame, header,
    };
    use osmates_agent::logon_wire;
    use osmates_agent::tree::walk::{Accessibility, Job};
    use serde::Serialize;
    use serde_json::{Value, json};

    use windows_sys::Win32::Foundation::{
        CloseHandle, DUPLICATE_CLOSE_SOURCE, DUPLICATE_SAME_ACCESS, DuplicateHandle,
        ERROR_BROKEN_PIPE, ERROR_IO_PENDING, ERROR_NO_DATA, ERROR_PIPE_CONNECTED,
        ERROR_PIPE_NOT_CONNECTED, ERROR_TIMEOUT, GENERIC_ALL, GENERIC_READ, GENERIC_WRITE, HANDLE,
        INVALID_HANDLE_VALUE, STATUS_DLL_INIT_FAILED, WAIT_FAILED, WAIT_OBJECT_0, WAIT_TIMEOUT,
    };
    use windows_sys::Win32::Security::{
        ACL, ACL_REVISION, AddAccessAllowedAce, AddMandatoryAce, CreateWellKnownSid,
        DuplicateTokenEx, InitializeAcl, InitializeSecurityDescriptor, PSID, SECURITY_ATTRIBUTES,
        SECURITY_DESCRIPTOR, SecurityImpersonation, SetSecurityDescriptorDacl,
        SetSecurityDescriptorSacl, SetTokenInformation, TOKEN_ADJUST_DEFAULT,
        TOKEN_ADJUST_SESSIONID, TOKEN_ASSIGN_PRIMARY, TOKEN_DUPLICATE, TOKEN_QUERY, TokenPrimary,
        TokenSessionId, WinLocalSystemSid, WinMediumLabelSid,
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
        GetCurrentProcess, GetExitCodeProcess, GetProcessId, INFINITE, OpenProcessToken,
        PROCESS_INFORMATION, PROCESS_QUERY_LIMITED_INFORMATION, ResetEvent, STARTUPINFOW, SetEvent,
        TerminateProcess, WaitForMultipleObjects, WaitForSingleObject,
    };
    use windows_sys::Win32::UI::HiDpi::{
        DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
    };
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        DispatchMessageW, MSG, MWMO_INPUTAVAILABLE, MsgWaitForMultipleObjectsEx, PM_REMOVE,
        PeekMessageW, QS_ALLINPUT, TranslateMessage,
    };

    use super::{
        IDLE, Mode, Request, StartReply, StartRequest, display_reply, drag_reply, drop_reply,
        idles, start_reply,
    };
    use crate::accessibility::queue::Queue;
    use crate::accessibility::{ActParams, TreeParams};
    use crate::app_windows::windows::Watcher;
    use crate::app_windows::{
        ActParams as WindowActParams, Answer as WindowsAnswer, ArrangeParams,
        WatchParams as WindowsParams, Woke,
    };
    use crate::apps::windows::{Done as AppsDone, Job as AppsJob, Shell};
    use crate::apps::{AppList, IconParams, ListParams, OpenParams};
    use crate::clipboard::windows::Service;
    use crate::clipboard::{ReadParams, SetParams, WatchParams};
    use crate::display;
    use crate::dragdrop;
    use crate::logon;
    use crate::process::windows::create;
    use crate::protocol::{MAX_MESSAGE, RpcError};
    use crate::service::wide;
    use crate::session;

    const DEADLINE: Duration = Duration::from_secs(10);
    // The login screen's helper reads last before its wait ends, and that UIA call takes at most a second.
    const LOGON_ANSWER: Duration = Duration::from_secs(5);
    // Windows scans a program it has not seen before it creates it, which took 24 seconds on Windows 11; the host
    // waits 90 for a start.
    const START_DEADLINE: Duration = Duration::from_secs(60);
    // A program that sets the clipboard and then flushes it, as OleFlushClipboard does, opens it twice, and the second
    // fails while the helper reads. A watch hears of a change once the clipboard has been still this long.
    const SETTLE: Duration = Duration::from_millis(300);
    const MAX_PARKED: usize = 64;
    // The desktop's windows: at most this many long polls, each read again this often, beside the hooks.
    const MAX_PARKED_WINDOWS: usize = 8;
    const REREAD: Duration = Duration::from_millis(100);
    // The Start menu's apps: at most this many long polls, and the shell thread's answers wait in line.
    const MAX_PARKED_APPS: usize = 8;
    const MAX_ASKED: usize = 16;
    // A first read of every app and icon may outlast a call's wait by this much.
    const FIRST_READ: Duration = Duration::from_secs(8);
    // A list this old is read again for the next call.
    const APPS_STALE: Duration = Duration::from_secs(60);
    const ICON_DEADLINE: Duration = Duration::from_secs(10);
    const OPEN_DEADLINE: Duration = Duration::from_secs(15);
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

    // What ended an exchange with the helper, which is then ended too.
    fn stopped(process: &OwnedHandle, stop: Stop, verb: &str) -> RpcError {
        let error = match stop {
            Stop::TimedOut => RpcError::failed(format!(
                "the agent could not {verb} the session helper in time"
            )),
            // Windows cannot start a program on a desktop it is still making, as a user's right after a sign-in.
            Stop::Exited if exit_code(process) == Some(STATUS_DLL_INIT_FAILED as u32) => {
                RpcError::new(
                    RpcError::NOT_SIGNED_IN,
                    "the user's desktop does not take programs yet",
                )
            }
            Stop::Exited => RpcError::failed(format!(
                "the session helper {} before the agent could {verb} it",
                exit_reason(process)
            )),
            Stop::Closed => RpcError::failed("the session helper closed the pipe"),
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
        mode: Mode,
        deadline: Instant,
    ) -> Result<(OwnedHandle, OwnedHandle), RpcError> {
        let name = pipe_name();
        let pipe = make_pipe(&name, token)
            .map_err(|error| RpcError::system("cannot make the helper pipe", &error))?;
        let process = spawn_helper(token, &name, mode)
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
            return Err(RpcError::failed("another process opened the helper pipe"));
        }
        Ok((pipe, process))
    }

    // A helper for one request: a start, the display, a drop or a drag, or on Winlogon the focus, the layout or the
    // mode.
    pub struct Helper {
        process: OwnedHandle,
        pipe: OwnedHandle,
        event: OwnedHandle,
        deadline: Instant,
    }

    impl Helper {
        pub fn start(token: &OwnedHandle) -> Result<Helper, RpcError> {
            Helper::start_in(token, Mode::One)
        }

        fn start_in(token: &OwnedHandle, mode: Mode) -> Result<Helper, RpcError> {
            let deadline = Instant::now() + DEADLINE;
            let (pipe, process) = launch(token, mode, deadline)?;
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

        fn login_focus(
            mut self,
            params: logon_wire::Params,
        ) -> Result<logon_wire::Focus, RpcError> {
            self.send(&logon_wire::Request::Focus(params))?;
            self.deadline =
                Instant::now() + Duration::from_millis(u64::from(params.wait_ms)) + LOGON_ANSWER;
            let json = self.receive()?;
            logon_wire::reply(&json)
        }

        fn login_keyboard(mut self) -> Result<crate::keyboard::Layout, RpcError> {
            self.send(&logon_wire::Request::Keyboard(crate::protocol::NoParams {}))?;
            self.deadline = Instant::now() + LOGON_ANSWER;
            let json = self.receive()?;
            serde_json::from_value(logon_wire::keyboard_reply(&json)?).map_err(|_| {
                RpcError::new(
                    RpcError::INTERNAL_ERROR,
                    "the login screen's helper answered something else",
                )
            })
        }

        // The helper tries for 2 seconds and reads the mode back.
        fn login_display(mut self, mode: logon_wire::Mode) -> Result<logon_wire::Shown, RpcError> {
            self.send(&logon_wire::Request::Display(mode))?;
            self.deadline = Instant::now() + LOGON_ANSWER;
            let json = self.receive()?;
            logon_wire::display_reply(&json, &mode)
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
                return Err(RpcError::failed(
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

        fn send(&mut self, request: &impl Serialize) -> Result<(), RpcError> {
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
            let (pipe, process) = launch(&token, Mode::Resident, Instant::now() + DEADLINE)?;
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
                    return Err(RpcError::failed(reason.clone()));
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
                Err(RecvTimeoutError::Disconnected) => {
                    Err(RpcError::failed("the session helper ended"))
                }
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
                let _ = sender.send(Err(RpcError::failed(reason)));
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

    // What has the keyboard at the console session's login or lock screen, from a helper on its Winlogon desktop.
    pub fn read_login_focus(
        session: u32,
        params: logon_wire::Params,
    ) -> Result<logon_wire::Focus, RpcError> {
        let token = console_system_token(session).map_err(|error| {
            RpcError::system("cannot make a token for the login screen", &error)
        })?;
        Helper::start_in(&token, Mode::Logon)?.login_focus(params)
    }

    // The layout the console session's login screen types with, from a helper on its Winlogon desktop.
    pub fn read_login_keyboard(session: u32) -> Result<crate::keyboard::Layout, RpcError> {
        let token = console_system_token(session).map_err(|error| {
            RpcError::system("cannot make a token for the login screen", &error)
        })?;
        Helper::start_in(&token, Mode::Logon)?.login_keyboard()
    }

    // The display's mode while the console session's Winlogon desktop has the input, from a helper on that desktop,
    // which ends with its answer.
    pub fn set_login_display(
        session: u32,
        mode: logon_wire::Mode,
    ) -> Result<logon_wire::Shown, RpcError> {
        let token = console_system_token(session).map_err(|error| {
            RpcError::system("cannot make a token for the login screen", &error)
        })?;
        Helper::start_in(&token, Mode::Logon)?.login_display(mode)
    }

    // No user token exists at the login screen, so the service's own token moves to the console session.
    fn console_system_token(session: u32) -> io::Result<OwnedHandle> {
        let mut own: HANDLE = ptr::null_mut();
        // SAFETY: the pseudo handle needs no closing; `own` is owned below.
        if unsafe { OpenProcessToken(GetCurrentProcess(), TOKEN_DUPLICATE | TOKEN_QUERY, &mut own) }
            == 0
        {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: OpenProcessToken opened the handle.
        let own = unsafe { OwnedHandle::from_raw_handle(own) };
        let mut primary: HANDLE = ptr::null_mut();
        // SAFETY: the token is open; `primary` is owned below.
        let duplicated = unsafe {
            DuplicateTokenEx(
                own.as_raw_handle(),
                // Setting its session also takes TOKEN_ADJUST_DEFAULT, or Windows denies it.
                TOKEN_QUERY
                    | TOKEN_DUPLICATE
                    | TOKEN_ASSIGN_PRIMARY
                    | TOKEN_ADJUST_DEFAULT
                    | TOKEN_ADJUST_SESSIONID,
                ptr::null(),
                SecurityImpersonation,
                TokenPrimary,
                &mut primary,
            )
        } != 0;
        if !duplicated {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: DuplicateTokenEx opened the handle.
        let primary = unsafe { OwnedHandle::from_raw_handle(primary) };
        // SAFETY: the token is open and `session` outlives the call.
        let moved = unsafe {
            SetTokenInformation(
                primary.as_raw_handle(),
                TokenSessionId,
                (&raw const session).cast(),
                size_of::<u32>() as u32,
            )
        } != 0;
        if !moved {
            return Err(io::Error::last_os_error());
        }
        Ok(primary)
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

    fn spawn_helper(token: &OwnedHandle, name: &[u16], mode: Mode) -> io::Result<OwnedHandle> {
        let program = helper_program()?;
        let path: String = program.display().to_string();
        let pipe_name = String::from_utf16_lossy(&name[..name.len() - 1]);
        let mut command_line = wide(&format!(
            "\"{path}\" session {pipe_name}{}",
            mode.argument()
        ));
        let mut desktop = wide(mode.desktop());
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

    pub fn serve_logon(name: &str) -> io::Result<()> {
        let mut channel = Channel {
            pipe: open_pipe(name, 0)?,
        };
        let json = channel.receive()?;
        let outcome = logon_wire::request(&json).and_then(|request| match request {
            logon_wire::Request::Focus(params) => logon::watch(params).map(|focus| {
                serde_json::to_value(logon_wire::Answer { focus })
                    .expect("a reply always serialises")
            }),
            logon_wire::Request::Keyboard(_) => crate::keyboard::windows::login_screen()
                .map(|layout| serde_json::to_value(layout).expect("a reply always serialises")),
            logon_wire::Request::Display(mode) => display::winlogon::apply(mode)
                .map(|shown| serde_json::to_value(shown).expect("a reply always serialises")),
        });
        channel.answer(&outcome)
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
                Err(error) => json!({ "error": ReplyError::from(error) }),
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

    // A watch of the desktop's windows, answered once they differ from `last`, or at `until`.
    struct ParkedWindows {
        id: u64,
        after: u64,
        until: Instant,
        last: WindowsAnswer,
    }

    // A list of apps, answered once its digest is not `after`, or at `until` once there is a list.
    struct ParkedApps {
        id: u64,
        after: Option<String>,
        until: Instant,
    }

    fn windows_result(
        outcome: Result<WindowsAnswer, RpcError>,
    ) -> Result<(Value, Vec<u8>), RpcError> {
        Ok((serde_json::to_value(outcome?)?, Vec::new()))
    }

    fn apps_result(list: &AppList) -> Result<(Value, Vec<u8>), RpcError> {
        Ok((serde_json::to_value(list)?, Vec::new()))
    }

    // Started at the first windows request, with the shortcuts of the apps list read last.
    fn watcher<'a>(windows: &'a mut Option<Watcher>, apps: Option<&AppList>) -> &'a mut Watcher {
        windows.get_or_insert_with(|| {
            let mut watcher = Watcher::start();
            if let Some(apps) = apps {
                watcher.follow_shortcuts(&apps.targets);
            }
            watcher
        })
    }

    // Started at the first apps request and again once it ended; it sets `answered` as each answer waits.
    fn started<'a>(
        shell: &'a mut Option<Shell>,
        answered: &Arc<OwnedHandle>,
    ) -> Result<&'a Shell, RpcError> {
        if shell.as_ref().is_none_or(|shell| !shell.alive()) {
            let event = Arc::clone(answered);
            // SAFETY: the closure keeps the event open.
            let started = Shell::start(move || unsafe {
                SetEvent(event.as_raw_handle());
            })
            .map_err(|error| RpcError::system("cannot start the shell thread", &error))?;
            *shell = Some(started);
        }
        Ok(shell.as_ref().expect("started above"))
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
                    json!({ "id": id, "error": ReplyError::from(&error) }),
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
        // Hooked at the first windows request, and unhooked as the helper ends.
        let mut windows: Option<Watcher> = None;
        let mut parked_windows: Vec<ParkedWindows> = Vec::new();
        let mut next_read = Instant::now();
        // Started at the first apps request; the list is the latest it read, `listing` while it reads one asked for.
        let mut shell: Option<Shell> = None;
        let mut apps: Option<AppList> = None;
        let mut apps_read = Instant::now();
        let mut apps_failure: Option<RpcError> = None;
        let mut listing = false;
        let mut watching = false;
        let mut parked_apps: Vec<ParkedApps> = Vec::new();
        // Icon and open calls the shell thread has, each with its deadline.
        let mut asked: Vec<(u64, Instant)> = Vec::new();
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
                .chain(last_accessibility.map(|last| last + osmates_agent::tree::walk::KEEP))
                .chain(parked_windows.iter().map(|parked| parked.until))
                .chain((!parked_windows.is_empty()).then_some(next_read))
                .chain(parked_apps.iter().map(|parked| {
                    if apps.is_some() {
                        parked.until
                    } else {
                        parked.until + FIRST_READ
                    }
                }))
                .chain(asked.iter().map(|(_, deadline)| *deadline))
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
                        "keyboard" => {
                            let outcome =
                                serde_json::from_value::<crate::protocol::NoParams>(call.params)
                                    .map_err(RpcError::from)
                                    .and_then(|crate::protocol::NoParams {}| {
                                        crate::keyboard::windows::current()
                                    })
                                    .and_then(|layout| {
                                        Ok((serde_json::to_value(layout)?, Vec::new()))
                                    });
                            answer(call.id, outcome)?;
                        }
                        "windows" => {
                            let checked = serde_json::from_value::<WindowsParams>(call.params)
                                .map_err(RpcError::from)
                                .and_then(|params| params.check().map(|()| params));
                            match checked {
                                Ok(params) => {
                                    let watcher = watcher(&mut windows, apps.as_ref());
                                    let generation = watcher.generation();
                                    let read = watcher.read(Woke::Now);
                                    let waits = params.after == Some(generation)
                                        && params.wait_ms > 0
                                        && parked_windows.len() < MAX_PARKED_WINDOWS;
                                    match read {
                                        Ok(last) if waits => {
                                            if parked_windows.is_empty() {
                                                next_read = Instant::now() + REREAD;
                                            }
                                            parked_windows.push(ParkedWindows {
                                                id: call.id,
                                                until: Instant::now()
                                                    + Duration::from_millis(params.wait_ms),
                                                after: generation,
                                                last,
                                            });
                                        }
                                        read => answer(call.id, windows_result(read))?,
                                    }
                                }
                                Err(error) => answer(call.id, Err(error))?,
                            }
                        }
                        "arrange" => {
                            let outcome = serde_json::from_value::<ArrangeParams>(call.params)
                                .map_err(RpcError::from)
                                .and_then(|params| params.check().map(|()| params))
                                .and_then(|params| {
                                    watcher(&mut windows, apps.as_ref()).arrange(&params.order)
                                })
                                .map(|generation| {
                                    (json!({ "generation": generation }), Vec::new())
                                });
                            answer(call.id, outcome)?;
                        }
                        "window" => {
                            let outcome = serde_json::from_value::<WindowActParams>(call.params)
                                .map_err(RpcError::from)
                                .and_then(|params| params.check().map(|()| params))
                                .and_then(|params| {
                                    watcher(&mut windows, apps.as_ref()).act(&params)
                                })
                                .map(|result| (result, Vec::new()));
                            answer(call.id, outcome)?;
                        }
                        "apps" => {
                            let checked = serde_json::from_value::<ListParams>(call.params)
                                .map_err(RpcError::from)
                                .and_then(|params| params.check().map(|()| params))
                                .and_then(|params| Ok((params, started(&mut shell, &answered)?)));
                            match checked {
                                Ok((params, shell)) => {
                                    let stale = apps.is_none() || apps_read.elapsed() >= APPS_STALE;
                                    if stale && !listing {
                                        shell.send(AppsJob::List);
                                        listing = true;
                                        apps_failure = None;
                                    }
                                    let full = parked_apps.len() >= MAX_PARKED_APPS;
                                    match &apps {
                                        Some(list)
                                            if params.after.as_deref() != Some(&list.digest)
                                                || params.wait_ms == 0
                                                || full =>
                                        {
                                            answer(call.id, apps_result(list))?;
                                        }
                                        _ if full => answer(
                                            call.id,
                                            Err(RpcError::new(
                                                RpcError::BUSY,
                                                format!(
                                                    "{MAX_PARKED_APPS} lists of apps already wait"
                                                ),
                                            )),
                                        )?,
                                        _ => parked_apps.push(ParkedApps {
                                            id: call.id,
                                            after: params.after,
                                            until: Instant::now()
                                                + Duration::from_millis(params.wait_ms),
                                        }),
                                    }
                                }
                                Err(error) => answer(call.id, Err(error))?,
                            }
                        }
                        "icon" | "open" => {
                            let job = if call.method == "icon" {
                                serde_json::from_value::<IconParams>(call.params)
                                    .map_err(RpcError::from)
                                    .and_then(|params| params.check().map(|()| params))
                                    .map(|params| {
                                        let job = AppsJob::Icon {
                                            call: call.id,
                                            id: params.id,
                                        };
                                        (job, ICON_DEADLINE)
                                    })
                            } else {
                                serde_json::from_value::<OpenParams>(call.params)
                                    .map_err(RpcError::from)
                                    .and_then(|params| params.check().map(|()| params))
                                    .map(|params| {
                                        let job = AppsJob::Open {
                                            call: call.id,
                                            id: params.id,
                                        };
                                        (job, OPEN_DEADLINE)
                                    })
                            };
                            let sent = job.and_then(|(job, deadline)| {
                                if asked.len() >= MAX_ASKED {
                                    return Err(RpcError::new(
                                        RpcError::BUSY,
                                        format!("{MAX_ASKED} requests already wait for the shell"),
                                    ));
                                }
                                started(&mut shell, &answered)?.send(job);
                                asked.push((call.id, Instant::now() + deadline));
                                Ok(())
                            });
                            if let Err(error) = sent {
                                answer(call.id, Err(error))?;
                            }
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
            // SAFETY: the event is open. Reset before the polls, so an answer after them sets it again.
            unsafe { ResetEvent(answered.as_raw_handle()) };
            let ended = shell.as_ref().is_some_and(|shell| !shell.alive());
            if let Some(shell) = &shell {
                for done in shell.take() {
                    match done {
                        AppsDone::Listed(list) => {
                            if let Some(watcher) = &mut windows {
                                watcher.follow_shortcuts(&list.targets);
                            }
                            apps = Some(list);
                            apps_read = Instant::now();
                            apps_failure = None;
                            listing = false;
                        }
                        AppsDone::Failed(error) => {
                            apps_failure = apps.is_none().then_some(error);
                            listing = false;
                        }
                        AppsDone::Answer(id, outcome) => {
                            if let Some(index) = asked.iter().position(|(asked, _)| *asked == id) {
                                asked.remove(index);
                                answer(id, outcome)?;
                            }
                        }
                    }
                }
            }
            if ended {
                shell = None;
                watching = false;
                if listing {
                    listing = false;
                    apps_failure = apps
                        .is_none()
                        .then(|| RpcError::failed("the shell thread ended"));
                }
                for (id, _) in asked.drain(..) {
                    answer(id, Err(RpcError::failed("the shell thread ended")))?;
                }
            }
            if let Some(uia) = &accessibility {
                for (id, outcome) in uia.queue.poll(Instant::now()) {
                    answer(id, outcome.map(|result| (result, Vec::new())))?;
                }
                if uia.queue.stuck(Instant::now()) {
                    let stuck =
                        RpcError::failed("a program in the guest is not answering UI Automation");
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
            if let Some(watcher) = &mut windows
                && !parked_windows.is_empty()
            {
                let now = Instant::now();
                let generation = watcher.generation();
                let reread = now >= next_read;
                if reread {
                    next_read = now + REREAD;
                }
                let mut due = Vec::new();
                let mut waiting = Vec::new();
                for mut parked in parked_windows.drain(..) {
                    let woke = if generation != parked.after {
                        Some(Woke::Hook)
                    } else if reread {
                        Some(Woke::Poll)
                    } else {
                        None
                    };
                    let read = woke.map(|woke| watcher.read(woke));
                    match read {
                        Some(Ok(mut read)) if read.same_windows(&parked.last) => {
                            if now < parked.until {
                                parked.after = generation;
                                waiting.push(parked);
                            } else {
                                read.woke = Woke::Time;
                                due.push((parked.id, Ok(read)));
                            }
                        }
                        Some(read) => due.push((parked.id, read)),
                        None if now >= parked.until => {
                            due.push((parked.id, watcher.read(Woke::Time)));
                        }
                        None => waiting.push(parked),
                    }
                }
                parked_windows = waiting;
                for (id, read) in due {
                    answer(id, windows_result(read))?;
                }
            }
            let now = Instant::now();
            let mut due = Vec::new();
            parked_apps.retain(|parked| {
                let outcome = match (&apps, &apps_failure) {
                    (Some(list), _)
                        if parked.after.as_deref() != Some(&list.digest) || now >= parked.until =>
                    {
                        apps_result(list)
                    }
                    (None, Some(error)) => Err(error.clone()),
                    (None, None) if now >= parked.until + FIRST_READ => Err(RpcError::failed(
                        "the Start menu's apps took too long to read",
                    )),
                    _ => return true,
                };
                due.push((parked.id, outcome));
                false
            });
            asked.retain(|(id, deadline)| {
                let late = now >= *deadline;
                if late {
                    due.push((
                        *id,
                        Err(RpcError::failed("the shell did not answer in time")),
                    ));
                }
                !late
            });
            for (id, outcome) in due {
                answer(id, outcome)?;
            }
            if let Some(shell) = &shell
                && watching == parked_apps.is_empty()
            {
                watching = !parked_apps.is_empty();
                shell.send(AppsJob::Watch(watching));
            }
            let holds_refs = accessibility.as_ref().is_some_and(Accessible::holds_refs);
            let busy = accessibility.as_ref().is_some_and(|uia| uia.queue.busy())
                || listing
                || !asked.is_empty();
            // A call that came as the time ran out is served rather than lost.
            if !calls.is_open()
                && idles(
                    last_call.elapsed(),
                    !parked.is_empty() || !parked_windows.is_empty() || !parked_apps.is_empty(),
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
                            Err(error) => Err(RpcError::failed(format!(
                                "cannot start UI Automation: {error}"
                            ))),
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
            let (pipe, process) =
                launch(&token, Mode::Resident, Instant::now() + DEADLINE).unwrap();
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
    use osmates_agent::logon_wire;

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
            serde_json::json!({ "result": { "files": [file(r"C:\Users\me\a.txt")] } }),
        ))
        .unwrap();
        assert_eq!(taken.files[0].path, r"C:\Users\me\a.txt");
        assert_eq!(taken.files[0].bytes, 7);
        let many = vec![file(r"C:\a"); crate::dragdrop::MAX_PATHS + 1];
        for wrong in [
            serde_json::json!({ "result": { "files": [file("a.txt")] } }),
            serde_json::json!({ "result": { "files": [file("/Users/me/a.txt")] } }),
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
            display: 0,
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

    #[test]
    fn each_helper_serves_its_own_requests() {
        let focus = logon_wire::Request::Focus(logon_wire::Params { wait_ms: 3000 });
        let display = Request::Display(display::Params {
            width: 1920,
            height: 1200,
            scale: 1,
            display: 0,
        });
        assert!(
            serde_json::from_value::<Request>(serde_json::to_value(focus).unwrap()).is_err(),
            "a user's helper does not read the login screen"
        );
        let keyboard = logon_wire::Request::Keyboard(crate::protocol::NoParams {});
        assert!(
            serde_json::from_value::<Request>(serde_json::to_value(keyboard).unwrap()).is_err(),
            "a user's helper answers keyboard/layout as a call of its own"
        );
        let mode = logon_wire::Request::Display(logon_wire::Mode {
            width: 1920,
            height: 1200,
        });
        assert!(
            serde_json::from_value::<Request>(serde_json::to_value(mode).unwrap()).is_err(),
            "a user's helper sets the scale with the mode"
        );
        for other in [display, Request::Done] {
            assert_eq!(
                logon_wire::request(&serde_json::to_vec(&other).unwrap())
                    .unwrap_err()
                    .code,
                RpcError::INVALID_PARAMS,
                "the login screen's helper takes the focus, the layout and a mode without a scale: {other:?}"
            );
        }
        assert_eq!(
            [Mode::One, Mode::Resident, Mode::Logon].map(Mode::argument),
            ["", " resident", " logon"]
        );
        assert_eq!(
            [Mode::One, Mode::Resident, Mode::Logon].map(Mode::desktop),
            ["winsta0\\default", "winsta0\\default", "winsta0\\winlogon"]
        );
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
}
