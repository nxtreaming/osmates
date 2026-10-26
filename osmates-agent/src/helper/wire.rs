// The resident session helper's wire, the same over Windows' pipe and macOS's socket (ADR-0045, ADR-0081): frames of an
// 8-byte header, JSON and bytes; calls whose answers come in any order; bytes past one frame in frames of their own.

use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::protocol::{MAX_MESSAGE, RpcError};

#[cfg_attr(not(any(windows, test)), expect(dead_code))]
#[derive(Debug, Serialize, Deserialize)]
pub struct Reply {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<ReplyError>,
}

#[derive(Debug, Serialize, Deserialize)]
pub struct ReplyError {
    code: i64,
    message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    data: Option<Value>,
}

impl From<ReplyError> for RpcError {
    fn from(error: ReplyError) -> RpcError {
        RpcError {
            code: error.code,
            message: error.message,
            data: error.data,
        }
    }
}

impl From<&RpcError> for ReplyError {
    fn from(error: &RpcError) -> ReplyError {
        ReplyError {
            code: error.code,
            message: error.message.clone(),
            data: error.data.clone(),
        }
    }
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct Call {
    pub id: u64,
    pub method: String,
    #[serde(default)]
    pub params: Value,
    #[serde(default)]
    pub bytes: u64,
}

#[derive(Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct More {
    pub id: u64,
}

#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Answer {
    pub id: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<ReplyError>,
}

impl Answer {
    #[cfg_attr(all(windows, not(test)), expect(dead_code))]
    pub fn new(id: u64, outcome: &Result<Value, RpcError>) -> Answer {
        match outcome {
            Ok(result) => Answer {
                id,
                result: Some(result.clone()),
                error: None,
            },
            Err(error) => Answer {
                id,
                result: None,
                error: Some(error.into()),
            },
        }
    }

    #[cfg_attr(all(windows, not(test)), expect(dead_code))]
    pub fn outcome(self) -> Result<Value, RpcError> {
        match (self.result, self.error) {
            (_, Some(error)) => Err(error.into()),
            (Some(result), None) => Ok(result),
            (None, None) => Err(RpcError::new(
                RpcError::INTERNAL_ERROR,
                "the session helper sent no result",
            )),
        }
    }
}

pub fn header(json: &[u8], data: &[u8]) -> [u8; 8] {
    let mut header = [0u8; 8];
    header[..4].copy_from_slice(&(json.len() as u32).to_be_bytes());
    header[4..].copy_from_slice(&(data.len() as u32).to_be_bytes());
    header
}

// The JSON and bytes of each frame that carries a call.
pub fn call_frames<'a>(
    id: u64,
    method: &str,
    params: Value,
    data: &'a [u8],
) -> Vec<(Vec<u8>, &'a [u8])> {
    let call = Call {
        id,
        method: method.to_string(),
        params,
        bytes: data.len() as u64,
    };
    let first = serde_json::to_vec(&call).expect("a call always serialises");
    let more = serde_json::to_vec(&More { id }).expect("a frame always serialises");
    let mut chunks = data.chunks(MAX_MESSAGE);
    let mut frames = vec![(first, chunks.next().unwrap_or_default())];
    frames.extend(chunks.map(|chunk| (more.clone(), chunk)));
    frames
}

// A frame's JSON and bytes.
pub type Frame = (Vec<u8>, Vec<u8>);

// Bytes from the pipe or the socket, cut into frames.
#[derive(Default)]
pub struct Inbox {
    bytes: Vec<u8>,
}

impl Inbox {
    pub fn push(&mut self, bytes: &[u8]) {
        self.bytes.extend_from_slice(bytes);
    }

    pub fn next(&mut self) -> Result<Option<Frame>, String> {
        let Some(header) = self.bytes.get(..8) else {
            return Ok(None);
        };
        let json = u32::from_be_bytes([header[0], header[1], header[2], header[3]]) as usize;
        let data = u32::from_be_bytes([header[4], header[5], header[6], header[7]]) as usize;
        if json == 0 || json > MAX_MESSAGE || data > MAX_MESSAGE {
            return Err(format!("a frame of {json} and {data} bytes"));
        }
        if self.bytes.len() < 8 + json + data {
            return Ok(None);
        }
        let frame: Vec<u8> = self.bytes.drain(..8 + json + data).collect();
        Ok(Some((
            frame[8..8 + json].to_vec(),
            frame[8 + json..].to_vec(),
        )))
    }
}

// A call and all its bytes.
pub type Whole = (Call, Vec<u8>);

// Frames put together into calls with all their bytes.
#[derive(Default)]
pub struct Calls {
    open: Option<Whole>,
}

impl Calls {
    pub fn take(&mut self, json: &[u8], data: Vec<u8>) -> Result<Option<Whole>, String> {
        let (call, bytes) = match self.open.take() {
            Some((call, mut bytes)) => {
                let more: More = serde_json::from_slice(json).map_err(|error| error.to_string())?;
                if more.id != call.id {
                    return Err(format!("bytes of call {} within call {}", more.id, call.id));
                }
                bytes.extend_from_slice(&data);
                (call, bytes)
            }
            None => (
                serde_json::from_slice(json).map_err(|error| error.to_string())?,
                data,
            ),
        };
        if bytes.len() as u64 > call.bytes || call.bytes > crate::clipboard::MAX_STAGE {
            return Err(format!("call {} has more bytes than it says", call.id));
        }
        if (bytes.len() as u64) < call.bytes {
            self.open = Some((call, bytes));
            return Ok(None);
        }
        Ok(Some((call, bytes)))
    }

    #[cfg_attr(not(any(windows, test)), expect(dead_code))]
    pub fn is_open(&self) -> bool {
        self.open.is_some()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // A call's bytes go in frames of at most MAX_MESSAGE, which the helper puts back together.
    #[test]
    fn a_call_crosses_the_pipe_in_frames() {
        let data: Vec<u8> = (0..MAX_MESSAGE * 2 + 5).map(|byte| byte as u8).collect();
        let frames = call_frames(3, "set", serde_json::json!({ "origin": "mac" }), &data);
        assert_eq!(
            frames
                .iter()
                .map(|(_, chunk)| chunk.len())
                .collect::<Vec<_>>(),
            [MAX_MESSAGE, MAX_MESSAGE, 5]
        );
        let mut inbox = Inbox::default();
        for (json, chunk) in &frames {
            inbox.push(&header(json, chunk));
            inbox.push(json);
            inbox.push(chunk);
        }
        let mut calls = Calls::default();
        let mut taken = Vec::new();
        while let Some((json, chunk)) = inbox.next().unwrap() {
            assert!(taken.is_empty());
            if let Some(call) = calls.take(&json, chunk).unwrap() {
                taken.push(call);
            } else {
                assert!(calls.is_open());
            }
        }
        let (call, bytes) = taken.pop().unwrap();
        assert_eq!(
            (call.id, call.method.as_str(), call.bytes),
            (3, "set", data.len() as u64)
        );
        assert_eq!(bytes, data);
        assert!(!calls.is_open());

        let frames = call_frames(4, "watch", serde_json::json!({ "waitMs": 10 }), &[]);
        assert_eq!(frames.len(), 1);
        let (call, bytes) = Calls::default()
            .take(&frames[0].0, Vec::new())
            .unwrap()
            .unwrap();
        assert_eq!((call.method.as_str(), bytes.len()), ("watch", 0));
    }

    // The helper answers a tree as one flat array, which the agent parses whatever its depth: serde_json stops at 128
    // nested levels, and the agent ends a helper whose answer it cannot parse.
    #[test]
    fn tree_and_act_cross_the_pipe_in_frames() {
        use crate::accessibility::walk::tests::{FakeSource, button, params, read, rect};
        use crate::accessibility::{Scope, TreeParams};

        let params_json =
            serde_json::json!({ "scope": "screen", "maxDepth": 100, "epoch": "0123456789abcdef" });
        let frames = call_frames(9, "tree", params_json.clone(), &[]);
        let (call, bytes) = Calls::default()
            .take(&frames[0].0, Vec::new())
            .unwrap()
            .unwrap();
        assert_eq!((call.id, call.method.as_str(), bytes.len()), (9, "tree", 0));
        let taken: TreeParams = serde_json::from_value(call.params).unwrap();
        assert_eq!((taken.scope, taken.max_depth), (Scope::Screen, 100));
        let act = serde_json::json!({ "ref": "kqzxw41", "action": "setValue", "value": "x", "epoch": "0123456789abcdef" });
        let frames = call_frames(10, "act", act, &[]);
        let (call, _) = Calls::default()
            .take(&frames[0].0, Vec::new())
            .unwrap()
            .unwrap();
        assert!(serde_json::from_value::<crate::accessibility::ActParams>(call.params).is_ok());

        let mut source = FakeSource::new(std::time::Instant::now());
        let mut parent = source.window(1, 10, "deep", rect(0, 0, 100, 100));
        for level in 0..150 {
            parent = source.add(Some(parent), button(&format!("{level}"), 10));
        }
        let mut refs = crate::accessibility::refs::Refs::new(1);
        let mut deep = params(Scope::Screen);
        deep.max_depth = 100;
        let tree = read(&mut source, &mut refs, &deep);
        let answer =
            serde_json::to_vec(&Answer::new(9, &Ok(serde_json::to_value(tree).unwrap()))).unwrap();
        let mut inbox = Inbox::default();
        inbox.push(&header(&answer, &[]));
        inbox.push(&answer);
        let (json, _) = inbox.next().unwrap().unwrap();
        let parsed: serde_json::Value = serde_json::from_slice(&json).unwrap();
        assert_eq!(parsed["result"]["elements"].as_array().unwrap().len(), 101);

        let nested = format!("{}{}", "[".repeat(150), "]".repeat(150));
        assert!(
            serde_json::from_str::<serde_json::Value>(&nested).is_err(),
            "a nested tree would not parse"
        );
    }

    #[test]
    fn refuses_frames_that_do_not_fit() {
        let mut inbox = Inbox::default();
        inbox.push(&[0, 0, 0, 0, 0, 0, 0, 0]);
        assert!(inbox.next().is_err());
        let mut inbox = Inbox::default();
        inbox.push(&[0, 0, 0, 2, 0, 0, 0, 1, b'{']);
        assert_eq!(inbox.next().unwrap(), None);

        let mut calls = Calls::default();
        let first =
            serde_json::to_vec(&serde_json::json!({ "id": 1, "method": "set", "bytes": 4 }))
                .unwrap();
        assert!(calls.take(&first, vec![1, 2]).unwrap().is_none());
        let other = serde_json::to_vec(&serde_json::json!({ "id": 2 })).unwrap();
        assert!(calls.take(&other, vec![3, 4]).is_err());
        let mut calls = Calls::default();
        assert!(calls.take(&first, vec![1, 2, 3, 4, 5]).is_err());
    }

    #[test]
    fn an_answer_carries_a_result_or_an_error() {
        let answered = Answer::new(5, &Ok(serde_json::json!({ "allowed": true })));
        let json = serde_json::to_value(&answered).unwrap();
        assert_eq!(
            json,
            serde_json::json!({ "id": 5, "result": { "allowed": true } })
        );
        let refused = Answer::new(6, &Err(RpcError::permission_missing()));
        let back: Answer = serde_json::from_value(serde_json::to_value(&refused).unwrap()).unwrap();
        let error = back.outcome().unwrap_err();
        assert_eq!(
            (error.code, error.data),
            (
                -32011,
                Some(serde_json::json!({ "permission": "accessibility" }))
            )
        );
        let empty: Answer = serde_json::from_value(serde_json::json!({ "id": 7 })).unwrap();
        assert_eq!(empty.outcome().unwrap_err().code, RpcError::INTERNAL_ERROR);
    }
}
