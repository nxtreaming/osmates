// The bodies of the fuzz crate's targets in fuzz/fuzz_targets, their seeds, and what `cargo test` replays of their
// corpus in fuzz/corpus (ADR-0103 point 8). A failed check panics with the property it names.

use std::ops::Range;

pub mod atspi;

use crate::clipboard_formats::{self, DibLayout};
use crate::clipboard_limits::{MAX_PIXELS, MAX_STAGE};
use crate::display_wire;
use crate::dns_wire::{self, Refusal, Transport};
use crate::gitignore::{self, Matcher, Rules};
use crate::helper_wire::{Answer, Calls, Inbox, Reply};
use crate::host_request::{self, Action, MAX_REQUEST};
use crate::input_wire::{
    self, BUTTONS, Device, EV_ABS, EV_KEY, EV_REL, EVENT, Event, Held, KEYS, Route,
};
use crate::logon_wire;
use crate::protocol::{self, MAX_MESSAGE};

pub type Target = fn(&[u8]);

pub const TARGETS: [(&str, Target); 9] = [
    ("agent_frame", frame),
    ("agent_helper_wire", helper_wire),
    ("agent_gitignore", gitignore),
    ("agent_dib", dib),
    ("agent_host_request", host_request),
    ("agent_atspi_replies", atspi::replies),
    ("agent_input", input),
    ("agent_dns", dns),
    ("agent_display_layout", display_layout),
];

// What each desktop's tool says of its outputs, and an EDID, as the agent reads them: the first byte picks the reader.
// A layout lists each port once, from the origin, within the bounds; params past their bounds are refused (ADR-0226).
pub fn display_layout(data: &[u8]) {
    let Some((&kind, rest)) = data.split_first() else {
        return;
    };
    if kind % 6 == 4 {
        if let Some(port) = display_wire::edid_port(rest) {
            assert!(port < display_wire::PORTS, "an EDID's port is one of the 4");
        }
        return;
    }
    let text = String::from_utf8_lossy(rest);
    if kind % 6 == 5 {
        if let Ok(params) = serde_json::from_str::<display_wire::ArrangeParams>(&text)
            && let Ok(params) = params.checked()
        {
            assert!(
                params.displays.len() <= display_wire::PORTS as usize,
                "at most 4 places"
            );
        }
        if let Ok(params) = serde_json::from_str::<display_wire::WatchParams>(&text)
            && let Ok(params) = params.checked()
        {
            assert!(
                params.wait_ms <= display_wire::MAX_WAIT_MS,
                "a watch within its wait"
            );
        }
        return;
    }
    let read = match kind % 6 {
        0 => display_wire::hyprland(&text),
        1 => display_wire::plasma(&text),
        2 => display_wire::x11(&text),
        _ => display_wire::gnome(&text),
    };
    let Ok(read) = read else {
        return;
    };
    let ports = (0..display_wire::PORTS)
        .map(|port| (format!("Virtual-{}", port + 1), port))
        .collect();
    let layout = display_wire::layout("fuzz", &read, &ports, 1);
    let mut seen = std::collections::BTreeSet::new();
    for output in &layout.displays {
        assert!(seen.insert(output.display), "each port once");
        assert!(output.display < display_wire::PORTS, "a port of the 4");
        assert!(output.width > 0 && output.height > 0, "a size");
        assert!(output.x >= 0 && output.y >= 0, "from the origin");
        assert!(
            display_wire::COORDINATES.contains(&(output.x + i64::from(output.width)))
                && display_wire::COORDINATES.contains(&(output.y + i64::from(output.height))),
            "within the bounds"
        );
    }
    assert!(
        layout.others.len() <= display_wire::MOST_OTHERS,
        "a few others"
    );
    for area in &layout.others {
        assert!(area.width > 0 && area.height > 0, "a size");
        assert!(area.x >= 0 && area.y >= 0, "from the origin");
        assert!(
            display_wire::COORDINATES.contains(&(area.x + i64::from(area.width)))
                && display_wire::COORDINATES.contains(&(area.y + i64::from(area.height))),
            "within the bounds"
        );
    }
    if layout.displays.is_empty() {
        assert!(layout.others.is_empty(), "no others without a display");
    } else {
        let corners = || {
            layout
                .displays
                .iter()
                .map(|output| (output.x, output.y))
                .chain(layout.others.iter().map(|area| (area.x, area.y)))
        };
        assert!(
            corners().any(|corner| corner.0 == 0) && corners().any(|corner| corner.1 == 0),
            "the layout's top left is the origin"
        );
    }
}

// The host's frames as the agent reads them, whole and within a caller's limits.
pub fn frame(data: &[u8]) {
    let mut reader = data;
    while let Ok(Some(message)) = protocol::read_message(&mut reader) {
        let _ = serde_json::from_slice::<protocol::Request>(&message.json);
        let mut written = Vec::new();
        protocol::write_message(&mut written, &message.json, &message.data)
            .expect("a message read is written");
        let back = protocol::read_message(&mut written.as_slice())
            .ok()
            .flatten();
        assert_eq!(
            back.as_ref(),
            Some(&message),
            "a message reads back as written"
        );
    }
    let mut reader = data;
    while let Ok(Some(message)) = protocol::read_message_within(&mut reader, 1024, 16) {
        assert!(
            message.json.len() <= 1024 && message.data.len() <= 16,
            "a message within its limits"
        );
    }
}

// The first byte sizes the pieces the rest arrives in; each frame is also read through logon_wire (ADR-0145,
// ADR-0190).
pub fn helper_wire(data: &[u8]) {
    let _ = helper_frames(data);
}

type LogonRead = (
    Result<logon_wire::Request, protocol::RpcError>,
    Result<logon_wire::Focus, protocol::RpcError>,
    Result<logon_wire::Shown, protocol::RpcError>,
);

// Each frame's request and answers as the login screen's wire reads them; a display answer is checked against the
// last display request accepted before it.
fn helper_frames(data: &[u8]) -> Vec<LogonRead> {
    let mut reads = Vec::new();
    let Some((&size, rest)) = data.split_first() else {
        return reads;
    };
    let mut asked = logon_wire::Mode {
        width: 2880,
        height: 1800,
    };
    let mut inbox = Inbox::default();
    // A resident helper's connection ends at a frame that is no call, as the login screen's request is.
    let mut calls = Some(Calls::default());
    for piece in rest.chunks(usize::from(size).max(1)) {
        inbox.push(piece);
        loop {
            let (json, bytes) = match inbox.next() {
                Ok(Some(frame)) => frame,
                Ok(None) => break,
                Err(_) => return reads,
            };
            assert!(
                json.len() <= MAX_MESSAGE && bytes.len() <= MAX_MESSAGE,
                "a frame within MAX_MESSAGE"
            );
            let _ = serde_json::from_slice::<Reply>(&json);
            if let Ok(answer) = serde_json::from_slice::<Answer>(&json) {
                let _ = answer.outcome();
            }
            let request = logon_wire::request(&json);
            if let Ok(logon_wire::Request::Focus(params)) = &request {
                assert!(
                    params.wait_ms <= logon_wire::MAX_WAIT_MS,
                    "an accepted request waits at most MAX_WAIT_MS"
                );
            }
            if let Ok(logon_wire::Request::Display(mode)) = &request {
                assert!(
                    logon_wire::WIDTHS.contains(&mode.width)
                        && logon_wire::HEIGHTS.contains(&mode.height),
                    "an accepted mode is a size of the rule"
                );
                asked = *mode;
            }
            let _ = logon_wire::keyboard_reply(&json);
            let shown = logon_wire::display_reply(&json, &asked);
            if let Ok(shown) = &shown {
                assert!(
                    (shown.width, shown.height) == (asked.width, asked.height)
                        && logon_wire::DPIS.contains(&shown.dpi),
                    "an accepted answer is the mode asked for"
                );
            }
            reads.push((request, logon_wire::reply(&json), shown));
            let Some(resident) = calls.as_mut() else {
                continue;
            };
            match resident.take(&json, bytes) {
                Ok(Some((call, whole))) => {
                    assert_eq!(whole.len() as u64, call.bytes, "a whole call has its bytes");
                    assert!(call.bytes <= MAX_STAGE, "a call within MAX_STAGE");
                }
                Ok(None) => {}
                Err(_) => calls = None,
            }
        }
    }
    reads
}

// Rules up to the first NUL, then paths a line each; the first byte's low bit folds case. Each rule line is also a
// glob checked against each path by the reference below.
pub fn gitignore(data: &[u8]) {
    let Some((&first, rest)) = data.split_first() else {
        return;
    };
    let fold_case = first & 1 != 0;
    let (rules, paths) = match rest.iter().position(|&byte| byte == 0) {
        Some(at) => (&rest[..at], &rest[at + 1..]),
        None => (rest, &[][..]),
    };
    let paths: Vec<&[u8]> = paths.split(|&byte| byte == b'\n').take(64).collect();
    let mut matcher = Matcher::new(fold_case);
    matcher.push(Rules::parse("", rules));
    matcher.push(Rules::parse("sub", rules));
    for path in paths
        .iter()
        .filter_map(|path| std::str::from_utf8(path).ok())
    {
        matcher.is_ignored(path, false);
        matcher.is_ignored(path, true);
    }
    let mut budget = REFERENCE_BUDGET;
    for line in rules.split(|&byte| byte == b'\n').take(64) {
        let line = line.strip_suffix(b"\r").unwrap_or(line);
        for path in &paths {
            if line.len() * path.len() > 1 << 16 {
                continue;
            }
            let Some(expected) = reference_wildmatch(line, path, fold_case, &mut budget) else {
                return;
            };
            assert_eq!(
                gitignore::wildmatch(line, path, fold_case),
                expected,
                "the pruned wildmatch answers as the unpruned one"
            );
        }
    }
}

// Steps of the reference's search an input may take, so that the reference itself stays within a fuzz run's limit.
const REFERENCE_BUDGET: u64 = 1 << 24;

// wildmatch as it was before git's aborts, every split tried, with each (pattern, text) offset searched once. None
// once `budget` runs out.
pub fn reference_wildmatch(
    pattern: &[u8],
    text: &[u8],
    fold_case: bool,
    budget: &mut u64,
) -> Option<bool> {
    let mut search = Reference {
        pattern,
        text,
        fold_case,
        memo: vec![0; (pattern.len() + 1) * (text.len() + 1)],
        budget,
    };
    search.matches(0, 0)
}

struct Reference<'a> {
    pattern: &'a [u8],
    text: &'a [u8],
    fold_case: bool,
    // 0 not searched yet, 1 no match, 2 a match.
    memo: Vec<u8>,
    budget: &'a mut u64,
}

impl Reference<'_> {
    fn spend(&mut self, steps: usize) -> Option<()> {
        *self.budget = self.budget.checked_sub(steps as u64 + 1)?;
        Some(())
    }

    fn matches(&mut self, p: usize, t: usize) -> Option<bool> {
        let key = p * (self.text.len() + 1) + t;
        if self.memo[key] != 0 {
            return Some(self.memo[key] == 2);
        }
        let matched = self.search(p, t)?;
        self.memo[key] = 1 + u8::from(matched);
        Some(matched)
    }

    fn search(&mut self, mut p: usize, mut t: usize) -> Option<bool> {
        let (pattern, text, fold_case) = (self.pattern, self.text, self.fold_case);
        while p < pattern.len() {
            self.spend(0)?;
            match pattern[p] {
                b'\\' if p + 1 < pattern.len() => {
                    if t >= text.len() || pattern[p + 1] != gitignore::folded(text[t], fold_case) {
                        return Some(false);
                    }
                    p += 2;
                    t += 1;
                }
                b'\\' => return Some(false),
                b'?' => {
                    if t >= text.len() || text[t] == b'/' {
                        return Some(false);
                    }
                    p += 1;
                    t += 1;
                }
                b'*' => {
                    let start = p;
                    while p < pattern.len() && pattern[p] == b'*' {
                        p += 1;
                    }
                    let double = p - start >= 2;
                    let after_slash = start == 0 || pattern[start - 1] == b'/';
                    let escaped_slash = pattern[p..].starts_with(b"\\/");
                    if double
                        && after_slash
                        && (p == pattern.len() || pattern[p] == b'/' || escaped_slash)
                    {
                        if p == pattern.len() {
                            return Some(true);
                        }
                        let rest = if escaped_slash { p + 2 } else { p + 1 };
                        if !escaped_slash && self.matches(rest, t)? {
                            return Some(true);
                        }
                        for (index, &byte) in text.iter().enumerate().skip(t) {
                            self.spend(0)?;
                            if byte == b'/' && self.matches(rest, index + 1)? {
                                return Some(true);
                            }
                        }
                        return Some(false);
                    }
                    if p == pattern.len() {
                        self.spend(text.len() - t)?;
                        return Some(!text[t..].contains(&b'/'));
                    }
                    for index in t..=text.len() {
                        self.spend(0)?;
                        if self.matches(p, index)? {
                            return Some(true);
                        }
                        if index < text.len() && text[index] == b'/' {
                            return Some(false);
                        }
                    }
                    return Some(false);
                }
                b'[' => {
                    if t >= text.len() {
                        return Some(false);
                    }
                    let parsed = gitignore::bracket(pattern, p, text[t], fold_case);
                    self.spend(parsed.map_or(pattern.len(), |(_, end)| end) - p)?;
                    let Some((matched, end)) = parsed else {
                        return Some(false);
                    };
                    if !matched {
                        return Some(false);
                    }
                    p = end;
                    t += 1;
                }
                byte => {
                    if t >= text.len() || !gitignore::same(byte, text[t], fold_case) {
                        return Some(false);
                    }
                    p += 1;
                    t += 1;
                }
            }
        }
        Some(t == text.len())
    }
}

// A clipboard DIB as the Windows agent reads it, and the bytes GDI's StretchDIBits reads of one without alpha.
pub fn dib(data: &[u8]) {
    let Ok(layout) = clipboard_formats::dib_layout(data) else {
        return;
    };
    let (info, pixels) = gdi_reads(data, layout.offset);
    assert!(
        info <= data.len() as u64 && pixels.end <= data.len() as u64,
        "GDI reads only the DIB's bytes"
    );
    if !layout.alpha {
        return;
    }
    let bgra = clipboard_formats::bgra_from_dib(data, &layout);
    let size = u64::from(layout.width) * u64::from(layout.height) * 4;
    assert!(
        bgra.len() as u64 == size && size <= MAX_PIXELS,
        "the pixels are width x height x 4 bytes within MAX_PIXELS"
    );
    let back = clipboard_formats::dibv5_from_bgra(layout.width, layout.height, &bgra);
    let again = clipboard_formats::dib_layout(&back).expect("a DIB written reads back");
    assert_eq!(
        again,
        DibLayout {
            width: layout.width,
            height: layout.height,
            top_down: false,
            offset: 124,
            alpha: true,
        },
        "a DIB written reads back"
    );
    assert_eq!(
        clipboard_formats::bgra_from_dib(&back, &again),
        bgra,
        "a DIB written reads back"
    );
}

// What StretchDIBits reads, from the header alone: the BITMAPINFO from the start, which is the header, three masks
// after a BITMAPINFOHEADER of BI_BITFIELDS, and the color table; and the rows at the bit count's stride from
// `pixels`, where the caller points it.
pub fn gdi_reads(dib: &[u8], pixels: usize) -> (u64, Range<u64>) {
    let u32_at = |at: usize| {
        dib.get(at..at + 4)
            .map_or(0, |bytes| u32::from_le_bytes(bytes.try_into().unwrap()))
    };
    let size = u64::from(u32_at(0));
    let width = u64::from(u32_at(4) as i32 as u32);
    let height = u64::from((u32_at(8) as i32).unsigned_abs());
    let bits = u64::from(u32_at(14) & 0xFFFF);
    let masks = if u32_at(16) == 3 && size == 40 { 12 } else { 0 };
    let used = u64::from(u32_at(32));
    let colors = if bits <= 8 && used == 0 {
        1 << bits
    } else {
        used
    };
    let stride = (width * bits).div_ceil(32) * 4;
    let start = pixels as u64;
    (size + masks + colors * 4, start..start + stride * height)
}

// The host's input events as the agent reads them, in pieces the first byte sizes: each event it routes is one its
// device has, at most part of an event waits, and the connection's end lets go of all it pressed (ADR-0175).
pub fn input(data: &[u8]) {
    let Some((&size, rest)) = data.split_first() else {
        return;
    };
    let mut inbox = input_wire::Inbox::default();
    let mut held = Held::default();
    'pieces: for piece in rest.chunks(usize::from(size).max(1)) {
        for event in inbox.push(piece) {
            match input_wire::route(event) {
                Ok(Route::To(device)) => {
                    let fits = match (device, event.kind) {
                        (Device::Keyboard, EV_KEY) => KEYS.contains(&event.code),
                        (Device::Tablet, EV_KEY) => BUTTONS.contains(&event.code),
                        (Device::Tablet, EV_REL | EV_ABS) => true,
                        _ => false,
                    };
                    assert!(fits, "a routed event is one its device has: {event:?}");
                    held.note(event);
                }
                Ok(Route::Report) => assert_eq!(event, Event::report(), "a report is SYN_REPORT"),
                Err(_) => break 'pieces,
            }
        }
        assert!(inbox.waiting() < EVENT, "at most part of an event waits");
    }
    for (device, events) in held.releases() {
        let (last, releases) = events.split_last().expect("a release ends with a report");
        assert_eq!(*last, Event::report(), "a release ends with a report");
        for event in releases {
            let codes = if device == Device::Keyboard {
                KEYS
            } else {
                BUTTONS
            };
            assert!(
                event.kind == EV_KEY && event.value == 0 && codes.contains(&event.code),
                "a release lets a key or button of its device up: {event:?}"
            );
        }
    }
    assert!(held.is_empty(), "the end lets go of everything");
}

// A program's query and the host's frames, which the first byte cuts into pieces, as the agent reads them (ADR-0015):
// a query it takes has one question and an answer limit within its transport's, and its own failure answer passes the
// check; an answer that passes is the query's and within its limit; the search domains it takes make a drop-in of four
// lines of host names; at most part of a frame waits.
pub fn dns(data: &[u8]) {
    let [size, high, low, rest @ ..] = data else {
        return;
    };
    let length = usize::from(u16::from_be_bytes([*high, *low])).min(rest.len());
    let (message, frames) = rest.split_at(length);
    let mut taken = None;
    for transport in [Transport::Udp, Transport::Tcp] {
        match dns_wire::check_query(message, transport) {
            Ok(query) => {
                let most = match transport {
                    Transport::Udp => dns_wire::CLASSIC_UDP..=dns_wire::MAX_UDP,
                    Transport::Tcp => dns_wire::MAX_ANSWER..=dns_wire::MAX_ANSWER,
                };
                assert!(
                    most.contains(&query.limit),
                    "a limit within the transport's"
                );
                assert!(
                    query.question.len() >= 5,
                    "a question with its name, type and class"
                );
                assert!(
                    message.len() <= dns_wire::MAX_QUERY,
                    "a query within its bound"
                );
                let failed = dns_wire::failure(&query, dns_wire::SERVER_FAILURE);
                assert_eq!(
                    dns_wire::check_answer(&query, &failed),
                    Ok(()),
                    "the agent's own failure is an answer"
                );
                if transport == Transport::Udp {
                    taken = Some(query);
                }
            }
            Err(Refusal::Answer(answer)) => {
                assert!(
                    answer.len() == dns_wire::MESSAGE_HEADER && answer[..2] == message[..2],
                    "a refusal is a header with the query's id"
                );
                assert_ne!(answer[2] & 0x80, 0, "a refusal is a response");
            }
            Err(Refusal::Dropped) => {}
        }
    }
    let mut inbox = dns_wire::Inbox::default();
    let mut pending = dns_wire::Pending::default();
    if let Some(query) = &taken {
        pending.send(query.clone(), (), 0);
    }
    for piece in frames.chunks(usize::from(*size).max(1)) {
        let Ok(arrived) = inbox.push(piece) else {
            return;
        };
        for frame in arrived {
            match frame.kind {
                dns_wire::ANSWER => {
                    if let dns_wire::Taken::Waiting(query, ()) = pending.take(frame.tag)
                        && dns_wire::check_answer(&query, &frame.body).is_ok()
                    {
                        assert!(
                            frame.body.len() <= query.limit,
                            "an answer within its limit"
                        );
                        assert_eq!(&frame.body[..2], &query.id.to_be_bytes(), "the query's id");
                    }
                }
                dns_wire::DOMAINS => {
                    if let Ok(domains) = dns_wire::domains(&frame.body) {
                        assert!(domains.len() <= dns_wire::MAX_DOMAINS, "at most 16 domains");
                        let text = dns_wire::drop_in(&domains);
                        assert_eq!(text.lines().count(), 4, "a drop-in of four lines");
                        assert!(
                            domains.iter().all(|domain| !domain.is_empty()
                                && domain.bytes().all(|byte| byte.is_ascii_alphanumeric()
                                    || matches!(byte, b'-' | b'_' | b'.'))),
                            "search domains of host names"
                        );
                    }
                }
                kind => panic!("a frame of kind {kind} came through"),
            }
        }
        assert!(
            inbox.waiting() < dns_wire::HEADER + dns_wire::MAX_ANSWER,
            "at most part of a frame waits"
        );
    }
}

fn dns_seed(size: u8, query: &[u8], frames: &[Vec<u8>]) -> Vec<u8> {
    let mut bytes = vec![size];
    bytes.extend_from_slice(&(query.len() as u16).to_be_bytes());
    bytes.extend_from_slice(query);
    for frame in frames {
        bytes.extend_from_slice(frame);
    }
    bytes
}

fn events(events: &[(u16, u16, i32)]) -> Vec<u8> {
    events
        .iter()
        .flat_map(|&(kind, code, value)| Event::new(kind, code, value).to_bytes())
        .collect()
}

// A local caller's frame to `osmates-agent host`, as the listener reads it.
pub fn host_request(data: &[u8]) {
    let _ = request(data);
}

pub fn request(data: &[u8]) -> Result<Action, String> {
    let message = protocol::read_message_within(&mut &data[..], MAX_REQUEST, 0)
        .ok()
        .flatten()
        .ok_or_else(|| "a frame".to_string())?;
    let action = host_request::parse_request(&message.json)?;
    let names = match &action {
        Action::Snapshot(params) => params.name.iter().collect(),
        Action::Revert(params) => vec![&params.snapshot],
        Action::Status | Action::List | Action::Restart => Vec::new(),
    };
    for name in names {
        assert!(
            host_request::check_name(name, "a name").is_ok(),
            "an accepted request's names pass check_name"
        );
    }
    let json = serde_json::to_vec(&action).expect("a request serialises");
    assert_eq!(
        host_request::parse_request(&json),
        Ok(action.clone()),
        "an accepted request's JSON parses back equal"
    );
    Ok(action)
}

fn header(json: u32, data: u32) -> Vec<u8> {
    [json.to_be_bytes(), data.to_be_bytes()].concat()
}

fn framed(json: &[u8], data: &[u8]) -> Vec<u8> {
    [
        header(json.len() as u32, data.len() as u32),
        json.to_vec(),
        data.to_vec(),
    ]
    .concat()
}

// Each target's `seed-<label>` files, as the unit tests drive the code.
pub fn seeds() -> Vec<(&'static str, String, Vec<u8>)> {
    let mut seeds = Vec::new();
    let mut seed = |target: &'static str, label: &str, bytes: Vec<u8>| {
        seeds.push((target, label.to_string(), bytes));
    };

    let layout = |kind: u8, text: &str| [vec![kind], text.as_bytes().to_vec()].concat();
    seed(
        "agent_display_layout",
        "hyprland",
        layout(
            0,
            r#"[{"name":"Virtual-1","width":2560,"height":1600,"x":0,"y":0,"scale":2.0,"transform":0},{"name":"Virtual-2","width":1920,"height":1080,"x":1280,"y":0,"scale":1.0,"transform":1}]"#,
        ),
    );
    seed(
        "agent_display_layout",
        "hyprland-firmware",
        layout(
            0,
            r#"[{"name":"Virtual-1","width":2880,"height":1800,"x":0,"y":0,"scale":2.0},{"name":"Unknown-1","width":800,"height":600,"x":1440,"y":0,"scale":1.0}]"#,
        ),
    );
    seed(
        "agent_display_layout",
        "plasma",
        layout(
            1,
            r#"{"outputs":[{"name":"Virtual-1","enabled":true,"connected":true,"priority":1,"pos":{"x":0,"y":0},"size":{"width":1920,"height":1080},"scale":1,"rotation":1}]}"#,
        ),
    );
    seed(
        "agent_display_layout",
        "x11",
        layout(
            2,
            r#"{"units":"pixels","outputs":[{"connector":"Virtual-1","x":0,"y":0,"width":1280,"height":800,"scale":1.0,"transform":0,"primary":true},{"connector":"Virtual-2","x":0,"y":0,"width":1280,"height":800,"scale":1.0,"transform":0,"primary":false}]}"#,
        ),
    );
    seed(
        "agent_display_layout",
        "gnome",
        layout(
            3,
            r#"{"serial":3,"monitors":[{"connector":"Virtual-1","mode":{"id":"1920x1200@60","width":1920,"height":1200}}],"logical":[{"x":0,"y":0,"scale":1.0,"transform":0,"primary":true,"connectors":["Virtual-1"]}],"layout_mode":1}"#,
        ),
    );
    let mut edid = vec![
        0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00, 0x3E, 0x6D, 0x01, 0x00, 0x02, 0, 0, 0,
    ];
    edid.resize(128, 0);
    seed("agent_display_layout", "edid", [vec![4], edid].concat());
    seed(
        "agent_display_layout",
        "arrange",
        layout(
            5,
            r#"{"units":"pixels","displays":[{"display":1,"x":1920,"y":0}],"primary":0}"#,
        ),
    );

    let hello = br#"{"jsonrpc":"2.0","id":1,"method":"hello","params":{"version":2}}"#;
    let write =
        br#"{"jsonrpc":"2.0","id":2,"method":"file/write","params":{"path":"/tmp/a","offset":0}}"#;
    seed("agent_frame", "hello", framed(hello, b""));
    seed("agent_frame", "with-data", framed(write, &[0, 1, 2, 255]));
    seed(
        "agent_frame",
        "two",
        [framed(hello, b""), framed(b"{}", b"x")].concat(),
    );
    seed("agent_frame", "cut", framed(hello, b"")[..20].to_vec());
    seed(
        "agent_frame",
        "login-focus",
        framed(
            br#"{"jsonrpc":"2.0","id":3,"method":"login/focus","params":{"waitMs":3000}}"#,
            b"",
        ),
    );
    seed("agent_frame", "empty-json", header(0, 0));

    let call = |id: u64, method: &str, params: serde_json::Value, data: &[u8]| {
        crate::helper_wire::call_frames(id, method, params, data)
            .into_iter()
            .flat_map(|(json, chunk)| framed(&json, chunk))
            .collect::<Vec<u8>>()
    };
    let set = call(3, "set", serde_json::json!({ "origin": "mac" }), b"abc");
    let watch = call(4, "watch", serde_json::json!({ "waitMs": 10 }), b"");
    let answer = framed(br#"{"id":5,"result":{"allowed":true}}"#, b"");
    let refused = framed(
        br#"{"id":6,"error":{"code":-32011,"message":"no","data":{"permission":"accessibility"}}}"#,
        b"",
    );
    let reply = framed(br#"{"result":{"sequence":2}}"#, b"");
    seed(
        "agent_helper_wire",
        "call",
        [&[255u8][..], &set[..]].concat(),
    );
    seed(
        "agent_helper_wire",
        "calls-in-pieces",
        [&[7u8][..], &set[..], &watch[..]].concat(),
    );
    seed(
        "agent_helper_wire",
        "answers",
        [&[1u8][..], &answer[..], &refused[..]].concat(),
    );
    seed(
        "agent_helper_wire",
        "reply",
        [&[64u8][..], &reply[..]].concat(),
    );
    // The login screen's helper: the agent's one request and the helper's answer (ADR-0145).
    let focus = framed(br#"{"method":"focus","params":{"waitMs":3000}}"#, b"");
    let focused = framed(br#"{"result":{"focus":"passwordBox"}}"#, b"");
    seed(
        "agent_helper_wire",
        "login-focus",
        [&[3u8][..], &focus[..], &focused[..]].concat(),
    );
    // Its other request, the login screen's layout (ADR-0115).
    let keyboard = framed(br#"{"method":"keyboard","params":{}}"#, b"");
    let layout = framed(
        br#"{"result":{"layout":"040C0409","source":"system","keys":[{"scan":16,"vk":65,"shift":false,"altgr":false,"text":"a","dead":false}]}}"#,
        b"",
    );
    seed(
        "agent_helper_wire",
        "login-keyboard",
        [&[5u8][..], &keyboard[..], &layout[..]].concat(),
    );
    // And the display's mode on the Winlogon desktop (ADR-0190).
    let display = framed(
        br#"{"method":"display","params":{"width":2560,"height":1600}}"#,
        b"",
    );
    let shown = framed(br#"{"result":{"width":2560,"height":1600,"dpi":96}}"#, b"");
    seed(
        "agent_helper_wire",
        "login-display",
        [&[9u8][..], &display[..], &shown[..]].concat(),
    );

    let rules = |fold: u8, rules: &str, paths: &str| {
        [&[fold][..], rules.as_bytes(), &[0u8][..], paths.as_bytes()].concat()
    };
    seed(
        "agent_gitignore",
        "gitignore-examples",
        rules(
            0,
            "*.log\n!keep.log\nbuild/\n/out\n**/node_modules\na/**/b\nfile[0-9].txt\n\\#notes\ndoc/frotz/\n",
            "a.log\nkeep.log\nbuild\nsrc/out\nout\nx/node_modules\na/x/y/b\nfile7.txt\n#notes\ndoc/frotz",
        ),
    );
    seed(
        "agent_gitignore",
        "folded",
        rules(
            1,
            "Build/\n*.LOG\n[[:digit:]]x\nfile[!a-c].TXT\r\n",
            "build\nx/a.log\n7x\nFILE7.txt",
        ),
    );
    seed(
        "agent_gitignore",
        "stars",
        rules(
            0,
            "foo/*\nabc/**\n*/x\n**\na**b\n*.tmp\nstar\\*\nspace\\ \n",
            "foo/test.json\nfoo/bar/hello.c\nabc/x/y\na/x\naxyb\nsub/a.tmp\nstar*\nspace ",
        ),
    );

    let pixels: [u8; 16] = [0, 0, 128, 128, 0, 255, 0, 255, 255, 0, 0, 255, 0, 0, 0, 0];
    let v5 = clipboard_formats::dibv5_from_bgra(2, 2, &pixels);
    seed("agent_dib", "v5-alpha", v5.clone());
    let mut info = v5[..40].to_vec();
    info[0] = 40;
    info.extend_from_slice(&v5[40..52]);
    info.extend_from_slice(&v5[124..]);
    seed("agent_dib", "info-bitfields", info);
    let bitmap = |bits: u16, colors: u32, rows: usize| {
        let mut dib = Vec::new();
        dib.extend_from_slice(&40u32.to_le_bytes());
        dib.extend_from_slice(&2i32.to_le_bytes());
        dib.extend_from_slice(&(-2i32).to_le_bytes());
        dib.extend_from_slice(&1u16.to_le_bytes());
        dib.extend_from_slice(&bits.to_le_bytes());
        dib.extend_from_slice(&[0; 16]);
        dib.extend_from_slice(&colors.to_le_bytes());
        dib.extend_from_slice(&[0; 4]);
        let table = if bits <= 8 && colors == 0 {
            1 << bits
        } else {
            colors as usize
        };
        dib.extend(std::iter::repeat_n(0x7F, table * 4 + rows));
        dib
    };
    seed("agent_dib", "rgb24", bitmap(24, 0, 16));
    seed("agent_dib", "palette8", bitmap(8, 0, 8));
    seed("agent_dib", "palette1-two-colors", bitmap(1, 2, 8));

    let snapshot =
        |name: &str| format!(r#"{{"action": "snapshot", "params": {{"name": "{name}"}}}}"#);
    let host = |label: &str, bytes: Vec<u8>| ("agent_host_request", label.to_string(), bytes);
    let requests = [
        host("ok-list", framed(br#"{"action": "list"}"#, b"")),
        host("ok-restart", framed(br#"{"action": "restart"}"#, b"")),
        host(
            "ok-revert",
            framed(
                br#"{"action": "revert", "params": {"snapshot": "before-tests"}}"#,
                b"",
            ),
        ),
        host(
            "ok-snapshot",
            framed(snapshot("before-tests").as_bytes(), b""),
        ),
        host(
            "ok-snapshot-memory",
            framed(
                br#"{"action": "snapshot", "params": {"memory": true}}"#,
                b"",
            ),
        ),
        host("ok-status", framed(br#"{"action": "status"}"#, b"")),
        host(
            "bad-cut-short",
            [header(20, 0), br#"{"action""#.to_vec()].concat(),
        ),
        host(
            "bad-data-part",
            [header(20, 1), br#"{"action": "status"}x"#.to_vec()].concat(),
        ),
        host("bad-empty-json", header(0, 0)),
        host("bad-huge-header", vec![0xFF; 8]),
        host(
            "bad-name-bidi",
            framed(snapshot("a\u{202E}b").as_bytes(), b""),
        ),
        host(
            "bad-name-control",
            framed(snapshot(r"a\u0007b").as_bytes(), b""),
        ),
        host("bad-name-empty", framed(snapshot("").as_bytes(), b"")),
        host(
            "bad-name-long",
            framed(snapshot(&"a".repeat(101)).as_bytes(), b""),
        ),
        host(
            "bad-name-tag",
            framed(
                "{\"action\": \"revert\", \"params\": {\"snapshot\": \"a\u{E0041}\"}}".as_bytes(),
                b"",
            ),
        ),
        host("bad-not-json", framed(b"not json", b"")),
        host(
            "bad-oversize-header",
            [header(0x4001, 0), b"{".to_vec()].concat(),
        ),
        host(
            "bad-unknown-action",
            framed(br#"{"action": "shutdown"}"#, b""),
        ),
        host(
            "bad-unknown-field",
            framed(
                br#"{"action": "snapshot", "params": {"name": "x", "size": 1}}"#,
                b"",
            ),
        ),
    ];
    seeds.extend(requests);
    seeds.extend(atspi::seeds());

    let typed = events(&[
        (EV_KEY, 42, 1),
        (0, 0, 0),
        (EV_KEY, 30, 1),
        (0, 0, 0),
        (EV_KEY, 30, 0),
        (0, 0, 0),
        (EV_KEY, 42, 0),
        (0, 0, 0),
    ]);
    let clicked = events(&[
        (EV_ABS, 0, 16384),
        (EV_ABS, 1, 0),
        (EV_KEY, 0x110, 1),
        (0, 0, 0),
        (EV_ABS, 0, 32767),
        (EV_ABS, 1, 32767),
        (EV_KEY, 0x110, 0),
        (0, 0, 0),
    ]);
    let scrolled = events(&[
        (EV_REL, 0x08, -3),
        (EV_REL, 0x0b, -360),
        (EV_REL, 0x0c, 60),
        (0, 0, 0),
    ]);
    let held = events(&[(EV_KEY, 29, 1), (EV_KEY, 0x111, 1), (0, 0, 0)]);
    let refused = events(&[(EV_KEY, 30, 1), (0, 0, 0), (0x11, 1, 1), (EV_KEY, 31, 1)]);
    seeds.push((
        "agent_input",
        "typed".to_string(),
        [vec![8], typed.clone()].concat(),
    ));
    seeds.push((
        "agent_input",
        "typed-in-parts".to_string(),
        [vec![3], typed].concat(),
    ));
    seeds.push((
        "agent_input",
        "clicked".to_string(),
        [vec![64], clicked].concat(),
    ));
    seeds.push((
        "agent_input",
        "scrolled".to_string(),
        [vec![255], scrolled].concat(),
    ));
    seeds.push((
        "agent_input",
        "held-at-the-end".to_string(),
        [vec![8], held.clone()].concat(),
    ));
    seeds.push((
        "agent_input",
        "cut".to_string(),
        [vec![8], held[..13].to_vec()].concat(),
    ));
    seeds.push((
        "agent_input",
        "refused".to_string(),
        [vec![16], refused].concat(),
    ));

    let asked = dns_wire::query(0x1234, "intranet.corp.example", 1, Some(1232));
    let plain = dns_wire::query(0x1234, "intranet.corp.example", 1, None);
    let answered = dns_wire::answer(&plain, [10, 1, 2, 3]);
    let domains = dns_wire::frame(
        dns_wire::DOMAINS,
        0,
        &dns_wire::encode_domains(&["corp.example", "lab_2.internal"]),
    );
    let mut looped = answered.clone();
    looped[7] = 2;
    let at = looped.len();
    looped.extend_from_slice(&[0xC0, at as u8, 0, 1, 0, 1, 0, 0, 0, 0, 0, 0]);
    let mut update = asked.clone();
    update[2] = 5 << 3;
    for (label, size, query, frames) in [
        (
            "answered",
            255,
            asked.clone(),
            vec![
                domains.clone(),
                dns_wire::frame(dns_wire::ANSWER, 1, &answered),
            ],
        ),
        (
            "in-parts",
            3,
            asked.clone(),
            vec![
                dns_wire::frame(dns_wire::ANSWER, 1, &answered),
                domains.clone(),
            ],
        ),
        (
            "late-and-made-up",
            64,
            asked.clone(),
            vec![
                dns_wire::frame(dns_wire::ANSWER, 1, &answered),
                dns_wire::frame(dns_wire::ANSWER, 1, &answered),
                dns_wire::frame(dns_wire::ANSWER, 9, &answered),
            ],
        ),
        (
            "pointer-loop",
            255,
            asked.clone(),
            vec![dns_wire::frame(dns_wire::ANSWER, 1, &looped)],
        ),
        (
            "domain-with-a-space",
            255,
            asked.clone(),
            vec![dns_wire::frame(
                dns_wire::DOMAINS,
                0,
                &[3, b'a', b' ', b'b', 0],
            )],
        ),
        ("update", 255, update, vec![]),
        (
            "root",
            255,
            dns_wire::query(1, "", 2, None),
            vec![dns_wire::frame(dns_wire::ANSWER, 1, &[0; 12])],
        ),
    ] {
        seeds.push((
            "agent_dns",
            label.to_string(),
            dns_seed(size, &query, &frames),
        ));
    }
    seeds
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::{Path, PathBuf};
    use std::sync::mpsc;
    use std::time::Duration;

    fn corpus() -> PathBuf {
        Path::new(env!("CARGO_MANIFEST_DIR")).join("fuzz/corpus")
    }

    // A target's run of one input, on a thread of its own, within 10 seconds, as `make fuzz` holds an input to.
    fn run(target: Target, bytes: Vec<u8>, name: &str) {
        let (sender, receiver) = mpsc::channel();
        std::thread::Builder::new()
            .stack_size(64 << 20)
            .spawn(move || {
                target(&bytes);
                let _ = sender.send(());
            })
            .unwrap();
        match receiver.recv_timeout(Duration::from_secs(10)) {
            Ok(()) => {}
            Err(mpsc::RecvTimeoutError::Timeout) => panic!("{name} ran for over 10 seconds"),
            Err(mpsc::RecvTimeoutError::Disconnected) => panic!("{name} failed"),
        }
    }

    // Every committed input of every target: seeds and the crash-* files of fixed findings. A local caller's ok-*
    // frames parse and its bad-* frames do not (ADR-0131).
    #[test]
    fn replays_every_corpus() {
        let mut folders: Vec<String> = std::fs::read_dir(corpus())
            .unwrap()
            .map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned())
            .filter(|name| !name.starts_with('.'))
            .collect();
        folders.sort();
        let mut names: Vec<String> = TARGETS.iter().map(|(name, _)| name.to_string()).collect();
        names.sort();
        assert_eq!(
            folders, names,
            "a corpus folder for each target and no other"
        );
        for (target, body) in TARGETS {
            let mut inputs: Vec<PathBuf> = std::fs::read_dir(corpus().join(target))
                .unwrap()
                .map(|entry| entry.unwrap().path())
                .filter(|path| !path.file_name().unwrap().to_string_lossy().starts_with('.'))
                .collect();
            inputs.sort();
            assert!(!inputs.is_empty(), "{target} has no corpus");
            for path in inputs {
                let bytes = std::fs::read(&path).unwrap();
                let name = format!("{target}/{}", path.file_name().unwrap().to_string_lossy());
                if target == "agent_host_request" {
                    let label = path.file_name().unwrap().to_string_lossy().into_owned();
                    if label.starts_with("seed-ok-") {
                        assert!(request(&bytes).is_ok(), "{name} parses");
                    } else if label.starts_with("seed-bad-") {
                        assert!(request(&bytes).is_err(), "{name} is refused");
                    }
                }
                run(body, bytes, &name);
            }
        }
    }

    // The target takes the login screen's seed past the frames, to the helper's request and the agent's answer.
    #[test]
    fn the_login_seed_reaches_the_helpers_request_and_the_agents_answer() {
        let bytes = std::fs::read(corpus().join("agent_helper_wire/seed-login-focus")).unwrap();
        let [(request, _, _), (_, answer, _)] = helper_frames(&bytes).try_into().unwrap();
        assert_eq!(
            request,
            Ok(logon_wire::Request::Focus(logon_wire::Params {
                wait_ms: 3000
            }))
        );
        assert_eq!(answer, Ok(logon_wire::Focus::PasswordBox));
    }

    // And the display's seed to the mode and the answer that it is.
    #[test]
    fn the_display_seed_reaches_the_helpers_request_and_the_agents_answer() {
        let bytes = std::fs::read(corpus().join("agent_helper_wire/seed-login-display")).unwrap();
        let [(request, _, _), (_, _, answer)] = helper_frames(&bytes).try_into().unwrap();
        assert_eq!(
            request,
            Ok(logon_wire::Request::Display(logon_wire::Mode {
                width: 2560,
                height: 1600
            }))
        );
        assert_eq!(
            answer,
            Ok(logon_wire::Shown {
                width: 2560,
                height: 1600,
                dpi: 96
            })
        );
    }

    // OSMATES_FUZZ_WRITE_SEEDS=1 cargo test writes_seeds: the seed-* files again, once an encoding changed; crash-*
    // files stay.
    #[test]
    fn writes_seeds() {
        if std::env::var("OSMATES_FUZZ_WRITE_SEEDS").as_deref() != Ok("1") {
            return;
        }
        for (target, _) in TARGETS {
            let folder = corpus().join(target);
            std::fs::create_dir_all(&folder).unwrap();
            for entry in std::fs::read_dir(&folder).unwrap() {
                let path = entry.unwrap().path();
                if path
                    .file_name()
                    .unwrap()
                    .to_string_lossy()
                    .starts_with("seed-")
                {
                    std::fs::remove_file(path).unwrap();
                }
            }
        }
        for (target, label, bytes) in seeds() {
            std::fs::write(corpus().join(target).join(format!("seed-{label}")), bytes).unwrap();
        }
    }

    // The gitignore tests' patterns and paths, both ways of folding case.
    #[test]
    fn pruned_wildmatch_agrees_with_the_reference() {
        let patterns = [
            "doc/frotz",
            "frotz",
            "foo/*",
            "**/foo",
            "**/foo/bar",
            "abc/**",
            "a/**/b",
            "a**b",
            "a/x**/b",
            "*.log",
            "/*.log",
            "file[0-9].txt",
            "file[!0-9].txt",
            "?.c",
            "keep.log",
            "*.tmp",
            "out",
            "\\#notes",
            "\\!bang",
            "a.txt",
            "space\\ ",
            "star\\*",
            "[[:digit:]]x",
            "foo[",
            "*[ab",
            "Build",
            "*.LOG",
            "**",
            "*",
            "**/",
            "*/",
            "a\\",
            "[]a]",
            "[!]a]",
            "[a-]",
            "*a*a*b",
            "a/**/**/b",
            "**/*",
            "*/*/b",
            "[[:alpha:]",
            "x*/y",
            "**\\/b",
            "a/**\\/b",
            "\\Build",
        ];
        let paths = [
            "doc/frotz",
            "a/doc/frotz",
            "foo/test.json",
            "foo/bar/hello.c",
            "a/b/foo",
            "foo",
            "x/foo/bar",
            "x/foo/y/bar",
            "abc/x/y",
            "abc",
            "a/b",
            "a/x/b",
            "a/x/y/b",
            "a/xb",
            "axyb",
            "build/out/a.log",
            "build/a.log",
            "a.log",
            "file7.txt",
            "filex.txt",
            "x.c",
            "keep.log",
            "sub/a.tmp",
            "#notes",
            "!bang",
            "a.txt",
            "space ",
            "star*",
            "starx",
            "7x",
            "foo[",
            "x[ab",
            "build",
            "x/a.log",
            "",
            "a//b",
            "/",
            "]",
            "aaab",
            "aaa/b",
            "xa/y",
            "x/y",
            "Build",
            "a\\",
        ];
        for fold_case in [false, true] {
            for pattern in patterns {
                for path in paths {
                    let mut budget = REFERENCE_BUDGET;
                    let expected = reference_wildmatch(
                        pattern.as_bytes(),
                        path.as_bytes(),
                        fold_case,
                        &mut budget,
                    );
                    assert_eq!(
                        Some(gitignore::wildmatch(
                            pattern.as_bytes(),
                            path.as_bytes(),
                            fold_case
                        )),
                        expected,
                        "{pattern} {path} {fold_case}"
                    );
                }
            }
        }
    }
}
