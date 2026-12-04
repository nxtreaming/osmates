use std::io::{self, Read, Write};
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use serde::Deserialize;

use super::spawn::{Exit, Group, Process, Spawned};
use super::{Signal, Status, Table, no_such_process};
#[cfg(target_os = "linux")]
use crate::clipboard::linux::Kept;
use crate::protocol::RpcError;
use crate::stream::{Held, Queue};

pub const MAX_HELD: usize = 4 << 20;
pub const MAX_QUEUED: usize = 1 << 20;
const CHUNK: usize = 64 * 1024;
// Longer than the host follows a silent agent (ADR-0071).
pub const IDLE: Duration = Duration::from_secs(70 * 60);
// How long a killed group that held the clipboard may take to end.
#[cfg(target_os = "linux")]
const GROUP_END: Duration = Duration::from_secs(2);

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
    // A Linux desktop program, whose group may hold the clipboard.
    #[cfg_attr(not(target_os = "linux"), expect(dead_code))]
    keeps_clipboard: bool,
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
        desktop: bool,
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
            keeps_clipboard: cfg!(target_os = "linux") && desktop,
            state: Mutex::new(State {
                stdout: Held::default(),
                stderr: Held::default(),
                input: stdin.as_ref().map(|_| Queue::new(MAX_QUEUED)),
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
        let fresh = queue.fresh(data, offset)?;
        if queue.busy {
            return Ok(queue.taken());
        }
        if fresh.is_empty() {
            if close && !queue.closing && !queue.broken {
                queue.closing = true;
                self.changed.notify_all();
            }
            return Ok(queue.taken());
        }
        if queue.closing || queue.broken {
            return Err(input_closed("the process's standard input is closed"));
        }
        queue.busy = true;
        let mut state = self.wait_until(state, deadline, |state| {
            let released = state.released;
            let queue = state.queue();
            queue.room() == 0 && !(queue.closing || queue.broken || released)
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
        queue.accept(fresh);
        if close && queue.taken() == end {
            queue.closing = true;
        }
        Ok(queue.taken())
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
            if held.seek(offset)? {
                self.changed.notify_all();
            }
            let now = Instant::now();
            if held.has_news() || now >= deadline {
                break;
            }
            state = self
                .changed
                .wait_timeout(state, deadline - now)
                .expect("the process lock is never poisoned")
                .0;
        }
        Ok(state.held(stream).peek(max))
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
        if self.lock().released {
            return;
        }
        let kept = self.clipboard_to_keep();
        if kept.is_some() {
            self.group.kill();
            self.wait_for_group();
        }
        let mut state = self.lock();
        if state.released {
            return;
        }
        self.group.kill();
        state.released = true;
        state.stdout = Held::default();
        state.stderr = Held::default();
        if let Some(queue) = &mut state.input {
            queue.clear();
        }
        self.changed.notify_all();
        drop(state);
        Self::put_back(kept);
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
                        !state.released && state.held(stream).len() >= MAX_HELD
                    })
                    .expect("the process lock is never poisoned");
                if state.released {
                    return;
                }
                MAX_HELD - state.held(stream).len()
            };
            let count = match pipe.read(&mut chunk[..room.min(CHUNK)]) {
                Ok(0) => break,
                Ok(count) => count,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => break,
            };
            self.lock().held(stream).push(&chunk[..count]);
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
                        !released && queue.is_empty() && !queue.closing
                    })
                    .expect("the process lock is never poisoned");
                if state.released || state.queue().is_empty() {
                    return;
                }
                let front = state.queue().front();
                chunk.clear();
                chunk.extend_from_slice(&front[..front.len().min(CHUNK)]);
            }
            match pipe.write(&chunk) {
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Ok(count) if count > 0 => {
                    // A release during the write has emptied the queue.
                    self.lock().queue().consume(count);
                    self.changed.notify_all();
                }
                _ => {
                    let mut state = self.lock();
                    let queue = state.queue();
                    queue.broken = true;
                    queue.clear();
                    self.changed.notify_all();
                    return;
                }
            }
        }
    }

    fn limit(&self, deadline: Instant) {
        let state = self.lock();
        let timeout = deadline.saturating_duration_since(Instant::now());
        let state = self.wait_for(state, timeout, |state| !state.released && !state.finished());
        if state.released || state.finished() {
            return;
        }
        drop(state);
        let kept = self.clipboard_to_keep();
        let mut state = self.lock();
        if !state.released && !state.finished() {
            self.group.kill();
            state.timed_out = true;
            self.changed.notify_all();
        }
        drop(state);
        if kept.is_some() {
            self.wait_for_group();
        }
        Self::put_back(kept);
    }

    // The text a group that still runs may take with it when it ends (ADR-0045).
    #[cfg(target_os = "linux")]
    fn clipboard_to_keep(&self) -> Option<Kept> {
        if self.keeps_clipboard && self.group.runs() {
            Kept::take()
        } else {
            None
        }
    }

    // While the record is not released its leader stays unreaped, so the group's id names no other group.
    #[cfg(target_os = "linux")]
    fn wait_for_group(&self) {
        let deadline = Instant::now() + GROUP_END;
        while self.group.runs() && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(10));
        }
    }

    #[cfg(target_os = "linux")]
    fn put_back(kept: Option<Kept>) {
        if let Some(kept) = kept {
            kept.restore();
        }
    }

    #[cfg(not(target_os = "linux"))]
    fn clipboard_to_keep(&self) -> Option<()> {
        None
    }

    #[cfg(not(target_os = "linux"))]
    fn wait_for_group(&self) {}

    #[cfg(not(target_os = "linux"))]
    fn put_back(_: Option<()>) {}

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
        self.lock().held(stream).len()
    }

    #[cfg(all(test, unix))]
    pub fn idle_after(&self, elapsed: Duration) -> bool {
        self.idle_at(Instant::now() + elapsed)
    }
}

fn input_closed(message: &str) -> RpcError {
    RpcError::new(RpcError::INPUT_CLOSED, message)
}
