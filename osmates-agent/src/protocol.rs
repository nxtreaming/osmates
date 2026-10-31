use std::io::{self, Read, Write};

use serde::Deserialize;
use serde_json::{Value, json};

// Only root can bind vsock ports below 1024, so a connection here reaches a root process.
#[cfg(unix)]
pub const PORT: u32 = 1023;

// The account's set-up agent while a new macOS machine installs the agent (ADR-0080); ports below 1024 are root's.
#[cfg(target_os = "macos")]
pub const SETUP_PORT: u32 = 1024;
#[cfg(target_os = "macos")]
const _: () = assert!(SETUP_PORT >= 1024 && SETUP_PORT != PORT);

// The product string of the USB serial port the agent serves in Windows. It finds the port by it, whatever the
// port's vendor and product IDs are (ADR-0040, ADR-0057).
#[cfg(any(windows, test))]
pub const SERIAL_PORT_PRODUCT: &str = "OSMates Serial Port";

// The first of the COM ports whose bus-reported description is that string exactly; never another port.
#[cfg(any(windows, test))]
pub fn serial_port<P>(ports: impl IntoIterator<Item = (P, Option<String>)>) -> Option<P> {
    ports.into_iter().find_map(|(port, description)| {
        (description.as_deref() == Some(SERIAL_PORT_PRODUCT)).then_some(port)
    })
}

#[cfg(not(feature = "other-protocol"))]
pub const VERSIONS: [u32; 1] = [2];
// For `make integration` only: an agent the host has to replace without a protocol in common (ADR-0040).
#[cfg(feature = "other-protocol")]
pub const VERSIONS: [u32; 1] = [1];

// For `make update-variant` only: an agent whose executable, and so whose build, differs from this one's (ADR-0093).
// `main` reads it, since a linker drops a static nothing reads, as Windows' does even with #[used].
#[cfg(feature = "build-variant")]
pub static BUILD_VARIANT: [u8; 13] = *b"build-variant";

// A message's JSON and the bytes it carries, each at most this long.
pub const MAX_MESSAGE: usize = 1 << 20;

// A JSON-RPC object, and the bytes of a file or a stream that go with it. The bytes stay out of the JSON, which
// would need a third more room for them and time to encode them.
#[derive(Debug, Default, PartialEq)]
pub struct Message {
    pub json: Vec<u8>,
    pub data: Vec<u8>,
}

// On the wire: the JSON's length and the bytes' length as big-endian 32-bit numbers, the JSON, the bytes.
pub fn read_message(reader: &mut impl Read) -> io::Result<Option<Message>> {
    read_message_within(reader, MAX_MESSAGE, MAX_MESSAGE)
}

// Both lengths are checked from the header before anything is allocated, so a local caller's frame takes no more than
// its limits (ADR-0131).
pub fn read_message_within(
    reader: &mut impl Read,
    max_json: usize,
    max_data: usize,
) -> io::Result<Option<Message>> {
    let mut header = [0u8; 8];
    let first = loop {
        match reader.read(&mut header[..1]) {
            Ok(count) => break count,
            Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
            Err(error) => return Err(error),
        }
    };
    if first == 0 {
        return Ok(None);
    }
    reader.read_exact(&mut header[1..])?;
    let json = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
    let data = u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
    if json == 0 || json > max_json || data > max_data {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!(
                "a message of {json} and {data} bytes is outside 1...{max_json} and 0...{max_data}"
            ),
        ));
    }
    let mut message = Message {
        json: vec![0u8; json],
        data: vec![0u8; data],
    };
    reader.read_exact(&mut message.json)?;
    reader.read_exact(&mut message.data)?;
    Ok(Some(message))
}

pub fn write_message(writer: &mut impl Write, json: &[u8], data: &[u8]) -> io::Result<()> {
    if json.is_empty() || json.len() > MAX_MESSAGE || data.len() > MAX_MESSAGE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "a message of {} and {} bytes is outside 1...{MAX_MESSAGE} and 0...{MAX_MESSAGE}",
                json.len(),
                data.len()
            ),
        ));
    }
    let mut frame = Vec::with_capacity(8 + json.len() + data.len());
    frame.extend_from_slice(&(json.len() as u32).to_be_bytes());
    frame.extend_from_slice(&(data.len() as u32).to_be_bytes());
    frame.extend_from_slice(json);
    frame.extend_from_slice(data);
    writer.write_all(&frame)?;
    writer.flush()
}

#[derive(Debug, Deserialize)]
pub struct Request {
    pub jsonrpc: String,
    #[serde(default)]
    pub id: Option<Value>,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

#[derive(Debug, Clone, PartialEq)]
pub struct RpcError {
    pub code: i64,
    pub message: String,
    pub data: Option<Value>,
}

impl RpcError {
    pub const PARSE_ERROR: i64 = -32700;
    pub const INVALID_REQUEST: i64 = -32600;
    pub const METHOD_NOT_FOUND: i64 = -32601;
    pub const INVALID_PARAMS: i64 = -32602;
    pub const INTERNAL_ERROR: i64 = -32603;
    pub const SYSTEM_ERROR: i64 = -32000;
    pub const HELLO_REQUIRED: i64 = -32001;
    pub const UNSUPPORTED_VERSION: i64 = -32002;
    pub const BUSY: i64 = -32003;
    pub const NO_SUCH_PROCESS: i64 = -32004;
    pub const DISCARDED: i64 = -32005;
    pub const INPUT_CLOSED: i64 = -32006;
    pub const UNAVAILABLE: i64 = -32007;
    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub const NOT_SIGNED_IN: i64 = -32008;
    #[cfg_attr(not(windows), expect(dead_code))]
    pub const CLIPBOARD_CHANGED: i64 = -32009;
    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub const STALE: i64 = -32010;
    #[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
    pub const PERMISSION: i64 = -32011;
    pub const CONNECT_FAILED: i64 = -32012;
    pub const NO_SUCH_TUNNEL: i64 = -32013;

    pub fn new(code: i64, message: impl Into<String>) -> Self {
        RpcError {
            code,
            message: message.into(),
            data: None,
        }
    }

    pub fn invalid_params(message: impl Into<String>) -> Self {
        RpcError::new(Self::INVALID_PARAMS, message)
    }

    pub fn unavailable(message: impl Into<String>) -> Self {
        RpcError::new(Self::UNAVAILABLE, message)
    }

    // The clipboard is no longer the one whose sequence a read names.
    #[cfg_attr(not(windows), expect(dead_code))]
    pub fn clipboard_changed(sequence: u64) -> Self {
        RpcError::new(
            Self::CLIPBOARD_CHANGED,
            format!("the clipboard changed since sequence {sequence}"),
        )
    }

    // Nobody is signed in at the screen, or `at_screen` is and not the account the request names.
    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub fn not_signed_in(at_screen: Option<&str>) -> Self {
        match at_screen {
            None => RpcError::new(Self::NOT_SIGNED_IN, "no one is signed in at the screen"),
            Some(user) => RpcError {
                code: Self::NOT_SIGNED_IN,
                message: format!("{user} is signed in at the screen"),
                data: Some(json!({ "user": user })),
            },
        }
    }

    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub fn screen_locked(user: &str) -> Self {
        RpcError {
            code: Self::NOT_SIGNED_IN,
            message: format!("{user}'s screen is locked"),
            data: Some(json!({ "user": user, "locked": true })),
        }
    }

    // A User Account Control prompt shows on the secure desktop, which no program of the user's can read (ADR-0058).
    #[cfg_attr(not(any(windows, test)), expect(dead_code))]
    pub fn prompt_shows(user: &str) -> Self {
        RpcError {
            code: Self::NOT_SIGNED_IN,
            message: "a User Account Control prompt shows, which no program of the user's can read"
                .to_string(),
            data: Some(json!({ "user": user, "prompt": "elevation" })),
        }
    }

    // macOS has not let the session helper use accessibility features; a person allows it in the guest (ADR-0081).
    #[cfg_attr(not(any(target_os = "macos", test)), expect(dead_code))]
    pub fn permission_missing() -> Self {
        RpcError {
            code: Self::PERMISSION,
            message: "macOS has not allowed OSMates Agent to use accessibility features"
                .to_string(),
            data: Some(json!({ "permission": "accessibility" })),
        }
    }

    // The ref names no element the session helper holds now.
    #[cfg_attr(target_os = "linux", expect(dead_code))]
    pub fn stale(reference: &str, reason: &str) -> Self {
        RpcError {
            code: Self::STALE,
            message: format!("element {reference} is stale: {reason}"),
            data: Some(json!({ "ref": reference, "reason": reason })),
        }
    }

    pub fn system(context: &str, error: &io::Error) -> Self {
        RpcError {
            code: Self::SYSTEM_ERROR,
            message: format!("{context}: {error}"),
            data: error.raw_os_error().map(|errno| json!({ "errno": errno })),
        }
    }

    fn to_json(&self) -> Value {
        let mut error = json!({ "code": self.code, "message": self.message });
        if let Some(data) = &self.data {
            error["data"] = data.clone();
        }
        error
    }
}

impl From<serde_json::Error> for RpcError {
    fn from(error: serde_json::Error) -> Self {
        RpcError::invalid_params(error.to_string())
    }
}

pub fn response(id: &Value, outcome: &Result<Value, RpcError>) -> Vec<u8> {
    let message = match outcome {
        Ok(result) => json!({ "jsonrpc": "2.0", "id": id, "result": result }),
        Err(error) => json!({ "jsonrpc": "2.0", "id": id, "error": error.to_json() }),
    };
    serde_json::to_vec(&message).expect("a JSON value always serialises")
}

#[cfg(test)]
mod tests {
    use super::*;

    // A COM port interface of Windows on a USB device's first interface, with the device's IDs in it.
    fn com_port(ids: &str) -> String {
        format!(r"\\?\USB#{ids}&MI_00#7&2a3b4c5d&0&0000#{{86e0d1e0-8089-11d0-9ce4-08003e301f73}}")
    }

    #[test]
    fn finds_the_serial_port_by_its_product_string() {
        let moved = com_port("VID_ABCD&PID_1234");
        let ports = vec![
            (
                r"\\?\ACPI#PNP0501#1#{86e0d1e0-8089-11d0-9ce4-08003e301f73}".to_string(),
                Some("Communications Port".to_string()),
            ),
            (
                com_port("VID_1209&PID_0005"),
                Some("USB Serial Device".to_string()),
            ),
            (moved.clone(), Some(SERIAL_PORT_PRODUCT.to_string())),
        ];
        assert_eq!(serial_port(ports), Some(moved));
    }

    #[test]
    fn takes_no_other_port() {
        for description in [
            Some("osmates serial port"),
            Some("OSMates Serial Port "),
            Some("OSMates"),
            Some(""),
            None,
        ] {
            let ports = vec![(
                com_port("VID_1209&PID_0005"),
                description.map(str::to_string),
            )];
            assert_eq!(serial_port(ports), None, "{description:?}");
        }
    }

    #[test]
    fn messages_round_trip() {
        let mut buffer = Vec::new();
        write_message(&mut buffer, b"{}", b"").unwrap();
        write_message(&mut buffer, b"[1]", &[0, 255, 7]).unwrap();
        assert_eq!(&buffer[..8], &[0, 0, 0, 2, 0, 0, 0, 0]);

        let mut reader = buffer.as_slice();
        let first = read_message(&mut reader).unwrap().unwrap();
        assert_eq!((first.json.as_slice(), first.data.len()), (&b"{}"[..], 0));
        let second = read_message(&mut reader).unwrap().unwrap();
        assert_eq!(second.json, b"[1]");
        assert_eq!(second.data, [0, 255, 7]);
        assert!(read_message(&mut reader).unwrap().is_none());
    }

    #[test]
    fn oversized_and_empty_messages_are_refused() {
        let too_long = ((MAX_MESSAGE + 1) as u32).to_be_bytes();
        let header = [too_long, [0; 4]].concat();
        let error = read_message(&mut header.as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let header = [[0, 0, 0, 2], too_long].concat();
        let error = read_message(&mut header.as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let error = read_message(&mut [0u8; 8].as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let long = vec![b' '; MAX_MESSAGE + 1];
        let error = write_message(&mut Vec::new(), &long, b"").unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
        let error = write_message(&mut Vec::new(), b"{}", &long).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }

    // A reader that fails once asked for more than the header, so the refusal cannot come from a read of the body.
    struct HeaderOnly<'a>(&'a [u8]);

    impl Read for HeaderOnly<'_> {
        fn read(&mut self, buffer: &mut [u8]) -> io::Result<usize> {
            if self.0.is_empty() {
                panic!("the body was read");
            }
            let count = buffer.len().min(self.0.len());
            buffer[..count].copy_from_slice(&self.0[..count]);
            self.0 = &self.0[count..];
            Ok(count)
        }
    }

    #[test]
    fn read_message_within_refuses_a_large_header_before_allocating() {
        for (json, data) in [(16 * 1024 + 1, 0u32), (2, 1), (u32::MAX, 0), (2, u32::MAX)] {
            let header = [json.to_be_bytes(), data.to_be_bytes()].concat();
            let error = read_message_within(&mut HeaderOnly(&header), 16 * 1024, 0).unwrap_err();
            assert_eq!(error.kind(), io::ErrorKind::InvalidData, "{json} {data}");
        }
        let mut frame = Vec::new();
        write_message(&mut frame, b"{}", b"").unwrap();
        let message = read_message_within(&mut frame.as_slice(), 16 * 1024, 0)
            .unwrap()
            .unwrap();
        assert_eq!(message.json, b"{}");
    }

    #[test]
    fn a_message_cut_short_is_an_error() {
        let cut = [0u8, 0, 0, 5, 0, 0, 0, 0, b'{'];
        let error = read_message(&mut cut.as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);

        let cut = [0u8, 0, 0, 2, 0, 0, 0, 3, b'{', b'}', 1];
        let error = read_message(&mut cut.as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
    }

    #[test]
    fn errors_carry_their_data() {
        let error = RpcError::system("cannot open /x", &io::Error::from_raw_os_error(2));
        let message: Value = serde_json::from_slice(&response(&json!(7), &Err(error))).unwrap();
        assert_eq!(message["id"], 7);
        assert_eq!(message["error"]["code"], RpcError::SYSTEM_ERROR);
        assert_eq!(message["error"]["data"]["errno"], 2);

        let error = RpcError::not_signed_in(Some("dat"));
        let message: Value = serde_json::from_slice(&response(&json!(8), &Err(error))).unwrap();
        assert_eq!(message["error"]["code"], RpcError::NOT_SIGNED_IN);
        assert_eq!(message["error"]["data"], json!({ "user": "dat" }));
        let error = RpcError::not_signed_in(None);
        assert_eq!((error.code, error.data), (RpcError::NOT_SIGNED_IN, None));
        let error = RpcError::screen_locked("dat");
        let message: Value = serde_json::from_slice(&response(&json!(9), &Err(error))).unwrap();
        assert_eq!(message["error"]["code"], RpcError::NOT_SIGNED_IN);
        assert_eq!(message["error"]["message"], "dat's screen is locked");
        assert_eq!(
            message["error"]["data"],
            json!({ "user": "dat", "locked": true })
        );
        let error = RpcError::prompt_shows("dat");
        let message: Value = serde_json::from_slice(&response(&json!(10), &Err(error))).unwrap();
        assert_eq!(message["error"]["code"], RpcError::NOT_SIGNED_IN);
        assert_eq!(
            message["error"]["data"],
            json!({ "user": "dat", "prompt": "elevation" })
        );
        let error = RpcError::stale("kqzxw41", "it is gone");
        let message: Value = serde_json::from_slice(&response(&json!(11), &Err(error))).unwrap();
        assert_eq!(message["error"]["code"], -32010);
        assert_eq!(
            message["error"]["message"],
            "element kqzxw41 is stale: it is gone"
        );
        assert_eq!(
            message["error"]["data"],
            json!({ "ref": "kqzxw41", "reason": "it is gone" })
        );
        let error = RpcError::permission_missing();
        let message: Value = serde_json::from_slice(&response(&json!(12), &Err(error))).unwrap();
        assert_eq!(message["error"]["code"], -32011);
        assert_eq!(
            message["error"]["message"],
            "macOS has not allowed OSMates Agent to use accessibility features"
        );
        assert_eq!(
            message["error"]["data"],
            json!({ "permission": "accessibility" })
        );
    }
}
