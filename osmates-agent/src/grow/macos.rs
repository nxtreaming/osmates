// The host moved the recovery container to the disk's end first (ADR-0088); a locked volume fails the tool.

use serde_json::Value;

use super::Sizes;

#[derive(Debug, PartialEq)]
pub struct Boot {
    pub container: String,
    pub store: String,
    pub container_size: u64,
    pub container_free: u64,
}

#[derive(Debug, PartialEq)]
pub struct Store {
    pub disk: String,
    pub offset: u64,
    pub size: u64,
}

// `diskutil info -plist /`.
pub fn boot(info: &Value) -> Result<Boot, String> {
    let container = identifier(&info["APFSContainerReference"])
        .ok_or("the boot volume is not on an APFS container")?;
    let stores = info["APFSPhysicalStores"]
        .as_array()
        .ok_or("the boot container names no physical store")?;
    let [store] = stores.as_slice() else {
        return Err(format!(
            "the boot container has {} physical stores",
            stores.len()
        ));
    };
    Ok(Boot {
        container,
        store: identifier(&store["APFSPhysicalStore"])
            .ok_or("the boot container names no physical store")?,
        container_size: info["APFSContainerSize"]
            .as_u64()
            .ok_or("diskutil gives no container size")?,
        container_free: info["APFSContainerFree"].as_u64().unwrap_or(0),
    })
}

// `diskutil info -plist <store>`.
pub fn store(info: &Value) -> Result<Store, String> {
    Ok(Store {
        disk: identifier(&info["ParentWholeDisk"]).ok_or("the store has no whole disk")?,
        offset: info["PartitionMapPartitionOffset"]
            .as_u64()
            .ok_or("the store has no offset in its partition map")?,
        size: info["Size"].as_u64().ok_or("the store has no size")?,
    })
}

// `diskutil list -plist <disk>`: the disk's size and its partitions by identifier.
pub fn disk(list: &Value) -> Result<(u64, Vec<String>), String> {
    let disk = &list["AllDisksAndPartitions"][0];
    let size = disk["Size"].as_u64().ok_or("diskutil gives no disk size")?;
    let partitions = disk["Partitions"]
        .as_array()
        .map(|partitions| {
            partitions
                .iter()
                .filter_map(|partition| identifier(&partition["DeviceIdentifier"]))
                .collect()
        })
        .unwrap_or_default();
    Ok((size, partitions))
}

// `others` are the disk's other partitions by offset and size; those after the store hold what follows it.
pub fn sizes(boot: &Boot, store: &Store, disk: u64, others: &[(u64, u64)]) -> Sizes {
    let end = store.offset + store.size;
    let held: u64 = others
        .iter()
        .filter(|(offset, _)| *offset >= end)
        .map(|(_, size)| size)
        .sum();
    Sizes {
        disk,
        volume: boot.container.clone(),
        partition: store.size,
        volume_size: boot.container_size,
        volume_free: boot.container_free,
        space_after: disk.saturating_sub(end).saturating_sub(held),
    }
}

// A device identifier such as disk0s2; anything else is not one.
fn identifier(value: &Value) -> Option<String> {
    let text = value.as_str()?;
    (text.starts_with("disk")
        && text.len() <= 32
        && text.chars().all(|c| c.is_ascii_alphanumeric()))
    .then(|| text.to_string())
}

#[cfg(target_os = "macos")]
pub use guest::grow;

#[cfg(target_os = "macos")]
mod guest {
    use std::io::Write;
    use std::path::Path;
    use std::process::{Command, Stdio};

    use serde_json::Value;

    use super::{boot, disk, sizes, store};
    use crate::grow::{Growth, Outcome, Ran, Sizes, run};
    use crate::protocol::RpcError;

    const DISKUTIL: &str = "/usr/sbin/diskutil";
    const ENVIRONMENT: [(&str, &str); 2] =
        [("PATH", "/usr/bin:/bin:/usr/sbin:/sbin"), ("LC_ALL", "C")];

    pub fn grow(expected: u64) -> Result<Growth, RpcError> {
        let (sizes, container) = match read()? {
            Ok(read) => read,
            Err(reason) => {
                return Ok(Growth::because(
                    Outcome::CannotGrow,
                    reason,
                    &Sizes::default(),
                ));
            }
        };
        if sizes.disk < expected {
            return Ok(Growth::because(
                Outcome::NotYet,
                format!("macOS sees a disk of {} bytes, not {expected}", sizes.disk),
                &sizes,
            ));
        }
        if sizes.fills() {
            return Ok(Growth::new(Outcome::AlreadyFills, &sizes));
        }
        let ran = run(
            Path::new(DISKUTIL),
            &["apfs", "resizeContainer", &container, "0"],
            &ENVIRONMENT,
        )
        .map_err(|error| RpcError::system("cannot run diskutil", &error))?;
        if !ran.succeeded() {
            return Ok(Growth::because(
                Outcome::ToolFailed,
                ran.failure("diskutil"),
                &sizes,
            ));
        }
        match read()? {
            Ok((sizes, _)) => Ok(Growth::new(Outcome::Grown, &sizes)),
            Err(reason) => Ok(Growth::because(Outcome::ToolFailed, reason, &sizes)),
        }
    }

    fn read() -> Result<Result<(Sizes, String), String>, RpcError> {
        let booted = match boot(&plist(&["info", "-plist", "/"])?) {
            Ok(booted) => booted,
            Err(reason) => return Ok(Err(reason)),
        };
        let held = match store(&plist(&["info", "-plist", &booted.store])?) {
            Ok(held) => held,
            Err(reason) => return Ok(Err(reason)),
        };
        let (size, partitions) = match disk(&plist(&["list", "-plist", &held.disk])?) {
            Ok(listed) => listed,
            Err(reason) => return Ok(Err(reason)),
        };
        let mut others = Vec::new();
        for partition in partitions
            .iter()
            .filter(|partition| **partition != booted.store)
        {
            if let Ok(other) = store(&plist(&["info", "-plist", partition])?) {
                others.push((other.offset, other.size));
            }
        }
        let container = booted.container.clone();
        Ok(Ok((sizes(&booted, &held, size, &others), container)))
    }

    // diskutil's plist as plutil's JSON.
    fn plist(arguments: &[&str]) -> Result<Value, RpcError> {
        let ran = run(Path::new(DISKUTIL), arguments, &ENVIRONMENT)
            .map_err(|error| RpcError::system("cannot run diskutil", &error))?;
        if !ran.succeeded() {
            return Err(RpcError::new(
                RpcError::SYSTEM_ERROR,
                ran.failure("diskutil"),
            ));
        }
        let mut plutil = Command::new("/usr/bin/plutil")
            .args(["-convert", "json", "-o", "-", "-"])
            .env_clear()
            .envs(ENVIRONMENT)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|error| RpcError::system("cannot run plutil", &error))?;
        let mut input = plutil.stdin.take().expect("stdin is piped");
        let plist = ran.stdout;
        let writer = std::thread::spawn(move || input.write_all(&plist));
        let output: Ran = plutil
            .wait_with_output()
            .map_err(|error| RpcError::system("cannot run plutil", &error))?
            .into();
        let _ = writer.join();
        if !output.succeeded() {
            return Err(RpcError::new(
                RpcError::SYSTEM_ERROR,
                output.failure("plutil"),
            ));
        }
        serde_json::from_slice(&output.stdout).map_err(|error| {
            RpcError::new(RpcError::SYSTEM_ERROR, format!("plutil's JSON: {error}"))
        })
    }
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    // The keys and values `diskutil info -plist /` gave on a Mac with macOS 27.
    fn root() -> Value {
        json!({
            "APFSContainerReference": "disk3", "APFSPhysicalStores": [{ "APFSPhysicalStore": "disk0s2" }],
            "APFSContainerSize": 494_384_795_648u64, "APFSContainerFree": 43_599_159_296u64,
            "DeviceIdentifier": "disk3s1s1", "MountPoint": "/", "Locked": false
        })
    }

    #[test]
    fn reads_the_boot_container_and_its_store() {
        let booted = boot(&root()).unwrap();
        assert_eq!(booted.container, "disk3");
        assert_eq!(booted.store, "disk0s2");
        assert_eq!(booted.container_size, 494_384_795_648);
        let held = store(&json!({
            "ParentWholeDisk": "disk0", "PartitionMapPartitionOffset": 524_312_576u64,
            "Size": 494_384_795_648u64, "Content": "Apple_APFS"
        }))
        .unwrap();
        assert_eq!(held.disk, "disk0");
        let (size, partitions) = disk(&json!({ "AllDisksAndPartitions": [{
            "Size": 500_277_792_768u64, "Content": "GUID_partition_scheme", "DeviceIdentifier": "disk0",
            "Partitions": [
                { "DeviceIdentifier": "disk0s1", "Size": 524_288_000u64, "Content": "Apple_APFS_ISC" },
                { "DeviceIdentifier": "disk0s2", "Size": 494_384_795_648u64, "Content": "Apple_APFS" },
                { "DeviceIdentifier": "disk0s3", "Size": 5_368_664_064u64, "Content": "Apple_APFS_Recovery" }
            ]
        }]}))
        .unwrap();
        assert_eq!(size, 500_277_792_768);
        assert_eq!(partitions, ["disk0s1", "disk0s2", "disk0s3"]);
        // The recovery container ends the disk: what is left after the system's is the backup table's.
        let recovery = (500_277_792_768 - 5_368_664_064 - 20_480, 5_368_664_064);
        let read = sizes(&booted, &held, size, &[(24_576, 524_288_000), recovery]);
        assert_eq!(read.volume, "disk3");
        assert_eq!(read.partition, 494_384_795_648);
        assert_eq!(
            read.space_after,
            500_277_792_768 - 524_312_576 - 494_384_795_648 - 5_368_664_064
        );
    }

    #[test]
    fn refuses_what_is_not_one_apfs_store() {
        let mut fusion = root();
        fusion["APFSPhysicalStores"] = json!([
            { "APFSPhysicalStore": "disk0s2" }, { "APFSPhysicalStore": "disk1s2" }
        ]);
        assert!(boot(&fusion).unwrap_err().contains("2 physical stores"));
        assert!(boot(&json!({ "FilesystemType": "hfs" })).is_err());
        let mut named = root();
        named["APFSContainerReference"] = json!("disk3; rm -rf /");
        assert!(boot(&named).is_err());
    }
}
