use std::ffi::CStr;
use std::io;
use std::net::{Ipv4Addr, Ipv6Addr};

use serde::Serialize;

use crate::protocol::RpcError;

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Info {
    pub hostname: String,
    pub operating_system: String,
    pub kernel: String,
    pub addresses: Vec<Address>,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Address {
    pub interface: String,
    pub address: String,
}

pub fn read() -> Result<Info, RpcError> {
    let mut name = [0 as libc::c_char; 256];
    // SAFETY: the buffer holds `name.len()` bytes, and the last one stays NUL.
    if unsafe { libc::gethostname(name.as_mut_ptr(), name.len() - 1) } != 0 {
        return Err(RpcError::system(
            "cannot read the host name",
            &io::Error::last_os_error(),
        ));
    }
    // SAFETY: `utsname` is plain data, which `uname` fills in.
    let mut system: libc::utsname = unsafe { std::mem::zeroed() };
    // SAFETY: `system` is a valid utsname.
    if unsafe { libc::uname(&mut system) } != 0 {
        return Err(RpcError::system(
            "cannot read the kernel version",
            &io::Error::last_os_error(),
        ));
    }
    Ok(Info {
        // SAFETY: both strings are NUL-terminated within their buffers.
        hostname: unsafe { CStr::from_ptr(name.as_ptr()) }
            .to_string_lossy()
            .into_owned(),
        operating_system: operating_system(),
        kernel: unsafe { CStr::from_ptr(system.release.as_ptr()) }
            .to_string_lossy()
            .into_owned(),
        addresses: addresses()
            .map_err(|error| RpcError::system("cannot list the network interfaces", &error))?,
    })
}

#[cfg(not(target_os = "macos"))]
fn operating_system() -> String {
    let release = std::fs::read_to_string("/etc/os-release").unwrap_or_default();
    release
        .lines()
        .find_map(|line| line.strip_prefix("PRETTY_NAME="))
        .map(|value| value.trim_matches('"').to_string())
        .unwrap_or_else(|| std::env::consts::OS.to_string())
}

#[cfg(target_os = "macos")]
fn operating_system() -> String {
    let mut version = [0u8; 64];
    let mut length = version.len();
    // SAFETY: `version` holds `length` bytes, and the name is NUL-terminated.
    let found = unsafe {
        libc::sysctlbyname(
            c"kern.osproductversion".as_ptr(),
            version.as_mut_ptr().cast(),
            &mut length,
            std::ptr::null_mut(),
            0,
        )
    } == 0;
    let version =
        CStr::from_bytes_until_nul(&version).map(|text| text.to_string_lossy().into_owned());
    match version {
        Ok(version) if found => format!("macOS {version}"),
        _ => "macOS".to_string(),
    }
}

// Global addresses only: no loopback, and no IPv6 link-local address, which needs an interface to be used.
fn addresses() -> io::Result<Vec<Address>> {
    let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
    // SAFETY: `getifaddrs` fills `list`, which `freeifaddrs` releases below.
    if unsafe { libc::getifaddrs(&mut list) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let mut addresses = Vec::new();
    let mut entry = list;
    while !entry.is_null() {
        // SAFETY: every entry in the list stays valid until `freeifaddrs`.
        let interface = unsafe { &*entry };
        entry = interface.ifa_next;
        if interface.ifa_addr.is_null()
            || interface.ifa_flags & libc::IFF_LOOPBACK as libc::c_uint != 0
        {
            continue;
        }
        // SAFETY: `ifa_addr` is a socket address whose family says which structure it is.
        let address = unsafe {
            match i32::from((*interface.ifa_addr).sa_family) {
                libc::AF_INET => {
                    let ipv4 = &*(interface.ifa_addr as *const libc::sockaddr_in);
                    Some(Ipv4Addr::from(u32::from_be(ipv4.sin_addr.s_addr)).to_string())
                }
                libc::AF_INET6 => {
                    let ipv6 = Ipv6Addr::from(
                        (*(interface.ifa_addr as *const libc::sockaddr_in6))
                            .sin6_addr
                            .s6_addr,
                    );
                    (!ipv6.is_unicast_link_local()).then(|| ipv6.to_string())
                }
                _ => None,
            }
        };
        if let Some(address) = address {
            // SAFETY: the interface name is a NUL-terminated string.
            let name = unsafe { CStr::from_ptr(interface.ifa_name) }
                .to_string_lossy()
                .into_owned();
            addresses.push(Address {
                interface: name,
                address,
            });
        }
    }
    // SAFETY: `list` came from `getifaddrs` and is released once.
    unsafe { libc::freeifaddrs(list) };
    Ok(addresses)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn describes_this_system() {
        let info = read().unwrap();
        assert!(!info.hostname.is_empty());
        assert!(!info.kernel.is_empty());
        assert!(!info.operating_system.is_empty());
        assert!(
            info.addresses
                .iter()
                .all(|address| address.address != "127.0.0.1" && address.address != "::1")
        );
        assert!(
            info.addresses
                .iter()
                .all(|address| !address.address.starts_with("fe80"))
        );
    }
}
