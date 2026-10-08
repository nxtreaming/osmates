// Makes the display of the machine's virtio GPU the only one Windows shows (ADR-0030), through the Connecting and
// Configuring Displays API. The machine also has the framebuffer its firmware drew on, which Windows' basic
// display driver keeps as a monitor of its own. The setting is the system's, and lasts; the API takes it only from
// a program in the user's session, not from a service.

use std::io;
use std::ptr;
use std::thread;
use std::time::{Duration, Instant};

use windows_sys::Win32::Devices::Display::{
    DISPLAYCONFIG_ADAPTER_NAME, DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME,
    DISPLAYCONFIG_MODE_INFO, DISPLAYCONFIG_PATH_INFO, DisplayConfigGetDeviceInfo,
    GetDisplayConfigBufferSizes, QDC_ALL_PATHS, QueryDisplayConfig, SDC_ALLOW_CHANGES, SDC_APPLY,
    SDC_SAVE_TO_DATABASE, SDC_USE_SUPPLIED_DISPLAY_CONFIG, SetDisplayConfig,
};
use windows_sys::Win32::Foundation::{ERROR_INSUFFICIENT_BUFFER, ERROR_SUCCESS};
use windows_sys::Win32::Graphics::Gdi::{
    DISPLAYCONFIG_PATH_ACTIVE, DISPLAYCONFIG_PATH_MODE_IDX_INVALID,
};

// The GPU's PCI vendor and device, as Windows writes them in the adapter's device path.
const ADAPTER: &str = "ven_1af4&dev_1050";

// The GPU's monitor arrives a moment after its driver is installed.
const PATIENCE: Duration = Duration::from_secs(60);

pub fn show_only_gpu() -> io::Result<()> {
    let deadline = Instant::now() + PATIENCE;
    loop {
        if let Some(mut path) = gpu_path()? {
            // Windows chooses the modes: the monitor's preferred one.
            path.flags = DISPLAYCONFIG_PATH_ACTIVE;
            path.sourceInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            path.targetInfo.Anonymous.modeInfoIdx = DISPLAYCONFIG_PATH_MODE_IDX_INVALID;
            let flags = SDC_APPLY
                | SDC_USE_SUPPLIED_DISPLAY_CONFIG
                | SDC_ALLOW_CHANGES
                | SDC_SAVE_TO_DATABASE;
            // SAFETY: one valid path and no modes.
            let result = unsafe { SetDisplayConfig(1, &path, 0, ptr::null(), flags) };
            if result == ERROR_SUCCESS as i32 {
                return Ok(());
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

// A path from one of the GPU's sources to its connected monitor.
fn gpu_path() -> io::Result<Option<DISPLAYCONFIG_PATH_INFO>> {
    let (paths, _) = all_paths()?;
    for path in paths {
        if path.targetInfo.targetAvailable == 0 {
            continue;
        }
        let mut name = DISPLAYCONFIG_ADAPTER_NAME::default();
        name.header.r#type = DISPLAYCONFIG_DEVICE_INFO_GET_ADAPTER_NAME;
        name.header.size = size_of::<DISPLAYCONFIG_ADAPTER_NAME>() as u32;
        name.header.adapterId = path.targetInfo.adapterId;
        // SAFETY: the header says what the packet is and how large.
        if unsafe { DisplayConfigGetDeviceInfo(&mut name.header) } != ERROR_SUCCESS as i32 {
            continue;
        }
        let length = name
            .adapterDevicePath
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(name.adapterDevicePath.len());
        let device = String::from_utf16_lossy(&name.adapterDevicePath[..length]).to_lowercase();
        if device.contains(ADAPTER) {
            return Ok(Some(path));
        }
    }
    Ok(None)
}

// Every path the display adapters could drive, with the modes of those that are active.
fn all_paths() -> io::Result<(Vec<DISPLAYCONFIG_PATH_INFO>, Vec<DISPLAYCONFIG_MODE_INFO>)> {
    loop {
        let (mut path_count, mut mode_count) = (0, 0);
        // SAFETY: both counts are valid for the call.
        let result =
            unsafe { GetDisplayConfigBufferSizes(QDC_ALL_PATHS, &mut path_count, &mut mode_count) };
        if result != ERROR_SUCCESS {
            return Err(io::Error::from_raw_os_error(result as i32));
        }
        let mut paths = vec![DISPLAYCONFIG_PATH_INFO::default(); path_count as usize];
        let mut modes = vec![DISPLAYCONFIG_MODE_INFO::default(); mode_count as usize];
        // SAFETY: the arrays hold the counts passed with them.
        let result = unsafe {
            QueryDisplayConfig(
                QDC_ALL_PATHS,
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
