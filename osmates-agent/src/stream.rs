// Offsets let a request sent again read or take each byte once (ADR-0071, ADR-0084).
use std::collections::VecDeque;

use serde_json::json;

use crate::protocol::RpcError;

// A stream's bytes from `start`, the first offset the host has not passed yet.
#[derive(Default)]
pub struct Held {
    start: u64,
    bytes: VecDeque<u8>,
    pub ended: bool,
}

impl Held {
    pub fn len(&self) -> usize {
        self.bytes.len()
    }

    pub fn push(&mut self, data: &[u8]) {
        self.bytes.extend(data);
    }

    // Lets go of the bytes before `offset`, and says whether it let go of any.
    pub fn seek(&mut self, offset: u64) -> Result<bool, RpcError> {
        if offset < self.start {
            return Err(RpcError {
                code: RpcError::DISCARDED,
                message: format!("the output before {} was discarded", self.start),
                data: Some(json!({ "available": self.start })),
            });
        }
        let produced = self.start + self.bytes.len() as u64;
        if offset > produced {
            return Err(RpcError::invalid_params(format!(
                "offset {offset} is beyond the {produced} bytes produced"
            )));
        }
        if offset == self.start {
            return Ok(false);
        }
        self.bytes.drain(..(offset - self.start) as usize);
        self.start = offset;
        Ok(true)
    }

    pub fn has_news(&self) -> bool {
        !self.bytes.is_empty() || self.ended
    }

    // Up to `count` bytes from the start, kept until the host reads past them, and whether they reach the end.
    pub fn peek(&mut self, count: usize) -> (Vec<u8>, bool) {
        let count = count.min(self.bytes.len());
        let data = self.bytes.make_contiguous()[..count].to_vec();
        (data, self.ended && count == self.bytes.len())
    }

    pub fn front(&mut self) -> &[u8] {
        self.bytes.make_contiguous()
    }
}

// Bytes the host sends at offsets, of which the queue takes what fits under its limit.
pub struct Queue {
    bytes: VecDeque<u8>,
    // The bytes it ever accepted, which is where the host's next request starts.
    taken: u64,
    limit: usize,
    pub busy: bool,
    pub closing: bool,
    pub broken: bool,
}

impl Queue {
    pub fn new(limit: usize) -> Queue {
        Queue {
            bytes: VecDeque::new(),
            taken: 0,
            limit,
            busy: false,
            closing: false,
            broken: false,
        }
    }

    pub fn taken(&self) -> u64 {
        self.taken
    }

    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
    }

    pub fn room(&self) -> usize {
        self.limit.saturating_sub(self.bytes.len())
    }

    pub fn fresh<'a>(&self, data: &'a [u8], offset: u64) -> Result<&'a [u8], RpcError> {
        if offset > self.taken {
            return Err(RpcError::invalid_params(format!(
                "offset {offset} is beyond the {} bytes taken",
                self.taken
            )));
        }
        let end = offset + data.len() as u64;
        if end <= self.taken {
            return Ok(&[]);
        }
        Ok(&data[(self.taken - offset) as usize..])
    }

    pub fn accept(&mut self, fresh: &[u8]) -> usize {
        let accepted = fresh.len().min(self.room());
        self.bytes.extend(&fresh[..accepted]);
        self.taken += accepted as u64;
        accepted
    }

    pub fn front(&mut self) -> &[u8] {
        self.bytes.make_contiguous()
    }

    pub fn consume(&mut self, count: usize) {
        self.bytes.drain(..count.min(self.bytes.len()));
    }

    pub fn clear(&mut self) {
        self.bytes = VecDeque::new();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn held_reads_at_offsets_and_lets_go_before() {
        let mut held = Held::default();
        held.push(b"abcdef");
        assert_eq!(held.peek(3), (b"abc".to_vec(), false));
        assert!(held.seek(2).unwrap());
        assert_eq!(held.peek(10), (b"cdef".to_vec(), false));
        held.ended = true;
        assert_eq!(held.peek(10), (b"cdef".to_vec(), true));
        assert_eq!(held.seek(1).unwrap_err().code, RpcError::DISCARDED);
        assert_eq!(held.seek(7).unwrap_err().code, RpcError::INVALID_PARAMS);
        assert!(!held.seek(2).unwrap());
    }

    #[test]
    fn queue_takes_each_byte_once_and_what_fits() {
        let mut queue = Queue::new(4);
        let fresh = queue.fresh(b"abc", 0).unwrap();
        assert_eq!(queue.accept(fresh), 3);
        let fresh = queue.fresh(b"abcdef", 0).unwrap();
        assert_eq!(fresh, b"def");
        assert_eq!(queue.accept(fresh), 1);
        assert_eq!((queue.taken(), queue.room()), (4, 0));
        assert_eq!(queue.front(), b"abcd");
        queue.consume(2);
        assert_eq!(queue.room(), 2);
        assert!(queue.fresh(b"x", 5).is_err());
        assert!(queue.fresh(b"ab", 1).unwrap().is_empty());
    }
}
