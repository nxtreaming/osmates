// `input/open` (ADR-0175): the devices outlive each connection, so a new one is no new device to the compositor.

use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::mem;
use std::os::fd::AsRawFd;
use std::sync::Mutex;
use std::thread;

use osmates_agent::input_wire::{
    ABS_X, ABS_Y, BUTTONS, Device, EV_ABS, EV_KEY, EV_LED, EV_REL, EV_REP, Event, Held, Inbox,
    KEYS, LIGHTS, REL_HWHEEL, REL_HWHEEL_HI_RES, REL_WHEEL, REL_WHEEL_HI_RES, Route, TABLET_MAX,
    lights_message, route,
};
use serde::Deserialize;

use crate::protocol::RpcError;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct OpenParams {}

struct Devices {
    keyboard: File,
    tablet: File,
}

struct Shared {
    devices: Option<&'static Devices>,
    claimed: bool,
    // The connection the lights go to, once its answer went.
    carrier: Option<File>,
    lit: [bool; 5],
}

static SHARED: Mutex<Shared> = Mutex::new(Shared {
    devices: None,
    claimed: false,
    carrier: None,
    lit: [false; 5],
});

fn shared() -> std::sync::MutexGuard<'static, Shared> {
    SHARED
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner())
}

// One connection's hold of the devices, given back when it drops.
pub struct Claim {
    devices: &'static Devices,
}

impl Drop for Claim {
    fn drop(&mut self) {
        let mut shared = shared();
        shared.claimed = false;
        shared.carrier = None;
    }
}

// The devices for one connection, made the first time; refused while another connection carries them.
pub fn claim() -> Result<Claim, RpcError> {
    let mut shared = shared();
    if shared.claimed {
        return Err(RpcError::new(
            RpcError::BUSY,
            "another connection carries the input",
        ));
    }
    let devices = match shared.devices {
        Some(devices) => devices,
        None => {
            let devices: &'static Devices = Box::leak(Box::new(make().map_err(|error| {
                RpcError::system("cannot make the keyboard and tablet with uinput", &error)
            })?));
            let lights = devices
                .keyboard
                .try_clone()
                .map_err(|error| RpcError::system("cannot read the keyboard's lights", &error))?;
            thread::spawn(move || read_lights(lights));
            shared.devices = Some(devices);
            devices
        }
    };
    shared.claimed = true;
    Ok(Claim { devices })
}

// After the open's answer: the lights now, then the host's events until the connection ends or sends one the devices
// don't have.
pub fn run(claim: Claim, mut file: File) {
    {
        let mut shared = shared();
        let mut carrier = file.try_clone().ok();
        if let Some(carrier) = carrier.as_mut() {
            let _ = carrier.write_all(&lights_message(&shared.lit));
        }
        shared.carrier = carrier;
    }
    let devices = claim.devices;
    let mut inbox = Inbox::default();
    let mut held = Held::default();
    let mut touched = [false; 2];
    let mut buffer = [0u8; 4096];
    'reading: loop {
        let count = match file.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        };
        for event in inbox.push(&buffer[..count]) {
            match route(event) {
                Ok(Route::To(device)) => {
                    if let Err(error) = devices.write(device, event) {
                        eprintln!(
                            "The input connection ended: cannot write to the {device:?}: {error}"
                        );
                        break 'reading;
                    }
                    touched[index(device)] = true;
                    held.note(event);
                }
                Ok(Route::Report) => {
                    for device in [Device::Keyboard, Device::Tablet] {
                        if mem::take(&mut touched[index(device)]) {
                            let _ = devices.write(device, Event::report());
                        }
                    }
                }
                Err(reason) => {
                    eprintln!("The input connection ended: {reason}");
                    break 'reading;
                }
            }
        }
    }
    for (device, events) in held.releases() {
        touched[index(device)] = false;
        for event in events {
            let _ = devices.write(device, event);
        }
    }
    for device in [Device::Keyboard, Device::Tablet] {
        if touched[index(device)] {
            let _ = devices.write(device, Event::report());
        }
    }
    drop(claim);
}

fn index(device: Device) -> usize {
    match device {
        Device::Keyboard => 0,
        Device::Tablet => 1,
    }
}

impl Devices {
    fn write(&self, device: Device, event: Event) -> io::Result<()> {
        let file = match device {
            Device::Keyboard => &self.keyboard,
            Device::Tablet => &self.tablet,
        };
        // The kernel stamps the time.
        let raw = libc::input_event {
            time: libc::timeval {
                tv_sec: 0,
                tv_usec: 0,
            },
            type_: event.kind,
            code: event.code,
            value: event.value,
        };
        // SAFETY: `raw` is a plain struct of its size, which uinput reads whole.
        let bytes = unsafe {
            std::slice::from_raw_parts(
                (&raw as *const libc::input_event).cast::<u8>(),
                mem::size_of_val(&raw),
            )
        };
        (&*file).write_all(bytes)
    }
}

// The kernel writes the keyboard's EV_LED events to its uinput descriptor; each goes to the worker as the whole set.
fn read_lights(mut keyboard: File) {
    let mut raw = vec![0u8; mem::size_of::<libc::input_event>()];
    loop {
        match keyboard.read(&mut raw) {
            Ok(count) if count == raw.len() => {}
            Ok(_) => return,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(_) => return,
        }
        // SAFETY: the buffer holds one whole input_event the kernel wrote.
        let event = unsafe { std::ptr::read_unaligned(raw.as_ptr().cast::<libc::input_event>()) };
        if event.type_ != EV_LED || !LIGHTS.contains(&event.code) {
            continue;
        }
        let mut shared = shared();
        shared.lit[usize::from(event.code)] = event.value != 0;
        let message = lights_message(&shared.lit);
        if let Some(carrier) = shared.carrier.as_mut() {
            let _ = carrier.write_all(&message);
        }
    }
}

// uinput's requests (Documentation/input/uinput.rst).

const UINPUT: u32 = b'U' as u32;
const UI_DEV_CREATE: libc::Ioctl = libc::_IO(UINPUT, 1);
const UI_DEV_SETUP: libc::Ioctl = libc::_IOW::<libc::uinput_setup>(UINPUT, 3);
const UI_ABS_SETUP: libc::Ioctl = libc::_IOW::<libc::uinput_abs_setup>(UINPUT, 4);
const UI_SET_EVBIT: libc::Ioctl = libc::_IOW::<libc::c_int>(UINPUT, 100);
const UI_SET_KEYBIT: libc::Ioctl = libc::_IOW::<libc::c_int>(UINPUT, 101);
const UI_SET_RELBIT: libc::Ioctl = libc::_IOW::<libc::c_int>(UINPUT, 102);
const UI_SET_ABSBIT: libc::Ioctl = libc::_IOW::<libc::c_int>(UINPUT, 103);
const UI_SET_LEDBIT: libc::Ioctl = libc::_IOW::<libc::c_int>(UINPUT, 105);
const BUS_VIRTUAL: u16 = 0x06;

fn make() -> io::Result<Devices> {
    let keyboard = device("OSMates Keyboard", |fd| {
        set(fd, UI_SET_EVBIT, EV_KEY)?;
        for code in KEYS {
            set(fd, UI_SET_KEYBIT, code)?;
        }
        // The kernel repeats a key held down, as for a USB keyboard.
        set(fd, UI_SET_EVBIT, EV_REP)?;
        set(fd, UI_SET_EVBIT, EV_LED)?;
        for code in LIGHTS {
            set(fd, UI_SET_LEDBIT, code)?;
        }
        Ok(())
    })?;
    let tablet = device("OSMates Tablet", |fd| {
        set(fd, UI_SET_EVBIT, EV_KEY)?;
        for code in BUTTONS {
            set(fd, UI_SET_KEYBIT, code)?;
        }
        set(fd, UI_SET_EVBIT, EV_REL)?;
        for code in [REL_HWHEEL, REL_WHEEL, REL_WHEEL_HI_RES, REL_HWHEEL_HI_RES] {
            set(fd, UI_SET_RELBIT, code)?;
        }
        set(fd, UI_SET_EVBIT, EV_ABS)?;
        for code in [ABS_X, ABS_Y] {
            set(fd, UI_SET_ABSBIT, code)?;
            let axis = libc::uinput_abs_setup {
                code,
                absinfo: libc::input_absinfo {
                    value: 0,
                    minimum: 0,
                    maximum: TABLET_MAX,
                    fuzz: 0,
                    flat: 0,
                    resolution: 0,
                },
            };
            // SAFETY: UI_ABS_SETUP reads a uinput_abs_setup.
            check(unsafe { libc::ioctl(fd, UI_ABS_SETUP, &axis) })?;
        }
        Ok(())
    })?;
    Ok(Devices { keyboard, tablet })
}

// No other process opens the devices' descriptors; the agent runs as root.
fn device(name: &str, bits: impl FnOnce(libc::c_int) -> io::Result<()>) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .open("/dev/uinput")?;
    let fd = file.as_raw_fd();
    bits(fd)?;
    let mut setup = libc::uinput_setup {
        id: libc::input_id {
            bustype: BUS_VIRTUAL,
            vendor: 0,
            product: 0,
            version: 1,
        },
        name: [0; libc::UINPUT_MAX_NAME_SIZE],
        ff_effects_max: 0,
    };
    for (slot, byte) in setup.name.iter_mut().zip(name.bytes()) {
        *slot = byte as libc::c_char;
    }
    // SAFETY: UI_DEV_SETUP reads a uinput_setup, and UI_DEV_CREATE takes nothing.
    check(unsafe { libc::ioctl(fd, UI_DEV_SETUP, &setup) })?;
    check(unsafe { libc::ioctl(fd, UI_DEV_CREATE) })?;
    Ok(file)
}

fn set(fd: libc::c_int, request: libc::Ioctl, code: u16) -> io::Result<()> {
    // SAFETY: the UI_SET_*BIT requests take an int by value.
    check(unsafe { libc::ioctl(fd, request, libc::c_int::from(code)) })
}

fn check(result: libc::c_int) -> io::Result<()> {
    if result < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}
