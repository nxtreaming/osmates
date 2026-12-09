// `device/drivers` and `device/install` (ADR-0193): the drivers of Windows' PCI device instances, present or not, by
// one of their hardware or compatible IDs, read from the configuration manager's device properties, never localized
// text; and an INF's driver installed on the present devices of one ID through SetupAPI, as LocalSystem, whether Windows
// ranks it first or not. `device/stop` and `device/start` (ADR-0248): the present devices of one ID stopped until
// Windows' next restart, and started again.

#[cfg(windows)]
mod windows;

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

// The host's limit on the devices of one answer.
pub const MOST_DEVICES: usize = 64;
const MOST_ID_BYTES: usize = 200;
// MAX_PATH, which SetupAPI's INF paths keep to.
const MOST_PATH_UNITS: usize = 260;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct DriversParams {
    id: String,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct InstallParams {
    inf: String,
    id: String,
}

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize)]
pub struct Device {
    pub instance: String,
    pub present: bool,
    // The published INF of its driver, such as oem4.inf, and DriverVer's version.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub inf: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    // A present device's problem code, when it has one.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub problem: Option<u32>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Drivers {
    pub devices: Vec<Device>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
pub struct Installed {
    pub restart: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ChangeParams {
    id: String,
}

// The instances the call stopped or started, in order, at most the host's limit.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Changed {
    pub instances: Vec<String>,
}

// An ID as Windows writes one, such as PCI\VEN_1AF4&DEV_1050: printable ASCII without spaces.
fn check_id(id: &str) -> Result<(), RpcError> {
    if id.is_empty() || id.len() > MOST_ID_BYTES || !id.bytes().all(|byte| byte.is_ascii_graphic())
    {
        return Err(RpcError::invalid_params(format!(
            "id must be 1 to {MOST_ID_BYTES} printable ASCII characters"
        )));
    }
    Ok(())
}

// A full path to an INF file: a drive letter, a backslash and no parent folders.
fn check_inf(inf: &str) -> Result<(), RpcError> {
    let bytes = inf.as_bytes();
    let rooted =
        bytes.len() > 3 && bytes[0].is_ascii_alphabetic() && bytes[1] == b':' && bytes[2] == b'\\';
    let named = inf.to_ascii_lowercase().ends_with(".inf");
    let parents = inf.split(['\\', '/']).any(|part| part == "..");
    if !rooted
        || !named
        || parents
        || inf.contains('\0')
        || inf.encode_utf16().count() >= MOST_PATH_UNITS
    {
        return Err(RpcError::invalid_params(
            "inf must be the full path of an .inf file",
        ));
    }
    Ok(())
}

// Windows compares device IDs without case.
#[cfg_attr(not(any(windows, test)), expect(dead_code))]
fn has_id<'a>(id: &str, mut ids: impl Iterator<Item = &'a str>) -> bool {
    ids.any(|own| own.eq_ignore_ascii_case(id))
}

// In order of the instance, at most the host's limit.
#[cfg_attr(not(any(windows, test)), expect(dead_code))]
fn answer(mut devices: Vec<Device>) -> Drivers {
    devices.sort();
    devices.truncate(MOST_DEVICES);
    Drivers { devices }
}

#[cfg_attr(not(any(windows, test)), expect(dead_code))]
fn changed(mut instances: Vec<String>) -> Changed {
    instances.sort();
    instances.truncate(MOST_DEVICES);
    Changed { instances }
}

pub fn drivers(params: DriversParams) -> Result<Drivers, RpcError> {
    check_id(&params.id)?;
    system::drivers(&params.id)
}

pub fn install(params: InstallParams) -> Result<Installed, RpcError> {
    check_id(&params.id)?;
    check_inf(&params.inf)?;
    system::install(&params.inf, &params.id)
}

pub fn stop(params: ChangeParams) -> Result<Changed, RpcError> {
    check_id(&params.id)?;
    system::stop(&params.id)
}

pub fn start(params: ChangeParams) -> Result<Changed, RpcError> {
    check_id(&params.id)?;
    system::start(&params.id)
}

#[cfg(windows)]
mod system {
    use super::{Changed, Drivers, Installed, answer, changed, windows};
    use crate::protocol::RpcError;

    pub fn drivers(id: &str) -> Result<Drivers, RpcError> {
        Ok(answer(windows::devices(id)?))
    }

    pub fn install(inf: &str, id: &str) -> Result<Installed, RpcError> {
        windows::install(inf, id).map(|restart| Installed { restart })
    }

    pub fn stop(id: &str) -> Result<Changed, RpcError> {
        Ok(changed(windows::stop(id)?))
    }

    pub fn start(id: &str) -> Result<Changed, RpcError> {
        Ok(changed(windows::start(id)?))
    }
}

#[cfg(not(windows))]
mod system {
    use super::{Changed, Drivers, Installed};
    use crate::protocol::RpcError;

    fn unavailable() -> RpcError {
        RpcError::unavailable("device drivers are Windows'")
    }

    pub fn drivers(_id: &str) -> Result<Drivers, RpcError> {
        Err(unavailable())
    }

    pub fn install(_inf: &str, _id: &str) -> Result<Installed, RpcError> {
        Err(unavailable())
    }

    pub fn stop(_id: &str) -> Result<Changed, RpcError> {
        Err(unavailable())
    }

    pub fn start(_id: &str) -> Result<Changed, RpcError> {
        Err(unavailable())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn ids_are_printable_ascii_without_spaces() {
        assert!(check_id(r"PCI\VEN_1AF4&DEV_1050").is_ok());
        assert!(check_id(r"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02").is_ok());
        for wrong in ["", "PCI VEN", "PCI\u{e9}", "a\nb"] {
            let error = check_id(wrong).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{wrong:?}");
        }
        assert!(check_id(&"A".repeat(MOST_ID_BYTES)).is_ok());
        assert!(check_id(&"A".repeat(MOST_ID_BYTES + 1)).is_err());
    }

    #[test]
    fn an_inf_is_a_full_path() {
        let staged = r"C:\Program Files\OSMates\Drivers\viogpu3d\drivers\viogpu3d\viogpu3d.inf";
        assert!(check_inf(staged).is_ok());
        assert!(check_inf(r"D:\x\Driver.INF").is_ok());
        for wrong in [
            "viogpu3d.inf",
            r"\\server\share\a.inf",
            r"C:viogpu3d.inf",
            r"C:\Drivers\viogpu3d.sys",
            r"C:\Drivers\..\Windows\a.inf",
            "C:\\a\0.inf",
        ] {
            let error = check_inf(wrong).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{wrong:?}");
        }
        assert!(check_inf(&format!(r"C:\{}.inf", "a".repeat(MOST_PATH_UNITS))).is_err());
    }

    #[test]
    fn an_id_matches_without_case() {
        let ids = [
            r"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02",
            r"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4",
        ];
        let compatible = [r"PCI\VEN_1AF4&DEV_1050&REV_02", r"PCI\VEN_1AF4&DEV_1050"];
        let all = || ids.iter().chain(compatible.iter()).copied();
        assert!(has_id(r"pci\ven_1af4&dev_1050", all()));
        assert!(has_id(
            r"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02",
            all()
        ));
        assert!(!has_id(
            r"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01",
            all()
        ));
        assert!(!has_id(r"PCI\VEN_1AF4", all()), "a prefix is no ID");
    }

    #[test]
    fn an_answer_is_sorted_and_bounded() {
        let device = |n: usize| Device {
            instance: format!(r"PCI\VEN_1AF4&DEV_1050\{n:03}"),
            present: n == 0,
            inf: (n == 0).then(|| "oem4.inf".to_string()),
            version: (n == 0).then(|| "100.6.101.58000".to_string()),
            problem: None,
        };
        let drivers = answer((0..MOST_DEVICES + 3).rev().map(device).collect());
        assert_eq!(drivers.devices.len(), MOST_DEVICES);
        assert_eq!(drivers.devices[0], device(0));
        assert_eq!(
            serde_json::to_value(&drivers.devices[..2]).unwrap(),
            json!([
                {
                    "instance": r"PCI\VEN_1AF4&DEV_1050\000",
                    "present": true,
                    "inf": "oem4.inf",
                    "version": "100.6.101.58000"
                },
                { "instance": r"PCI\VEN_1AF4&DEV_1050\001", "present": false }
            ])
        );
        let problem = Device {
            problem: Some(43),
            ..device(0)
        };
        assert_eq!(serde_json::to_value(problem).unwrap()["problem"], 43);
        assert_eq!(
            serde_json::to_value(Installed { restart: true }).unwrap(),
            json!({ "restart": true })
        );
    }

    #[test]
    fn a_change_names_its_instances_sorted_and_bounded() {
        let instances = (0..MOST_DEVICES + 2)
            .rev()
            .map(|n| format!(r"PCI\VEN_1AF4&DEV_1050\{n:03}"))
            .collect();
        let answer = changed(instances);
        assert_eq!(answer.instances.len(), MOST_DEVICES);
        assert_eq!(answer.instances[0], r"PCI\VEN_1AF4&DEV_1050\000");
        assert_eq!(
            serde_json::to_value(changed(vec!["PCI\\A".to_string()])).unwrap(),
            json!({ "instances": ["PCI\\A"] })
        );
        let params: ChangeParams = serde_json::from_value(json!({ "id": "PCI" })).unwrap();
        assert_eq!(params.id, "PCI");
        assert!(serde_json::from_value::<ChangeParams>(json!({ "id": "PCI", "x": 1 })).is_err());
        assert!(serde_json::from_value::<ChangeParams>(json!({})).is_err());
    }

    #[test]
    fn requests_take_their_fields_alone() {
        let params: DriversParams = serde_json::from_value(json!({ "id": "PCI" })).unwrap();
        assert_eq!(params.id, "PCI");
        assert!(serde_json::from_value::<DriversParams>(json!({ "id": "PCI", "x": 1 })).is_err());
        let params: InstallParams =
            serde_json::from_value(json!({ "inf": r"C:\a.inf", "id": "PCI" })).unwrap();
        assert_eq!(
            (params.inf.as_str(), params.id.as_str()),
            (r"C:\a.inf", "PCI")
        );
        assert!(serde_json::from_value::<InstallParams>(json!({ "inf": r"C:\a.inf" })).is_err());
    }

    #[cfg(not(windows))]
    #[test]
    fn other_systems_have_none() {
        let error = drivers(DriversParams {
            id: "PCI".to_string(),
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        let error = install(InstallParams {
            inf: r"C:\a.inf".to_string(),
            id: "PCI".to_string(),
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::UNAVAILABLE);
        let error = install(InstallParams {
            inf: "a.inf".to_string(),
            id: "PCI".to_string(),
        })
        .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS, "the params first");
        for change in [stop, start] {
            let error = change(ChangeParams {
                id: "PCI".to_string(),
            })
            .unwrap_err();
            assert_eq!(error.code, RpcError::UNAVAILABLE);
            let error = change(ChangeParams { id: String::new() }).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "the params first");
        }
    }
}
