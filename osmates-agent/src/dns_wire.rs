// The DNS connection's frames and the DNS messages the agent forwards (ADR-0015, amended): queries from programs in
// the guest are read whole and refused past their bounds before they reach the host, and the host's answers are
// checked against the query they answer before a program gets them. Neither side is trusted with a length.

use std::collections::HashMap;

// An address of the loopback network that nothing else takes; systemd-resolved's own are 127.0.0.53 and 127.0.0.54.
pub const LISTEN: [u8; 4] = [127, 79, 83, 53];
pub const PORT: u16 = 53;

// A frame: its kind, a tag of the agent's and the body's length, then the body.
pub const HEADER: usize = 7;
pub const QUERY_UDP: u8 = 1;
pub const QUERY_TCP: u8 = 2;
pub const ANSWER: u8 = 3;
pub const DOMAINS: u8 = 4;

pub const MESSAGE_HEADER: usize = 12;
// A query holds one question and at most an OPT: far less than this.
pub const MAX_QUERY: usize = 4096;
pub const MAX_ANSWER: usize = 65535;
pub const MAX_DOMAINS: usize = 16;
pub const MAX_DOMAINS_BYTES: usize = 1024;
pub const MAX_IN_FLIGHT: usize = 64;
// RFC 1035 4.2.1 without EDNS, and RFC 9715's size with it.
pub const CLASSIC_UDP: usize = 512;
pub const MAX_UDP: usize = 1232;
const MAX_NAME: usize = 255;
const OPT: u16 = 41;

pub const FORMAT_ERROR: u8 = 1;
pub const SERVER_FAILURE: u8 = 2;
pub const NOT_IMPLEMENTED: u8 = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Transport {
    Udp,
    Tcp,
}

impl Transport {
    pub fn kind(self) -> u8 {
        match self {
            Transport::Udp => QUERY_UDP,
            Transport::Tcp => QUERY_TCP,
        }
    }
}

// A query the agent forwards: what its answer must repeat, and the most bytes the answer may take.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Query {
    pub id: u16,
    pub flags: u16,
    // The question section's bytes as the program sent them.
    pub question: Vec<u8>,
    pub limit: usize,
}

impl Query {
    pub fn opcode(&self) -> u8 {
        (self.flags >> 11 & 0x0F) as u8
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Refusal {
    // Nothing to answer: a message too short for its id, or a response.
    Dropped,
    // The agent's own answer to send back.
    Answer(Vec<u8>),
}

// One question, no answer or authority records, and at most an OPT whose options fit it (RFC 1035 4.1, RFC 6891 6);
// names uncompressed, as a query's are, within 255 octets. A query of another opcode gets NOTIMP, a malformed one
// FORMERR with its id.
pub fn check_query(bytes: &[u8], transport: Transport) -> Result<Query, Refusal> {
    if bytes.len() < 2 {
        return Err(Refusal::Dropped);
    }
    let id = u16::from_be_bytes([bytes[0], bytes[1]]);
    if bytes.len() < MESSAGE_HEADER {
        return Err(Refusal::Answer(header_only(id, 0, FORMAT_ERROR)));
    }
    let flags = u16::from_be_bytes([bytes[2], bytes[3]]);
    if flags & 0x8000 != 0 {
        return Err(Refusal::Dropped);
    }
    let formerr = || Refusal::Answer(header_only(id, flags, FORMAT_ERROR));
    if bytes.len() > MAX_QUERY {
        return Err(formerr());
    }
    if flags >> 11 & 0x0F != 0 {
        return Err(Refusal::Answer(header_only(id, flags, NOT_IMPLEMENTED)));
    }
    let counts = [4, 6, 8, 10].map(|at| u16::from_be_bytes([bytes[at], bytes[at + 1]]));
    if counts[0] != 1 || counts[1] != 0 || counts[2] != 0 || counts[3] > 1 {
        return Err(formerr());
    }
    let mut reader = Reader::new(bytes, MESSAGE_HEADER);
    reader.plain_name().map_err(|_| formerr())?;
    let kind = reader.u16().map_err(|_| formerr())?;
    let class = reader.u16().map_err(|_| formerr())?;
    let question = bytes[MESSAGE_HEADER..reader.at].to_vec();
    // The Mac's resolver answers the Internet class; zone transfers and the meta types are no stub's questions.
    if kind == 0 || kind == OPT {
        return Err(formerr());
    }
    if class != 1 || (251..=254).contains(&kind) {
        return Err(Refusal::Answer(header_only(id, flags, NOT_IMPLEMENTED)));
    }
    let mut offered = None;
    if counts[3] == 1 {
        if reader.take(1).map_err(|_| formerr())? != [0] {
            return Err(formerr());
        }
        let kind = reader.u16().map_err(|_| formerr())?;
        let payload = reader.u16().map_err(|_| formerr())?;
        reader.take(4).map_err(|_| formerr())?;
        let length = usize::from(reader.u16().map_err(|_| formerr())?);
        let data = reader.take(length).map_err(|_| formerr())?;
        if kind != OPT || !options_fit(data) {
            return Err(formerr());
        }
        offered = Some(usize::from(payload));
    }
    if reader.at != bytes.len() {
        return Err(formerr());
    }
    let limit = match (transport, offered) {
        (Transport::Tcp, _) => MAX_ANSWER,
        (Transport::Udp, None) => CLASSIC_UDP,
        (Transport::Udp, Some(offered)) => offered.clamp(CLASSIC_UDP, MAX_UDP),
    };
    Ok(Query {
        id,
        flags,
        question,
        limit,
    })
}

fn options_fit(mut data: &[u8]) -> bool {
    while !data.is_empty() {
        if data.len() < 4 {
            return false;
        }
        let length = usize::from(u16::from_be_bytes([data[2], data[3]]));
        if data.len() < 4 + length {
            return false;
        }
        data = &data[4 + length..];
    }
    true
}

// The host's answer to `query`: a response with its id and opcode, within its limit, whose records each fit the
// message with names that point only backwards. It repeats the question, or, for an error, may leave it out with
// every record (RFC 1035 4.1.1).
pub fn check_answer(query: &Query, bytes: &[u8]) -> Result<(), String> {
    if bytes.len() < MESSAGE_HEADER || bytes.len() > query.limit {
        return Err(format!(
            "an answer of {} bytes, outside {MESSAGE_HEADER}...{}",
            bytes.len(),
            query.limit
        ));
    }
    let id = u16::from_be_bytes([bytes[0], bytes[1]]);
    let flags = u16::from_be_bytes([bytes[2], bytes[3]]);
    if id != query.id || flags & 0x8000 == 0 || (flags >> 11 & 0x0F) as u8 != query.opcode() {
        return Err("an answer that is not the query's".into());
    }
    let counts =
        [4, 6, 8, 10].map(|at| usize::from(u16::from_be_bytes([bytes[at], bytes[at + 1]])));
    let records = counts[1] + counts[2] + counts[3];
    let at = match counts[0] {
        1 => {
            let end = MESSAGE_HEADER + query.question.len();
            if bytes.get(MESSAGE_HEADER..end) != Some(&query.question[..]) {
                return Err("an answer to another question".into());
            }
            end
        }
        0 if flags & 0x000F != 0 && records == 0 => MESSAGE_HEADER,
        _ => return Err("an answer with another question count".into()),
    };
    // Each record takes 11 octets at least.
    if records * 11 > bytes.len() - at {
        return Err("record counts past the answer's end".into());
    }
    let mut reader = Reader::new(bytes, at);
    let mut options = 0;
    for index in 0..records {
        reader.name().map_err(String::from)?;
        let kind = reader.u16().map_err(String::from)?;
        reader.take(6).map_err(String::from)?;
        let length = usize::from(reader.u16().map_err(String::from)?);
        reader.take(length).map_err(String::from)?;
        if kind == OPT {
            options += 1;
            if index < counts[1] + counts[2] || options > 1 {
                return Err("an OPT out of place".into());
            }
        }
    }
    if reader.at != bytes.len() {
        return Err("bytes past the answer's records".into());
    }
    Ok(())
}

// The agent's own answer, with the question, as when the host does not answer in time.
pub fn failure(query: &Query, code: u8) -> Vec<u8> {
    let mut bytes = header_only(query.id, query.flags, code);
    bytes[5] = 1;
    bytes.extend_from_slice(&query.question);
    bytes
}

// A response with the query's id, opcode and RD, recursion available, and nothing else.
fn header_only(id: u16, flags: u16, code: u8) -> Vec<u8> {
    let flags = 0x8000 | flags & 0x7900 | 0x0080 | u16::from(code);
    let mut bytes = vec![0u8; MESSAGE_HEADER];
    bytes[0..2].copy_from_slice(&id.to_be_bytes());
    bytes[2..4].copy_from_slice(&flags.to_be_bytes());
    bytes
}

struct Reader<'a> {
    bytes: &'a [u8],
    at: usize,
}

impl<'a> Reader<'a> {
    fn new(bytes: &'a [u8], at: usize) -> Reader<'a> {
        Reader { bytes, at }
    }

    fn take(&mut self, count: usize) -> Result<&'a [u8], &'static str> {
        let end = self
            .at
            .checked_add(count)
            .filter(|&end| end <= self.bytes.len())
            .ok_or("a field past the message's end")?;
        let taken = &self.bytes[self.at..end];
        self.at = end;
        Ok(taken)
    }

    fn u16(&mut self) -> Result<u16, &'static str> {
        let bytes = self.take(2)?;
        Ok(u16::from_be_bytes([bytes[0], bytes[1]]))
    }

    // Labels only, as a query's question and OPT are written.
    fn plain_name(&mut self) -> Result<(), &'static str> {
        let mut length = 1;
        loop {
            let label = usize::from(self.take(1)?[0]);
            if label == 0 {
                return Ok(());
            }
            if label > 63 {
                return Err("a label that is not one");
            }
            length += label + 1;
            if length > MAX_NAME {
                return Err("a name past 255 octets");
            }
            self.take(label)?;
        }
    }

    // A pointer goes back from itself, and each one after it further back, so that no name loops (RFC 1035 4.1.4).
    fn name(&mut self) -> Result<(), &'static str> {
        let mut cursor = self.at;
        let mut limit = self.at;
        let mut jumped = false;
        let mut length = 1;
        loop {
            let byte = *self
                .bytes
                .get(cursor)
                .ok_or("a name past the message's end")?;
            match byte & 0xC0 {
                0xC0 => {
                    let low = *self
                        .bytes
                        .get(cursor + 1)
                        .ok_or("a pointer past the message's end")?;
                    let target = usize::from(byte & 0x3F) << 8 | usize::from(low);
                    if target >= limit || target < MESSAGE_HEADER {
                        return Err("a pointer that does not point back");
                    }
                    if !jumped {
                        self.at = cursor + 2;
                        jumped = true;
                    }
                    limit = target;
                    cursor = target;
                }
                0x00 => {
                    if byte == 0 {
                        if !jumped {
                            self.at = cursor + 1;
                        }
                        return Ok(());
                    }
                    let end = cursor + 1 + usize::from(byte);
                    if end > self.bytes.len() {
                        return Err("a label past the message's end");
                    }
                    length += usize::from(byte) + 1;
                    if length > MAX_NAME {
                        return Err("a name past 255 octets");
                    }
                    cursor = end;
                }
                _ => return Err("a label that is not one"),
            }
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Frame {
    pub kind: u8,
    pub tag: u32,
    pub body: Vec<u8>,
}

pub fn frame(kind: u8, tag: u32, body: &[u8]) -> Vec<u8> {
    let length = u16::try_from(body.len()).expect("a frame's body fits its length");
    let mut bytes = Vec::with_capacity(HEADER + body.len());
    bytes.push(kind);
    bytes.extend_from_slice(&tag.to_be_bytes());
    bytes.extend_from_slice(&length.to_be_bytes());
    bytes.extend_from_slice(body);
    bytes
}

// The host's frames from the bytes as they arrive: answers of 12 bytes at least, and the Mac's search domains under
// tag 0 within their bound. A part of a frame waits for its rest; anything else ends the connection.
#[derive(Debug, Default)]
pub struct Inbox {
    partial: Vec<u8>,
}

impl Inbox {
    pub fn push(&mut self, bytes: &[u8]) -> Result<Vec<Frame>, String> {
        self.partial.extend_from_slice(bytes);
        let mut frames = Vec::new();
        let mut at = 0;
        while self.partial.len() - at >= HEADER {
            let header = &self.partial[at..at + HEADER];
            let kind = header[0];
            let tag = u32::from_be_bytes([header[1], header[2], header[3], header[4]]);
            let length = usize::from(u16::from_be_bytes([header[5], header[6]]));
            let fits = match kind {
                ANSWER => tag != 0 && length >= MESSAGE_HEADER,
                DOMAINS => tag == 0 && length <= MAX_DOMAINS_BYTES,
                _ => false,
            };
            if !fits {
                return Err(format!(
                    "a frame of kind {kind}, tag {tag} and {length} bytes"
                ));
            }
            if self.partial.len() - at < HEADER + length {
                break;
            }
            frames.push(Frame {
                kind,
                tag,
                body: self.partial[at + HEADER..at + HEADER + length].to_vec(),
            });
            at += HEADER + length;
        }
        self.partial.drain(..at);
        Ok(frames)
    }

    pub fn waiting(&self) -> usize {
        self.partial.len()
    }
}

// The Mac's search domains as names on the wire, uncompressed: at most 16, each of labels of letters, digits,
// hyphens and underscores, so that none can change the line of resolved's configuration they go in.
pub fn domains(mut body: &[u8]) -> Result<Vec<String>, String> {
    let mut names = Vec::new();
    while !body.is_empty() {
        if names.len() == MAX_DOMAINS {
            return Err(format!("more than {MAX_DOMAINS} search domains"));
        }
        let mut labels: Vec<String> = Vec::new();
        let mut length = 1;
        loop {
            let (&size, rest) = body.split_first().ok_or("a search domain cut short")?;
            body = rest;
            let size = usize::from(size);
            if size == 0 {
                break;
            }
            if size > 63 || size > body.len() {
                return Err("a search domain's label that is not one".into());
            }
            length += size + 1;
            if length > MAX_NAME {
                return Err("a search domain past 255 octets".into());
            }
            let (label, rest) = body.split_at(size);
            body = rest;
            if !label
                .iter()
                .all(|byte| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_'))
            {
                return Err("a search domain with a byte a host name has not".into());
            }
            labels.push(String::from_utf8_lossy(label).into_owned());
        }
        if labels.is_empty() {
            return Err("the root as a search domain".into());
        }
        names.push(labels.join("."));
    }
    Ok(names)
}

pub fn encode_domains(names: &[&str]) -> Vec<u8> {
    let mut bytes = Vec::new();
    for name in names {
        for label in name.split('.').filter(|label| !label.is_empty()) {
            bytes.push(label.len() as u8);
            bytes.extend_from_slice(label.as_bytes());
        }
        bytes.push(0);
    }
    bytes
}

// systemd-resolved's configuration while the agent forwards: its one global server, preferred for every name through
// the `~.` route-only domain over the links' servers, and the Mac's search domains (resolved.conf(5)).
pub fn drop_in(domains: &[String]) -> String {
    let address = LISTEN.map(|octet| octet.to_string()).join(".");
    let mut text = String::from(
        "# The OSMates guest agent forwards DNS to the Mac while it writes this file.\n[Resolve]\n",
    );
    text += &format!("DNS={address}\n");
    text += "Domains=~.";
    for domain in domains {
        text.push(' ');
        text += domain;
    }
    text.push('\n');
    text
}

// The queries a connection sent the host and has yet to answer, by tag: a tag the host names that was never sent
// ends the connection, one that was sent and since given up on is a late answer.
#[derive(Debug)]
pub struct Pending<C> {
    waiting: HashMap<u32, (Query, C, u64)>,
    next: u32,
}

#[derive(Debug, PartialEq, Eq)]
pub enum Taken<C> {
    Waiting(Query, C),
    Late,
    NeverSent,
}

impl<C> Default for Pending<C> {
    fn default() -> Self {
        Pending {
            waiting: HashMap::new(),
            next: 1,
        }
    }
}

impl<C> Pending<C> {
    // The tag the query goes under, or none while 64 wait or the tags ran out.
    pub fn send(&mut self, query: Query, client: C, now: u64) -> Option<u32> {
        if self.waiting.len() >= MAX_IN_FLIGHT || self.next == u32::MAX {
            return None;
        }
        let tag = self.next;
        self.next += 1;
        self.waiting.insert(tag, (query, client, now));
        Some(tag)
    }

    pub fn take(&mut self, tag: u32) -> Taken<C> {
        match self.waiting.remove(&tag) {
            Some((query, client, _)) => Taken::Waiting(query, client),
            None if tag != 0 && tag < self.next => Taken::Late,
            None => Taken::NeverSent,
        }
    }

    // Those sent `wait` or longer before `now`.
    pub fn expired(&mut self, now: u64, wait: u64) -> Vec<(Query, C)> {
        let late: Vec<u32> = self
            .waiting
            .iter()
            .filter(|(_, (_, _, sent))| now.saturating_sub(*sent) >= wait)
            .map(|(tag, _)| *tag)
            .collect();
        late.into_iter()
            .filter_map(|tag| self.waiting.remove(&tag))
            .map(|(query, client, _)| (query, client))
            .collect()
    }

    pub fn drain(&mut self) -> Vec<(Query, C)> {
        self.waiting
            .drain()
            .map(|(_, (query, client, _))| (query, client))
            .collect()
    }

    pub fn len(&self) -> usize {
        self.waiting.len()
    }

    pub fn is_empty(&self) -> bool {
        self.waiting.is_empty()
    }
}

// What the fuzz target's seeds and the tests build.
pub fn query(id: u16, name: &str, kind: u16, payload: Option<u16>) -> Vec<u8> {
    let mut bytes = id.to_be_bytes().to_vec();
    bytes.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, u8::from(payload.is_some())]);
    bytes.extend_from_slice(&encode_domains(&[name]));
    bytes.extend_from_slice(&kind.to_be_bytes());
    bytes.extend_from_slice(&[0, 1]);
    if let Some(payload) = payload {
        bytes.extend_from_slice(&[0, 0, 41]);
        bytes.extend_from_slice(&payload.to_be_bytes());
        bytes.extend_from_slice(&[0, 0, 0, 0, 0, 0]);
    }
    bytes
}

// An answer to `query` with one A record whose name points at the question.
pub fn answer(query: &[u8], address: [u8; 4]) -> Vec<u8> {
    let question_end = MESSAGE_HEADER
        + query[MESSAGE_HEADER..]
            .iter()
            .position(|&byte| byte == 0)
            .unwrap_or(0)
        + 5;
    let mut bytes = query[..question_end].to_vec();
    bytes[2] |= 0x80;
    bytes[3] = 0x80;
    bytes[6..12].copy_from_slice(&[0, 1, 0, 0, 0, 0]);
    bytes.extend_from_slice(&[0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4]);
    bytes.extend_from_slice(&address);
    bytes
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_query_with_edns_offers_its_size_within_rfc_9715s() {
        let asked = check_query(&query(7, "example.com", 1, Some(4096)), Transport::Udp).unwrap();
        assert_eq!(asked.id, 7);
        assert_eq!(asked.limit, MAX_UDP);
        assert_eq!(
            asked.question,
            [&encode_domains(&["example.com"])[..], &[0, 1, 0, 1]].concat()
        );
        let small = check_query(&query(7, "example.com", 1, Some(100)), Transport::Udp).unwrap();
        assert_eq!(small.limit, CLASSIC_UDP);
        let plain = check_query(&query(7, "example.com", 28, None), Transport::Udp).unwrap();
        assert_eq!(plain.limit, CLASSIC_UDP);
        let tcp = check_query(&query(7, "example.com", 28, Some(1232)), Transport::Tcp).unwrap();
        assert_eq!(tcp.limit, MAX_ANSWER);
        assert!(check_query(&query(1, "", 2, None), Transport::Udp).is_ok());
    }

    fn refused_with(bytes: &[u8]) -> Option<u8> {
        match check_query(bytes, Transport::Udp) {
            Err(Refusal::Answer(answer)) => {
                assert_eq!(&answer[..2], &bytes[..2], "the refusal keeps the id");
                assert_ne!(answer[2] & 0x80, 0, "a refusal is a response");
                Some(answer[3] & 0x0F)
            }
            Err(Refusal::Dropped) => None,
            Ok(_) => panic!("{bytes:?} was taken"),
        }
    }

    #[test]
    fn refuses_what_is_not_one_plain_query() {
        let good = query(9, "example.com", 1, Some(1232));
        let mut response = good.clone();
        response[2] |= 0x80;
        assert_eq!(refused_with(&response), None);
        assert_eq!(refused_with(&[1]), None);
        assert_eq!(refused_with(&good[..11]), Some(FORMAT_ERROR));
        let mut update = good.clone();
        update[2] = 5 << 3;
        assert_eq!(refused_with(&update), Some(NOT_IMPLEMENTED));
        let mut two = good.clone();
        two[5] = 2;
        assert_eq!(refused_with(&two), Some(FORMAT_ERROR));
        let mut answers = good.clone();
        answers[7] = 1;
        assert_eq!(refused_with(&answers), Some(FORMAT_ERROR));
        let mut extra = good.clone();
        extra.push(0);
        assert_eq!(refused_with(&extra), Some(FORMAT_ERROR));
        let cut = &good[..good.len() - 3];
        assert_eq!(refused_with(cut), Some(FORMAT_ERROR));
        let mut not_opt = good.clone();
        let at = not_opt.len() - 9;
        not_opt[at] = 1;
        assert_eq!(refused_with(&not_opt), Some(FORMAT_ERROR));
        let mut options_past = good.clone();
        let at = options_past.len() - 1;
        options_past[at] = 4;
        options_past.extend_from_slice(&[0, 10, 0, 9]);
        assert_eq!(refused_with(&options_past), Some(FORMAT_ERROR));
        assert_eq!(
            refused_with(&query(9, "example.com", 252, None)),
            Some(NOT_IMPLEMENTED)
        );
        let mut chaos = query(9, "version.bind", 16, None);
        let at = chaos.len() - 1;
        chaos[at] = 3;
        assert_eq!(refused_with(&chaos), Some(NOT_IMPLEMENTED));
        assert_eq!(
            refused_with(&query(9, "example.com", 41, None)),
            Some(FORMAT_ERROR)
        );
        let mut compressed = query(9, "example.com", 1, None);
        compressed.truncate(MESSAGE_HEADER);
        compressed.extend_from_slice(&[0xC0, 12, 0, 1, 0, 1]);
        assert_eq!(refused_with(&compressed), Some(FORMAT_ERROR));
        let long = vec!["a".repeat(63); 4].join(".");
        assert_eq!(refused_with(&query(9, &long, 1, None)), Some(FORMAT_ERROR));
        let mut huge = query(9, "example.com", 1, Some(1232));
        let at = huge.len() - 2;
        huge[at..].copy_from_slice(&[0x10, 0x00]);
        huge.extend(std::iter::repeat_n(0u8, 0x1000));
        assert_eq!(refused_with(&huge), Some(FORMAT_ERROR));
    }

    #[test]
    fn an_answer_must_be_the_querys() {
        let bytes = query(3, "example.com", 1, Some(1232));
        let query = check_query(&bytes, Transport::Udp).unwrap();
        let good = answer(&bytes[..bytes.len() - 11], [1, 2, 3, 4]);
        let mut good_with_counts = good.clone();
        good_with_counts[5] = 1;
        assert_eq!(check_answer(&query, &good_with_counts), Ok(()));
        let mut other_id = good_with_counts.clone();
        other_id[1] = 4;
        assert!(check_answer(&query, &other_id).is_err());
        let mut not_response = good_with_counts.clone();
        not_response[2] &= 0x7F;
        assert!(check_answer(&query, &not_response).is_err());
        let mut other_question = good_with_counts.clone();
        other_question[13] = b'f';
        assert!(check_answer(&query, &other_question).is_err());
        let mut forward = good_with_counts.clone();
        let at = good.len() - 16;
        forward[at + 1] = 200;
        assert!(check_answer(&query, &forward).is_err());
        let mut past = good_with_counts.clone();
        past[7] = 2;
        assert!(check_answer(&query, &past).is_err());
        let mut trailing = good_with_counts.clone();
        trailing.push(0);
        assert!(check_answer(&query, &trailing).is_err());
        let mut big = good_with_counts.clone();
        big.resize(MAX_UDP + 1, 0);
        assert!(check_answer(&query, &big).is_err());
        assert_eq!(
            check_answer(&query, &failure(&query, SERVER_FAILURE)),
            Ok(())
        );
        assert_eq!(
            check_answer(&query, &header_only(3, 0x0100, FORMAT_ERROR)),
            Ok(())
        );
        let mut empty_success = header_only(3, 0x0100, 0);
        empty_success[3] &= 0xF0;
        assert!(check_answer(&query, &empty_success).is_err());
    }

    #[test]
    fn a_pointer_loop_is_refused() {
        let bytes = query(3, "a", 1, None);
        let query = check_query(&bytes, Transport::Udp).unwrap();
        let mut looped = answer(&bytes, [1, 2, 3, 4]);
        looped[7] = 2;
        let at = looped.len();
        // A second record whose name points at itself.
        looped.extend_from_slice(&[0xC0, 0, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0]);
        looped[at + 1] = at as u8;
        assert!(check_answer(&query, &looped).is_err());
    }

    #[test]
    fn the_failure_repeats_the_question() {
        let bytes = query(0xBEEF, "example.com", 28, None);
        let query = check_query(&bytes, Transport::Tcp).unwrap();
        let failed = failure(&query, SERVER_FAILURE);
        assert_eq!(&failed[..2], &[0xBE, 0xEF]);
        assert_eq!(failed[2], 0x81);
        assert_eq!(failed[3], 0x80 | SERVER_FAILURE);
        assert_eq!(&failed[4..12], &[0, 1, 0, 0, 0, 0, 0, 0]);
        assert_eq!(&failed[12..], &query.question[..]);
    }

    #[test]
    fn frames_in_parts_wait_and_others_end_the_connection() {
        let bytes = [
            frame(ANSWER, 5, &[0; 12]),
            frame(DOMAINS, 0, &encode_domains(&["corp.example.com"])),
        ]
        .concat();
        let mut inbox = Inbox::default();
        assert_eq!(inbox.push(&bytes[..10]), Ok(vec![]));
        assert_eq!(inbox.waiting(), 10);
        let frames = inbox.push(&bytes[10..]).unwrap();
        assert_eq!(frames.len(), 2);
        assert_eq!((frames[0].kind, frames[0].tag), (ANSWER, 5));
        assert_eq!(
            domains(&frames[1].body),
            Ok(vec!["corp.example.com".to_string()])
        );
        assert_eq!(inbox.waiting(), 0);
        for bad in [
            frame(QUERY_UDP, 1, &[0; 12]),
            frame(ANSWER, 0, &[0; 12]),
            frame(ANSWER, 1, &[0; 11]),
            frame(DOMAINS, 1, &[]),
            frame(9, 1, &[0; 12]),
        ] {
            assert!(Inbox::default().push(&bad).is_err(), "{bad:?}");
        }
        let mut long = vec![DOMAINS, 0, 0, 0, 0];
        long.extend_from_slice(&((MAX_DOMAINS_BYTES + 1) as u16).to_be_bytes());
        assert!(Inbox::default().push(&long).is_err());
    }

    #[test]
    fn search_domains_are_host_names_only() {
        assert_eq!(
            domains(&encode_domains(&["corp.example.com", "lab_1.internal"])),
            Ok(vec!["corp.example.com".into(), "lab_1.internal".into()])
        );
        assert_eq!(domains(&[]), Ok(vec![]));
        for bad in [
            vec![0],
            vec![3, b'a', b' ', b'b', 0],
            vec![3, b'a', b'\n', b'b', 0],
            vec![1, b'a'],
            vec![5, b'a', 0],
            vec![0xC0, 12],
        ] {
            assert!(domains(&bad).is_err(), "{bad:?}");
        }
        let many: Vec<String> = (0..17).map(|index| format!("d{index}.example")).collect();
        let names: Vec<&str> = many.iter().map(String::as_str).collect();
        assert!(domains(&encode_domains(&names)).is_err());
    }

    #[test]
    fn resolveds_drop_in_prefers_the_agent_for_every_name() {
        assert_eq!(
            drop_in(&["corp.example.com".into()]),
            "# The OSMates guest agent forwards DNS to the Mac while it writes this file.\n[Resolve]\nDNS=127.79.83.53\nDomains=~. corp.example.com\n"
        );
        assert!(drop_in(&[]).ends_with("Domains=~.\n"));
    }

    #[test]
    fn pending_tags_tell_late_answers_from_made_up_ones() {
        let query = check_query(&query(1, "a", 1, None), Transport::Udp).unwrap();
        let mut pending = Pending::default();
        let first = pending.send(query.clone(), "first", 0).unwrap();
        let second = pending.send(query.clone(), "second", 10).unwrap();
        assert_eq!((first, second), (1, 2));
        assert_eq!(pending.take(first), Taken::Waiting(query.clone(), "first"));
        assert_eq!(pending.take(first), Taken::Late);
        assert_eq!(pending.take(3), Taken::NeverSent);
        assert_eq!(pending.take(0), Taken::NeverSent);
        assert_eq!(pending.expired(14, 5).len(), 0);
        assert_eq!(pending.expired(15, 5), vec![(query.clone(), "second")]);
        assert!(pending.is_empty());
        for index in 0..MAX_IN_FLIGHT {
            assert!(pending.send(query.clone(), "many", index as u64).is_some());
        }
        assert_eq!(pending.send(query.clone(), "one more", 0), None);
        assert_eq!(pending.drain().len(), MAX_IN_FLIGHT);
    }
}
