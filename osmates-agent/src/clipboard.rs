#[cfg(windows)]
use std::fs::File;
#[cfg(any(target_os = "macos", windows))]
use std::io::{self, Read, Write};
#[cfg(target_os = "macos")]
use std::os::unix::process::CommandExt;
#[cfg(windows)]
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
#[cfg(target_os = "macos")]
use std::process::{Command, Stdio};
#[cfg(windows)]
use std::ptr;
#[cfg(any(target_os = "macos", windows))]
use std::thread;
#[cfg(any(target_os = "macos", windows))]
use std::time::{Duration, Instant};

use serde::Deserialize;

use crate::protocol::RpcError;
#[cfg(any(target_os = "macos", windows))]
use crate::session;

#[cfg(any(target_os = "macos", windows))]
const LIMIT: Duration = Duration::from_secs(10);

#[derive(Debug, Deserialize)]
pub struct Params {
    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub text: String,
}

#[cfg(target_os = "linux")]
pub fn set(_: Params) -> Result<(), RpcError> {
    Err(RpcError::unavailable(
        "the agent cannot set the clipboard in Linux guests",
    ))
}

#[cfg(any(target_os = "macos", windows))]
fn signed_out() -> RpcError {
    RpcError::unavailable("no one is signed in at the screen")
}

// The pasteboard belongs to the user's login session, which launchctl runs pbcopy in.
#[cfg(target_os = "macos")]
pub fn set(params: Params) -> Result<(), RpcError> {
    let (user, uid) = session::console_user().ok_or_else(signed_out)?;
    let uid = uid.to_string();
    let mut child = Command::new("/bin/launchctl")
        .args([
            "asuser",
            &uid,
            "/usr/bin/sudo",
            "-u",
            &user,
            "/usr/bin/pbcopy",
        ])
        // pbcopy reads its input in the locale's encoding.
        .env("LANG", "en_US.UTF-8")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .process_group(0)
        .spawn()
        .map_err(|error| RpcError::system("cannot run pbcopy", &error))?;
    let mut input = child.stdin.take().expect("stdin is piped");
    // A program that stops reading closes the pipe, which ends this write.
    thread::spawn(move || {
        let _ = input.write_all(params.text.as_bytes());
    });
    let deadline = Instant::now() + LIMIT;
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                // SAFETY: no memory requirements; the group's leader is not reaped yet.
                unsafe { libc::kill(-(child.id() as libc::pid_t), libc::SIGKILL) };
                let _ = child.wait();
                let error = io::Error::new(io::ErrorKind::TimedOut, "pbcopy did not finish");
                return Err(RpcError::system("cannot set the clipboard", &error));
            }
            Err(error) => return Err(RpcError::system("cannot wait for pbcopy", &error)),
        }
    };
    if !status.success() {
        let mut message = String::new();
        let _ = child
            .stderr
            .take()
            .expect("stderr is piped")
            .read_to_string(&mut message);
        let error = io::Error::other(format!("pbcopy {status}: {}", message.trim()));
        return Err(RpcError::system("cannot set the clipboard", &error));
    }
    Ok(())
}

// The agent runs in session 0, and the clipboard belongs to the user's session: it starts itself there as
// `clipboard`, with the text on its standard input.
#[cfg(windows)]
pub fn set(params: Params) -> Result<(), RpcError> {
    let session = session::console_session().ok_or_else(signed_out)?;
    let token = user_token(session)?;
    let (input, mut writer) =
        pipe().map_err(|error| RpcError::system("cannot make a pipe", &error))?;
    let helper = start_helper(&token, &input)
        .map_err(|error| RpcError::system("cannot start the clipboard helper", &error))?;
    drop(input);
    // A helper that stops reading closes the pipe, which ends this write.
    thread::spawn(move || {
        let _ = writer.write_all(params.text.as_bytes());
    });
    finish_helper(&helper).map_err(|error| RpcError::system("cannot set the clipboard", &error))
}

#[cfg(windows)]
fn user_token(session: u32) -> Result<OwnedHandle, RpcError> {
    use windows_sys::Win32::Foundation::ERROR_NO_TOKEN;
    use windows_sys::Win32::System::RemoteDesktop::WTSQueryUserToken;
    let mut token = ptr::null_mut();
    // SAFETY: `token` receives a handle, which is owned below.
    if unsafe { WTSQueryUserToken(session, &mut token) } == 0 {
        let error = io::Error::last_os_error();
        if error.raw_os_error() == Some(ERROR_NO_TOKEN as i32) {
            return Err(signed_out());
        }
        return Err(RpcError::system("cannot read the user's token", &error));
    }
    // SAFETY: WTSQueryUserToken opened the handle.
    Ok(unsafe { OwnedHandle::from_raw_handle(token) })
}

// Only the helper's end can be inherited.
#[cfg(windows)]
fn pipe() -> io::Result<(OwnedHandle, File)> {
    use windows_sys::Win32::Foundation::{HANDLE_FLAG_INHERIT, SetHandleInformation};
    use windows_sys::Win32::System::Pipes::CreatePipe;
    let (mut read, mut write) = (ptr::null_mut(), ptr::null_mut());
    // SAFETY: both handles are owned below.
    if unsafe { CreatePipe(&mut read, &mut write, ptr::null(), 0) } == 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: CreatePipe opened both handles.
    let (read, write) = unsafe {
        (
            OwnedHandle::from_raw_handle(read),
            OwnedHandle::from_raw_handle(write),
        )
    };
    // SAFETY: the handle is open.
    if unsafe {
        SetHandleInformation(
            read.as_raw_handle(),
            HANDLE_FLAG_INHERIT,
            HANDLE_FLAG_INHERIT,
        )
    } == 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok((read, File::from(write)))
}

// This program as `clipboard` in the token's session, on the user's desktop, reading `input`.
#[cfg(windows)]
fn start_helper(token: &OwnedHandle, input: &OwnedHandle) -> io::Result<OwnedHandle> {
    use windows_sys::Win32::Foundation::CloseHandle;
    use windows_sys::Win32::System::Environment::{
        CreateEnvironmentBlock, DestroyEnvironmentBlock,
    };
    use windows_sys::Win32::System::Threading::{
        CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT, CreateProcessAsUserW,
        DeleteProcThreadAttributeList, EXTENDED_STARTUPINFO_PRESENT,
        InitializeProcThreadAttributeList, PROC_THREAD_ATTRIBUTE_HANDLE_LIST, PROCESS_INFORMATION,
        STARTF_USESTDHANDLES, STARTUPINFOEXW, STARTUPINFOW, UpdateProcThreadAttribute,
    };
    let program = std::env::current_exe()?;
    let mut command_line = crate::service::wide(&format!("\"{}\" clipboard", program.display()));
    let mut desktop = crate::service::wide("winsta0\\default");
    let mut size = 0;
    // SAFETY: a null list asks for the size of one with a single attribute.
    unsafe { InitializeProcThreadAttributeList(ptr::null_mut(), 1, 0, &mut size) };
    // u64 elements keep the list aligned.
    let mut list = vec![0u64; size.div_ceil(8)];
    let attributes = list.as_mut_ptr().cast();
    let handles = [input.as_raw_handle()];
    let info = STARTUPINFOEXW {
        StartupInfo: STARTUPINFOW {
            cb: size_of::<STARTUPINFOEXW>() as u32,
            lpDesktop: desktop.as_mut_ptr(),
            dwFlags: STARTF_USESTDHANDLES,
            hStdInput: input.as_raw_handle(),
            ..Default::default()
        },
        lpAttributeList: attributes,
    };
    let mut environment = ptr::null_mut();
    let mut process = PROCESS_INFORMATION::default();
    // SAFETY: the block is destroyed below.
    if unsafe { CreateEnvironmentBlock(&mut environment, token.as_raw_handle(), 0) } == 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `list` holds `size` bytes.
    let initialized =
        unsafe { InitializeProcThreadAttributeList(attributes, 1, 0, &mut size) } != 0;
    // The helper gets the pipe alone, not the handles another thread may be passing to a program it starts.
    // SAFETY: `handles`, the strings and the environment outlive the calls, and `info` says its size.
    let created = initialized
        && unsafe {
            UpdateProcThreadAttribute(
                attributes,
                0,
                PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize,
                handles.as_ptr().cast(),
                size_of_val(&handles),
                ptr::null_mut(),
                ptr::null(),
            ) != 0
                && CreateProcessAsUserW(
                    token.as_raw_handle(),
                    ptr::null(),
                    command_line.as_mut_ptr(),
                    ptr::null(),
                    ptr::null(),
                    1,
                    CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT,
                    environment,
                    ptr::null(),
                    &info.StartupInfo,
                    &mut process,
                ) != 0
        };
    let error = io::Error::last_os_error();
    if initialized {
        // SAFETY: the list was initialized and is deleted once.
        unsafe { DeleteProcThreadAttributeList(attributes) };
    }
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

// The helper exits with the system's error code when it cannot set the clipboard.
#[cfg(windows)]
fn finish_helper(helper: &OwnedHandle) -> io::Result<()> {
    use windows_sys::Win32::Foundation::{WAIT_OBJECT_0, WAIT_TIMEOUT};
    use windows_sys::Win32::System::Threading::{
        GetExitCodeProcess, TerminateProcess, WaitForSingleObject,
    };
    // SAFETY: the process handle is open.
    match unsafe { WaitForSingleObject(helper.as_raw_handle(), LIMIT.as_millis() as u32) } {
        WAIT_OBJECT_0 => {}
        WAIT_TIMEOUT => {
            // SAFETY: the process handle is open.
            unsafe { TerminateProcess(helper.as_raw_handle(), 1) };
            return Err(io::Error::new(
                io::ErrorKind::TimedOut,
                "the clipboard helper did not finish",
            ));
        }
        _ => return Err(io::Error::last_os_error()),
    }
    let mut code = 0;
    // SAFETY: the process handle is open, and `code` is valid for the call.
    if unsafe { GetExitCodeProcess(helper.as_raw_handle(), &mut code) } == 0 {
        return Err(io::Error::last_os_error());
    }
    match code {
        0 => Ok(()),
        code => Err(io::Error::from_raw_os_error(code as i32)),
    }
}

// `clipboard`: sets this session's clipboard to the UTF-8 text on standard input.
#[cfg(windows)]
pub fn helper() -> ! {
    let code = match set_here() {
        Ok(()) => 0,
        Err(error) => error.raw_os_error().unwrap_or(1),
    };
    std::process::exit(code)
}

#[cfg(windows)]
fn set_here() -> io::Result<()> {
    use windows_sys::Win32::System::DataExchange::CloseClipboard;
    let mut text = String::new();
    io::stdin().read_to_string(&mut text)?;
    let units: Vec<u16> = text.encode_utf16().chain([0]).collect();
    open_clipboard()?;
    let outcome = replace_clipboard(&units);
    // SAFETY: this thread opened the clipboard.
    unsafe { CloseClipboard() };
    outcome
}

// Another program may hold the clipboard for a moment.
#[cfg(windows)]
fn open_clipboard() -> io::Result<()> {
    use windows_sys::Win32::System::DataExchange::OpenClipboard;
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        // SAFETY: no memory requirements.
        if unsafe { OpenClipboard(ptr::null_mut()) } != 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if Instant::now() >= deadline {
            return Err(error);
        }
        thread::sleep(Duration::from_millis(50));
    }
}

#[cfg(windows)]
fn replace_clipboard(units: &[u16]) -> io::Result<()> {
    use windows_sys::Win32::Foundation::GlobalFree;
    use windows_sys::Win32::System::DataExchange::{EmptyClipboard, SetClipboardData};
    use windows_sys::Win32::System::Memory::{
        GMEM_MOVEABLE, GlobalAlloc, GlobalLock, GlobalUnlock,
    };
    use windows_sys::Win32::System::Ole::CF_UNICODETEXT;
    // SAFETY: this thread has the clipboard open.
    if unsafe { EmptyClipboard() } == 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: no memory requirements; the memory is freed below unless the clipboard takes it.
    let memory = unsafe { GlobalAlloc(GMEM_MOVEABLE, size_of_val(units)) };
    if memory.is_null() {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `memory` holds `units.len()` UTF-16 units, and stays locked while they are copied in.
    let taken = unsafe {
        let target = GlobalLock(memory);
        !target.is_null() && {
            ptr::copy_nonoverlapping(units.as_ptr(), target.cast(), units.len());
            GlobalUnlock(memory);
            !SetClipboardData(u32::from(CF_UNICODETEXT), memory).is_null()
        }
    };
    if !taken {
        let error = io::Error::last_os_error();
        // SAFETY: the clipboard did not take the memory.
        unsafe { GlobalFree(memory) };
        return Err(error);
    }
    Ok(())
}
