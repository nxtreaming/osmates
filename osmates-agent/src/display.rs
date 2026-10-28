// The display of the machine's virtio GPU (ADR-0030, ADR-0044): `display/set` has Windows show the GPU's monitor
// alone at the size the host gave the device, and has the user's session take the machine's scale at its next sign-in,
// through the Connecting and Configuring Displays API and the DPI settings Microsoft documents. The first logon's
// `display` command does the same with the monitor's preferred mode. The machine also has the framebuffer its firmware
// drew on, which Windows' basic display driver keeps as a monitor of its own. The API takes a change only from a
// program on the user's desktop, not from a service, so the session helper makes it.

use std::ops::RangeInclusive;

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

pub const WIDTHS: RangeInclusive<u32> = 640..=8192;
pub const HEIGHTS: RangeInclusive<u32> = 480..=8192;
pub const SCALES: RangeInclusive<u32> = 1..=2;

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Params {
    pub width: u32,
    pub height: u32,
    pub scale: u32,
}

impl Params {
    pub fn checked(self) -> Result<Self, RpcError> {
        if WIDTHS.contains(&self.width)
            && HEIGHTS.contains(&self.height)
            && SCALES.contains(&self.scale)
        {
            return Ok(self);
        }
        Err(RpcError::invalid_params(format!(
            "a display is {} to {} pixels wide and {} to {} high, at scale 1 or 2, not {} x {} at {}",
            WIDTHS.start(),
            WIDTHS.end(),
            HEIGHTS.start(),
            HEIGHTS.end(),
            self.width,
            self.height,
            self.scale
        )))
    }
}

// The mode Windows shows, the system DPI of the user's session, and the scale the user's settings ask for.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Shown {
    pub width: u32,
    pub height: u32,
    pub dpi: u32,
    pub scale: u32,
}

#[cfg(any(windows, test))]
impl Shown {
    // 100% to 500%, what LogPixels can ask for.
    pub fn answers(&self, params: &Params) -> bool {
        (self.width, self.height, self.scale) == (params.width, params.height, params.scale)
            && (96..=480).contains(&self.dpi)
    }
}

// LogPixels for a scale, as Microsoft's "DPI-related APIs and registry settings" has it: 96 is 100%, 192 is 200%.
#[cfg(any(windows, test))]
pub fn log_pixels(scale: u32) -> u32 {
    96 * scale
}

// What display/set changes: nothing that is already so.
#[cfg(any(windows, test))]
#[derive(Debug, PartialEq)]
pub struct Plan {
    pub sets_mode: bool,
    pub writes_scale: bool,
}

// `gpu_alone` is the size of the GPU's source mode while its path is the only active one; `scaling` the user's
// Win8DpiScaling and LogPixels.
#[cfg(any(windows, test))]
pub fn plan(
    gpu_alone: Option<(u32, u32)>,
    scaling: (Option<u32>, Option<u32>),
    wanted: &Params,
) -> Plan {
    Plan {
        sets_mode: gpu_alone != Some((wanted.width, wanted.height)),
        writes_scale: scaling != (Some(1), Some(log_pixels(wanted.scale))),
    }
}

#[cfg(not(windows))]
pub fn set(params: Params) -> Result<Shown, RpcError> {
    params.checked()?;
    Err(RpcError::unavailable(
        "the agent sets the display in Windows guests only",
    ))
}

// Nobody signed in at the screen is -32008, and so is a secure desktop that refuses the change.
#[cfg(windows)]
pub fn set(params: Params) -> Result<Shown, RpcError> {
    let params = params.checked()?;
    let (token, _screen) = crate::session::screen(None)?;
    crate::helper::Helper::start(&token)?.display(params)
}

#[cfg(windows)]
pub use windows::{apply, gpu_bounds, show_only_gpu};

#[cfg(windows)]
mod windows {
    use std::io;
    use std::ptr;
    use std::thread;
    use std::time::{Duration, Instant};

    use windows_sys::Win32::Devices::Display::{
        DISPLAYCONFIG_ADAPTER_NAME, DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME,
        DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_MODE_INFO_0, DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE,
        DISPLAYCONFIG_PATH_INFO, DISPLAYCONFIG_PIXELFORMAT_32BPP, DISPLAYCONFIG_SOURCE_MODE,
        DisplayConfigGetDeviceInfo, GetDisplayConfigBufferSizes, QDC_ALL_PATHS,
        QDC_ONLY_ACTIVE_PATHS, QUERY_DISPLAY_CONFIG_FLAGS, QueryDisplayConfig, SDC_ALLOW_CHANGES,
        SDC_APPLY, SDC_FORCE_MODE_ENUMERATION, SDC_SAVE_TO_DATABASE,
        SDC_USE_SUPPLIED_DISPLAY_CONFIG, SetDisplayConfig,
    };
    use windows_sys::Win32::Foundation::{
        ERROR_ACCESS_DENIED, ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS, LUID, POINTL,
    };
    use windows_sys::Win32::Graphics::Gdi::{
        DISPLAYCONFIG_PATH_ACTIVE, DISPLAYCONFIG_PATH_MODE_IDX_INVALID,
    };
    use windows_sys::Win32::System::Power::{ES_DISPLAY_REQUIRED, SetThreadExecutionState};
    use windows_sys::Win32::System::Registry::{
        HKEY_CURRENT_USER, REG_DWORD, RRF_RT_REG_DWORD, RegGetValueW, RegSetKeyValueW,
    };
    use windows_sys::Win32::UI::HiDpi::{
        DPI_AWARENESS_CONTEXT_SYSTEM_AWARE, GetDpiForSystem, SetThreadDpiAwarenessContext,
    };

    use super::{Params, Shown, log_pixels, plan};
    use crate::protocol::RpcError;
    use crate::service::wide;

    // The GPU's PCI vendor and device, as Windows writes them in the adapter's device path.
    const ADAPTER: &str = "ven_1af4&dev_1050";
    // The GPU's monitor arrives a moment after its driver is installed.
    const PATIENCE: Duration = Duration::from_secs(60);
    // The driver's mode list takes a new size during the call, which may take a retry.
    const MODE_PATIENCE: Duration = Duration::from_secs(2);
    const DESKTOP_KEY: &str = r"Control Panel\Desktop";
    const FLAGS: u32 = SDC_APPLY
        | SDC_USE_SUPPLIED_DISPLAY_CONFIG
        | SDC_ALLOW_CHANGES
        | SDC_SAVE_TO_DATABASE
        | SDC_FORCE_MODE_ENUMERATION;

    // In the session helper, on the user's desktop.
    pub fn apply(params: Params) -> Result<Shown, RpcError> {
        fn failed(context: &'static str) -> impl Fn(io::Error) -> RpcError {
            move |error| RpcError::system(context, &error)
        }
        // A display that the power plan turned off shows no new mode until it is on again.
        // SAFETY: no memory requirements.
        unsafe { SetThreadExecutionState(ES_DISPLAY_REQUIRED) };
        let scaling = (read_dword("Win8DpiScaling"), read_dword("LogPixels"));
        let current = gpu_alone().map_err(failed("cannot read the displays"))?;
        let plan = plan(current, scaling, &params);
        if plan.sets_mode {
            set_mode(params.width, params.height)?;
        }
        if plan.writes_scale {
            write_scaling(params.scale).map_err(failed("cannot set the scale"))?;
        }
        let (width, height) = gpu_alone()
            .map_err(failed("cannot read the displays"))?
            .ok_or_else(|| {
                RpcError::new(
                    RpcError::SYSTEM_ERROR,
                    "Windows does not show the GPU's display alone",
                )
            })?;
        Ok(Shown {
            width,
            height,
            dpi: system_dpi(),
            scale: params.scale,
        })
    }

    // The first logon's `display`: Windows chooses the monitor's preferred mode, which the host gave the device.
    pub fn show_only_gpu(scale: u32) -> io::Result<()> {
        let deadline = Instant::now() + PATIENCE;
        loop {
            if let Some(mut path) = gpu_path()? {
                path.flags = DISPLAYCONFIG_PATH_ACTIVE;
                path.sourceInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                path.targetInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
                // SAFETY: one valid path and no modes.
                let result = unsafe { SetDisplayConfig(1, &path, 0, ptr::null(), FLAGS) };
                if result == ERROR_SUCCESS as i32 {
                    return write_scaling(scale);
                }
                if Instant::now() >= deadline {
                    return Err(io::Error::from_raw_os_error(result));
                }
            } else if Instant::now() >= deadline {
                return Err(io::Error::new(
                    io::ErrorKind::NotFound,
                    "the virtio GPU has no display yet",
                ));
            }
            thread::sleep(Duration::from_secs(1));
        }
    }

    // The GPU's path alone, with an explicit source mode, until Windows reads that mode back.
    fn set_mode(width: u32, height: u32) -> Result<(), RpcError> {
        let deadline = Instant::now() + MODE_PATIENCE;
        loop {
            let result = try_set_mode(width, height);
            if let Err(error) = &result
                && error.raw_os_error() == Some(ERROR_ACCESS_DENIED as i32)
            {
                return Err(RpcError::new(
                    RpcError::NOT_SIGNED_IN,
                    "no user's desktop is on the screen: a secure desktop shows",
                ));
            }
            let shown = gpu_alone().ok().flatten();
            if result.is_ok() && shown == Some((width, height)) {
                return Ok(());
            }
            if Instant::now() >= deadline {
                return Err(match result {
                    Err(error) => RpcError::system("cannot set the display's mode", &error),
                    Ok(()) => RpcError::new(
                        RpcError::SYSTEM_ERROR,
                        format!("Windows does not show {width} x {height}"),
                    ),
                });
            }
            thread::sleep(Duration::from_millis(100));
        }
    }

    fn try_set_mode(width: u32, height: u32) -> io::Result<()> {
        let mut path = gpu_path()?.ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotFound, "the virtio GPU has no display")
        })?;
        path.flags = DISPLAYCONFIG_PATH_ACTIVE;
        path.sourceInfo.Anonymous.modeInfoIdx = 0;
        path.targetInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
        let mode = DISPLAYCONFIG_MODE_INFO {
            infoType: DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE,
            id: path.sourceInfo.id,
            adapterId: path.sourceInfo.adapterId,
            Anonymous: DISPLAYCONFIG_MODE_INFO_0 {
                sourceMode: DISPLAYCONFIG_SOURCE_MODE {
                    width,
                    height,
                    pixelFormat: DISPLAYCONFIG_PIXELFORMAT_32BPP,
                    position: POINTL { x: 0, y: 0 },
                },
            },
        };
        // SAFETY: one valid path and the source mode it names.
        let result = unsafe { SetDisplayConfig(1, &path, 1, &mode, FLAGS) };
        if result != ERROR_SUCCESS as i32 {
            return Err(io::Error::from_raw_os_error(result));
        }
        Ok(())
    }

    // The size of the GPU's source mode while its path is the only active one.
    fn gpu_alone() -> io::Result<Option<(u32, u32)>> {
        let (paths, modes) = query(QDC_ONLY_ACTIVE_PATHS)?;
        let [path] = paths.as_slice() else {
            return Ok(None);
        };
        if !is_gpu(path.sourceInfo.adapterId) {
            return Ok(None);
        }
        // SAFETY: without QDC_VIRTUAL_MODE_AWARE the index is the whole field.
        let index = unsafe { path.sourceInfo.Anonymous.modeInfoIdx } as usize;
        Ok(modes
            .get(index)
            .filter(|mode| mode.infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
            .map(|mode| {
                // SAFETY: a source mode's union holds its source mode.
                let source = unsafe { mode.Anonymous.sourceMode };
                (source.width, source.height)
            }))
    }

    // The position and size of the active GPU path's source mode. To a per-monitor aware thread desktop coordinates are
    // the source's pixels, which are the display's at scale 1 and 2 (ADR-0058).
    pub fn gpu_bounds() -> io::Result<Option<(i32, i32, u32, u32)>> {
        let (paths, modes) = query(QDC_ONLY_ACTIVE_PATHS)?;
        let Some(path) = paths.iter().find(|path| is_gpu(path.sourceInfo.adapterId)) else {
            return Ok(None);
        };
        // SAFETY: without QDC_VIRTUAL_MODE_AWARE the index is the whole field.
        let index = unsafe { path.sourceInfo.Anonymous.modeInfoIdx } as usize;
        Ok(modes
            .get(index)
            .filter(|mode| mode.infoType == DISPLAYCONFIG_MODE_INFO_TYPE_SOURCE)
            .map(|mode| {
                // SAFETY: a source mode's union holds its source mode.
                let source = unsafe { mode.Anonymous.sourceMode };
                (
                    source.position.x,
                    source.position.y,
                    source.width,
                    source.height,
                )
            }))
    }

    // A path from one of the GPU's sources to its connected monitor.
    fn gpu_path() -> io::Result<Option<DISPLAYCONFIG_PATH_INFO>> {
        let (paths, _) = query(QDC_ALL_PATHS)?;
        Ok(paths
            .into_iter()
            .find(|path| path.targetInfo.targetAvailable != 0 && is_gpu(path.targetInfo.adapterId)))
    }

    fn is_gpu(adapter: LUID) -> bool {
        let mut name = DISPLAYCONFIG_ADAPTER_NAME::default();
        name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
        name.header.size = size_of::<DISPLAYCONFIG_ADAPTER_NAME>() as u32;
        name.header.adapterId = adapter;
        // SAFETY: the header says what the packet is and how large.
        if unsafe { DisplayConfigGetDeviceInfo(&mut name.header) } != ERROR_SUCCESS as i32 {
            return false;
        }
        let length = name
            .adapterDevicePath
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(name.adapterDevicePath.len());
        String::from_utf16_lossy(&name.adapterDevicePath[..length])
            .to_lowercase()
            .contains(ADAPTER)
    }

    // The paths the flags ask for, with the modes of those that are active.
    fn query(
        flags: QUERY_DISPLAY_CONFIG_FLAGS,
    ) -> io::Result<(Vec<DISPLAYCONFIG_PATH_INFO>, Vec<DISPLAYCONFIG_MODE_INFO>)> {
        loop {
            let (mut path_count, mut mode_count) = (0, 0);
            // SAFETY: both counts are valid for the call.
            let result =
                unsafe { GetDisplayConfigBufferSizes(flags, &mut path_count, &mut mode_count) };
            if result != ERROR_SUCCESS {
                return Err(io::Error::from_raw_os_error(result as i32));
            }
            let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
            let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
            // SAFETY: the arrays hold the counts passed with them.
            let result = unsafe {
                QueryDisplayConfig(
                    flags,
                    &mut path_count,
                    paths.as_mut_ptr(),
                    &mut mode_count,
                    modes.as_mut_ptr(),
                    ptr::null_mut(),
                )
            };
            match result {
                ERROR_SUCCESS => {
                    paths.truncate(path_count as usize);
                    modes.truncate(mode_count as usize);
                    return Ok((paths, modes));
                }
                // The configuration changed between the two calls.
                ERROR_INSUFFICIENT_BUFFER => continue,
                error => return Err(io::Error::from_raw_os_error(error as i32)),
            }
        }
    }

    // One scale for every display, which the user's session takes when it starts.
    fn write_scaling(scale: u32) -> io::Result<()> {
        if (read_dword("Win8DpiScaling"), read_dword("LogPixels"))
            == (Some(1), Some(log_pixels(scale)))
        {
            return Ok(());
        }
        write_dword("Win8DpiScaling", 1)?;
        write_dword("LogPixels", log_pixels(scale))
    }

    fn read_dword(name: &str) -> Option<u32> {
        let key = wide(DESKTOP_KEY);
        let name = wide(name);
        let mut value = 0u32;
        let mut size = size_of::<u32>() as u32;
        // SAFETY: the strings are NUL-terminated, and `value` holds `size` bytes.
        let result = unsafe {
            RegGetValueW(
                HKEY_CURRENT_USER,
                key.as_ptr(),
                name.as_ptr(),
                RRF_RT_REG_DWORD,
                ptr::null_mut(),
                (&raw mut value).cast(),
                &mut size,
            )
        };
        (result == ERROR_SUCCESS).then_some(value)
    }

    fn write_dword(name: &str, value: u32) -> io::Result<()> {
        let key = wide(DESKTOP_KEY);
        let name = wide(name);
        // SAFETY: the strings are NUL-terminated, and `value` is four bytes.
        let result = unsafe {
            RegSetKeyValueW(
                HKEY_CURRENT_USER,
                key.as_ptr(),
                name.as_ptr(),
                REG_DWORD,
                (&raw const value).cast(),
                size_of::<u32>() as u32,
            )
        };
        if result != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(result as i32));
        }
        Ok(())
    }

    // A thread unaware of DPI reads 96; a system-aware one reads the DPI the session started with.
    fn system_dpi() -> u32 {
        // SAFETY: no memory requirements; the thread gets its own awareness back.
        unsafe {
            let previous = SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_SYSTEM_AWARE);
            let dpi = GetDpiForSystem();
            if !previous.is_null() {
                SetThreadDpiAwarenessContext(previous);
            }
            dpi
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;
        use windows_sys::Win32::Devices::Display::{
            DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME, DISPLAYCONFIG_SOURCE_DEVICE_NAME,
        };
        use windows_sys::Win32::Graphics::Gdi::{DEVMODEW, EnumDisplaySettingsW};

        // The modes the GPU's driver lists for its source.
        fn listed_modes() -> Vec<(u32, u32)> {
            let path = gpu_path().unwrap().expect("the GPU has a monitor");
            let mut source = DISPLAYCONFIG_SOURCE_DEVICE_NAME::default();
            source.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_SOURCE_NAME;
            source.header.size = size_of::<DISPLAYCONFIG_SOURCE_DEVICE_NAME>() as u32;
            source.header.adapterId = path.sourceInfo.adapterId;
            source.header.id = path.sourceInfo.id;
            // SAFETY: the header says what the packet is and how large.
            let result = unsafe { DisplayConfigGetDeviceInfo(&mut source.header) };
            assert_eq!(result, ERROR_SUCCESS as i32);
            let mut modes = Vec::new();
            let mut mode = DEVMODEW {
                dmSize: size_of::<DEVMODEW>() as u16,
                ..Default::default()
            };
            // SAFETY: the name is NUL-terminated, and `mode` says its size.
            while unsafe {
                EnumDisplaySettingsW(
                    source.viewGdiDeviceName.as_ptr(),
                    modes.len() as u32,
                    &mut mode,
                )
            } != 0
            {
                modes.push((mode.dmPelsWidth, mode.dmPelsHeight));
            }
            modes
        }

        // On the user's desktop of an OSMates machine, from `vm exec --desktop`: another mode the driver lists, then
        // the one shown before.
        #[test]
        #[ignore = "needs the user's desktop: run it as the user with --ignored"]
        fn set_mode_reads_back_the_source_mode() {
            let shown = gpu_alone()
                .unwrap()
                .expect("an OSMates machine shows the GPU's display alone");
            let other = listed_modes()
                .into_iter()
                .filter(|&mode| mode.0 < shown.0 && mode.1 < shown.1)
                .max()
                .expect("the driver lists a smaller mode");
            let changed = set_mode(other.0, other.1).map(|()| gpu_alone().unwrap());
            let restored = set_mode(shown.0, shown.1).map(|()| gpu_alone().unwrap());
            assert_eq!(changed.map_err(|error| error.message), Ok(Some(other)));
            assert_eq!(restored.map_err(|error| error.message), Ok(Some(shown)));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn display_set_refuses_unknown_fields() {
        let params = serde_json::json!({ "width": 1600, "height": 1000, "scale": 1, "x": 1 });
        assert!(serde_json::from_value::<Params>(params).is_err());
        let shown = serde_json::json!({ "width": 1, "height": 1, "dpi": 96, "scale": 1, "x": 1 });
        assert!(serde_json::from_value::<Shown>(shown).is_err());
    }

    #[test]
    fn display_set_refuses_sizes_out_of_range() {
        let good = Params {
            width: 2880,
            height: 1800,
            scale: 2,
        };
        assert_eq!(good.checked().unwrap(), good);
        for bad in [
            (639, 480, 1),
            (640, 479, 1),
            (8193, 480, 1),
            (1600, 1000, 0),
            (1600, 1000, 3),
        ] {
            let params = Params {
                width: bad.0,
                height: bad.1,
                scale: bad.2,
            };
            assert_eq!(
                params.checked().unwrap_err().code,
                RpcError::INVALID_PARAMS,
                "{bad:?}"
            );
        }
    }

    #[test]
    fn log_pixels_for_scale() {
        assert_eq!((log_pixels(1), log_pixels(2)), (96, 192));
    }

    #[test]
    fn plan_changes_nothing_when_mode_and_values_match() {
        let wanted = Params {
            width: 2880,
            height: 1800,
            scale: 2,
        };
        let nothing = Plan {
            sets_mode: false,
            writes_scale: false,
        };
        assert_eq!(
            plan(Some((2880, 1800)), (Some(1), Some(192)), &wanted),
            nothing
        );
        let both = plan(None, (None, None), &wanted);
        assert!(
            both.sets_mode && both.writes_scale,
            "two monitors, Windows' own scaling"
        );
        let mode = plan(Some((1920, 1200)), (Some(1), Some(192)), &wanted);
        assert!(mode.sets_mode && !mode.writes_scale);
        let scale = plan(Some((2880, 1800)), (Some(1), Some(96)), &wanted);
        assert!(!scale.sets_mode && scale.writes_scale);
    }

    #[test]
    fn a_reply_answers_its_request() {
        let params = Params {
            width: 1600,
            height: 1000,
            scale: 2,
        };
        let shown = Shown {
            width: 1600,
            height: 1000,
            dpi: 96,
            scale: 2,
        };
        assert!(
            shown.answers(&params),
            "the scale applies at the next sign-in"
        );
        assert!(
            !Shown {
                width: 1024,
                ..shown
            }
            .answers(&params)
        );
        assert!(!Shown { dpi: 20, ..shown }.answers(&params));
    }
}
