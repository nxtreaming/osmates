#[cfg(any(unix, test))]
pub mod deadline;
mod record;
mod spawn;
#[cfg(unix)]
pub mod unix;
#[cfg(windows)]
pub mod windows;
// The pure parts of the Windows path, unit-tested on macOS CI.
#[cfg(any(windows, test))]
#[path = "process/windows/command_line.rs"]
mod command_line;
#[cfg(any(windows, test))]
#[path = "process/windows/environment.rs"]
mod environment;

use std::collections::BTreeMap;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;
use record::Record;
pub use record::Stream;
#[cfg(target_os = "macos")]
pub use spawn::Exit;

const MAX_RECORDS: usize = 64;

const MAX_TIMEOUT: Duration = Duration::from_secs(60 * 60);

const MAX_WAIT: Duration = Duration::from_secs(10);

// A chunk is the bytes of one message.
const MAX_CHUNK: usize = 512 * 1024;

pub static PROCESSES: Table = Table::new();

// The processes the agent started, oldest first, and the ids of those it is starting. They outlive the connection
// that started them.
pub struct Table {
    slots: Mutex<Slots>,
    settled: Condvar,
}

struct Slots {
    records: Vec<Arc<Record>>,
    starting: Vec<String>,
}

// A slot in the table while a program starts, which it frees unless the program's record takes it.
struct Reservation<'a> {
    table: &'a Table,
    id: String,
    kept: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StartParams {
    // The host picks the id, so that it can ask about a start whose answer it lost.
    pub id: String,
    #[serde(default)]
    pub again: bool,
    pub argv: Vec<String>,
    #[serde(default)]
    pub env: BTreeMap<String, String>,
    pub cwd: Option<String>,
    pub user: Option<String>,
    #[serde(default)]
    pub stdin: bool,
    pub timeout_ms: Option<u64>,
    // As the user signed in at the screen, in that user's session; `user` then names the account expected there.
    #[serde(default)]
    pub desktop: bool,
    pub architecture: Option<Architecture>,
}

#[derive(Debug, Clone, Copy, PartialEq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Architecture {
    Arm64,
    X64,
}

#[derive(Debug, Serialize, PartialEq)]
pub struct Started {
    pub process: String,
    pub pid: u32,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct InputParams {
    pub process: String,
    // Where the request's first byte sits in the program's input.
    pub offset: u64,
    #[serde(default)]
    pub close: bool,
    #[serde(default)]
    pub wait_ms: u64,
}

#[derive(Debug, Serialize)]
pub struct Taken {
    pub taken: u64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct OutputParams {
    pub process: String,
    pub stream: Stream,
    pub offset: u64,
    pub max: usize,
    #[serde(default)]
    pub wait_ms: u64,
}

#[derive(Debug, Serialize)]
pub struct Output {
    pub offset: u64,
    pub end: bool,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct WaitParams {
    pub process: String,
    #[serde(default)]
    pub wait_ms: u64,
}

#[derive(Debug, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Status {
    pub running: bool,
    pub exit_code: Option<i32>,
    pub signal: Option<i32>,
    pub timed_out: bool,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SignalParams {
    pub process: String,
    pub signal: Signal,
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Signal {
    Interrupt,
    Terminate,
    Kill,
}

#[derive(Debug, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ReleaseParams {
    pub process: String,
}

impl Table {
    pub const fn new() -> Table {
        Table {
            slots: Mutex::new(Slots {
                records: Vec::new(),
                starting: Vec::new(),
            }),
            settled: Condvar::new(),
        }
    }

    fn lock(&self) -> MutexGuard<'_, Slots> {
        self.slots
            .lock()
            .expect("the process table lock is never poisoned")
    }

    // The program starts without the table's lock, so that a slow start holds up no one.
    pub fn start(&'static self, params: StartParams) -> Result<Started, RpcError> {
        if !is_process_id(&params.id) {
            return Err(RpcError::invalid_params(
                "id must be 16 lowercase hexadecimal digits",
            ));
        }
        // A start the host sends again never runs a program (ADR-0071).
        if params.again {
            return self.started(&params.id);
        }
        if params.argv.is_empty() {
            return Err(RpcError::invalid_params("argv is empty"));
        }
        let timeout = params.timeout_ms.map(Duration::from_millis);
        if timeout.is_some_and(|timeout| timeout.is_zero() || timeout > MAX_TIMEOUT) {
            return Err(RpcError::invalid_params(format!(
                "timeoutMs must be between 1 and {}",
                MAX_TIMEOUT.as_millis()
            )));
        }
        let reservation = self.reserve(&params.id)?;
        let deadline = timeout.map(|timeout| Instant::now() + timeout);
        let spawned = spawn::spawn(&params)?;
        let pid = spawned.pid;
        let mut slots = self.lock();
        slots.records.push(Record::spawn(
            self,
            params.id.clone(),
            spawned,
            deadline,
            params.desktop,
        ));
        reservation.taken(&mut slots);
        Ok(Started {
            process: params.id,
            pid,
        })
    }

    // What the first start of `id` answered, once it has ended; an id the agent does not hold is no process.
    fn started(&self, id: &str) -> Result<Started, RpcError> {
        let slots = self.lock();
        let slots = self
            .settled
            .wait_while(slots, |slots| {
                slots.starting.iter().any(|other| other == id)
            })
            .expect("the process table lock is never poisoned");
        let record = slots
            .records
            .iter()
            .find(|record| record.id == id)
            .ok_or_else(|| no_such_process(id))?;
        record.touch();
        Ok(Started {
            process: record.id.clone(),
            pid: record.pid,
        })
    }

    fn reserve(&self, id: &str) -> Result<Reservation<'_>, RpcError> {
        let mut slots = self.lock();
        if slots.records.iter().any(|record| record.id == id)
            || slots.starting.iter().any(|other| other == id)
        {
            return Err(RpcError::invalid_params(format!(
                "process id {id} is in use"
            )));
        }
        let mut evicted = None;
        if slots.records.len() + slots.starting.len() >= MAX_RECORDS {
            let Some(index) = slots
                .records
                .iter()
                .enumerate()
                .filter(|(_, record)| record.ended())
                .min_by_key(|(_, record)| record.touched())
                .map(|(index, _)| index)
            else {
                return Err(RpcError::new(
                    RpcError::BUSY,
                    format!("{MAX_RECORDS} processes are already running or starting"),
                ));
            };
            evicted = Some(slots.records.remove(index));
        }
        slots.starting.push(id.to_string());
        drop(slots);
        // Without the table's lock, as a release may wait for the clipboard.
        if let Some(record) = evicted {
            record.release();
        }
        Ok(Reservation {
            table: self,
            id: id.to_string(),
            kept: false,
        })
    }

    pub fn input(&self, params: InputParams, data: &[u8]) -> Result<Taken, RpcError> {
        if data.len() > MAX_CHUNK {
            return Err(RpcError::invalid_params(format!(
                "data must be at most {MAX_CHUNK} bytes"
            )));
        }
        if params.offset.checked_add(data.len() as u64).is_none() {
            return Err(RpcError::invalid_params(
                "offset and data go past the largest offset",
            ));
        }
        let wait = wait_limit(params.wait_ms)?;
        let taken = self
            .find(&params.process)?
            .input(data, params.offset, params.close, wait)?;
        Ok(Taken { taken })
    }

    // The stream's bytes go with the answer.
    pub fn output(&self, params: OutputParams) -> Result<(Output, Vec<u8>), RpcError> {
        if params.max == 0 || params.max > MAX_CHUNK {
            return Err(RpcError::invalid_params(format!(
                "max must be between 1 and {MAX_CHUNK}"
            )));
        }
        let wait = wait_limit(params.wait_ms)?;
        let (data, end) =
            self.find(&params.process)?
                .output(params.stream, params.offset, params.max, wait)?;
        let output = Output {
            offset: params.offset,
            end,
        };
        Ok((output, data))
    }

    pub fn wait(&self, params: WaitParams) -> Result<Status, RpcError> {
        let wait = wait_limit(params.wait_ms)?;
        self.find(&params.process)?.wait(wait)
    }

    pub fn signal(&self, params: SignalParams) -> Result<(), RpcError> {
        self.find(&params.process)?.signal(params.signal)
    }

    pub fn release(&self, params: ReleaseParams) -> Result<(), RpcError> {
        let mut slots = self.lock();
        let index = slots
            .records
            .iter()
            .position(|record| record.id == params.process)
            .ok_or_else(|| no_such_process(&params.process))?;
        let record = slots.records.remove(index);
        drop(slots);
        record.release();
        Ok(())
    }

    fn expire(&self, record: &Arc<Record>) {
        let mut slots = self.lock();
        if record.idle() {
            slots.records.retain(|other| !Arc::ptr_eq(other, record));
            drop(slots);
            record.release();
        }
    }

    fn find(&self, id: &str) -> Result<Arc<Record>, RpcError> {
        let slots = self.lock();
        let record = slots
            .records
            .iter()
            .find(|record| record.id == id)
            .ok_or_else(|| no_such_process(id))?;
        record.touch();
        Ok(Arc::clone(record))
    }
}

impl Reservation<'_> {
    fn taken(mut self, slots: &mut Slots) {
        slots.starting.retain(|other| *other != self.id);
        self.table.settled.notify_all();
        self.kept = true;
    }
}

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        if !self.kept {
            self.table.lock().starting.retain(|other| *other != self.id);
            self.table.settled.notify_all();
        }
    }
}

fn is_process_id(id: &str) -> bool {
    id.len() == 16
        && id
            .bytes()
            .all(|digit| matches!(digit, b'0'..=b'9' | b'a'..=b'f'))
}

fn wait_limit(milliseconds: u64) -> Result<Duration, RpcError> {
    let wait = Duration::from_millis(milliseconds);
    if wait > MAX_WAIT {
        return Err(RpcError::invalid_params(format!(
            "waitMs must be at most {}",
            MAX_WAIT.as_millis()
        )));
    }
    Ok(wait)
}

fn no_such_process(id: &str) -> RpcError {
    RpcError::new(
        RpcError::NO_SUCH_PROCESS,
        format!("there is no process \"{id}\""),
    )
}

// Ids for the programs the agent's own tests start, unique within the test binary, whose tests share the table.
#[cfg(test)]
pub fn test_id() -> String {
    use std::sync::atomic::{AtomicU64, Ordering};
    static NEXT: AtomicU64 = AtomicU64::new(0xa000_0000_0000_0000);
    format!("{:016x}", NEXT.fetch_add(1, Ordering::Relaxed))
}

#[cfg(all(test, unix))]
mod tests {
    use super::record::{IDLE, MAX_HELD, MAX_QUEUED};
    use super::unix::DEFAULT_PATH;
    use super::*;
    use sha2::{Digest, Sha256};
    use std::path::Path;
    use std::thread;
    use std::time::Instant;

    fn params(argv: &[&str]) -> StartParams {
        StartParams {
            id: test_id(),
            again: false,
            argv: argv.iter().map(|argument| argument.to_string()).collect(),
            env: BTreeMap::new(),
            cwd: None,
            user: None,
            stdin: false,
            timeout_ms: None,
            desktop: false,
            architecture: None,
        }
    }

    fn again(id: &str) -> StartParams {
        StartParams {
            id: id.to_string(),
            again: true,
            ..params(&[])
        }
    }

    fn start(params: StartParams) -> String {
        PROCESSES.start(params).unwrap().process
    }

    fn with_input(argv: &[&str]) -> String {
        start(StartParams {
            stdin: true,
            ..params(argv)
        })
    }

    fn input(
        id: &str,
        data: &[u8],
        offset: u64,
        close: bool,
        wait_ms: u64,
    ) -> Result<u64, RpcError> {
        let params = InputParams {
            process: id.into(),
            offset,
            close,
            wait_ms,
        };
        PROCESSES.input(params, data).map(|taken| taken.taken)
    }

    // Sends `data` from `offset` until the program took all of it, and moves `offset` past it.
    fn input_all(id: &str, offset: &mut u64, data: &[u8], close: bool) {
        let end = *offset + data.len() as u64;
        loop {
            let start = (*offset - (end - data.len() as u64)) as usize;
            *offset = input(id, &data[start..], *offset, close, 10_000).unwrap();
            if *offset == end {
                return;
            }
        }
    }

    fn output(
        id: &str,
        stream: Stream,
        offset: u64,
        max: usize,
        wait_ms: u64,
    ) -> Result<(Vec<u8>, bool), RpcError> {
        let (output, data) = PROCESSES.output(OutputParams {
            process: id.into(),
            stream,
            offset,
            max,
            wait_ms,
        })?;
        assert_eq!(output.offset, offset);
        Ok((data, output.end))
    }

    fn read_to_end(id: &str, stream: Stream) -> Vec<u8> {
        let mut bytes = Vec::new();
        loop {
            let (data, end) = output(id, stream, bytes.len() as u64, MAX_CHUNK, 10_000).unwrap();
            bytes.extend(data);
            if end {
                return bytes;
            }
        }
    }

    fn text(id: &str, stream: Stream) -> String {
        String::from_utf8(read_to_end(id, stream)).unwrap()
    }

    fn wait(id: &str, wait_ms: u64) -> Result<Status, RpcError> {
        PROCESSES.wait(WaitParams {
            process: id.into(),
            wait_ms,
        })
    }

    fn finish(id: &str) -> Status {
        loop {
            let status = wait(id, 10_000).unwrap();
            if !status.running {
                return status;
            }
        }
    }

    fn signal(id: &str, signal: Signal) -> Result<(), RpcError> {
        PROCESSES.signal(SignalParams {
            process: id.into(),
            signal,
        })
    }

    fn release(id: &str) -> Result<(), RpcError> {
        PROCESSES.release(ReleaseParams { process: id.into() })
    }

    fn scratch(name: &str) -> String {
        let directory = std::env::temp_dir().join(format!("osmates-agent-{}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join(name);
        let _ = std::fs::remove_file(&path);
        path.to_string_lossy().into_owned()
    }

    // Sends `data` until the program's input queue and pipe take no more, and returns the bytes taken.
    fn fill(id: &str, data: &[u8]) -> u64 {
        let mut offset = 0;
        loop {
            let taken = input(id, data, offset, false, 300).unwrap();
            if taken == offset {
                return offset;
            }
            offset = taken;
        }
    }

    // The programs whose command line holds `marker`, which each test names on its own.
    // A shell that waits for its input without forking, so that pgrep finds the marker once per start.
    fn holding(marker: &str) -> StartParams {
        StartParams {
            stdin: true,
            ..params(&["sh", "-c", "read line", marker])
        }
    }

    fn running(marker: &str) -> usize {
        let output = std::process::Command::new("pgrep")
            .args(["-f", marker])
            .output()
            .unwrap();
        String::from_utf8_lossy(&output.stdout).lines().count()
    }

    #[test]
    fn runs_a_program_with_its_arguments() {
        let id = start(params(&["sh", "-c", "echo out; echo err >&2; exit 3"]));
        assert_eq!(text(&id, Stream::Stdout), "out\n");
        assert_eq!(text(&id, Stream::Stderr), "err\n");
        assert_eq!(
            finish(&id),
            Status {
                running: false,
                exit_code: Some(3),
                signal: None,
                timed_out: false,
            }
        );
        release(&id).unwrap();
    }

    #[test]
    fn arguments_are_not_interpreted_by_a_shell() {
        let id = start(params(&["echo", "$HOME", "; true"]));
        assert_eq!(text(&id, Stream::Stdout), "$HOME ; true\n");
        release(&id).unwrap();
    }

    #[test]
    fn passes_input_environment_and_directory() {
        let mut request = params(&["sh", "-c", "cat; echo \" $GREETING\"; pwd"]);
        request.stdin = true;
        request.env.insert("GREETING".into(), "hi".into());
        request.cwd = Some("/".into());
        let id = start(request);
        input_all(&id, &mut 0, b"hello", true);
        assert_eq!(text(&id, Stream::Stdout), "hello hi\n/\n");
        release(&id).unwrap();
    }

    #[test]
    fn the_environment_starts_clean() {
        let id = start(params(&[
            "sh",
            "-c",
            "echo \"$PATH|$LANG|${CARGO:-unset}\"",
        ]));
        assert_eq!(
            text(&id, Stream::Stdout),
            format!("{DEFAULT_PATH}|C.UTF-8|unset\n")
        );
        release(&id).unwrap();
    }

    #[test]
    fn streams_a_large_payload_both_ways() {
        let mut seed = 0x9e37_79b9_7f4a_7c15u64;
        let payload: Arc<Vec<u8>> = Arc::new(
            (0..64 << 20)
                .map(|_| {
                    seed ^= seed << 13;
                    seed ^= seed >> 7;
                    seed ^= seed << 17;
                    (seed >> 32) as u8
                })
                .collect(),
        );
        let id = with_input(&["cat"]);
        let writer = {
            let (id, payload) = (id.clone(), Arc::clone(&payload));
            thread::spawn(move || {
                let mut sent = Sha256::new();
                let mut offset = 0;
                for chunk in payload.chunks(MAX_CHUNK) {
                    input_all(&id, &mut offset, chunk, false);
                    sent.update(chunk);
                }
                input_all(&id, &mut offset, &[], true);
                sent.finalize()
            })
        };
        let mut received = Sha256::new();
        let mut offset = 0;
        loop {
            let (data, end) = output(&id, Stream::Stdout, offset, MAX_CHUNK, 10_000).unwrap();
            offset += data.len() as u64;
            received.update(&data);
            if end {
                break;
            }
        }
        assert_eq!(offset, payload.len() as u64);
        assert_eq!(writer.join().unwrap(), received.finalize());
        assert_eq!(finish(&id).exit_code, Some(0));
        release(&id).unwrap();
    }

    #[test]
    fn a_process_that_floods_its_output_waits_for_the_host() {
        let size = 3 * MAX_HELD;
        let id = start(params(&["head", "-c", &size.to_string(), "/dev/zero"]));
        assert!(wait(&id, 500).unwrap().running);
        let record = PROCESSES.find(&id).unwrap();
        assert_eq!(record.held_bytes(Stream::Stdout), MAX_HELD);
        let mut offset = 0;
        loop {
            let (data, end) = output(&id, Stream::Stdout, offset, MAX_CHUNK, 10_000).unwrap();
            assert!(record.held_bytes(Stream::Stdout) <= MAX_HELD);
            offset += data.len() as u64;
            if end {
                break;
            }
        }
        assert_eq!(offset, size as u64);
        assert_eq!(finish(&id).exit_code, Some(0));
        release(&id).unwrap();
    }

    #[test]
    fn an_offset_drops_the_output_before_it() {
        let id = start(params(&["printf", "hello world"]));
        let (data, _) = output(&id, Stream::Stdout, 0, 5, 10_000).unwrap();
        assert_eq!(data, b"hello");
        let (data, _) = output(&id, Stream::Stdout, 0, 5, 0).unwrap();
        assert_eq!(data, b"hello");

        let (data, _) = output(&id, Stream::Stdout, 5, 3, 0).unwrap();
        assert_eq!(data, b" wo");
        let error = output(&id, Stream::Stdout, 4, 5, 0).unwrap_err();
        assert_eq!(error.code, RpcError::DISCARDED);
        assert_eq!(error.data.unwrap()["available"], 5);
        let error = output(&id, Stream::Stdout, 12, 5, 0).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);

        let (data, end) = output(&id, Stream::Stdout, 11, 5, 10_000).unwrap();
        assert_eq!((data, end), (Vec::new(), true));
        release(&id).unwrap();
    }

    #[test]
    fn output_waits_for_bytes_until_its_wait_passes() {
        let id = start(params(&["sh", "-c", "sleep 0.5; echo late"]));
        let started = Instant::now();
        let (data, end) = output(&id, Stream::Stdout, 0, MAX_CHUNK, 200).unwrap();
        assert!(started.elapsed() >= Duration::from_millis(200));
        assert_eq!((data, end), (Vec::new(), false));
        let (data, _) = output(&id, Stream::Stdout, 0, MAX_CHUNK, 10_000).unwrap();
        assert_eq!(data, b"late\n");
        release(&id).unwrap();
    }

    #[test]
    fn input_takes_what_fits_and_waits_no_longer_than_asked() {
        let ready = scratch("ready");
        let script = format!("while [ ! -e {ready} ]; do sleep 0.05; done; cat > /dev/null");
        let id = with_input(&["sh", "-c", &script]);
        let chunk = vec![7u8; MAX_CHUNK];
        let mut offset = 0;
        loop {
            let taken = input(&id, &chunk, offset, false, 300).unwrap();
            let accepted = taken - offset;
            offset = taken;
            if accepted == 0 {
                break;
            }
        }
        assert!(offset >= MAX_QUEUED as u64);

        let started = Instant::now();
        assert_eq!(input(&id, &chunk, offset, false, 300).unwrap(), offset);
        assert!(started.elapsed() >= Duration::from_millis(300));

        std::fs::write(&ready, b"").unwrap();
        input_all(&id, &mut offset, &chunk, true);
        assert_eq!(finish(&id).exit_code, Some(0));
        release(&id).unwrap();
    }

    #[test]
    fn takes_each_input_byte_once() {
        let id = with_input(&["cat"]);
        assert_eq!(input(&id, b"abc", 0, false, 1000).unwrap(), 3);
        assert_eq!(input(&id, b"abcdef", 0, false, 1000).unwrap(), 6);
        assert_eq!(input(&id, b"def", 3, false, 1000).unwrap(), 6);
        assert_eq!(input(&id, b"", 6, true, 1000).unwrap(), 6);
        assert_eq!(text(&id, Stream::Stdout), "abcdef");
        release(&id).unwrap();
    }

    #[test]
    fn refuses_an_input_offset_past_what_it_took() {
        let id = with_input(&["cat"]);
        assert_eq!(input(&id, b"ab", 0, false, 1000).unwrap(), 2);
        let error = input(&id, b"x", 3, false, 1000).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        assert!(error.message.contains("beyond the 2 bytes taken"));
        let error = input(&id, b"x", u64::MAX, false, 0).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        release(&id).unwrap();
    }

    #[test]
    fn a_repeated_input_waits_for_the_one_in_progress() {
        let ready = scratch("repeated-ready");
        let script = format!("while [ ! -e {ready} ]; do sleep 0.05; done; wc -c");
        let id = with_input(&["sh", "-c", &script]);
        let chunk = vec![1u8; MAX_CHUNK];
        let offset = fill(&id, &chunk);
        let send = || {
            let (id, chunk) = (id.clone(), chunk.clone());
            thread::spawn(move || input(&id, &chunk, offset, false, 5_000))
        };
        let first = send();
        thread::sleep(Duration::from_millis(200));
        let repeated = send();
        thread::sleep(Duration::from_millis(200));
        std::fs::write(&ready, b"").unwrap();
        let first = first.join().unwrap().unwrap();
        let repeated = repeated.join().unwrap().unwrap();
        assert!(offset < first && first <= repeated);
        let mut taken = repeated;
        input_all(
            &id,
            &mut taken,
            &chunk[(repeated - offset) as usize..],
            true,
        );
        assert_eq!(taken, offset + MAX_CHUNK as u64);
        assert_eq!(text(&id, Stream::Stdout).trim(), taken.to_string());
        release(&id).unwrap();
    }

    #[test]
    fn closes_input_only_once_its_end_is_taken() {
        let ready = scratch("closing-ready");
        let script = format!("while [ ! -e {ready} ]; do sleep 0.05; done; wc -c");
        let id = with_input(&["sh", "-c", &script]);
        let data = vec![2u8; MAX_CHUNK];
        let mut offset = fill(&id, &data);
        assert_eq!(input(&id, &data, offset, true, 0).unwrap(), offset);
        assert_eq!(input(&id, b"x", offset, false, 0).unwrap(), offset);
        std::fs::write(&ready, b"").unwrap();
        input_all(&id, &mut offset, &data, true);
        assert_eq!(
            input(&id, b"y", offset, false, 0).unwrap_err().code,
            RpcError::INPUT_CLOSED
        );
        let last = offset - data.len() as u64;
        assert_eq!(input(&id, &data, last, true, 0).unwrap(), offset);
        assert_eq!(text(&id, Stream::Stdout).trim(), offset.to_string());
        release(&id).unwrap();
    }

    #[test]
    fn refuses_input_to_a_closed_pipe() {
        let id = start(params(&["cat"]));
        assert_eq!(
            input(&id, b"x", 0, false, 0).unwrap_err().code,
            RpcError::INPUT_CLOSED
        );
        release(&id).unwrap();

        let id = with_input(&["cat"]);
        assert_eq!(input(&id, b"x", 0, true, 0).unwrap(), 1);
        assert_eq!(
            input(&id, b"y", 1, false, 0).unwrap_err().code,
            RpcError::INPUT_CLOSED
        );
        assert_eq!(text(&id, Stream::Stdout), "x");
        release(&id).unwrap();

        // The writer finds out at its first write that nothing reads any more.
        let id = with_input(&["true"]);
        finish(&id);
        let deadline = Instant::now() + Duration::from_secs(5);
        let mut offset = 0;
        let error = loop {
            match input(&id, b"x", offset, false, 0) {
                Ok(taken) if Instant::now() < deadline => {
                    offset = taken;
                    thread::sleep(Duration::from_millis(20))
                }
                outcome => break outcome.unwrap_err(),
            }
        };
        assert_eq!(error.code, RpcError::INPUT_CLOSED);
        release(&id).unwrap();
    }

    #[test]
    fn kills_a_process_that_runs_too_long() {
        let started = Instant::now();
        let id = start(StartParams {
            timeout_ms: Some(300),
            ..params(&["sh", "-c", "echo started; sleep 30"])
        });
        let status = finish(&id);
        assert!(started.elapsed() < Duration::from_secs(5));
        assert!(status.timed_out);
        assert_eq!(status.signal, Some(libc::SIGKILL));
        assert_eq!(text(&id, Stream::Stdout), "started\n");
        release(&id).unwrap();
    }

    #[test]
    fn kills_background_processes_that_keep_the_output_open() {
        let started = Instant::now();
        let id = start(StartParams {
            timeout_ms: Some(300),
            ..params(&["sh", "-c", "sleep 30 & echo done"])
        });
        assert_eq!(text(&id, Stream::Stdout), "done\n");
        assert!(started.elapsed() < Duration::from_secs(5));
        let status = finish(&id);
        assert_eq!(status.exit_code, Some(0));
        assert!(status.timed_out);
        release(&id).unwrap();
    }

    #[test]
    fn signals_and_releases_the_group() {
        let id = start(params(&["sleep", "30"]));
        signal(&id, Signal::Terminate).unwrap();
        assert_eq!(finish(&id).signal, Some(libc::SIGTERM));
        signal(&id, Signal::Kill).unwrap();
        release(&id).unwrap();
        assert_eq!(wait(&id, 0).unwrap_err().code, RpcError::NO_SUCH_PROCESS);

        let marker = scratch("released");
        let id = start(params(&["sh", "-c", &format!("sleep 0.3; touch {marker}")]));
        release(&id).unwrap();
        thread::sleep(Duration::from_millis(800));
        assert!(!Path::new(&marker).exists());
    }

    #[test]
    fn wait_answers_when_the_process_ends() {
        let id = start(params(&["sleep", "0.5"]));
        assert!(wait(&id, 0).unwrap().running);
        let started = Instant::now();
        let status = wait(&id, 10_000).unwrap();
        assert!(started.elapsed() < Duration::from_secs(5));
        assert!(!status.running);
        assert_eq!(status.exit_code, Some(0));
        release(&id).unwrap();
    }

    #[test]
    fn an_unknown_process_is_an_error() {
        let id = "0123456789abcdef";
        let codes = [
            input(id, b"x", 0, false, 0).unwrap_err().code,
            output(id, Stream::Stdout, 0, 1, 0).unwrap_err().code,
            wait(id, 0).unwrap_err().code,
            signal(id, Signal::Kill).unwrap_err().code,
            release(id).unwrap_err().code,
        ];
        assert_eq!(codes, [RpcError::NO_SUCH_PROCESS; 5]);
    }

    #[test]
    fn start_answers_the_pid() {
        let request = params(&["sleep", "30"]);
        let id = request.id.clone();
        let started = PROCESSES.start(request).unwrap();
        assert_eq!(started.process, id);
        // SAFETY: signal 0 only checks that the process exists.
        assert_eq!(unsafe { libc::kill(started.pid as libc::pid_t, 0) }, 0);
        release(&id).unwrap();
    }

    #[test]
    fn a_repeated_start_answers_without_starting() {
        let marker = format!("osmates-repeat-{}", test_id());
        let request = holding(&marker);
        let id = request.id.clone();
        let first = PROCESSES.start(request).unwrap();
        let repeated = PROCESSES.start(again(&id)).unwrap();
        assert_eq!(repeated, first);
        assert_eq!(running(&marker), 1);
        release(&id).unwrap();
    }

    #[test]
    fn a_first_start_refuses_an_id_in_use() {
        let request = params(&["sleep", "30"]);
        let id = request.id.clone();
        start(request);
        let error = PROCESSES
            .start(StartParams {
                id: id.clone(),
                ..params(&["true"])
            })
            .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        assert_eq!(error.message, format!("process id {id} is in use"));
        release(&id).unwrap();
    }

    #[test]
    fn a_repeated_start_never_spawns() {
        let marker = format!("osmates-never-{}", test_id());
        let request = StartParams {
            again: true,
            ..holding(&marker)
        };
        let error = PROCESSES.start(request).unwrap_err();
        assert_eq!(error.code, RpcError::NO_SUCH_PROCESS);
        assert_eq!(running(&marker), 0);
    }

    // As `start` does it, with the program spawned by the test while the start sent again waits.
    #[test]
    fn a_repeated_start_waits_for_the_first() {
        static TABLE: Table = Table::new();
        let marker = format!("osmates-waits-{}", test_id());
        let request = holding(&marker);
        let id = request.id.clone();
        let reservation = TABLE.reserve(&id).unwrap();
        let repeated = {
            let id = id.clone();
            thread::spawn(move || TABLE.start(again(&id)))
        };
        thread::sleep(Duration::from_millis(200));
        assert!(!repeated.is_finished());
        let spawned = spawn::spawn(&request).unwrap();
        let pid = spawned.pid;
        {
            let mut slots = TABLE.lock();
            slots
                .records
                .push(Record::spawn(&TABLE, id.clone(), spawned, None, false));
            reservation.taken(&mut slots);
        }
        let answer = repeated.join().unwrap().unwrap();
        assert_eq!(
            answer,
            Started {
                process: id.clone(),
                pid
            }
        );
        assert_eq!(running(&marker), 1);
        TABLE.release(ReleaseParams { process: id }).unwrap();

        let id = test_id();
        let reservation = TABLE.reserve(&id).unwrap();
        let repeated = {
            let id = id.clone();
            thread::spawn(move || TABLE.start(again(&id)))
        };
        thread::sleep(Duration::from_millis(100));
        drop(reservation);
        let error = repeated.join().unwrap().unwrap_err();
        assert_eq!(error.code, RpcError::NO_SUCH_PROCESS);
    }

    #[test]
    fn refuses_an_id_that_is_not_sixteen_hex_digits() {
        for id in [
            "",
            "0123456789abcde",
            "0123456789abcdef0",
            "0123456789ABCDEF",
            "0123456789abcdeg",
            "../../etc/passwd",
        ] {
            for again in [false, true] {
                let request = StartParams {
                    id: id.to_string(),
                    again,
                    ..params(&["true"])
                };
                let error = PROCESSES.start(request).unwrap_err();
                assert_eq!(error.code, RpcError::INVALID_PARAMS, "{id:?}");
            }
        }
        let error = RpcError::from(
            serde_json::from_value::<StartParams>(serde_json::json!({ "argv": ["true"] }))
                .unwrap_err(),
        );
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
    }

    #[test]
    fn keeps_an_ended_program_longer_than_the_host_follows() {
        assert!(IDLE > Duration::from_secs(60 * 60));
        let id = start(params(&["true"]));
        finish(&id);
        let record = PROCESSES.find(&id).unwrap();
        assert!(!record.idle_after(Duration::from_secs(60 * 60)));
        assert!(record.idle_after(IDLE));
        release(&id).unwrap();
    }

    #[test]
    fn evicts_the_ended_program_asked_about_longest_ago() {
        static TABLE: Table = Table::new();
        let start = |argv: &[&str]| TABLE.start(params(argv)).unwrap().process;
        let status = |id: &String, wait_ms| {
            TABLE.wait(WaitParams {
                process: id.clone(),
                wait_ms,
            })
        };
        let ended = [start(&["true"]), start(&["true"])];
        for id in &ended {
            while status(id, 10_000).unwrap().running {}
        }
        thread::sleep(Duration::from_millis(10));
        status(&ended[0], 0).unwrap();
        let running: Vec<String> = (ended.len()..MAX_RECORDS)
            .map(|_| start(&["sleep", "30"]))
            .collect();
        let newest = start(&["sleep", "30"]);
        assert!(status(&ended[0], 0).is_ok());
        assert_eq!(
            status(&ended[1], 0).unwrap_err().code,
            RpcError::NO_SUCH_PROCESS
        );
        for id in running.into_iter().chain([newest, ended[0].clone()]) {
            TABLE.release(ReleaseParams { process: id }).unwrap();
        }
    }

    #[test]
    fn keeps_a_limited_number_of_records() {
        static TABLE: Table = Table::new();
        let start = |argv: &[&str]| TABLE.start(params(argv)).unwrap().process;
        let finish = |id: &String| loop {
            let params = WaitParams {
                process: id.clone(),
                wait_ms: 10_000,
            };
            if !TABLE.wait(params).unwrap().running {
                return;
            }
        };
        let known = |id: &String| {
            let params = WaitParams {
                process: id.clone(),
                wait_ms: 0,
            };
            TABLE.wait(params).is_ok()
        };

        let ended = [start(&["true"]), start(&["true"])];
        ended.iter().for_each(finish);
        let mut running: Vec<String> = (ended.len()..MAX_RECORDS)
            .map(|_| start(&["sleep", "30"]))
            .collect();
        running.push(start(&["sleep", "30"]));
        assert!(!known(&ended[0]) && known(&ended[1]));
        running.push(start(&["sleep", "30"]));
        assert!(!known(&ended[1]));
        assert!(running.iter().all(known));

        let error = TABLE.start(params(&["true"])).unwrap_err();
        assert_eq!(error.code, RpcError::BUSY);
        for id in running {
            TABLE.release(ReleaseParams { process: id }).unwrap();
        }
    }

    #[test]
    fn refuses_malformed_start_fields() {
        for params in [
            serde_json::json!({ "id": "0123456789abcdef", "argv": ["true"], "architecture": "x86" }),
            serde_json::json!({ "id": "0123456789abcdef", "argv": ["true"], "desktop": "yes" }),
            serde_json::json!({ "id": "0123456789abcdef", "argv": ["true"], "again": "yes" }),
        ] {
            let error = RpcError::from(serde_json::from_value::<StartParams>(params).unwrap_err());
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
        }
        let params: StartParams = serde_json::from_value(serde_json::json!({
            "id": "0123456789abcdef", "argv": ["true"], "desktop": true, "architecture": "x64",
        }))
        .unwrap();
        assert!(params.desktop);
        assert!(!params.again);
        assert_eq!(params.architecture, Some(Architecture::X64));
    }

    #[test]
    fn a_start_holds_a_slot_not_the_lock() {
        static TABLE: Table = Table::new();
        let reservations: Vec<_> = (0..MAX_RECORDS / 2)
            .map(|_| TABLE.reserve(&test_id()).unwrap())
            .collect();
        let running: Vec<String> = (reservations.len()..MAX_RECORDS)
            .map(|_| TABLE.start(params(&["sleep", "30"])).unwrap().process)
            .collect();
        assert_eq!(
            TABLE.start(params(&["true"])).unwrap_err().code,
            RpcError::BUSY
        );
        assert_eq!(
            TABLE.reserve(&test_id()).err().unwrap().code,
            RpcError::BUSY
        );
        assert!(TABLE.find(&running[0]).is_ok());

        drop(reservations);
        let started = TABLE.start(params(&["true"])).unwrap().process;
        assert!(TABLE.lock().starting.is_empty());
        let error = TABLE
            .start(params(&["osmates-no-such-program"]))
            .unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(TABLE.lock().starting.is_empty());
        for id in running.into_iter().chain([started]) {
            TABLE.release(ReleaseParams { process: id }).unwrap();
        }
    }

    #[test]
    fn a_missing_program_is_a_system_error() {
        let error = PROCESSES
            .start(params(&["osmates-no-such-program"]))
            .unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(
            error
                .message
                .starts_with("cannot run osmates-no-such-program")
        );
    }

    #[test]
    fn refuses_invalid_requests() {
        let refused = |params| PROCESSES.start(params).unwrap_err().code;
        assert_eq!(refused(params(&[])), RpcError::INVALID_PARAMS);
        for timeout in [0, MAX_TIMEOUT.as_millis() as u64 + 1] {
            let request = StartParams {
                timeout_ms: Some(timeout),
                ..params(&["true"])
            };
            assert_eq!(refused(request), RpcError::INVALID_PARAMS);
        }
        let request = StartParams {
            user: Some("osmates-no-such-user".into()),
            ..params(&["true"])
        };
        assert_eq!(refused(request), RpcError::INVALID_PARAMS);

        let id = with_input(&["cat"]);
        let too_long = vec![0; MAX_CHUNK + 1];
        assert_eq!(
            input(&id, &too_long, 0, false, 0).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            input(&id, b"x", 0, false, 10_001).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
        for max in [0, MAX_CHUNK + 1] {
            let error = output(&id, Stream::Stdout, 0, max, 0).unwrap_err();
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
        }
        assert_eq!(
            wait(&id, 10_001).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
        release(&id).unwrap();
    }
}
