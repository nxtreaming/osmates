// The Mac's credential authority in the guest's trust (ADR-0160 point 7): its DER with `{approve}` installs it, replacing
// the one OSMates set before, and no bytes remove it. Windows takes it in the local machine's Root store, Linux in its
// distribution's anchors, and macOS as a file whose trust an administrator approves only when the person asks. Each
// system also gets the PEM at a fixed path, for programs with a trust list of their own.

#[cfg(any(target_os = "linux", all(test, unix)))]
mod linux;
#[cfg(any(target_os = "macos", all(test, unix)))]
mod macos;
#[cfg(windows)]
mod windows;

#[cfg(unix)]
use std::fs;
#[cfg(unix)]
use std::io;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
#[cfg(unix)]
use std::path::Path;

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;

// An authority's certificate is far smaller; the bound keeps a wrong request from writing much.
pub const MAX_CERTIFICATE: usize = 16 * 1024;

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Params {
    // On macOS, ask an administrator in the console user's session to trust the authority.
    #[serde(default)]
    pub approve: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum State {
    Trusted,
    // A macOS guest holds the file and waits for an administrator.
    #[cfg_attr(not(any(target_os = "macos", all(test, unix))), expect(dead_code))]
    AwaitingApproval,
    Removed,
}

#[derive(Debug, PartialEq, Serialize)]
pub struct Answer {
    pub state: State,
}

pub fn set(params: Params, data: &[u8]) -> Result<Answer, RpcError> {
    let state = if data.is_empty() {
        if params.approve {
            return Err(RpcError::invalid_params(
                "approve goes with the authority's certificate",
            ));
        }
        remove()?
    } else {
        check_certificate(data)?;
        install(data, params.approve)?
    };
    Ok(Answer { state })
}

#[cfg(target_os = "linux")]
fn install(der: &[u8], _approve: bool) -> Result<State, RpcError> {
    linux::system().install(der)
}

#[cfg(target_os = "linux")]
fn remove() -> Result<State, RpcError> {
    linux::system().remove()
}

#[cfg(target_os = "macos")]
fn install(der: &[u8], approve: bool) -> Result<State, RpcError> {
    macos::system().install(der, approve)
}

#[cfg(target_os = "macos")]
fn remove() -> Result<State, RpcError> {
    macos::system().remove()
}

#[cfg(windows)]
fn install(der: &[u8], _approve: bool) -> Result<State, RpcError> {
    windows::install(der, windows::NAME)
}

#[cfg(windows)]
fn remove() -> Result<State, RpcError> {
    windows::remove(windows::NAME)
}

// One DER SEQUENCE, its length in the shortest form, filling the bytes: what a certificate is on the outside.
pub fn check_certificate(der: &[u8]) -> Result<(), RpcError> {
    if der.len() > MAX_CERTIFICATE {
        return Err(RpcError::invalid_params(format!(
            "the certificate must be at most {MAX_CERTIFICATE} bytes"
        )));
    }
    let not_one = || RpcError::invalid_params("the bytes are not one DER certificate");
    if der.first() != Some(&0x30) {
        return Err(not_one());
    }
    let (length, header) = match *der.get(1).ok_or_else(not_one)? {
        short @ 0..=0x7F => (usize::from(short), 2),
        0x81 => match der.get(2) {
            Some(&long) if long >= 0x80 => (usize::from(long), 3),
            _ => return Err(not_one()),
        },
        0x82 => match (der.get(2), der.get(3)) {
            (Some(&high), Some(&low)) if high != 0 => {
                (usize::from(high) << 8 | usize::from(low), 4)
            }
            _ => return Err(not_one()),
        },
        _ => return Err(not_one()),
    };
    if header + length != der.len() {
        return Err(not_one());
    }
    Ok(())
}

// RFC 7468's textual encoding, which every trust tool reads.
pub fn pem(der: &[u8]) -> String {
    let encoded = base64(der);
    let mut text = String::from("-----BEGIN CERTIFICATE-----\n");
    for line in encoded.as_bytes().chunks(64) {
        text.push_str(std::str::from_utf8(line).expect("base64 is ASCII"));
        text.push('\n');
    }
    text.push_str("-----END CERTIFICATE-----\n");
    text
}

// The DER of the first certificate in a PEM file this agent wrote.
#[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
pub fn der_of_pem(text: &str) -> Option<Vec<u8>> {
    let body = text
        .split_once("-----BEGIN CERTIFICATE-----")?
        .1
        .split_once("-----END CERTIFICATE-----")?
        .0;
    let encoded: String = body.chars().filter(|c| !c.is_ascii_whitespace()).collect();
    from_base64(&encoded)
}

const ALPHABET: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";

// RFC 4648 4, with padding.
fn base64(bytes: &[u8]) -> String {
    let mut text = String::with_capacity(bytes.len().div_ceil(3) * 4);
    for group in bytes.chunks(3) {
        let value = group
            .iter()
            .enumerate()
            .fold(0u32, |value, (index, &byte)| {
                value | u32::from(byte) << (16 - 8 * index)
            });
        for index in 0..4 {
            if index <= group.len() {
                text.push(char::from(
                    ALPHABET[(value >> (18 - 6 * index)) as usize & 0x3F],
                ));
            } else {
                text.push('=');
            }
        }
    }
    text
}

fn from_base64(text: &str) -> Option<Vec<u8>> {
    if !text.len().is_multiple_of(4) {
        return None;
    }
    let mut bytes = Vec::with_capacity(text.len() / 4 * 3);
    let groups: Vec<&[u8]> = text.as_bytes().chunks(4).collect();
    for (number, group) in groups.iter().enumerate() {
        let padding = group.iter().rev().take_while(|&&c| c == b'=').count();
        if padding > 2 || (padding > 0 && number + 1 != groups.len()) {
            return None;
        }
        let mut value = 0u32;
        for (index, &c) in group[..4 - padding].iter().enumerate() {
            let digit = ALPHABET.iter().position(|&a| a == c)? as u32;
            value |= digit << (18 - 6 * index);
        }
        let count = 3 - padding;
        bytes.extend((0..count).map(|index| (value >> (16 - 8 * index)) as u8));
    }
    Some(bytes)
}

// Readable by every account, as a system's trust anchors are; the folder is made as needed.
#[cfg(unix)]
fn write_public(path: &Path, text: &str) -> io::Result<()> {
    if let Some(folder) = path.parent() {
        fs::create_dir_all(folder)?;
    }
    fs::write(path, text)?;
    fs::set_permissions(path, fs::Permissions::from_mode(0o644))
}

// True when there was a file.
#[cfg(unix)]
fn remove_file(path: &Path) -> io::Result<bool> {
    match fs::remove_file(path) {
        Ok(()) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // A P-256 authority as OSMates makes one: self-signed, a CA with path length 0.
    pub const AUTHORITY: &[u8] = include_bytes!("../../tests/fixtures/trust/authority.der");

    #[test]
    fn trust_set_refuses_unknown_fields() {
        let error = serde_json::from_value::<Params>(
            serde_json::json!({ "approve": true, "user": "root" }),
        )
        .unwrap_err();
        assert!(error.to_string().contains("unknown field"));
        let params: Params = serde_json::from_value(serde_json::json!({})).unwrap();
        assert!(!params.approve);
    }

    #[test]
    fn trust_set_refuses_what_is_not_a_certificate() {
        check_certificate(AUTHORITY).unwrap();
        for bytes in [
            &b"not a certificate"[..],
            &[0x30],
            &[0x30, 0x03, 0x02, 0x01],
            &[0x30, 0x01, 0x05, 0x00],
            &[0x30, 0x81, 0x01, 0x00],
            &[0x30, 0x82, 0x00, 0x01, 0x00],
            &[0x30, 0x83, 0x00, 0x00, 0x01, 0x00],
            &[0x31, 0x00],
        ] {
            let error = check_certificate(bytes).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS, "{bytes:?}");
        }
        let mut long = vec![0x30, 0x82, 0x40, 0x01];
        long.resize(4 + 0x4001, 0);
        assert!(
            check_certificate(&long)
                .unwrap_err()
                .message
                .contains("16384")
        );
        let mut extra = AUTHORITY.to_vec();
        extra.push(0);
        assert!(check_certificate(&extra).is_err());
    }

    #[test]
    fn approve_needs_a_certificate() {
        let error = set(Params { approve: true }, &[]).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
    }

    #[test]
    fn pem_round_trips_in_lines_of_64() {
        let text = pem(AUTHORITY);
        assert!(text.starts_with("-----BEGIN CERTIFICATE-----\n"));
        assert!(text.ends_with("\n-----END CERTIFICATE-----\n"));
        assert!(text.lines().all(|line| line.len() <= 64));
        assert_eq!(der_of_pem(&text).as_deref(), Some(AUTHORITY));
        for bytes in [&b""[..], b"f", b"fo", b"foo", b"foob", b"fooba", b"foobar"] {
            assert_eq!(from_base64(&base64(bytes)).as_deref(), Some(bytes));
        }
        assert_eq!(base64(b"foobar"), "Zm9vYmFy");
        assert_eq!(base64(b"fo"), "Zm8=");
        assert_eq!(from_base64("Zm=v"), None);
        assert_eq!(from_base64("Zm8"), None);
    }
}
