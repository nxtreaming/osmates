mod record;
mod spawn;
#[cfg(unix)]
mod unix;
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
use std::hash::{BuildHasher, Hasher, RandomState};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use crate::protocol::RpcError;
use record::Record;
pub use record::Stream;

const MAX_RECORDS: usize = 64;

const MAX_TIMEOUT: Duration = Duration::from_secs(60 * 60);

const MAX_WAIT: Duration = Duration::from_secs(10);

// A chunk is the bytes of one message.
const MAX_CHUNK: usize = 512 * 1024;

pub static PROCESSES: Table = Table::new();

// The processes the agent started, oldest first, and the slots of those it is starting. They outlive the connection
// that started them.
pub struct Table(Mutex<Slots>);

struct Slots {
    records: Vec<Arc<Record>>,
    reserved: usize,
}

// A slot in the table while a program starts, which it frees unless the program's record takes it.
struct Reservation<'a> {
    table: &'a Table,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct StartParams {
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

#[derive(Debug, Serialize)]
pub struct Started {
    pub process: String,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct InputParams {
    pub process: String,
    #[serde(default)]
    pub close: bool,
    #[serde(default)]
    pub wait_ms: u64,
}

#[derive(Debug, Serialize)]
pub struct Accepted {
    pub accepted: usize,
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
        Table(Mutex::new(Slots {
            records: Vec::new(),
            reserved: 0,
        }))
    }

    fn lock(&self) -> MutexGuard<'_, Slots> {
        self.0
            .lock()
            .expect("the process table lock is never poisoned")
    }

    // The program starts without the table's lock, so that a slow start holds up no one.
    pub fn start(&'static self, params: StartParams) -> Result<Started, RpcError> {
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
        let reservation = self.reserve()?;
        let deadline = timeout.map(|timeout| Instant::now() + timeout);
        let spawned = spawn::spawn(&params)?;
        let mut slots = self.lock();
        let id = loop {
            // RandomState's keys come from the system's random source.
            let id = format!("{:016x}", RandomState::new().build_hasher().finish());
            if !slots.records.iter().any(|record| record.id == id) {
                break id;
            }
        };
        slots
            .records
            .push(Record::spawn(self, id.clone(), spawned, deadline));
        reservation.taken(&mut slots);
        Ok(Started { process: id })
    }

    fn reserve(&self) -> Result<Reservation<'_>, RpcError> {
        let mut slots = self.lock();
        if slots.records.len() + slots.reserved >= MAX_RECORDS {
            let Some(index) = slots.records.iter().position(|record| record.ended()) else {
                return Err(RpcError::new(
                    RpcError::BUSY,
                    format!("{MAX_RECORDS} processes are already running or starting"),
                ));
            };
            slots.records.remove(index).release();
        }
        slots.reserved += 1;
        Ok(Reservation { table: self })
    }

    pub fn input(&self, params: InputParams, data: &[u8]) -> Result<Accepted, RpcError> {
        if data.len() > MAX_CHUNK {
            return Err(RpcError::invalid_params(format!(
                "data must be at most {MAX_CHUNK} bytes"
            )));
        }
        let wait = wait_limit(params.wait_ms)?;
        let accepted = self
            .find(&params.process)?
            .input(data, params.close, wait)?;
        Ok(Accepted { accepted })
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
        slots.records.remove(index).release();
        Ok(())
    }

    fn expire(&self, record: &Arc<Record>) {
        let mut slots = self.lock();
        if record.idle() {
            slots.records.retain(|other| !Arc::ptr_eq(other, record));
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
    fn taken(self, slots: &mut Slots) {
        slots.reserved -= 1;
        std::mem::forget(self);
    }
}

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        self.table.lock().reserved -= 1;
    }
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

#[cfg(all(test, unix))]
mod tests {
    use super::record::{MAX_HELD, MAX_QUEUED};
    use super::unix::DEFAULT_PATH;
    use super::*;
    use sha2::{Digest, Sha256};
    use std::path::Path;
    use std::thread;
    use std::time::Instant;

    fn params(argv: &[&str]) -> StartParams {
        StartParams {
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

    fn start(params: StartParams) -> String {
        PROCESSES.start(params).unwrap().process
    }

    fn with_input(argv: &[&str]) -> String {
        start(StartParams {
            stdin: true,
            ..params(argv)
        })
    }

    fn input(id: &str, data: &[u8], close: bool, wait_ms: u64) -> Result<usize, RpcError> {
        let params = InputParams {
            process: id.into(),
            close,
            wait_ms,
        };
        PROCESSES
            .input(params, data)
            .map(|accepted| accepted.accepted)
    }

    fn input_all(id: &str, mut data: &[u8], close: bool) {
        loop {
            let accepted = input(id, data, close, 10_000).unwrap();
            if accepted == data.len() {
                return;
            }
            data = &data[accepted..];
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
        input_all(&id, b"hello", true);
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
                for chunk in payload.chunks(MAX_CHUNK) {
                    input_all(&id, chunk, false);
                    sent.update(chunk);
                }
                input_all(&id, &[], true);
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
        let mut queued = 0;
        loop {
            let accepted = input(&id, &chunk, false, 300).unwrap();
            queued += accepted;
            if accepted == 0 {
                break;
            }
        }
        assert!(queued >= MAX_QUEUED);

        let started = Instant::now();
        assert_eq!(input(&id, &chunk, false, 300).unwrap(), 0);
        assert!(started.elapsed() >= Duration::from_millis(300));

        let waiting = {
            let (id, chunk) = (id.clone(), chunk.clone());
            thread::spawn(move || input(&id, &chunk, false, 1_000))
        };
        thread::sleep(Duration::from_millis(200));
        let error = input(&id, b"x", false, 0).unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        assert_eq!(waiting.join().unwrap().unwrap(), 0);

        std::fs::write(&ready, b"").unwrap();
        input_all(&id, &chunk, true);
        assert_eq!(finish(&id).exit_code, Some(0));
        release(&id).unwrap();
    }

    #[test]
    fn refuses_input_to_a_closed_pipe() {
        let id = start(params(&["cat"]));
        assert_eq!(
            input(&id, b"x", false, 0).unwrap_err().code,
            RpcError::INPUT_CLOSED
        );
        release(&id).unwrap();

        let id = with_input(&["cat"]);
        assert_eq!(input(&id, b"x", true, 0).unwrap(), 1);
        assert_eq!(
            input(&id, b"y", false, 0).unwrap_err().code,
            RpcError::INPUT_CLOSED
        );
        assert_eq!(text(&id, Stream::Stdout), "x");
        release(&id).unwrap();

        // The writer finds out at its first write that nothing reads any more.
        let id = with_input(&["true"]);
        finish(&id);
        let deadline = Instant::now() + Duration::from_secs(5);
        let error = loop {
            match input(&id, b"x", false, 0) {
                Ok(_) if Instant::now() < deadline => thread::sleep(Duration::from_millis(20)),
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
            input(id, b"x", false, 0).unwrap_err().code,
            output(id, Stream::Stdout, 0, 1, 0).unwrap_err().code,
            wait(id, 0).unwrap_err().code,
            signal(id, Signal::Kill).unwrap_err().code,
            release(id).unwrap_err().code,
        ];
        assert_eq!(codes, [RpcError::NO_SUCH_PROCESS; 5]);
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
            serde_json::json!({ "argv": ["true"], "architecture": "x86" }),
            serde_json::json!({ "argv": ["true"], "desktop": "yes" }),
        ] {
            let error = RpcError::from(serde_json::from_value::<StartParams>(params).unwrap_err());
            assert_eq!(error.code, RpcError::INVALID_PARAMS);
        }
        let params: StartParams = serde_json::from_value(
            serde_json::json!({ "argv": ["true"], "desktop": true, "architecture": "x64" }),
        )
        .unwrap();
        assert!(params.desktop);
        assert_eq!(params.architecture, Some(Architecture::X64));
    }

    #[test]
    fn a_start_holds_a_slot_not_the_lock() {
        static TABLE: Table = Table::new();
        let reservations: Vec<_> = (0..MAX_RECORDS / 2)
            .map(|_| TABLE.reserve().unwrap())
            .collect();
        let running: Vec<String> = (reservations.len()..MAX_RECORDS)
            .map(|_| TABLE.start(params(&["sleep", "30"])).unwrap().process)
            .collect();
        assert_eq!(
            TABLE.start(params(&["true"])).unwrap_err().code,
            RpcError::BUSY
        );
        assert_eq!(TABLE.reserve().err().unwrap().code, RpcError::BUSY);
        assert!(TABLE.find(&running[0]).is_ok());

        drop(reservations);
        let started = TABLE.start(params(&["true"])).unwrap().process;
        assert_eq!(TABLE.lock().reserved, 0);
        let error = TABLE
            .start(params(&["osmates-no-such-program"]))
            .unwrap_err();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert_eq!(TABLE.lock().reserved, 0);
        for id in running.into_iter().chain([started]) {
            TABLE.release(ReleaseParams { process: id }).unwrap();
        }
    }

    #[test]
    fn ids_are_16_hex_digits() {
        let id = start(params(&["true"]));
        assert_eq!(id.len(), 16);
        assert!(
            id.chars()
                .all(|digit| matches!(digit, '0'..='9' | 'a'..='f'))
        );
        release(&id).unwrap();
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
            input(&id, &too_long, false, 0).unwrap_err().code,
            RpcError::INVALID_PARAMS
        );
        assert_eq!(
            input(&id, b"x", false, 10_001).unwrap_err().code,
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
