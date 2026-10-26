use serde::Serialize;

use crate::protocol::RpcError;

#[derive(Debug, Serialize, PartialEq)]
pub struct Controllers {
    pub controllers: Vec<Controller>,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Controller {
    pub address: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub driver: Option<String>,
}

// Virtualization.framework does not load the saved memory of a Linux guest whose USB controller has no driver, so the
// host asks before it saves any (ADR-0079).
#[cfg(target_os = "linux")]
pub fn controllers() -> Result<Controllers, RpcError> {
    controllers_in(std::path::Path::new("/sys/bus/pci/devices"))
        .map(|controllers| Controllers { controllers })
        .map_err(|error| RpcError::system("cannot read the PCI devices", &error))
}

#[cfg(not(target_os = "linux"))]
pub fn controllers() -> Result<Controllers, RpcError> {
    Err(RpcError::unavailable(
        "the agent lists USB controllers in Linux guests only",
    ))
}

// The devices of class 0x0c03 (serial bus, USB) in a sysfs folder of PCI devices, by address.
#[cfg(any(target_os = "linux", all(test, unix)))]
fn controllers_in(devices: &std::path::Path) -> std::io::Result<Vec<Controller>> {
    let mut controllers = Vec::new();
    for entry in std::fs::read_dir(devices)? {
        let device = entry?.path();
        let Ok(class) = std::fs::read_to_string(device.join("class")) else {
            continue;
        };
        let class = class.trim().trim_start_matches("0x");
        if u32::from_str_radix(class, 16).is_ok_and(|class| class >> 8 == 0x0c03) {
            controllers.push(Controller {
                address: device
                    .file_name()
                    .map(|name| name.to_string_lossy().into_owned())
                    .unwrap_or_default(),
                driver: std::fs::read_link(device.join("driver"))
                    .ok()
                    .and_then(|driver| {
                        driver
                            .file_name()
                            .map(|name| name.to_string_lossy().into_owned())
                    }),
            });
        }
    }
    controllers.sort_by(|a, b| a.address.cmp(&b.address));
    Ok(controllers)
}

#[cfg(test)]
mod tests {
    use super::*;

    // As Linux has them under Virtualization.framework: the xHCI controller with its driver, one without, and a
    // network device.
    #[cfg(unix)]
    #[test]
    fn lists_usb_controllers_with_their_drivers() {
        let devices =
            std::env::temp_dir().join(format!("osmates-pci-devices-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&devices);
        for (address, class, driver) in [
            ("0000:00:0c.0", "0x0c0330", None),
            ("0000:00:0b.0", "0x0c0330", Some("xhci_hcd")),
            ("0000:00:01.0", "0x020000", Some("virtio-pci")),
        ] {
            let device = devices.join(address);
            std::fs::create_dir_all(&device).unwrap();
            std::fs::write(device.join("class"), format!("{class}\n")).unwrap();
            if let Some(driver) = driver {
                std::os::unix::fs::symlink(
                    format!("../../../bus/pci/drivers/{driver}"),
                    device.join("driver"),
                )
                .unwrap();
            }
        }

        let found = controllers_in(&devices);
        std::fs::remove_dir_all(&devices).unwrap();
        assert_eq!(
            found.unwrap(),
            [
                Controller {
                    address: "0000:00:0b.0".into(),
                    driver: Some("xhci_hcd".into())
                },
                Controller {
                    address: "0000:00:0c.0".into(),
                    driver: None
                },
            ]
        );
    }

    #[cfg(not(target_os = "linux"))]
    #[test]
    fn answers_only_in_linux_guests() {
        assert_eq!(controllers().unwrap_err().code, RpcError::UNAVAILABLE);
    }
}
