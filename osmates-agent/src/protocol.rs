use std::io::{self, Read, Write};

use serde::Deserialize;
use serde_json::{Value, json};

// Only root can bind vsock ports below 1024, so a connection here reaches a root process.
#[cfg(unix)]
pub const PORT: u32 = 1023;

pub const VERSIONS: [u32; 1] = [1];

pub const MAX_MESSAGE: usize = 1 << 20;

pub fn read_message(reader: &mut impl Read) -> io::Result<Option<Vec<u8>>> {
    let mut header = [0u8; 4];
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
    let length = u32::from_be_bytes(header) as usize;
    if length == 0 || length > MAX_MESSAGE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("a message of {length} bytes is outside 1...{MAX_MESSAGE}"),
        ));
    }
    let mut message = vec![0u8; length];
    reader.read_exact(&mut message)?;
    Ok(Some(message))
}

pub fn write_message(writer: &mut impl Write, message: &[u8]) -> io::Result<()> {
    if message.is_empty() || message.len() > MAX_MESSAGE {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!(
                "a message of {} bytes is outside 1...{MAX_MESSAGE}",
                message.len()
            ),
        ));
    }
    let length = u32::try_from(message.len()).expect("MAX_MESSAGE fits in 32 bits");
    let mut frame = Vec::with_capacity(4 + message.len());
    frame.extend_from_slice(&length.to_be_bytes());
    frame.extend_from_slice(message);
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

    #[test]
    fn messages_round_trip() {
        let mut buffer = Vec::new();
        write_message(&mut buffer, b"{}").unwrap();
        write_message(&mut buffer, b"[1]").unwrap();
        assert_eq!(&buffer[..4], &[0, 0, 0, 2]);

        let mut reader = buffer.as_slice();
        assert_eq!(read_message(&mut reader).unwrap().unwrap(), b"{}");
        assert_eq!(read_message(&mut reader).unwrap().unwrap(), b"[1]");
        assert!(read_message(&mut reader).unwrap().is_none());
    }

    #[test]
    fn oversized_and_empty_messages_are_refused() {
        let header = ((MAX_MESSAGE + 1) as u32).to_be_bytes();
        let error = read_message(&mut header.as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let error = read_message(&mut [0u8, 0, 0, 0].as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidData);

        let error = write_message(&mut Vec::new(), &vec![b' '; MAX_MESSAGE + 1]).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::InvalidInput);
    }

    #[test]
    fn a_message_cut_short_is_an_error() {
        let error = read_message(&mut [0u8, 0, 0, 5, b'{'].as_slice()).unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
    }

    #[test]
    fn errors_carry_their_data() {
        let error = RpcError::system(
            "cannot open /x",
            &io::Error::from_raw_os_error(libc::ENOENT),
        );
        let message: Value = serde_json::from_slice(&response(&json!(7), &Err(error))).unwrap();
        assert_eq!(message["id"], 7);
        assert_eq!(message["error"]["code"], RpcError::SYSTEM_ERROR);
        assert_eq!(message["error"]["data"]["errno"], libc::ENOENT);
    }
}
