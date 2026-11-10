// `bitlocker/status`, `bitlocker/suspend` and `bitlocker/resume` (ADR-0172): the system volume's BitLocker through
// WMI's Win32_EncryptableVolume, as LocalSystem. The decision reads codes and counts, never localized text.

#[cfg(windows)]
mod windows;

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

// Win32_EncryptableVolume's DisableKeyProtectors takes 0 to 15 restarts; 0 suspends until a resume, which OSMates never
// asks for.
pub const MAX_REBOOTS: u32 = 15;

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct SuspendParams {
    reboots: u32,
}

// What WMI says of the volume of VolumeType 0. Without BitLocker's namespace or such a volume, only `present` false.
#[derive(Debug, Clone, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub present: bool,
    // GetConversionStatus: 0 FullyDecrypted to 5 DecryptionPaused.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub conversion: Option<u32>,
    // GetProtectionStatus: 0 unprotected or key in the clear, 1 protected, 2 unknown.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub protection: Option<u32>,
    // A protector of type 1, 4, 5 or 6, which the TPM unseals.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tpm_protector: Option<bool>,
    // GetSuspendCount, while the protectors are disabled; absent when they are not.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub suspend_count: Option<u32>,
}

#[cfg_attr(not(any(windows, test)), expect(dead_code))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NotNeeded {
    NotPresent,
    NotEncrypted,
    NoTpmProtector,
}

#[cfg_attr(not(any(windows, test)), expect(dead_code))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Plan {
    NotNeeded(NotNeeded),
    // The person's suspension, left as it is.
    AlreadySuspended(u32),
    Suspend,
}

// Protection status is reported, never decided on: a volume still encrypting reads 0 with its TPM protector in use.
#[cfg_attr(not(any(windows, test)), expect(dead_code))]
pub fn decide(status: &Status) -> Plan {
    if !status.present {
        return Plan::NotNeeded(NotNeeded::NotPresent);
    }
    if status.conversion == Some(0) {
        return Plan::NotNeeded(NotNeeded::NotEncrypted);
    }
    if status.tpm_protector != Some(true) {
        return Plan::NotNeeded(NotNeeded::NoTpmProtector);
    }
    match status.suspend_count {
        Some(count) => Plan::AlreadySuspended(count),
        None => Plan::Suspend,
    }
}

#[cfg_attr(not(any(windows, test)), expect(dead_code))]
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Outcome {
    Suspended,
    AlreadySuspended,
    NotNeeded,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Suspension {
    pub result: Outcome,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reboots: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<NotNeeded>,
}

impl Suspension {
    #[cfg_attr(not(any(windows, test)), expect(dead_code))]
    fn of(plan: Plan, reboots: u32) -> Suspension {
        match plan {
            Plan::NotNeeded(reason) => Suspension {
                result: Outcome::NotNeeded,
                reboots: None,
                reason: Some(reason),
            },
            Plan::AlreadySuspended(count) => Suspension {
                result: Outcome::AlreadySuspended,
                reboots: Some(count),
                reason: None,
            },
            Plan::Suspend => Suspension {
                result: Outcome::Suspended,
                reboots: Some(reboots),
                reason: None,
            },
        }
    }
}

// What a volume needs to read as suspended for `reboots` once DisableKeyProtectors returned.
#[cfg_attr(not(any(windows, test)), expect(dead_code))]
fn suspended(after: &Status, reboots: u32) -> Result<(), RpcError> {
    match after.suspend_count {
        Some(count) if count == reboots => Ok(()),
        Some(count) => Err(RpcError::new(
            RpcError::SYSTEM_ERROR,
            format!("DisableKeyProtectors left a suspend count of {count}, not {reboots}"),
        )),
        None => Err(RpcError::new(
            RpcError::SYSTEM_ERROR,
            "DisableKeyProtectors returned 0 and left no suspend count",
        )),
    }
}

pub fn status() -> Result<Status, RpcError> {
    system::status()
}

pub fn suspend(params: SuspendParams) -> Result<Suspension, RpcError> {
    if !(1..=MAX_REBOOTS).contains(&params.reboots) {
        return Err(RpcError::invalid_params(format!(
            "reboots must be 1 to {MAX_REBOOTS}"
        )));
    }
    system::suspend(params.reboots)
}

pub fn resume() -> Result<Status, RpcError> {
    system::resume()
}

#[cfg(windows)]
mod system {
    use super::{Plan, Status, Suspension, decide, suspended, windows};
    use crate::protocol::RpcError;

    pub fn status() -> Result<Status, RpcError> {
        windows::with_volume(|volume| match volume {
            None => Ok(Status::default()),
            Some(volume) => volume.status(),
        })
    }

    pub fn suspend(reboots: u32) -> Result<Suspension, RpcError> {
        windows::with_volume(|volume| {
            let Some(volume) = volume else {
                return Ok(Suspension::of(decide(&Status::default()), reboots));
            };
            let plan = decide(&volume.status()?);
            if plan == Plan::Suspend {
                volume.disable_protectors(reboots)?;
                suspended(&volume.status()?, reboots)?;
            }
            Ok(Suspension::of(plan, reboots))
        })
    }

    pub fn resume() -> Result<Status, RpcError> {
        windows::with_volume(|volume| match volume {
            None => Ok(Status::default()),
            Some(volume) => {
                volume.enable_protectors()?;
                volume.status()
            }
        })
    }
}

#[cfg(not(windows))]
mod system {
    use super::{Status, Suspension};
    use crate::protocol::RpcError;

    fn unavailable() -> RpcError {
        RpcError::unavailable("BitLocker is Windows'")
    }

    pub fn status() -> Result<Status, RpcError> {
        Err(unavailable())
    }

    pub fn suspend(_reboots: u32) -> Result<Suspension, RpcError> {
        Err(unavailable())
    }

    pub fn resume() -> Result<Status, RpcError> {
        Err(unavailable())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn encrypted() -> Status {
        Status {
            present: true,
            conversion: Some(1),
            protection: Some(1),
            tpm_protector: Some(true),
            suspend_count: None,
        }
    }

    #[test]
    fn decide() {
        assert_eq!(
            super::decide(&Status::default()),
            Plan::NotNeeded(NotNeeded::NotPresent)
        );
        assert_eq!(super::decide(&encrypted()), Plan::Suspend);
        let decrypted = Status {
            conversion: Some(0),
            protection: Some(0),
            tpm_protector: Some(false),
            ..encrypted()
        };
        assert_eq!(
            super::decide(&decrypted),
            Plan::NotNeeded(NotNeeded::NotEncrypted)
        );
        let password_only = Status {
            tpm_protector: Some(false),
            ..encrypted()
        };
        assert_eq!(
            super::decide(&password_only),
            Plan::NotNeeded(NotNeeded::NoTpmProtector)
        );
        let unknown_protectors = Status {
            tpm_protector: None,
            ..encrypted()
        };
        assert_eq!(
            super::decide(&unknown_protectors),
            Plan::NotNeeded(NotNeeded::NoTpmProtector)
        );
        // After a disk growth: Off, EncryptionPaused, the TPM protector kept and no suspend count.
        let paused = Status {
            conversion: Some(4),
            protection: Some(0),
            ..encrypted()
        };
        assert_eq!(super::decide(&paused), Plan::Suspend);
        let still_encrypting = Status {
            conversion: Some(2),
            protection: Some(0),
            ..encrypted()
        };
        assert_eq!(super::decide(&still_encrypting), Plan::Suspend);
        let unknown = Status {
            protection: Some(2),
            ..encrypted()
        };
        assert_eq!(super::decide(&unknown), Plan::Suspend);
        let by_person = Status {
            protection: Some(0),
            suspend_count: Some(2),
            ..encrypted()
        };
        assert_eq!(super::decide(&by_person), Plan::AlreadySuspended(2));
        let until_resumed = Status {
            suspend_count: Some(0),
            ..encrypted()
        };
        assert_eq!(super::decide(&until_resumed), Plan::AlreadySuspended(0));
    }

    #[test]
    fn a_suspension_must_leave_the_count_it_asked_for() {
        let after = Status {
            suspend_count: Some(1),
            ..encrypted()
        };
        assert!(suspended(&after, 1).is_ok());
        let none = suspended(&encrypted(), 1).unwrap_err();
        assert_eq!(none.code, RpcError::SYSTEM_ERROR);
        assert!(
            none.message.contains("no suspend count"),
            "{}",
            none.message
        );
        let other = Status {
            suspend_count: Some(0),
            ..encrypted()
        };
        assert!(suspended(&other, 1).is_err());
    }

    #[test]
    fn answers_in_the_hosts_shape() {
        assert_eq!(
            serde_json::to_value(Status::default()).unwrap(),
            json!({ "present": false })
        );
        assert_eq!(
            serde_json::to_value(encrypted()).unwrap(),
            json!({ "present": true, "conversion": 1, "protection": 1, "tpmProtector": true })
        );
        assert_eq!(
            serde_json::to_value(Suspension::of(Plan::Suspend, 1)).unwrap(),
            json!({ "result": "suspended", "reboots": 1 })
        );
        assert_eq!(
            serde_json::to_value(Suspension::of(Plan::AlreadySuspended(3), 1)).unwrap(),
            json!({ "result": "alreadySuspended", "reboots": 3 })
        );
        assert_eq!(
            serde_json::to_value(Suspension::of(
                Plan::NotNeeded(NotNeeded::NoTpmProtector),
                1
            ))
            .unwrap(),
            json!({ "result": "notNeeded", "reason": "noTpmProtector" })
        );
    }

    #[test]
    fn refuses_a_count_outside_one_to_fifteen() {
        for reboots in [0, 16, 100] {
            let error = suspend(SuspendParams { reboots }).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{reboots}");
        }
    }

    #[cfg(not(windows))]
    #[test]
    fn other_systems_have_no_bitlocker() {
        assert_eq!(status().unwrap_err().code, RpcError::UNAVAILABLE);
        assert_eq!(
            suspend(SuspendParams { reboots: 1 }).unwrap_err().code,
            RpcError::UNAVAILABLE
        );
        assert_eq!(resume().unwrap_err().code, RpcError::UNAVAILABLE);
    }
}
