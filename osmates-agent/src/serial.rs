// The host's end of the agent's channel in a Windows guest: the serial port OSMates' USB device gives the machine
// (ADR-0028). V.24's signals say who is there: the agent raises DTR while it waits for the host, and the port
// raises DCD while the host is connected. Each connection gets the agent's protocol from its start. While an update
// replaces the agent, DTR stays low (ADR-0040).

use std::io::{self, Read, Write};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

use windows_sys::Win32::Devices::Communication::{
    CLRDTR, COMMTIMEOUTS, DCB, EscapeCommFunction, GetCommModemStatus, MS_RLSD_ON, NOPARITY,
    ONESTOPBIT, PURGE_RXABORT, PURGE_RXCLEAR, PURGE_TXABORT, PURGE_TXCLEAR, PurgeComm, SETDTR,
    SetCommState, SetCommTimeouts, SetupComm,
};
use windows_sys::Win32::Devices::DeviceAndDriverInstallation::{
    CM_GET_DEVICE_INTERFACE_LIST_PRESENT, CM_Get_DevNode_PropertyW,
    CM_Get_Device_Interface_List_SizeW, CM_Get_Device_Interface_ListW,
    CM_Get_Device_Interface_PropertyW, CM_LOCATE_DEVNODE_NORMAL, CM_Locate_DevNodeW, CONFIGRET,
    CR_BUFFER_SMALL, CR_SUCCESS,
};
use windows_sys::Win32::Devices::Properties::{
    DEVPKEY_Device_BusReportedDeviceDesc, DEVPKEY_Device_InstanceId, DEVPROP_TYPE_STRING,
    DEVPROPTYPE,
};
use windows_sys::Win32::Foundation::{
    CloseHandle, ERROR_IO_PENDING, GENERIC_READ, GENERIC_WRITE, GetLastError, HANDLE,
    INVALID_HANDLE_VALUE,
};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, FILE_FLAG_OVERLAPPED, OPEN_EXISTING, ReadFile, WriteFile,
};
use windows_sys::Win32::System::IO::{GetOverlappedResult, OVERLAPPED};
use windows_sys::Win32::System::Ioctl::GUID_DEVINTERFACE_COMPORT;
use windows_sys::Win32::System::Threading::CreateEventW;

use crate::protocol;
use crate::server;
use crate::update::Updates;

// How long a read waits for a byte before the agent looks at DCD again.
const POLL: u32 = 200;

// The driver's queues, which hold a whole message.
const QUEUE: u32 = 1 << 20;

pub fn run(updates: &'static Updates) -> ! {
    loop {
        match Port::open() {
            Ok(port) => {
                let port = Arc::new(port);
                if let Err(error) = serve(updates, &port) {
                    eprintln!("The serial port failed: {error}");
                }
            }
            Err(error) => eprintln!("Cannot open the serial port: {error}"),
        }
        thread::sleep(Duration::from_secs(1));
    }
}

fn serve(updates: &'static Updates, port: &Arc<Port>) -> io::Result<()> {
    loop {
        port.purge()?;
        updates.wait_until_serving();
        port.escape(SETDTR)?;
        while !port.carrier()? {
            thread::sleep(Duration::from_millis(u64::from(POLL)));
        }
        let session = Arc::new(Session {
            port: Arc::clone(port),
            open: AtomicBool::new(true),
            writing: Mutex::new(()),
        });
        let hang_up = Arc::clone(&session);
        server::serve(
            updates,
            SessionReader(Arc::clone(&session)),
            SessionWriter(Arc::clone(&session)),
            Box::new(move || hang_up.open.store(false, Ordering::SeqCst)),
        );
        // Requests still running answer nobody; once none is writing, letting go of DTR ends the connection.
        session.open.store(false, Ordering::SeqCst);
        drop(
            session
                .writing
                .lock()
                .expect("the write lock is never poisoned"),
        );
        port.escape(CLRDTR)?;
    }
}

struct Session {
    port: Arc<Port>,
    open: AtomicBool,
    writing: Mutex<()>,
}

struct SessionReader(Arc<Session>);

impl Read for SessionReader {
    // Ends the stream when the host hangs up.
    fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
        let session = &self.0;
        while session.open.load(Ordering::SeqCst) {
            let count = session.port.read(buffer)?;
            if count > 0 {
                return Ok(count);
            }
            if !session.port.carrier()? {
                session.open.store(false, Ordering::SeqCst);
            }
        }
        Ok(0)
    }
}

struct SessionWriter(Arc<Session>);

impl Write for SessionWriter {
    fn write(&mut self, data: &[u8]) -> io::Result<usize> {
        let session = &self.0;
        let _writing = session
            .writing
            .lock()
            .expect("the write lock is never poisoned");
        if !session.open.load(Ordering::SeqCst) {
            return Err(io::ErrorKind::BrokenPipe.into());
        }
        session.port.write(data)
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

struct Port(HANDLE);

// SAFETY: the handle is used with overlapped I/O, which Windows allows from several threads at once.
unsafe impl Send for Port {}
unsafe impl Sync for Port {}

impl Drop for Port {
    fn drop(&mut self) {
        // SAFETY: the handle is open and owned here.
        unsafe { CloseHandle(self.0) };
    }
}

impl Port {
    fn open() -> io::Result<Port> {
        let path = path()?;
        // SAFETY: `path` is a NUL-terminated UTF-16 string.
        let handle = unsafe {
            CreateFileW(
                path.as_ptr(),
                GENERIC_READ | GENERIC_WRITE,
                0,
                ptr::null(),
                OPEN_EXISTING,
                FILE_FLAG_OVERLAPPED,
                ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        let port = Port(handle);
        // 8 data bits, no parity, 1 stop bit, binary, no flow control; DTR stays low until the agent raises it.
        let state = DCB {
            DCBlength: size_of::<DCB>() as u32,
            BaudRate: 115_200,
            _bitfield: 1,
            ByteSize: 8,
            Parity: NOPARITY,
            StopBits: ONESTOPBIT,
            ..Default::default()
        };
        // A read returns as soon as a byte is there, or empty after `POLL` milliseconds; writes never time out.
        let timeouts = COMMTIMEOUTS {
            ReadIntervalTimeout: u32::MAX,
            ReadTotalTimeoutMultiplier: u32::MAX,
            ReadTotalTimeoutConstant: POLL,
            WriteTotalTimeoutMultiplier: 0,
            WriteTotalTimeoutConstant: 0,
        };
        // SAFETY: both structures are valid for the calls.
        if unsafe { SetCommState(port.0, &state) } == 0
            || unsafe { SetCommTimeouts(port.0, &timeouts) } == 0
            || unsafe { SetupComm(port.0, QUEUE, QUEUE) } == 0
        {
            return Err(io::Error::last_os_error());
        }
        Ok(port)
    }

    fn read(&self, buffer: &mut [u8]) -> io::Result<usize> {
        let length = u32::try_from(buffer.len()).unwrap_or(u32::MAX);
        self.overlapped(|overlapped| {
            // SAFETY: `buffer` and `overlapped` outlive the operation, which `overlapped` waits for.
            unsafe {
                ReadFile(
                    self.0,
                    buffer.as_mut_ptr(),
                    length,
                    ptr::null_mut(),
                    overlapped,
                )
            }
        })
    }

    fn write(&self, data: &[u8]) -> io::Result<usize> {
        let length = u32::try_from(data.len()).unwrap_or(u32::MAX);
        self.overlapped(|overlapped| {
            // SAFETY: as in `read`.
            unsafe { WriteFile(self.0, data.as_ptr(), length, ptr::null_mut(), overlapped) }
        })
    }

    // Starts an operation and waits for it to finish.
    fn overlapped(&self, start: impl FnOnce(*mut OVERLAPPED) -> i32) -> io::Result<usize> {
        // SAFETY: no memory requirements; the event is closed below.
        let event = unsafe { CreateEventW(ptr::null(), 1, 0, ptr::null()) };
        if event.is_null() {
            return Err(io::Error::last_os_error());
        }
        let mut overlapped = OVERLAPPED {
            hEvent: event,
            ..Default::default()
        };
        let mut transferred = 0;
        // SAFETY: `overlapped` stays in place until GetOverlappedResult has waited for the operation.
        let result = if start(&mut overlapped) != 0 || unsafe { GetLastError() } == ERROR_IO_PENDING
        {
            if unsafe { GetOverlappedResult(self.0, &overlapped, &mut transferred, 1) } != 0 {
                Ok(transferred as usize)
            } else {
                Err(io::Error::last_os_error())
            }
        } else {
            Err(io::Error::last_os_error())
        };
        // SAFETY: the event is open and nothing waits on it any more.
        unsafe { CloseHandle(event) };
        result
    }

    fn carrier(&self) -> io::Result<bool> {
        let mut status = 0;
        // SAFETY: `status` is valid for the call.
        if unsafe { GetCommModemStatus(self.0, &mut status) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(status & MS_RLSD_ON != 0)
    }

    fn escape(&self, function: u32) -> io::Result<()> {
        // SAFETY: no memory requirements.
        if unsafe { EscapeCommFunction(self.0, function) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn purge(&self) -> io::Result<()> {
        let flags = PURGE_RXABORT | PURGE_RXCLEAR | PURGE_TXABORT | PURGE_TXCLEAR;
        // SAFETY: no memory requirements.
        if unsafe { PurgeComm(self.0, flags) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
}

// The interface path of OSMates' serial port among the present COM port interfaces, by the description its bus
// reported, which is the port's USB product string (ADR-0057).
fn path() -> io::Result<Vec<u16>> {
    let mut length = 0;
    // SAFETY: `length` is valid for the call.
    let result = unsafe {
        CM_Get_Device_Interface_List_SizeW(
            &mut length,
            &GUID_DEVINTERFACE_COMPORT,
            ptr::null(),
            CM_GET_DEVICE_INTERFACE_LIST_PRESENT,
        )
    };
    if result != CR_SUCCESS {
        return Err(io::Error::other(format!(
            "the COM ports cannot be listed ({result})"
        )));
    }
    let mut list = vec![0u16; length as usize];
    // SAFETY: `list` holds `length` characters.
    let result = unsafe {
        CM_Get_Device_Interface_ListW(
            &GUID_DEVINTERFACE_COMPORT,
            ptr::null(),
            list.as_mut_ptr(),
            length,
            CM_GET_DEVICE_INTERFACE_LIST_PRESENT,
        )
    };
    if result != CR_SUCCESS {
        return Err(io::Error::other(format!(
            "the COM ports cannot be listed ({result})"
        )));
    }
    let ports = list
        .split(|&unit| unit == 0)
        .filter(|path| !path.is_empty())
        .map(|path| {
            let path: Vec<u16> = path.iter().copied().chain([0]).collect();
            let description = bus_description(&path);
            (path, description)
        });
    protocol::serial_port(ports)
        .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "OSMates' serial port is missing"))
}

// DEVPKEY_Device_BusReportedDeviceDesc of the device that has the NUL-terminated interface path.
fn bus_description(interface: &[u16]) -> Option<String> {
    let instance = string_property(|kind, buffer, size| {
        // SAFETY: `interface` is NUL-terminated, and the buffer holds `size` bytes.
        unsafe {
            CM_Get_Device_Interface_PropertyW(
                interface.as_ptr(),
                &DEVPKEY_Device_InstanceId,
                kind,
                buffer,
                size,
                0,
            )
        }
    })?;
    let instance: Vec<u16> = instance.encode_utf16().chain([0]).collect();
    let mut node = 0;
    // SAFETY: `instance` is NUL-terminated and `node` is valid for the call.
    if unsafe { CM_Locate_DevNodeW(&mut node, instance.as_ptr(), CM_LOCATE_DEVNODE_NORMAL) }
        != CR_SUCCESS
    {
        return None;
    }
    string_property(|kind, buffer, size| {
        // SAFETY: the buffer holds `size` bytes.
        unsafe {
            CM_Get_DevNode_PropertyW(
                node,
                &DEVPKEY_Device_BusReportedDeviceDesc,
                kind,
                buffer,
                size,
                0,
            )
        }
    })
}

// A string property, asked once for its size and once for its value.
fn string_property(
    read: impl Fn(*mut DEVPROPTYPE, *mut u8, *mut u32) -> CONFIGRET,
) -> Option<String> {
    let (mut kind, mut size) = (0, 0);
    if read(&mut kind, ptr::null_mut(), &mut size) != CR_BUFFER_SMALL {
        return None;
    }
    let mut buffer = vec![0u16; (size as usize).div_ceil(2)];
    if read(&mut kind, buffer.as_mut_ptr().cast(), &mut size) != CR_SUCCESS
        || kind != DEVPROP_TYPE_STRING
    {
        return None;
    }
    let text = buffer.split(|&unit| unit == 0).next().unwrap_or_default();
    Some(String::from_utf16_lossy(text))
}
