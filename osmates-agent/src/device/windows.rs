// The configuration manager's view of PCI's device instances, and newdev's install of an INF's driver on the present
// devices of one ID.

use std::io;
use std::ptr;

use windows_sys::Win32::Devices::DeviceAndDriverInstallation::{
    CM_GETIDLIST_FILTER_ENUMERATOR, CM_Get_DevNode_PropertyW, CM_Get_DevNode_Status,
    CM_Get_Device_ID_List_SizeW, CM_Get_Device_ID_ListW, CM_LOCATE_DEVNODE_NORMAL,
    CM_LOCATE_DEVNODE_PHANTOM, CM_Locate_DevNodeW, CONFIGRET, CR_BUFFER_SMALL, CR_SUCCESS,
    DN_HAS_PROBLEM, INSTALLFLAG_FORCE, UpdateDriverForPlugAndPlayDevicesW,
};
use windows_sys::Win32::Devices::Properties::{
    DEVPKEY_Device_CompatibleIds, DEVPKEY_Device_DriverInfPath, DEVPKEY_Device_DriverVersion,
    DEVPKEY_Device_HardwareIds, DEVPROP_TYPE_STRING, DEVPROP_TYPE_STRING_LIST, DEVPROPTYPE,
};
use windows_sys::Win32::Foundation::DEVPROPKEY;

use super::{Device, has_id};
use crate::protocol::RpcError;
use crate::service::wide;

pub fn devices(id: &str) -> Result<Vec<Device>, RpcError> {
    let mut devices = Vec::new();
    for instance in instances()? {
        let Some((node, present)) = locate(&instance) else {
            continue;
        };
        let hardware = strings(node, &DEVPKEY_Device_HardwareIds);
        let compatible = strings(node, &DEVPKEY_Device_CompatibleIds);
        let ids = hardware.iter().chain(compatible.iter()).map(String::as_str);
        if !has_id(id, ids) {
            continue;
        }
        devices.push(Device {
            inf: string(node, &DEVPKEY_Device_DriverInfPath),
            version: string(node, &DEVPKEY_Device_DriverVersion),
            problem: if present { problem(node) } else { None },
            instance,
            present,
        });
    }
    Ok(devices)
}

// Every instance PCI enumerated, present or not, from the registry's Enum key.
fn instances() -> Result<Vec<String>, RpcError> {
    let enumerator = wide("PCI");
    let mut length = 0;
    // SAFETY: `enumerator` is NUL-terminated and `length` is valid for the call.
    let result = unsafe {
        CM_Get_Device_ID_List_SizeW(
            &mut length,
            enumerator.as_ptr(),
            CM_GETIDLIST_FILTER_ENUMERATOR,
        )
    };
    if result != CR_SUCCESS {
        return Err(RpcError::failed(format!(
            "PCI's devices cannot be listed ({result})"
        )));
    }
    let mut list = vec![0u16; length as usize];
    // SAFETY: `list` holds `length` characters.
    let result = unsafe {
        CM_Get_Device_ID_ListW(
            enumerator.as_ptr(),
            list.as_mut_ptr(),
            length,
            CM_GETIDLIST_FILTER_ENUMERATOR,
        )
    };
    if result != CR_SUCCESS {
        return Err(RpcError::failed(format!(
            "PCI's devices cannot be listed ({result})"
        )));
    }
    Ok(list
        .split(|&unit| unit == 0)
        .filter(|instance| !instance.is_empty())
        .map(String::from_utf16_lossy)
        .collect())
}

// The device node and whether the device is present: a phantom's node still has its properties.
fn locate(instance: &str) -> Option<(u32, bool)> {
    let instance = wide(instance);
    for (flags, present) in [
        (CM_LOCATE_DEVNODE_NORMAL, true),
        (CM_LOCATE_DEVNODE_PHANTOM, false),
    ] {
        let mut node = 0;
        // SAFETY: `instance` is NUL-terminated and `node` is valid for the call.
        if unsafe { CM_Locate_DevNodeW(&mut node, instance.as_ptr(), flags) } == CR_SUCCESS {
            return Some((node, present));
        }
    }
    None
}

fn problem(node: u32) -> Option<u32> {
    let (mut status, mut problem) = (0, 0);
    // SAFETY: both are valid for the call.
    let result = unsafe { CM_Get_DevNode_Status(&mut status, &mut problem, node, 0) };
    (result == CR_SUCCESS && status & DN_HAS_PROBLEM != 0).then_some(problem)
}

// A property of the node's of `kind`, asked once for its size and once for its value, as UTF-16 code units.
fn property(node: u32, key: &DEVPROPKEY, kind: DEVPROPTYPE) -> Option<Vec<u16>> {
    let read = |found: &mut DEVPROPTYPE, buffer: *mut u8, size: &mut u32| -> CONFIGRET {
        // SAFETY: the buffer holds `size` bytes or is null with a size of 0.
        unsafe { CM_Get_DevNode_PropertyW(node, key, found, buffer, size, 0) }
    };
    let (mut found, mut size) = (0, 0);
    if read(&mut found, ptr::null_mut(), &mut size) != CR_BUFFER_SMALL {
        return None;
    }
    let mut buffer = vec![0u16; (size as usize).div_ceil(2)];
    if read(&mut found, buffer.as_mut_ptr().cast(), &mut size) != CR_SUCCESS || found != kind {
        return None;
    }
    Some(buffer)
}

fn string(node: u32, key: &DEVPROPKEY) -> Option<String> {
    let units = property(node, key, DEVPROP_TYPE_STRING)?;
    let text = units.split(|&unit| unit == 0).next().unwrap_or_default();
    (!text.is_empty()).then(|| String::from_utf16_lossy(text))
}

fn strings(node: u32, key: &DEVPROPKEY) -> Vec<String> {
    property(node, key, DEVPROP_TYPE_STRING_LIST)
        .map(|units| {
            units
                .split(|&unit| unit == 0)
                .filter(|text| !text.is_empty())
                .map(String::from_utf16_lossy)
                .collect()
        })
        .unwrap_or_default()
}

// INSTALLFLAG_FORCE installs it whether or not Windows ranks a driver in its store higher. True when Windows finishes
// at its next restart.
pub fn install(inf: &str, id: &str) -> Result<bool, RpcError> {
    let (inf, id) = (wide(inf), wide(id));
    let mut restart = 0;
    // SAFETY: both strings are NUL-terminated and `restart` is valid for the call; no window owns it.
    let installed = unsafe {
        UpdateDriverForPlugAndPlayDevicesW(
            ptr::null_mut(),
            id.as_ptr(),
            inf.as_ptr(),
            INSTALLFLAG_FORCE,
            &mut restart,
        )
    };
    if installed == 0 {
        return Err(RpcError::system(
            "UpdateDriverForPlugAndPlayDevices",
            &io::Error::last_os_error(),
        ));
    }
    Ok(restart != 0)
}
