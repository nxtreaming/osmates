// The local end in Windows: the pipe \\.\pipe\osmates-agent-host, which the service makes (ADR-0131 point 3). The
// agent reads the client's token while it impersonates it and admits LocalSystem and administrators, an unelevated
// one through its linked token.

#[cfg(any(windows, test))]
use std::time::{Duration, Instant};

#[cfg(any(windows, test))]
use super::{QUEUE_FULL, REFUSED, Reply, UNAVAILABLE, command};

#[cfg(windows)]
pub const PIPE: &str = r"\\.\pipe\osmates-agent-host";
#[cfg(any(windows, test))]
pub const REFUSAL: &str = "Only LocalSystem and administrators can ask OSMates about this machine.";

// Win32 errors: ERROR_ACCESS_DENIED, ERROR_PIPE_BUSY, and ERROR_BROKEN_PIPE, ERROR_NO_DATA and
// ERROR_PIPE_NOT_CONNECTED, which a pipe gives once its other end closed.
#[cfg(any(windows, test))]
const ACCESS_DENIED: u32 = 5;
#[cfg(any(windows, test))]
const PIPE_BUSY: u32 = 231;
#[cfg(any(windows, test))]
const CLOSED: [u32; 3] = [109, 232, 233];

pub const SYSTEM: &str = "S-1-5-18";
pub const ADMINISTRATORS: &str = "S-1-5-32-544";

// TOKEN_GROUPS' attributes.
pub const SE_GROUP_ENABLED: u32 = 0x4;
pub const SE_GROUP_USE_FOR_DENY_ONLY: u32 = 0x10;
// SECURITY_IMPERSONATION_LEVEL's SecurityImpersonation.
pub const IMPERSONATION: u32 = 2;

// A client that sends no whole frame in this long is dropped, so that idle clients cannot hold the 8 instances.
#[cfg(any(windows, test))]
const FIRST_FRAME: Duration = Duration::from_secs(5);

// What a pipe operation waits for until `deadline`; never INFINITE, which is u32::MAX.
#[cfg(any(windows, test))]
fn wait_millis(deadline: Instant, now: Instant) -> u32 {
    deadline
        .saturating_duration_since(now)
        .as_millis()
        .min(u128::from(u32::MAX - 1)) as u32
}

// The caller wrote its one frame: anything it sends after, or its end, means it no longer waits. `peeked` is
// PeekNamedPipe's answer: the bytes waiting, or its error.
#[cfg(any(windows, test))]
fn has_gone(peeked: Result<u32, u32>) -> bool {
    match peeked {
        Ok(waiting) => waiting > 0,
        Err(code) => CLOSED.contains(&code),
    }
}

// What the command says when the pipe did not open, by the error. Busy past the wait is 8 callers served already.
#[cfg(any(windows, test))]
fn not_opened(code: Option<u32>) -> Reply {
    match code {
        Some(ACCESS_DENIED) => Reply::new(REFUSED, REFUSAL),
        Some(PIPE_BUSY) => Reply::new(REFUSED, QUEUE_FULL),
        _ => Reply::new(UNAVAILABLE, command::NOT_RUNNING),
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Elevation {
    Default,
    Full,
    Limited,
}

// What the agent read of the client's token: the user's SID, the groups with their attributes, the elevation, the
// linked token's groups, and whether it is restricted, an AppContainer, and at which impersonation level.
#[derive(Debug, Clone, PartialEq)]
pub struct TokenFacts {
    pub user: String,
    pub groups: Vec<(String, u32)>,
    pub elevation: Elevation,
    pub linked_groups: Option<Vec<(String, u32)>>,
    pub restricted: bool,
    pub app_container: bool,
    pub level: u32,
}

fn holds_administrators(groups: &[(String, u32)]) -> bool {
    groups.iter().any(|(sid, attributes)| {
        sid == ADMINISTRATORS
            && attributes & SE_GROUP_ENABLED != 0
            && attributes & SE_GROUP_USE_FOR_DENY_ONLY == 0
    })
}

// None: the impersonation failed, which admits nobody. A restricted or AppContainer token, or one below
// SecurityImpersonation, whose AppContainer answer cannot be trusted, is refused.
pub fn admits(facts: Option<&TokenFacts>) -> bool {
    let Some(facts) = facts else { return false };
    if facts.level < IMPERSONATION || facts.restricted || facts.app_container {
        return false;
    }
    facts.user == SYSTEM
        || holds_administrators(&facts.groups)
        || (facts.elevation == Elevation::Limited
            && facts
                .linked_groups
                .as_deref()
                .is_some_and(holds_administrators))
}

#[cfg(windows)]
pub use server::{ask, listen};

#[cfg(windows)]
mod server {
    use std::fs::File;
    use std::io;
    use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
    use std::ptr;
    use std::sync::{Arc, Condvar, Mutex};
    use std::thread;
    use std::time::{Duration, Instant};

    use windows_sys::Win32::Foundation::{
        CloseHandle, ERROR_IO_PENDING, ERROR_PIPE_BUSY, ERROR_PIPE_CONNECTED, GENERIC_ALL, HANDLE,
        HLOCAL, INVALID_HANDLE_VALUE, LocalFree, WAIT_OBJECT_0,
    };
    use windows_sys::Win32::Security::Authorization::{
        ConvertSidToStringSidW, GetSecurityInfo, SE_KERNEL_OBJECT,
    };
    use windows_sys::Win32::Security::{
        ACL, ACL_REVISION, AddAccessAllowedAce, AddMandatoryAce, CreateWellKnownSid,
        GetTokenInformation, InitializeAcl, InitializeSecurityDescriptor, IsTokenRestricted,
        OWNER_SECURITY_INFORMATION, PSID, RevertToSelf, SECURITY_ATTRIBUTES, SECURITY_DESCRIPTOR,
        SID_AND_ATTRIBUTES, SetSecurityDescriptorDacl, SetSecurityDescriptorSacl, TOKEN_GROUPS,
        TOKEN_LINKED_TOKEN, TOKEN_QUERY, TOKEN_USER, TokenElevationType, TokenGroups,
        TokenImpersonationLevel, TokenIsAppContainer, TokenLinkedToken, TokenUser,
        WELL_KNOWN_SID_TYPE, WinAuthenticatedUserSid, WinLocalSystemSid, WinMediumLabelSid,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_CREATE_PIPE_INSTANCE, FILE_FLAG_FIRST_PIPE_INSTANCE,
        FILE_FLAG_OVERLAPPED, FILE_READ_ATTRIBUTES, FILE_READ_DATA, FILE_WRITE_DATA, OPEN_EXISTING,
        PIPE_ACCESS_DUPLEX, READ_CONTROL, ReadFile, SECURITY_IMPERSONATION, SECURITY_SQOS_PRESENT,
        SYNCHRONIZE, WriteFile,
    };
    use windows_sys::Win32::System::IO::{CancelIoEx, GetOverlappedResult, OVERLAPPED};
    use windows_sys::Win32::System::Pipes::{
        ConnectNamedPipe, CreateNamedPipeW, GetNamedPipeClientProcessId,
        ImpersonateNamedPipeClient, PIPE_REJECT_REMOTE_CLIENTS, PIPE_TYPE_BYTE, PeekNamedPipe,
        WaitNamedPipeW,
    };
    use windows_sys::Win32::System::SystemServices::{
        SECURITY_DESCRIPTOR_REVISION, SYSTEM_MANDATORY_LABEL_NO_WRITE_UP,
    };
    use windows_sys::Win32::System::Threading::{
        CreateEventW, GetCurrentThread, OpenProcess, OpenThreadToken, PROCESS_NAME_WIN32,
        PROCESS_QUERY_LIMITED_INFORMATION, QueryFullProcessImageNameW, WaitForSingleObject,
    };

    use super::super::{
        Caller, HOST, MAX_REQUEST, REFUSED, Reply, UNAVAILABLE, USAGE, command, parse_request,
    };
    use super::{
        Elevation, FIRST_FRAME, PIPE, REFUSAL, TokenFacts, admits, has_gone, not_opened,
        wait_millis,
    };
    use crate::protocol;
    use crate::service::wide;

    const INSTANCES: u32 = 8;
    const BUFFER: u32 = 64 * 1024;
    const RETRY: Duration = Duration::from_secs(10);
    const REPLY_WRITE: Duration = Duration::from_secs(10);

    // What Authenticated Users may do and the command asks for: the pipe's data both ways, its attributes and its
    // owner. Not FILE_GENERIC_WRITE: its FILE_APPEND_DATA is FILE_CREATE_PIPE_INSTANCE, which would let any user add
    // instances of the agent's pipe that serve its callers.
    const CLIENT_RIGHTS: u32 =
        FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE;
    const _: () = assert!(CLIENT_RIGHTS & FILE_CREATE_PIPE_INSTANCE == 0);

    fn event() -> io::Result<OwnedHandle> {
        // SAFETY: no memory requirements.
        let event = unsafe { CreateEventW(ptr::null(), 1, 0, ptr::null()) };
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: CreateEventW opened the handle.
        Ok(unsafe { OwnedHandle::from_raw_handle(event) })
    }

    // An overlapped read or write on the pipe that gives up at `deadline`.
    fn operate(
        pipe: HANDLE,
        deadline: Instant,
        start: impl FnOnce(*mut OVERLAPPED) -> i32,
    ) -> io::Result<u32> {
        let event = event()?;
        let mut overlapped = OVERLAPPED {
            hEvent: event.as_raw_handle(),
            ..Default::default()
        };
        if start(&mut overlapped) == 0 {
            let error = io::Error::last_os_error();
            if error.raw_os_error().map(|code| code as u32) != Some(ERROR_IO_PENDING) {
                return Err(error);
            }
        }
        let milliseconds = wait_millis(deadline, Instant::now());
        let mut transferred = 0;
        // SAFETY: the event is open.
        if unsafe { WaitForSingleObject(event.as_raw_handle(), milliseconds) } == WAIT_OBJECT_0 {
            // SAFETY: the operation has completed.
            if unsafe { GetOverlappedResult(pipe, &overlapped, &mut transferred, 0) } == 0 {
                return Err(io::Error::last_os_error());
            }
            return Ok(transferred);
        }
        // The kernel writes to `overlapped` and its buffer until the cancelled operation completes.
        // SAFETY: the operation was started with `overlapped`.
        unsafe {
            CancelIoEx(pipe, &overlapped);
            GetOverlappedResult(pipe, &overlapped, &mut transferred, 1);
        }
        Err(io::ErrorKind::TimedOut.into())
    }

    // The pipe's end, read and written with a deadline.
    struct Pipe {
        handle: OwnedHandle,
        deadline: Instant,
    }

    impl io::Read for Pipe {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            let pipe = self.handle.as_raw_handle();
            let length = buffer.len().min(BUFFER as usize) as u32;
            // SAFETY: the buffer stays valid until the operation completes.
            operate(pipe, self.deadline, |overlapped| unsafe {
                ReadFile(
                    pipe,
                    buffer.as_mut_ptr(),
                    length,
                    ptr::null_mut(),
                    overlapped,
                )
            })
            .map(|count| count as usize)
        }
    }

    impl io::Write for Pipe {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            let pipe = self.handle.as_raw_handle();
            let length = bytes.len().min(BUFFER as usize) as u32;
            // SAFETY: the bytes stay valid until the operation completes.
            operate(pipe, self.deadline, |overlapped| unsafe {
                WriteFile(pipe, bytes.as_ptr(), length, ptr::null_mut(), overlapped)
            })
            .map(|count| count as usize)
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    fn well_known_sid(kind: WELL_KNOWN_SID_TYPE) -> io::Result<Vec<u8>> {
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

    // LocalSystem full control and Authenticated Users CLIENT_RIGHTS: an unelevated administrator's Administrators SID
    // is deny-only, so a narrower allow would refuse it. Only LocalSystem may make an instance, so every instance is
    // the agent's, and the owner the command checks is the agent's pipe's. The medium label keeps lower integrity out.
    struct Security {
        descriptor: SECURITY_DESCRIPTOR,
        _dacl: Vec<u8>,
        _sacl: Vec<u8>,
        _sids: [Vec<u8>; 3],
    }

    impl Security {
        fn build() -> io::Result<Box<Security>> {
            let mut security = Box::new(Security {
                descriptor: SECURITY_DESCRIPTOR::default(),
                _dacl: vec![0u8; 1024],
                _sacl: vec![0u8; 256],
                _sids: [
                    well_known_sid(WinLocalSystemSid)?,
                    well_known_sid(WinAuthenticatedUserSid)?,
                    well_known_sid(WinMediumLabelSid)?,
                ],
            });
            let system = security._sids[0].as_ptr() as PSID;
            let users = security._sids[1].as_ptr() as PSID;
            let medium = security._sids[2].as_ptr() as PSID;
            let dacl = security._dacl.as_mut_ptr().cast::<ACL>();
            let sacl = security._sacl.as_mut_ptr().cast::<ACL>();
            // SAFETY: the descriptor is a SECURITY_DESCRIPTOR and the ACL buffers hold two and one ACEs.
            unsafe {
                if InitializeSecurityDescriptor(
                    (&raw mut security.descriptor).cast(),
                    SECURITY_DESCRIPTOR_REVISION,
                ) == 0
                    || InitializeAcl(dacl, security._dacl.len() as u32, ACL_REVISION) == 0
                    || AddAccessAllowedAce(dacl, ACL_REVISION, GENERIC_ALL, system) == 0
                    || AddAccessAllowedAce(dacl, ACL_REVISION, CLIENT_RIGHTS, users) == 0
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

    fn instance(security: &mut Security, first: bool) -> io::Result<OwnedHandle> {
        let attributes = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: (&raw mut security.descriptor).cast(),
            bInheritHandle: 0,
        };
        let name = wide(PIPE);
        let first = if first {
            FILE_FLAG_FIRST_PIPE_INSTANCE
        } else {
            0
        };
        // SAFETY: the name, the attributes and their descriptor outlive the call.
        let pipe = unsafe {
            CreateNamedPipeW(
                name.as_ptr(),
                PIPE_ACCESS_DUPLEX | FILE_FLAG_OVERLAPPED | first,
                PIPE_TYPE_BYTE | PIPE_REJECT_REMOTE_CLIENTS,
                INSTANCES,
                BUFFER,
                BUFFER,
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

    fn connect(pipe: &OwnedHandle) -> io::Result<()> {
        let event = event()?;
        let mut overlapped = OVERLAPPED {
            hEvent: event.as_raw_handle(),
            ..Default::default()
        };
        // SAFETY: the pipe and the event are open.
        if unsafe { ConnectNamedPipe(pipe.as_raw_handle(), &mut overlapped) } != 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        match error.raw_os_error().map(|code| code as u32) {
            Some(ERROR_PIPE_CONNECTED) => Ok(()),
            Some(ERROR_IO_PENDING) => {
                let mut transferred = 0;
                // SAFETY: the operation was started with `overlapped`, and the call waits for it.
                if unsafe {
                    GetOverlappedResult(pipe.as_raw_handle(), &overlapped, &mut transferred, 1)
                } == 0
                {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            }
            _ => Err(error),
        }
    }

    fn sid_text(sid: PSID) -> String {
        let mut text = ptr::null_mut();
        // SAFETY: a valid SID; the string is freed below.
        if unsafe { ConvertSidToStringSidW(sid, &mut text) } == 0 {
            return String::new();
        }
        // SAFETY: a NUL-terminated string from the call.
        let length = (0..)
            .take_while(|&index| unsafe { *text.add(index) } != 0)
            .count();
        // SAFETY: as above.
        let value = String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(text, length) });
        // SAFETY: allocated by ConvertSidToStringSidW.
        unsafe { LocalFree(text as HLOCAL) };
        value
    }

    // In u64s, which keep the structures in it aligned; their SIDs point into it.
    fn information(token: HANDLE, class: i32) -> io::Result<Vec<u64>> {
        let mut size = 0;
        // SAFETY: a null buffer asks for the size.
        unsafe { GetTokenInformation(token, class, ptr::null_mut(), 0, &mut size) };
        if size == 0 {
            return Err(io::Error::last_os_error());
        }
        let mut buffer = vec![0u64; (size as usize).div_ceil(8)];
        // SAFETY: the buffer holds `size` bytes.
        if unsafe { GetTokenInformation(token, class, buffer.as_mut_ptr().cast(), size, &mut size) }
            == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(buffer)
    }

    fn number(token: HANDLE, class: i32) -> io::Result<u32> {
        let mut value = 0u32;
        let mut size = 0;
        // SAFETY: `value` holds four bytes.
        if unsafe { GetTokenInformation(token, class, (&raw mut value).cast(), 4, &mut size) } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(value)
    }

    fn groups(token: HANDLE) -> io::Result<Vec<(String, u32)>> {
        let buffer = information(token, TokenGroups)?;
        let groups = buffer.as_ptr().cast::<TOKEN_GROUPS>();
        // SAFETY: the buffer holds a TOKEN_GROUPS with `GroupCount` entries, whose SIDs point into it.
        let (count, first) = unsafe { ((*groups).GroupCount as usize, (*groups).Groups.as_ptr()) };
        Ok((0..count)
            .map(|index| {
                // SAFETY: `count` entries follow.
                let group: &SID_AND_ATTRIBUTES = unsafe { &*first.add(index) };
                (sid_text(group.Sid), group.Attributes)
            })
            .collect())
    }

    fn facts(token: HANDLE) -> io::Result<TokenFacts> {
        let user = information(token, TokenUser)?;
        // SAFETY: a TOKEN_USER whose SID points into `user`.
        let user = sid_text(unsafe { (*user.as_ptr().cast::<TOKEN_USER>()).User.Sid });
        let elevation = match number(token, TokenElevationType)? {
            2 => Elevation::Full,
            3 => Elevation::Limited,
            _ => Elevation::Default,
        };
        let linked_groups = if elevation == Elevation::Limited {
            information(token, TokenLinkedToken)
                .ok()
                .and_then(|linked| {
                    // SAFETY: a TOKEN_LINKED_TOKEN, whose handle the agent closes.
                    let handle =
                        unsafe { (*linked.as_ptr().cast::<TOKEN_LINKED_TOKEN>()).LinkedToken };
                    let groups = groups(handle).ok();
                    // SAFETY: the linked token's handle is the agent's to close.
                    unsafe { CloseHandle(handle) };
                    groups
                })
        } else {
            None
        };
        Ok(TokenFacts {
            user,
            groups: groups(token)?,
            elevation,
            linked_groups,
            // SAFETY: an open token.
            restricted: unsafe { IsTokenRestricted(token) } != 0,
            app_container: number(token, TokenIsAppContainer)? != 0,
            level: number(token, TokenImpersonationLevel)?,
        })
    }

    // The client's token, read while the thread impersonates it and only after it reverted; None when any step
    // failed.
    fn client_token(pipe: &OwnedHandle) -> Option<OwnedHandle> {
        // SAFETY: a connected pipe whose message was read.
        if unsafe { ImpersonateNamedPipeClient(pipe.as_raw_handle()) } == 0 {
            return None;
        }
        let mut token = ptr::null_mut();
        // SAFETY: the current thread's token, opened against the process's own context.
        let opened =
            unsafe { OpenThreadToken(GetCurrentThread(), TOKEN_QUERY, 1, &mut token) } != 0;
        // SAFETY: no memory requirements.
        if unsafe { RevertToSelf() } == 0 {
            // A thread that cannot stop impersonating must not go on.
            std::process::abort();
        }
        // SAFETY: OpenThreadToken opened the handle.
        opened.then(|| unsafe { OwnedHandle::from_raw_handle(token) })
    }

    fn client_process(pipe: &OwnedHandle) -> (u32, String) {
        let mut pid = 0;
        // SAFETY: a connected pipe.
        if unsafe { GetNamedPipeClientProcessId(pipe.as_raw_handle(), &mut pid) } == 0 {
            return (0, String::new());
        }
        // SAFETY: no memory requirements.
        let process = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
        if process.is_null() {
            return (pid, String::new());
        }
        // SAFETY: OpenProcess opened the handle.
        let process = unsafe { OwnedHandle::from_raw_handle(process) };
        let mut name = vec![0u16; 1024];
        let mut length = name.len() as u32;
        // SAFETY: `name` holds `length` units.
        if unsafe {
            QueryFullProcessImageNameW(
                process.as_raw_handle(),
                PROCESS_NAME_WIN32,
                name.as_mut_ptr(),
                &mut length,
            )
        } == 0
        {
            return (pid, String::new());
        }
        let path = String::from_utf16_lossy(&name[..length as usize]);
        (
            pid,
            path.rsplit('\\').next().unwrap_or_default().to_string(),
        )
    }

    fn account(token: &OwnedHandle) -> String {
        crate::session::token_user(token)
            .map(|(_, name)| name)
            .unwrap_or_default()
    }

    fn reply(pipe: &mut Pipe, reply: &Reply) -> bool {
        pipe.deadline = Instant::now() + REPLY_WRITE;
        let json = serde_json::to_vec(reply).expect("a reply always serialises");
        protocol::write_message(pipe, &json, b"").is_ok()
    }

    fn gone(pipe: &OwnedHandle) -> bool {
        let mut waiting = 0u32;
        // SAFETY: an open pipe; nothing is read.
        let peeked = unsafe {
            PeekNamedPipe(
                pipe.as_raw_handle(),
                ptr::null_mut(),
                0,
                ptr::null_mut(),
                &mut waiting,
                ptr::null_mut(),
            )
        };
        has_gone(if peeked != 0 {
            Ok(waiting)
        } else {
            Err(io::Error::last_os_error().raw_os_error().unwrap_or(0) as u32)
        })
    }

    // Gives the instance back for its thread to close.
    fn serve(handle: OwnedHandle) -> OwnedHandle {
        let mut pipe = Pipe {
            handle,
            deadline: Instant::now() + FIRST_FRAME,
        };
        answer(&mut pipe);
        pipe.handle
    }

    fn answer(pipe: &mut Pipe) {
        let message = match protocol::read_message_within(pipe, MAX_REQUEST, 0) {
            Ok(Some(message)) => message,
            Ok(None) | Err(_) => return,
        };
        let token = client_token(&pipe.handle);
        let token_facts = token
            .as_ref()
            .and_then(|token| facts(token.as_raw_handle()).ok());
        if !admits(token_facts.as_ref()) {
            reply(pipe, &Reply::new(REFUSED, REFUSAL));
            return;
        }
        let action = match parse_request(&message.json) {
            Ok(action) => action,
            Err(reason) => {
                let words = format!("The agent did not take the request: {reason}.");
                reply(pipe, &Reply::new(USAGE, words));
                return;
            }
        };
        let (Some(token), Some(token_facts)) = (token, token_facts) else {
            return;
        };
        let (pid, image) = client_process(&pipe.handle);
        let caller = Caller::new(&account(&token), &token_facts.user, pid, &image, true);
        let writer = match pipe.handle.try_clone() {
            Ok(handle) => handle,
            Err(_) => return,
        };
        let deliver = Box::new(move |answer: &Reply| {
            let mut writer = Pipe {
                handle: writer,
                deadline: Instant::now(),
            };
            reply(&mut writer, answer)
        });
        let handle = &pipe.handle;
        if let Some(answer) = HOST.ask(action, caller, deliver, || gone(handle)) {
            reply(pipe, &answer);
        }
    }

    // The callers served, whose instances are open while they count.
    type Callers = Arc<(Mutex<u32>, Condvar)>;

    // The next instance, once fewer than INSTANCES callers are served. With none served the agent holds no instance,
    // so it makes the first of a new pipe, which fails with ERROR_ACCESS_DENIED while another process holds the name.
    fn listening(security: &mut Security, callers: &Callers) -> io::Result<OwnedHandle> {
        let (count, freed) = &**callers;
        let mut count = count.lock().expect("the callers lock is never poisoned");
        while *count >= INSTANCES {
            count = freed
                .wait(count)
                .expect("the callers lock is never poisoned");
        }
        instance(security, *count == 0)
    }

    // At most INSTANCES callers at once. The name never lapses while the agent holds an instance, and one that another
    // process took while it held none is logged and tried again.
    pub fn listen() {
        let started = thread::Builder::new()
            .name("host requests".into())
            .spawn(|| {
                let callers: Callers = Arc::new((Mutex::new(0), Condvar::new()));
                let mut security = loop {
                    match Security::build() {
                        Ok(security) => break security,
                        Err(error) => {
                            eprintln!("Cannot describe {PIPE}'s security: {error}");
                            thread::sleep(RETRY);
                        }
                    }
                };
                let mut ready = None;
                loop {
                    let pipe = match ready.take() {
                        Some(pipe) => pipe,
                        None => match listening(&mut security, &callers) {
                            Ok(pipe) => pipe,
                            Err(error) => {
                                eprintln!("Cannot make {PIPE}: {error}");
                                thread::sleep(RETRY);
                                continue;
                            }
                        },
                    };
                    if let Err(error) = connect(&pipe) {
                        eprintln!("Cannot take a caller of {PIPE}: {error}");
                        // The next instance comes before this one closes.
                        ready = instance(&mut security, false).ok();
                        continue;
                    }
                    *callers
                        .0
                        .lock()
                        .expect("the callers lock is never poisoned") += 1;
                    let callers = Arc::clone(&callers);
                    thread::spawn(move || {
                        let pipe = serve(pipe);
                        let (count, freed) = &*callers;
                        let mut count = count.lock().expect("the callers lock is never poisoned");
                        // Closed under the lock, so that a count above 0 means an instance is open.
                        drop(pipe);
                        *count -= 1;
                        freed.notify_all();
                    });
                }
            });
        if let Err(error) = started {
            eprintln!("Cannot start the host requests' thread: {error}");
        }
    }

    // The pipe's owner, which LocalSystem's service makes LocalSystem or Administrators.
    fn owner(pipe: &File) -> Option<String> {
        let mut owner: PSID = ptr::null_mut();
        let mut descriptor = ptr::null_mut();
        // SAFETY: the handle has READ_CONTROL; the descriptor is freed below.
        let result = unsafe {
            GetSecurityInfo(
                pipe.as_raw_handle(),
                SE_KERNEL_OBJECT,
                OWNER_SECURITY_INFORMATION,
                &mut owner,
                ptr::null_mut(),
                ptr::null_mut(),
                ptr::null_mut(),
                &mut descriptor,
            )
        };
        if result != 0 || owner.is_null() {
            return None;
        }
        let text = sid_text(owner);
        // SAFETY: allocated by GetSecurityInfo.
        unsafe { LocalFree(descriptor as HLOCAL) };
        Some(text)
    }

    fn open() -> io::Result<File> {
        let name = wide(PIPE);
        let deadline = Instant::now() + FIRST_FRAME;
        loop {
            // SAFETY: the name outlives the call. Impersonation level lets the agent read the token's AppContainer
            // answer truthfully.
            let pipe = unsafe {
                CreateFileW(
                    name.as_ptr(),
                    CLIENT_RIGHTS,
                    0,
                    ptr::null(),
                    OPEN_EXISTING,
                    SECURITY_SQOS_PRESENT | SECURITY_IMPERSONATION,
                    ptr::null_mut(),
                )
            };
            if pipe != INVALID_HANDLE_VALUE {
                // SAFETY: CreateFileW opened the handle.
                return Ok(unsafe { File::from_raw_handle(pipe) });
            }
            let error = io::Error::last_os_error();
            if error.raw_os_error().map(|code| code as u32) != Some(ERROR_PIPE_BUSY)
                || Instant::now() >= deadline
            {
                return Err(error);
            }
            // SAFETY: the name outlives the call.
            unsafe { WaitNamedPipeW(name.as_ptr(), 1000) };
        }
    }

    pub fn ask(action: &super::super::Action) -> Reply {
        let mut pipe = match open() {
            Ok(pipe) => pipe,
            Err(error) => return not_opened(error.raw_os_error().map(|code| code as u32)),
        };
        match owner(&pipe) {
            Some(sid) if command::is_agents_owner(&sid) => command::exchange(&mut pipe, action),
            _ => Reply::new(
                UNAVAILABLE,
                format!("{PIPE} is not the guest agent's; nothing was sent."),
            ),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn token(user: &str, groups: &[(&str, u32)]) -> TokenFacts {
        TokenFacts {
            user: user.to_string(),
            groups: groups
                .iter()
                .map(|(sid, attributes)| (sid.to_string(), *attributes))
                .collect(),
            elevation: Elevation::Default,
            linked_groups: None,
            restricted: false,
            app_container: false,
            level: IMPERSONATION,
        }
    }

    const USER: &str = "S-1-5-21-1-2-3-1001";
    const USERS: &str = "S-1-5-32-545";

    #[test]
    fn a_caller_whose_end_closed_or_that_wrote_more_has_gone() {
        assert!(!has_gone(Ok(0)));
        assert!(has_gone(Ok(1)));
        for closed in [109, 232, 233] {
            assert!(has_gone(Err(closed)), "{closed}");
        }
        assert!(!has_gone(Err(ACCESS_DENIED)));
    }

    #[test]
    fn eight_callers_served_is_a_full_queue() {
        assert_eq!(not_opened(Some(PIPE_BUSY)), Reply::new(REFUSED, QUEUE_FULL));
        assert_eq!(
            not_opened(Some(ACCESS_DENIED)),
            Reply::new(REFUSED, REFUSAL)
        );
        assert_eq!(
            not_opened(Some(2)),
            Reply::new(UNAVAILABLE, command::NOT_RUNNING)
        );
        assert_eq!(
            not_opened(None),
            Reply::new(UNAVAILABLE, command::NOT_RUNNING)
        );
    }

    #[test]
    fn a_first_frame_gets_five_seconds_and_a_passed_deadline_none() {
        let now = Instant::now();
        assert_eq!(wait_millis(now + FIRST_FRAME, now), 5_000);
        assert_eq!(wait_millis(now, now + Duration::from_secs(1)), 0);
        let far = now + Duration::from_secs(u64::from(u32::MAX));
        assert_eq!(wait_millis(far, now), u32::MAX - 1);
    }

    #[test]
    fn windows_admits_system_and_enabled_administrators() {
        assert!(admits(Some(&token(SYSTEM, &[]))));
        let elevated = TokenFacts {
            elevation: Elevation::Full,
            ..token(
                USER,
                &[
                    (ADMINISTRATORS, SE_GROUP_ENABLED),
                    (USERS, SE_GROUP_ENABLED),
                ],
            )
        };
        assert!(admits(Some(&elevated)));
        // UAC off: a default token with Administrators enabled.
        assert!(admits(Some(&token(
            USER,
            &[(ADMINISTRATORS, SE_GROUP_ENABLED)]
        ))));
        // Delegation is above impersonation.
        assert!(admits(Some(&TokenFacts {
            level: 3,
            ..token(SYSTEM, &[])
        })));
    }

    #[test]
    fn windows_admits_a_limited_token_whose_linked_token_is_an_administrator() {
        let limited = TokenFacts {
            elevation: Elevation::Limited,
            linked_groups: Some(vec![(ADMINISTRATORS.to_string(), SE_GROUP_ENABLED)]),
            ..token(
                USER,
                &[
                    (ADMINISTRATORS, SE_GROUP_USE_FOR_DENY_ONLY),
                    (USERS, SE_GROUP_ENABLED),
                ],
            )
        };
        assert!(admits(Some(&limited)));
    }

    #[test]
    fn refuses_deny_only_administrators_without_such_a_linked_token() {
        let deny_only = token(USER, &[(ADMINISTRATORS, SE_GROUP_USE_FOR_DENY_ONLY)]);
        assert!(!admits(Some(&deny_only)));
        // Enabled and deny-only together is still deny-only.
        let both = token(
            USER,
            &[(
                ADMINISTRATORS,
                SE_GROUP_ENABLED | SE_GROUP_USE_FOR_DENY_ONLY,
            )],
        );
        assert!(!admits(Some(&both)));
        // A linked token counts only for a limited one, and only with Administrators enabled.
        let not_limited = TokenFacts {
            linked_groups: Some(vec![(ADMINISTRATORS.to_string(), SE_GROUP_ENABLED)]),
            ..deny_only.clone()
        };
        assert!(!admits(Some(&not_limited)));
        let linked_deny_only = TokenFacts {
            elevation: Elevation::Limited,
            linked_groups: Some(vec![(
                ADMINISTRATORS.to_string(),
                SE_GROUP_USE_FOR_DENY_ONLY,
            )]),
            ..deny_only.clone()
        };
        assert!(!admits(Some(&linked_deny_only)));
        let unreadable = TokenFacts {
            elevation: Elevation::Limited,
            ..deny_only
        };
        assert!(!admits(Some(&unreadable)));
    }

    #[test]
    fn refuses_restricted_and_appcontainer_tokens() {
        let administrator = token(USER, &[(ADMINISTRATORS, SE_GROUP_ENABLED)]);
        assert!(!admits(Some(&TokenFacts {
            restricted: true,
            ..administrator.clone()
        })));
        assert!(!admits(Some(&TokenFacts {
            app_container: true,
            ..administrator.clone()
        })));
        assert!(!admits(Some(&TokenFacts {
            restricted: true,
            ..token(SYSTEM, &[])
        })));
    }

    #[test]
    fn refuses_identification_level() {
        for level in [0, 1] {
            assert!(!admits(Some(&TokenFacts {
                level,
                ..token(SYSTEM, &[])
            })));
        }
    }

    #[test]
    fn refuses_when_impersonation_failed() {
        assert!(!admits(None));
    }

    #[test]
    fn refuses_a_standard_user() {
        assert!(!admits(Some(&token(USER, &[(USERS, SE_GROUP_ENABLED)]))));
        let limited_standard = TokenFacts {
            elevation: Elevation::Limited,
            linked_groups: Some(vec![(USERS.to_string(), SE_GROUP_ENABLED)]),
            ..token(USER, &[(USERS, SE_GROUP_ENABLED)])
        };
        assert!(!admits(Some(&limited_standard)));
    }
}
