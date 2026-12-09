#[cfg(unix)]
use std::ffi::CStr;
use std::io;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::Serialize;

use crate::protocol::RpcError;

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Info {
    pub hostname: String,
    pub operating_system: String,
    pub kernel: String,
    pub addresses: Vec<Address>,
    // Where Windows mounted the host's shares (ADR-0043), or the agent mounted them in Linux and macOS (ADR-0082).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shares_root: Option<String>,
    // The guest's clock as it answers, which the host reads back after it sets it (ADR-0078).
    pub time: Time,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Time {
    pub seconds: i64,
    pub nanoseconds: u32,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Address {
    pub interface: String,
    pub address: String,
}

pub fn read() -> Result<Info, RpcError> {
    Ok(Info {
        hostname: hostname()
            .map_err(|error| RpcError::system("cannot read the host name", &error))?,
        operating_system: operating_system(),
        kernel: kernel()
            .map_err(|error| RpcError::system("cannot read the kernel version", &error))?,
        addresses: addresses()
            .map_err(|error| RpcError::system("cannot list the network interfaces", &error))?,
        shares_root: shares_root(),
        // Last, so that it is as close to the reply as the agent can make it.
        time: now(),
    })
}

fn now() -> Time {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(since) => Time {
            seconds: i64::try_from(since.as_secs()).unwrap_or(i64::MAX),
            nanoseconds: since.subsec_nanos(),
        },
        // A clock before 1970: whole seconds down, and the nanoseconds up from there.
        Err(error) => {
            let before = error.duration();
            let seconds = i64::try_from(before.as_secs()).unwrap_or(i64::MAX);
            match before.subsec_nanos() {
                0 => Time {
                    seconds: -seconds,
                    nanoseconds: 0,
                },
                nanoseconds => Time {
                    seconds: -seconds - 1,
                    nanoseconds: 1_000_000_000 - nanoseconds,
                },
            }
        }
    }
}

#[cfg(unix)]
fn shares_root() -> Option<String> {
    crate::share::mounted_root()
}

// The volume virtiofs.exe mounts, a fixed drive of WinFsp's, carries the device's tag as its label. Other drives are
// left alone: an empty disc drive or a lost network drive answers slowly.
#[cfg(windows)]
pub(crate) fn shares_root() -> Option<String> {
    use windows_sys::Win32::Storage::FileSystem::{
        GetDriveTypeW, GetLogicalDrives, GetVolumeInformationW,
    };
    use windows_sys::Win32::System::WindowsProgramming::DRIVE_FIXED;

    // SAFETY: no arguments.
    let drives = unsafe { GetLogicalDrives() };
    (0..26u8)
        .filter(|letter| drives & (1 << letter) != 0)
        .map(|letter| format!("{}:\\", char::from(b'A' + letter)))
        .find(|root| {
            let wide = crate::service::wide(root);
            // SAFETY: `wide` is NUL-terminated.
            let kind = unsafe { GetDriveTypeW(wide.as_ptr()) };
            if kind != DRIVE_FIXED {
                return false;
            }
            let mut label = [0u16; 261];
            // SAFETY: `label` holds its length in characters; the other outputs are not asked for.
            let read = unsafe {
                GetVolumeInformationW(
                    wide.as_ptr(),
                    label.as_mut_ptr(),
                    label.len() as u32,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    0,
                )
            };
            let length = label
                .iter()
                .position(|&unit| unit == 0)
                .unwrap_or(label.len());
            read != 0 && String::from_utf16_lossy(&label[..length]) == crate::share::TAG
        })
}

#[cfg(unix)]
fn hostname() -> io::Result<String> {
    let mut name = [0 as libc::c_char; 256];
    // SAFETY: the buffer holds `name.len()` bytes, and the last one stays NUL.
    if unsafe { libc::gethostname(name.as_mut_ptr(), name.len() - 1) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the name is NUL-terminated within its buffer.
    Ok(unsafe { CStr::from_ptr(name.as_ptr()) }
        .to_string_lossy()
        .into_owned())
}

#[cfg(unix)]
fn kernel() -> io::Result<String> {
    // SAFETY: `utsname` is plain data, which `uname` fills in.
    let mut system: libc::utsname = unsafe { std::mem::zeroed() };
    // SAFETY: `system` is a valid utsname.
    if unsafe { libc::uname(&mut system) } != 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: the release is NUL-terminated within its buffer.
    Ok(unsafe { CStr::from_ptr(system.release.as_ptr()) }
        .to_string_lossy()
        .into_owned())
}

#[cfg(target_os = "linux")]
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
#[cfg(unix)]
pub fn addresses() -> io::Result<Vec<Address>> {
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

#[cfg(windows)]
fn hostname() -> io::Result<String> {
    use windows_sys::Win32::System::SystemInformation::{
        ComputerNameDnsHostname, GetComputerNameExW,
    };
    let mut name = [0u16; 256];
    let mut length = name.len() as u32;
    // SAFETY: `name` holds `length` characters.
    if unsafe { GetComputerNameExW(ComputerNameDnsHostname, name.as_mut_ptr(), &mut length) } == 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(String::from_utf16_lossy(&name[..length as usize]))
}

// The version Windows keeps in the registry, as Microsoft's own tools show it: 10.0.26100.4349.
#[cfg(windows)]
fn kernel() -> io::Result<String> {
    let number = |name| version_value(name).and_then(|value| value.number());
    Ok(format!(
        "{}.{}.{}.{}",
        number("CurrentMajorVersionNumber")?,
        number("CurrentMinorVersionNumber")?,
        version_value("CurrentBuildNumber")?.text()?,
        number("UBR")?
    ))
}

#[cfg(windows)]
pub fn windows_build() -> Option<u32> {
    version_value("CurrentBuildNumber")
        .and_then(|value| value.text())
        .ok()?
        .parse()
        .ok()
}

// Windows 11 still names itself Windows 10 in ProductName; its builds start at 22000.
#[cfg(windows)]
fn operating_system() -> String {
    let text = |name| version_value(name).and_then(|value| value.text()).ok();
    let Some(product) = text("ProductName") else {
        return "Windows".to_string();
    };
    let build = windows_build().unwrap_or(0);
    let product = if build >= 22000 {
        product.replacen("Windows 10", "Windows 11", 1)
    } else {
        product
    };
    match text("DisplayVersion") {
        Some(version) => format!("{product} {version}"),
        None => product,
    }
}

#[cfg(windows)]
enum RegistryValue {
    Text(String),
    Number(u32),
}

#[cfg(windows)]
impl RegistryValue {
    fn text(self) -> io::Result<String> {
        match self {
            RegistryValue::Text(text) => Ok(text),
            RegistryValue::Number(number) => Ok(number.to_string()),
        }
    }

    fn number(self) -> io::Result<u32> {
        match self {
            RegistryValue::Number(number) => Ok(number),
            RegistryValue::Text(_) => Err(io::ErrorKind::InvalidData.into()),
        }
    }
}

#[cfg(windows)]
fn version_value(name: &str) -> io::Result<RegistryValue> {
    use windows_sys::Win32::System::Registry::{
        HKEY_LOCAL_MACHINE, REG_DWORD, RRF_RT_REG_DWORD, RRF_RT_REG_SZ, RegGetValueW,
    };
    let key = crate::service::wide(r"SOFTWARE\Microsoft\Windows NT\CurrentVersion");
    let name = crate::service::wide(name);
    let mut kind = 0;
    let mut buffer = [0u16; 256];
    let mut size = std::mem::size_of_val(&buffer) as u32;
    // SAFETY: `buffer` holds `size` bytes, and the strings are NUL-terminated.
    let result = unsafe {
        RegGetValueW(
            HKEY_LOCAL_MACHINE,
            key.as_ptr(),
            name.as_ptr(),
            RRF_RT_REG_SZ | RRF_RT_REG_DWORD,
            &mut kind,
            buffer.as_mut_ptr().cast(),
            &mut size,
        )
    };
    if result != 0 {
        return Err(io::Error::from_raw_os_error(result as i32));
    }
    if kind == REG_DWORD {
        return Ok(RegistryValue::Number(
            u32::from(buffer[0]) | u32::from(buffer[1]) << 16,
        ));
    }
    let characters = (size as usize / 2).saturating_sub(1);
    Ok(RegistryValue::Text(String::from_utf16_lossy(
        &buffer[..characters],
    )))
}

// Unicast addresses of every adapter but loopback, without IPv6 link-local ones, named as Windows shows them.
#[cfg(windows)]
pub fn addresses() -> io::Result<Vec<Address>> {
    use windows_sys::Win32::Foundation::{ERROR_BUFFER_OVERFLOW, NO_ERROR};
    use windows_sys::Win32::NetworkManagement::IpHelper::{
        GAA_FLAG_SKIP_ANYCAST, GAA_FLAG_SKIP_DNS_SERVER, GAA_FLAG_SKIP_MULTICAST,
        GetAdaptersAddresses, IF_TYPE_SOFTWARE_LOOPBACK, IP_ADAPTER_ADDRESSES_LH,
    };
    use windows_sys::Win32::Networking::WinSock::{
        AF_INET, AF_INET6, AF_UNSPEC, SOCKADDR_IN, SOCKADDR_IN6,
    };

    let flags = GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST | GAA_FLAG_SKIP_DNS_SERVER;
    let mut size: u32 = 16 * 1024;
    let mut buffer: Vec<u64>;
    loop {
        // u64 elements keep the list aligned for its structures.
        buffer = vec![0u64; (size as usize).div_ceil(8)];
        // SAFETY: `buffer` holds at least `size` bytes.
        let result = unsafe {
            GetAdaptersAddresses(
                u32::from(AF_UNSPEC),
                flags,
                std::ptr::null(),
                buffer.as_mut_ptr().cast(),
                &mut size,
            )
        };
        match result {
            NO_ERROR => break,
            ERROR_BUFFER_OVERFLOW => continue,
            error => return Err(io::Error::from_raw_os_error(error as i32)),
        }
    }
    let mut addresses = Vec::new();
    let mut adapter = buffer.as_ptr().cast::<IP_ADAPTER_ADDRESSES_LH>();
    while !adapter.is_null() {
        // SAFETY: every adapter and address in the list stays valid while `buffer` lives.
        let current = unsafe { &*adapter };
        adapter = current.Next;
        if current.IfType == IF_TYPE_SOFTWARE_LOOPBACK {
            continue;
        }
        // SAFETY: the friendly name is a NUL-terminated string.
        let name = unsafe { wide_string(current.FriendlyName) };
        let mut unicast = current.FirstUnicastAddress;
        while !unicast.is_null() {
            // SAFETY: as above; the socket address's family says which structure it is.
            let (entry, address) = unsafe {
                let entry = &*unicast;
                let socket = entry.Address.lpSockaddr;
                let address = match (*socket).sa_family {
                    AF_INET => {
                        let ipv4 = &*socket.cast::<SOCKADDR_IN>();
                        Some(Ipv4Addr::from(u32::from_be(ipv4.sin_addr.S_un.S_addr)).to_string())
                    }
                    AF_INET6 => {
                        let ipv6 =
                            Ipv6Addr::from((*socket.cast::<SOCKADDR_IN6>()).sin6_addr.u.Byte);
                        (!ipv6.is_unicast_link_local()).then(|| ipv6.to_string())
                    }
                    _ => None,
                };
                (entry, address)
            };
            unicast = entry.Next;
            if let Some(address) = address {
                addresses.push(Address {
                    interface: name.clone(),
                    address,
                });
            }
        }
    }
    Ok(addresses)
}

// SAFETY: `text` is null or a NUL-terminated UTF-16 string.
#[cfg(windows)]
unsafe fn wide_string(text: *const u16) -> String {
    if text.is_null() {
        return String::new();
    }
    let mut length = 0;
    // SAFETY: the string ends with a NUL, which stops the count.
    while unsafe { *text.add(length) } != 0 {
        length += 1;
    }
    // SAFETY: `length` characters precede the NUL.
    String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(text, length) })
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
        let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
        assert!(info.time.nanoseconds < 1_000_000_000);
        assert!((now.as_secs() as i64 - info.time.seconds).abs() <= 1);
    }
}
