use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use serde::Deserialize;

use super::spawn::{Exit, Group, Process, Spawned};
use super::{Signal, Status, Table, no_such_process};
use crate::protocol::RpcError;

pub const MAX_HELD: usize = 4 << 20;
pub const MAX_QUEUED: usize = 1 << 20;
const CHUNK: usize = 64 * 1024;
// Longer than the host follows a silent agent (ADR-0071).
pub const IDLE: Duration = Duration::from_secs(70 * 60);

#[derive(Debug, Clone, Copy, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Stream {
    Stdout,
    Stderr,
}

pub struct Record {
    pub id: String,
    pub pid: u32,
    group: Group,
    state: Mutex<State>,
    changed: Condvar,
}

struct State {
    stdout: Held,
    stderr: Held,
    input: Option<Queue>,
    exit: Option<Exit>,
    timed_out: bool,
    released: bool,
    touched: Instant,
}

// A stream's bytes from `start`, the first offset the host has not passed yet.
#[derive(Default)]
struct Held {
    start: u64,
    bytes: VecDeque<u8>,
    ended: bool,
}

#[derive(Default)]
struct Queue {
    bytes: VecDeque<u8>,
    // The bytes it ever accepted, which is where the host's next request starts.
    taken: u64,
    busy: bool,
    closing: bool,
    broken: bool,
}

impl State {
    fn held(&mut self, stream: Stream) -> &mut Held {
        match stream {
            Stream::Stdout => &mut self.stdout,
            Stream::Stderr => &mut self.stderr,
        }
    }

    fn queue(&mut self) -> &mut Queue {
        self.input
            .as_mut()
            .expect("only a process with an input pipe has a writer")
    }

    fn finished(&self) -> bool {
        self.exit.is_some() && self.stdout.ended && self.stderr.ended
    }
}

impl Record {
    pub fn spawn(
        table: &'static Table,
        id: String,
        spawned: Spawned,
        deadline: Option<Instant>,
    ) -> Arc<Record> {
        let Spawned {
            process,
            pid,
            group,
            stdin,
            stdout,
            stderr,
        } = spawned;
        let record = Arc::new(Record {
            id,
            pid,
            group,
            state: Mutex::new(State {
                stdout: Held::default(),
                stderr: Held::default(),
                input: stdin.as_ref().map(|_| Queue::default()),
                exit: None,
                timed_out: false,
                released: false,
                touched: Instant::now(),
            }),
            changed: Condvar::new(),
        });
        record.detach(move |record| record.pump(Stream::Stdout, stdout));
        record.detach(move |record| record.pump(Stream::Stderr, stderr));
        if let Some(stdin) = stdin {
            record.detach(move |record| record.feed(stdin));
        }
        if let Some(deadline) = deadline {
            record.detach(move |record| record.limit(deadline));
        }
        record.detach(move |record| record.watch(table, process));
        record
    }

    fn detach(self: &Arc<Self>, work: impl FnOnce(Arc<Record>) + Send + 'static) {
        let record = Arc::clone(self);
        thread::spawn(move || work(record));
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .expect("the process lock is never poisoned")
    }

    fn wait_for<'a>(
        &self,
        state: MutexGuard<'a, State>,
        timeout: Duration,
        condition: impl FnMut(&mut State) -> bool,
    ) -> MutexGuard<'a, State> {
        self.changed
            .wait_timeout_while(state, timeout, condition)
            .expect("the process lock is never poisoned")
            .0
    }

    pub fn touch(&self) {
        self.lock().touched = Instant::now();
    }

    // When the host last asked about it, which decides the ended record a full table lets go first.
    pub fn touched(&self) -> Instant {
        self.lock().touched
    }

    pub fn ended(&self) -> bool {
        self.lock().exit.is_some()
    }

    pub fn idle(&self) -> bool {
        self.idle_at(Instant::now())
    }

    fn idle_at(&self, now: Instant) -> bool {
        let state = self.lock();
        !state.released
            && state.exit.is_some()
            && now.saturating_duration_since(state.touched) >= IDLE
    }

    // Takes the bytes of `data` past what the program's input already took, from `offset`, its first byte's place,
    // and returns the bytes taken in all. A request sent again, as after a lost answer, waits for one in progress and
    // then takes only what that one left.
    pub fn input(
        &self,
        data: &[u8],
        offset: u64,
        close: bool,
        wait: Duration,
    ) -> Result<u64, RpcError> {
        let deadline = Instant::now() + wait;
        let mut state = self.lock();
        if state.input.is_none() {
            return Err(input_closed("the process has no input pipe"));
        }
        state = self.wait_until(state, deadline, |state| {
            !state.released && state.queue().busy
        });
        if state.released {
            return Err(no_such_process(&self.id));
        }
        let end = offset + data.len() as u64;
        let queue = state.queue();
        if offset > queue.taken {
            return Err(RpcError::invalid_params(format!(
                "offset {offset} is beyond the {} bytes taken",
                queue.taken
            )));
        }
        if queue.busy {
            return Ok(queue.taken);
        }
        if end <= queue.taken {
            if close && !queue.closing && !queue.broken {
                queue.closing = true;
                self.changed.notify_all();
            }
            return Ok(queue.taken);
        }
        if queue.closing || queue.broken {
            return Err(input_closed("the process's standard input is closed"));
        }
        let fresh = &data[(queue.taken - offset) as usize..];
        queue.busy = true;
        let mut state = self.wait_until(state, deadline, |state| {
            let released = state.released;
            let queue = state.queue();
            queue.bytes.len() >= MAX_QUEUED && !(queue.closing || queue.broken || released)
        });
        let released = state.released;
        let queue = state.queue();
        queue.busy = false;
        self.changed.notify_all();
        if released {
            return Err(no_such_process(&self.id));
        }
        if queue.closing || queue.broken {
            return Err(input_closed("the process's standard input is closed"));
        }
        let accepted = fresh.len().min(MAX_QUEUED - queue.bytes.len());
        queue.bytes.extend(&fresh[..accepted]);
        queue.taken += accepted as u64;
        if close && queue.taken == end {
            queue.closing = true;
        }
        Ok(queue.taken)
    }

    fn wait_until<'a>(
        &self,
        state: MutexGuard<'a, State>,
        deadline: Instant,
        condition: impl FnMut(&mut State) -> bool,
    ) -> MutexGuard<'a, State> {
        self.wait_for(
            state,
            deadline.saturating_duration_since(Instant::now()),
            condition,
        )
    }

    pub fn output(
        &self,
        stream: Stream,
        offset: u64,
        max: usize,
        wait: Duration,
    ) -> Result<(Vec<u8>, bool), RpcError> {
        let deadline = Instant::now() + wait;
        let mut state = self.lock();
        loop {
            if state.released {
                return Err(no_such_process(&self.id));
            }
            let held = state.held(stream);
            if offset < held.start {
                return Err(RpcError {
                    code: RpcError::DISCARDED,
                    message: format!("the output before {} was discarded", held.start),
                    data: Some(serde_json::json!({ "available": held.start })),
                });
            }
            let produced = held.start + held.bytes.len() as u64;
            if offset > produced {
                return Err(RpcError::invalid_params(format!(
                    "offset {offset} is beyond the {produced} bytes produced"
                )));
            }
            if offset > held.start {
                held.bytes.drain(..(offset - held.start) as usize);
                held.start = offset;
                self.changed.notify_all();
            }
            let now = Instant::now();
            if !held.bytes.is_empty() || held.ended || now >= deadline {
                break;
            }
            state = self
                .changed
                .wait_timeout(state, deadline - now)
                .expect("the process lock is never poisoned")
                .0;
        }
        let held = state.held(stream);
        let count = max.min(held.bytes.len());
        let data = held.bytes.make_contiguous()[..count].to_vec();
        Ok((data, held.ended && count == held.bytes.len()))
    }

    pub fn wait(&self, wait: Duration) -> Result<Status, RpcError> {
        let state = self.lock();
        let state = self.wait_for(state, wait, |state| state.exit.is_none() && !state.released);
        if state.released {
            return Err(no_such_process(&self.id));
        }
        let exit = state.exit.unwrap_or_default();
        Ok(Status {
            running: state.exit.is_none(),
            exit_code: exit.code,
            signal: exit.signal,
            timed_out: state.timed_out,
        })
    }

    pub fn signal(&self, signal: Signal) -> Result<(), RpcError> {
        let state = self.lock();
        if state.released {
            return Err(no_such_process(&self.id));
        }
        match self.group.signal(signal) {
            // Once the process has ended its group can be empty, which macOS answers with EPERM.
            Err(error) if state.exit.is_none() => {
                Err(RpcError::system("cannot signal the process", &error))
            }
            _ => Ok(()),
        }
    }

    // Kills before setting `released`, which lets the watching thread reap the leader and free the group's id.
    pub fn release(&self) {
        let mut state = self.lock();
        if state.released {
            return;
        }
        self.group.kill();
        state.released = true;
        state.stdout = Held::default();
        state.stderr = Held::default();
        if let Some(queue) = &mut state.input {
            queue.bytes = VecDeque::new();
        }
        self.changed.notify_all();
    }

    // Holds what the pipe gives while there is room, so a process that writes faster than the host reads blocks.
    fn pump(&self, stream: Stream, mut pipe: impl Read) {
        let mut chunk = vec![0u8; CHUNK];
        loop {
            let room = {
                let state = self.lock();
                let mut state = self
                    .changed
                    .wait_while(state, |state| {
                        !state.released && state.held(stream).bytes.len() >= MAX_HELD
                    })
                    .expect("the process lock is never poisoned");
                if state.released {
                    return;
                }
                MAX_HELD - state.held(stream).bytes.len()
            };
            let count = match pipe.read(&mut chunk[..room.min(CHUNK)]) {
                Ok(0) => break,
                Ok(count) => count,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            };
            self.lock().held(stream).bytes.extend(&chunk[..count]);
            self.changed.notify_all();
        }
        self.lock().held(stream).ended = true;
        self.changed.notify_all();
    }

    fn feed(&self, mut pipe: impl Write) {
        let mut chunk = Vec::with_capacity(CHUNK);
        loop {
            {
                let state = self.lock();
                let mut state = self
                    .changed
                    .wait_while(state, |state| {
                        let released = state.released;
                        let queue = state.queue();
                        !released && queue.bytes.is_empty() && !queue.closing
                    })
                    .expect("the process lock is never poisoned");
                if state.released || state.queue().bytes.is_empty() {
                    return;
                }
                let (front, _) = state.queue().bytes.as_slices();
                chunk.clear();
                chunk.extend_from_slice(&front[..front.len().min(CHUNK)]);
            }
            match pipe.write(&chunk) {
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Ok(count) if count > 0 => {
                    // A release during the write has emptied the queue.
                    let mut state = self.lock();
                    let bytes = &mut state.queue().bytes;
                    bytes.drain(..count.min(bytes.len()));
                    self.changed.notify_all();
                }
                _ => {
                    let mut state = self.lock();
                    let queue = state.queue();
                    queue.broken = true;
                    queue.bytes = VecDeque::new();
                    self.changed.notify_all();
                    return;
                }
            }
        }
    }

    fn limit(&self, deadline: Instant) {
        let state = self.lock();
        let timeout = deadline.saturating_duration_since(Instant::now());
        let mut state = self.wait_for(state, timeout, |state| !state.released && !state.finished());
        if !state.released && !state.finished() {
            self.group.kill();
            state.timed_out = true;
            self.changed.notify_all();
        }
    }

    // Reaps the process once the record is released, by the host or after it has been idle for long enough.
    fn watch(self: Arc<Self>, table: &Table, mut process: Process) {
        let exit = process.wait().unwrap_or_else(|error| {
            eprintln!("Cannot wait for process {}: {error}", self.id);
            Exit::default()
        });
        let mut state = self.lock();
        state.exit = Some(exit);
        state.touched = Instant::now();
        self.changed.notify_all();
        while !state.released {
            let idle = state.touched.elapsed();
            if idle >= IDLE {
                drop(state);
                table.expire(&self);
                state = self.lock();
            } else {
                state = self.wait_for(state, IDLE - idle, |state| !state.released);
            }
        }
        drop(state);
        process.reap();
    }

    #[cfg(all(test, unix))]
    pub fn held_bytes(&self, stream: Stream) -> usize {
        self.lock().held(stream).bytes.len()
    }

    #[cfg(all(test, unix))]
    pub fn idle_after(&self, elapsed: Duration) -> bool {
        self.idle_at(Instant::now() + elapsed)
    }
}

fn input_closed(message: &str) -> RpcError {
    RpcError::new(RpcError::INPUT_CLOSED, message)
}
