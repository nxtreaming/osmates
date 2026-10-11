// `osmates-agent session <pipe>` in the user's session, since no handle can be inherited across sessions (ADR-0041).

use std::collections::BTreeMap;

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::display;
use crate::protocol::RpcError;

// Agent to helper. `clipboard` carries its UTF-8 text as the frame's bytes.
#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(tag = "method", content = "params", rename_all = "lowercase")]
pub enum Request {
    Start(StartRequest),
    Clipboard,
    Display(display::Params),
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

fn reply(json: &[u8]) -> Result<Option<Value>, RpcError> {
    let reply: Reply = serde_json::from_slice(json)?;
    if let Some(error) = reply.error {
        return Err(RpcError {
            code: error.code,
            message: error.message,
            data: error.data,
        });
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

#[cfg(windows)]
pub use windows::Helper;
#[cfg(windows)]
pub use windows::serve;

#[cfg(windows)]
mod windows {
    use std::collections::BTreeMap;
    use std::io;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, IntoRawHandle, OwnedHandle};
    use std::ptr;
    use std::time::{Duration, Instant};

    use serde_json::json;

    use windows_sys::Win32::Foundation::{
        CloseHandle, DUPLICATE_CLOSE_SOURCE, DUPLICATE_SAME_ACCESS, DuplicateHandle,
        ERROR_IO_PENDING, ERROR_PIPE_CONNECTED, GENERIC_ALL, GENERIC_READ, GENERIC_WRITE, HANDLE,
        STATUS_DLL_INIT_FAILED, WAIT_OBJECT_0, WAIT_TIMEOUT,
    };
    use windows_sys::Win32::Security::{
        ACL, ACL_REVISION, AddAccessAllowedAce, AddMandatoryAce, CreateWellKnownSid, InitializeAcl,
        InitializeSecurityDescriptor, PSID, SECURITY_ATTRIBUTES, SECURITY_DESCRIPTOR,
        SetSecurityDescriptorDacl, SetSecurityDescriptorSacl, WinLocalSystemSid, WinMediumLabelSid,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_FLAG_FIRST_PIPE_INSTANCE, FILE_FLAG_OVERLAPPED, OPEN_EXISTING,
        PIPE_ACCESS_DUPLEX, ReadFile, SYNCHRONIZE, WriteFile,
    };
    use windows_sys::Win32::System::Environment::{
        CreateEnvironmentBlock, DestroyEnvironmentBlock,
    };
    use windows_sys::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
    use windows_sys::Win32::System::JobObjects::{IsProcessInJob, TerminateJobObject};
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, GetNamedPipeClientProcessId,
        PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE,
    };
    use windows_sys::Win32::System::SystemServices::{
        JOB_OBJECT_QUERY, JOB_OBJECT_SET_ATTRIBUTES, JOB_OBJECT_TERMINATE,
        SECURITY_DESCRIPTOR_REVISION, SYSTEM_MANDATORY_LABEL_NO_WRITE_UP,
    };
    use windows_sys::Win32::System::Threading::{
        CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, CreateEventW, CreateProcessAsUserW,
        GetCurrentProcess, GetExitCodeProcess, GetProcessId, PROCESS_INFORMATION,
        PROCESS_QUERY_LIMITED_INFORMATION, STARTUPINFOW, TerminateProcess, WaitForMultipleObjects,
        WaitForSingleObject,
    };

    use super::{Request, StartReply, StartRequest, display_reply, reply, start_reply};
    use crate::display;
    use crate::process::windows::create;
    use crate::protocol::RpcError;
    use crate::service::wide;

    const DEADLINE: Duration = Duration::from_secs(10);
    // Windows scans a program it has not seen before it creates it, which took 24 seconds on Windows 11; the host
    // waits 90 for a start.
    const START_DEADLINE: Duration = Duration::from_secs(60);
    const PIPE_BUFFER: u32 = 64 * 1024;
    const STILL_ACTIVE: u32 = 259;

    pub struct Helper {
        process: OwnedHandle,
        pipe: OwnedHandle,
        event: OwnedHandle,
        deadline: Instant,
    }

    impl Helper {
        pub fn start(token: &OwnedHandle) -> Result<Helper, RpcError> {
            let name = pipe_name();
            let (pipe, event) = make_pipe(&name, token)
                .map_err(|error| RpcError::system("cannot make the helper pipe", &error))?;
            let process = spawn_helper(token, &name)
                .map_err(|error| RpcError::system("cannot start the session helper", &error))?;
            let mut helper = Helper {
                process,
                pipe,
                event,
                deadline: Instant::now() + DEADLINE,
            };
            helper.connect()?;
            Ok(helper)
        }

        fn connect(&mut self) -> Result<(), RpcError> {
            let mut overlapped = self.overlapped();
            // SAFETY: the pipe and the overlapped's event are open.
            let started = unsafe { ConnectNamedPipe(self.raw_pipe(), &mut overlapped) };
            if started == 0 {
                let error = io::Error::last_os_error();
                match error.raw_os_error().map(|code| code as u32) {
                    Some(ERROR_PIPE_CONNECTED) => {}
                    Some(ERROR_IO_PENDING) => {
                        self.await_overlapped(&mut overlapped, "connect to")?;
                        self.overlapped_count(&overlapped, "connect to")?;
                    }
                    _ => return Err(self.fail("cannot connect to the session helper", &error)),
                }
            }
            self.check_client()
        }

        fn check_client(&mut self) -> Result<(), RpcError> {
            let mut client = 0;
            // SAFETY: the pipe is open and connected.
            if unsafe { GetNamedPipeClientProcessId(self.raw_pipe(), &mut client) } == 0 {
                let error = io::Error::last_os_error();
                return Err(self.fail("cannot read the helper's pid", &error));
            }
            // SAFETY: the helper handle is open.
            if client != unsafe { GetProcessId(self.process.as_raw_handle()) } {
                return Err(self.terminate("another process opened the helper pipe"));
            }
            Ok(())
        }

        pub fn clipboard(mut self, text: &str) -> Result<(), RpcError> {
            self.send(&Request::Clipboard, text.as_bytes())?;
            let (json, _) = self.receive()?;
            reply(&json)?;
            Ok(())
        }

        pub fn display(mut self, params: display::Params) -> Result<display::Shown, RpcError> {
            self.send(&Request::Display(params), &[])?;
            let (json, _) = self.receive()?;
            display_reply(&json, &params)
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
            self.send(&Request::Start(request), &[])?;
            let (json, _) = self.receive()?;
            let reply = start_reply(&json)?;
            let (process, job) = self.take(&reply)?;
            // Once the job is kept, nothing ends it but the agent.
            let handed_over = create::keep_after_close(&job)
                .map_err(|error| RpcError::system("cannot keep the program's job", &error))
                .and_then(|()| self.send(&Request::Done, &[]));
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
                return Err(self.terminate("the session helper's program did not check out"));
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

        fn send(&mut self, request: &Request, data: &[u8]) -> Result<(), RpcError> {
            let json = serde_json::to_vec(request).expect("a request always serialises");
            let frame = frame(&json, data);
            self.write(&frame)
        }

        fn receive(&mut self) -> Result<(Vec<u8>, Vec<u8>), RpcError> {
            let mut header = [0u8; 8];
            self.read(&mut header)?;
            let json = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
            let data = u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
            if json == 0
                || json > crate::protocol::MAX_MESSAGE
                || data > crate::protocol::MAX_MESSAGE
            {
                return Err(self.terminate("the session helper sent an oversized message"));
            }
            let mut body = vec![0u8; json + data];
            self.read(&mut body)?;
            let bytes = body.split_off(json);
            Ok((body, bytes))
        }

        fn write(&mut self, bytes: &[u8]) -> Result<(), RpcError> {
            let mut written = 0;
            while written < bytes.len() {
                let mut overlapped = self.overlapped();
                let mut count = 0;
                let chunk = &bytes[written..];
                // SAFETY: the pipe and the event are open; `chunk` and `count` are valid.
                let done = unsafe {
                    WriteFile(
                        self.raw_pipe(),
                        chunk.as_ptr(),
                        chunk.len() as u32,
                        &mut count,
                        &mut overlapped,
                    )
                } != 0;
                if !done {
                    self.pend(&mut overlapped, "write to")?;
                }
                count = self.overlapped_count(&overlapped, "write to")?;
                written += count as usize;
            }
            Ok(())
        }

        fn read(&mut self, buffer: &mut [u8]) -> Result<(), RpcError> {
            let mut read = 0;
            while read < buffer.len() {
                let mut overlapped = self.overlapped();
                let mut count = 0;
                let chunk = &mut buffer[read..];
                // SAFETY: the pipe and the event are open; `chunk` and `count` are valid.
                let done = unsafe {
                    ReadFile(
                        self.raw_pipe(),
                        chunk.as_mut_ptr(),
                        chunk.len() as u32,
                        &mut count,
                        &mut overlapped,
                    )
                } != 0;
                if !done {
                    self.pend(&mut overlapped, "read from")?;
                }
                count = self.overlapped_count(&overlapped, "read from")?;
                if count == 0 {
                    return Err(self.terminate("the session helper closed the pipe"));
                }
                read += count as usize;
            }
            Ok(())
        }

        fn pend(&mut self, overlapped: &mut OVERLAPPED, verb: &str) -> Result<(), RpcError> {
            let error = io::Error::last_os_error();
            if error.raw_os_error().map(|code| code as u32) == Some(ERROR_IO_PENDING) {
                return self.await_overlapped(overlapped, verb);
            }
            Err(self.fail(&format!("cannot {verb} the session helper"), &error))
        }

        fn await_overlapped(
            &mut self,
            overlapped: &mut OVERLAPPED,
            verb: &str,
        ) -> Result<(), RpcError> {
            let remaining = self.deadline.saturating_duration_since(Instant::now());
            let handles = [self.event.as_raw_handle(), self.process.as_raw_handle()];
            // SAFETY: both handles are open.
            let waited = unsafe {
                WaitForMultipleObjects(2, handles.as_ptr(), 0, remaining.as_millis() as u32)
            };
            if waited == WAIT_OBJECT_0 {
                return Ok(());
            }
            let failure = io::Error::last_os_error();
            let mut count = 0;
            // The kernel writes to `overlapped` and its buffer until the cancelled operation completes.
            // SAFETY: the pipe is open, and the operation was started with `overlapped`.
            unsafe {
                CancelIoEx(self.raw_pipe(), overlapped);
                GetOverlappedResult(self.raw_pipe(), overlapped, &mut count, 1);
            }
            let message = match waited {
                WAIT_TIMEOUT => format!("the agent could not {verb} the session helper in time"),
                // Windows cannot start a program on a desktop it is still making, as a user's right after a sign-in.
                exited
                    if exited == WAIT_OBJECT_0 + 1
                        && self.exit_code() == Some(STATUS_DLL_INIT_FAILED as u32) =>
                {
                    self.end();
                    return Err(RpcError::new(
                        RpcError::NOT_SIGNED_IN,
                        "the user's desktop does not take programs yet",
                    ));
                }
                exited if exited == WAIT_OBJECT_0 + 1 => format!(
                    "the session helper {} before the agent could {verb} it",
                    self.exit_reason()
                ),
                _ => return Err(self.fail("cannot wait for the session helper", &failure)),
            };
            Err(self.terminate(&message))
        }

        fn exit_code(&self) -> Option<u32> {
            let mut code = 0;
            // SAFETY: the helper handle is open.
            (unsafe { GetExitCodeProcess(self.process.as_raw_handle(), &mut code) } != 0)
                .then_some(code)
        }

        fn exit_reason(&self) -> String {
            match self.exit_code() {
                None => "exited".to_string(),
                Some(code @ (0 | 1)) => format!("exited with code {code}"),
                // `session` exits with the system's code for what stopped it.
                Some(code) => format!("exited: {}", io::Error::from_raw_os_error(code as i32)),
            }
        }

        fn overlapped_count(
            &mut self,
            overlapped: &OVERLAPPED,
            verb: &str,
        ) -> Result<u32, RpcError> {
            let mut count = 0;
            // SAFETY: the pipe is open and the operation has completed.
            if unsafe { GetOverlappedResult(self.raw_pipe(), overlapped, &mut count, 1) } == 0 {
                let error = io::Error::last_os_error();
                return Err(self.fail(&format!("cannot {verb} the session helper"), &error));
            }
            Ok(count)
        }

        fn overlapped(&self) -> OVERLAPPED {
            OVERLAPPED {
                hEvent: self.event.as_raw_handle(),
                ..Default::default()
            }
        }

        fn raw_pipe(&self) -> HANDLE {
            self.pipe.as_raw_handle()
        }

        fn fail(&mut self, context: &str, error: &io::Error) -> RpcError {
            self.end();
            RpcError::system(context, error)
        }

        fn terminate(&mut self, message: &str) -> RpcError {
            self.end();
            RpcError::new(RpcError::SYSTEM_ERROR, message)
        }

        fn end(&mut self) {
            // SAFETY: the helper handle is open; a helper that has exited is unaffected.
            unsafe { TerminateProcess(self.process.as_raw_handle(), 1) };
        }
    }

    impl Drop for Helper {
        fn drop(&mut self) {
            let mut code = 0;
            // SAFETY: the helper handle is open.
            let running = unsafe { GetExitCodeProcess(self.process.as_raw_handle(), &mut code) }
                != 0
                && code == STILL_ACTIVE;
            if running {
                self.end();
                // SAFETY: the helper handle is open.
                unsafe { WaitForSingleObject(self.process.as_raw_handle(), 2000) };
            }
        }
    }

    fn pipe_name() -> Vec<u16> {
        use std::hash::{BuildHasher, Hasher, RandomState};
        let bits = || RandomState::new().build_hasher().finish();
        let name = format!("\\\\.\\pipe\\osmates-agent-{:016x}{:016x}", bits(), bits());
        wide(&name)
    }

    // One instance of the pipe, for LocalSystem and the token's user only, labelled medium so the helper can write.
    fn make_pipe(name: &[u16], token: &OwnedHandle) -> io::Result<(OwnedHandle, OwnedHandle)> {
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
        if pipe == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: CreateNamedPipeW opened the handle.
        let pipe = unsafe { OwnedHandle::from_raw_handle(pipe) };
        // SAFETY: a manual-reset, unsignalled, unnamed event.
        let event = unsafe { CreateEventW(ptr::null(), 1, 0, ptr::null()) };
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: CreateEventW opened the handle.
        Ok((pipe, unsafe { OwnedHandle::from_raw_handle(event) }))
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

    fn spawn_helper(token: &OwnedHandle, name: &[u16]) -> io::Result<OwnedHandle> {
        let program = std::env::current_exe()?;
        let path: String = program.display().to_string();
        let pipe_name = String::from_utf16_lossy(&name[..name.len() - 1]);
        let mut command_line = wide(&format!("\"{path}\" session {pipe_name}"));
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

    fn frame(json: &[u8], data: &[u8]) -> Vec<u8> {
        let mut frame = Vec::with_capacity(8 + json.len() + data.len());
        frame.extend_from_slice(&(json.len() as u32).to_be_bytes());
        frame.extend_from_slice(&(data.len() as u32).to_be_bytes());
        frame.extend_from_slice(json);
        frame.extend_from_slice(data);
        frame
    }

    pub fn serve(name: &str) -> io::Result<()> {
        let wide = wide(name);
        // SAFETY: the name outlives the call.
        let pipe = unsafe {
            CreateFileW(
                wide.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                ptr::null(),
                OPEN_EXISTING,
                0,
                ptr::null_mut(),
            )
        };
        if pipe == windows_sys::Win32::Foundation::INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: CreateFileW opened the handle.
        let pipe = unsafe { OwnedHandle::from_raw_handle(pipe) };
        let mut channel = Channel { pipe };
        let (json, data) = channel.receive()?;
        let request: Request = match serde_json::from_slice(&json) {
            Ok(request) => request,
            Err(error) => {
                channel.answer(&Err(RpcError::invalid_params(error.to_string())))?;
                return Ok(());
            }
        };
        match request {
            Request::Clipboard => {
                let text = String::from_utf8_lossy(&data).into_owned();
                let outcome = crate::clipboard::set_here_text(&text)
                    .map(|()| json!({}))
                    .map_err(|error| RpcError::system("cannot set the clipboard", &error));
                channel.answer(&outcome)
            }
            Request::Display(params) => {
                let outcome = display::apply(params)
                    .map(|shown| serde_json::to_value(shown).expect("a reply always serialises"));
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
                Ok((json, _)) if matches!(serde_json::from_slice(&json), Ok(Request::Done)) => {}
                _ => {
                    // SAFETY: the job handle is open.
                    unsafe { TerminateJobObject(created.job.as_raw_handle(), 1) };
                }
            }
            Ok(())
        }

        fn answer(&mut self, outcome: &Result<serde_json::Value, RpcError>) -> io::Result<()> {
            let json = match outcome {
                Ok(result) => json!({ "result": result }),
                Err(error) => {
                    let mut value =
                        json!({ "error": { "code": error.code, "message": error.message } });
                    if let Some(data) = &error.data {
                        value["error"]["data"] = data.clone();
                    }
                    value
                }
            };
            let json = serde_json::to_vec(&json).expect("a reply always serialises");
            self.write(&frame(&json, &[]))
        }

        fn receive(&mut self) -> io::Result<(Vec<u8>, Vec<u8>)> {
            let mut header = [0u8; 8];
            self.read(&mut header)?;
            let json = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
            let data = u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
            if json == 0
                || json > crate::protocol::MAX_MESSAGE
                || data > crate::protocol::MAX_MESSAGE
            {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "an oversized message",
                ));
            }
            let mut body = vec![0u8; json + data];
            self.read(&mut body)?;
            let bytes = body.split_off(json);
            Ok((body, bytes))
        }

        fn read(&mut self, buffer: &mut [u8]) -> io::Result<()> {
            let mut read = 0;
            while read < buffer.len() {
                let mut count = 0;
                let chunk = &mut buffer[read..];
                // SAFETY: the pipe is open; `chunk` and `count` are valid.
                if unsafe {
                    ReadFile(
                        self.raw(),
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
                        self.raw(),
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

        fn raw(&self) -> HANDLE {
            self.pipe.as_raw_handle()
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
        assert_eq!(
            serde_json::from_value::<Request>(serde_json::json!({ "method": "clipboard" }))
                .unwrap(),
            Request::Clipboard
        );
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
}
