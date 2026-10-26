// The UIA thread of the resident helper and the requests that wait for it (ADR-0058). The helper's message thread
// submits, polls answers when the notify callback has set its event, and answers a request still queued at its
// deadline itself. A request still running 2 seconds past its deadline is stuck: a provider that UI Automation's
// timeouts do not bound holds the thread.

use std::collections::VecDeque;
use std::sync::{Arc, Condvar, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use serde_json::Value;

use crate::protocol::RpcError;

pub const QUEUED: usize = 4;
pub const STUCK_AFTER: Duration = Duration::from_secs(2);

pub type Outcome = Result<Value, RpcError>;

struct Pending<J> {
    id: u64,
    job: J,
    arrived: Instant,
    deadline: Instant,
}

struct State<J> {
    queued: VecDeque<Pending<J>>,
    running: Option<(u64, Instant)>,
    done: Vec<(u64, Outcome)>,
    closed: bool,
}

struct Shared<J> {
    state: Mutex<State<J>>,
    work: Condvar,
    notify: Box<dyn Fn() + Send + Sync>,
}

impl<J> Shared<J> {
    fn lock(&self) -> MutexGuard<'_, State<J>> {
        self.state
            .lock()
            .expect("the queue's lock is never poisoned")
    }
}

pub struct Queue<J> {
    shared: Arc<Shared<J>>,
}

fn late() -> RpcError {
    RpcError::new(
        RpcError::BUSY,
        "the session helper could not begin the request before its deadline",
    )
}

impl<J: Send + 'static> Queue<J> {
    // `make` runs on the new thread, where COM and the source are set up.
    pub fn start<W>(
        make: impl FnOnce() -> W + Send + 'static,
        notify: impl Fn() + Send + Sync + 'static,
    ) -> std::io::Result<Queue<J>>
    where
        W: FnMut(J, Instant) -> Outcome,
    {
        let shared = Arc::new(Shared {
            state: Mutex::new(State {
                queued: VecDeque::new(),
                running: None,
                done: Vec::new(),
                closed: false,
            }),
            work: Condvar::new(),
            notify: Box::new(notify),
        });
        let worker = Arc::clone(&shared);
        thread::Builder::new()
            .name("uia".into())
            .stack_size(8 << 20)
            .spawn(move || serve(&worker, make()))?;
        Ok(Queue { shared })
    }

    // A fifth request while four wait is -32003, as is one past its deadline before the thread takes it.
    pub fn submit(
        &self,
        id: u64,
        job: J,
        arrived: Instant,
        timeout: Duration,
    ) -> Result<(), RpcError> {
        let mut state = self.shared.lock();
        if state.queued.len() >= QUEUED {
            return Err(RpcError::new(
                RpcError::BUSY,
                format!("{QUEUED} accessibility requests are already waiting"),
            ));
        }
        state.queued.push_back(Pending {
            id,
            job,
            arrived,
            deadline: arrived + timeout,
        });
        self.shared.work.notify_one();
        Ok(())
    }

    // The answers that are ready, and -32003 for requests still queued at their deadline.
    pub fn poll(&self, now: Instant) -> Vec<(u64, Outcome)> {
        let mut state = self.shared.lock();
        let mut answers = std::mem::take(&mut state.done);
        state.queued.retain(|pending| {
            let expired = now >= pending.deadline;
            if expired {
                answers.push((pending.id, Err(late())));
            }
            !expired
        });
        answers
    }

    pub fn next_deadline(&self) -> Option<Instant> {
        let state = self.shared.lock();
        state
            .queued
            .iter()
            .map(|pending| pending.deadline)
            .chain(state.running.map(|(_, deadline)| deadline + STUCK_AFTER))
            .min()
    }

    pub fn stuck(&self, now: Instant) -> bool {
        self.shared
            .lock()
            .running
            .is_some_and(|(_, deadline)| now >= deadline + STUCK_AFTER)
    }

    #[cfg_attr(not(any(windows, test)), expect(dead_code))]
    pub fn busy(&self) -> bool {
        let state = self.shared.lock();
        state.running.is_some() || !state.queued.is_empty() || !state.done.is_empty()
    }

    // The running request and the queued ones, which the helper answers before it ends.
    pub fn abandon(&self) -> Vec<u64> {
        let mut state = self.shared.lock();
        state.closed = true;
        let mut ids: Vec<u64> = state.running.take().map(|(id, _)| id).into_iter().collect();
        ids.extend(state.queued.drain(..).map(|pending| pending.id));
        ids
    }
}

impl<J> Drop for Queue<J> {
    fn drop(&mut self) {
        self.shared.lock().closed = true;
        self.shared.work.notify_one();
    }
}

fn serve<J>(shared: &Shared<J>, mut work: impl FnMut(J, Instant) -> Outcome) {
    loop {
        let pending = {
            let mut state = shared.lock();
            loop {
                if state.closed {
                    return;
                }
                if let Some(pending) = state.queued.pop_front() {
                    break pending;
                }
                state = shared
                    .work
                    .wait(state)
                    .expect("the queue's lock is never poisoned");
            }
        };
        let outcome = if Instant::now() >= pending.deadline {
            Err(late())
        } else {
            shared.lock().running = Some((pending.id, pending.deadline));
            work(pending.job, pending.arrived)
        };
        {
            let mut state = shared.lock();
            if state.closed {
                return;
            }
            state.running = None;
            state.done.push((pending.id, outcome));
        }
        (shared.notify)();
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;

    // A worker that answers each job once the test lets it.
    fn blocking() -> (Queue<u32>, mpsc::Sender<()>, mpsc::Receiver<()>) {
        let (release, released) = mpsc::channel::<()>();
        let (notified, notifications) = mpsc::channel::<()>();
        let released = Mutex::new(released);
        let queue = Queue::start(
            move || {
                move |job: u32, _: Instant| {
                    let _ = released.lock().unwrap().recv();
                    Ok(Value::from(job))
                }
            },
            move || {
                let _ = notified.send(());
            },
        )
        .unwrap();
        (queue, release, notifications)
    }

    fn wait_for_answers(
        queue: &Queue<u32>,
        notifications: &mpsc::Receiver<()>,
        count: usize,
    ) -> Vec<(u64, Outcome)> {
        let mut answers = Vec::new();
        while answers.len() < count {
            notifications
                .recv_timeout(Duration::from_secs(10))
                .expect("an answer");
            answers.extend(queue.poll(Instant::now()));
        }
        answers
    }

    #[test]
    fn serves_one_request_at_a_time_in_order() {
        let (queue, release, notifications) = blocking();
        let now = Instant::now();
        for id in 1..=3 {
            queue
                .submit(id, id as u32 * 10, now, Duration::from_secs(60))
                .unwrap();
        }
        assert!(queue.busy());
        for _ in 0..3 {
            release.send(()).unwrap();
        }
        let answers = wait_for_answers(&queue, &notifications, 3);
        let answered: Vec<_> = answers
            .into_iter()
            .map(|(id, outcome)| (id, outcome.unwrap()))
            .collect();
        assert_eq!(
            answered,
            [
                (1, Value::from(10)),
                (2, Value::from(20)),
                (3, Value::from(30))
            ]
        );
        assert!(!queue.busy());
    }

    #[test]
    fn a_fifth_waiting_request_is_busy() {
        let (queue, release, notifications) = blocking();
        let now = Instant::now();
        queue.submit(1, 1, now, Duration::from_secs(60)).unwrap();
        // The first is running once the thread has taken it.
        while queue.shared.lock().running.is_none() {
            thread::yield_now();
        }
        for id in 2..=5 {
            queue.submit(id, 1, now, Duration::from_secs(60)).unwrap();
        }
        let refused = queue
            .submit(6, 1, now, Duration::from_secs(60))
            .unwrap_err();
        assert_eq!(refused.code, RpcError::BUSY);
        for _ in 0..5 {
            release.send(()).unwrap();
        }
        assert_eq!(wait_for_answers(&queue, &notifications, 5).len(), 5);
    }

    #[test]
    fn a_request_still_queued_at_its_deadline_is_busy() {
        let (queue, release, notifications) = blocking();
        let now = Instant::now();
        queue.submit(1, 1, now, Duration::from_secs(60)).unwrap();
        queue.submit(2, 2, now, Duration::from_millis(500)).unwrap();
        assert_eq!(
            queue.next_deadline(),
            Some(now + Duration::from_millis(500))
        );
        assert!(queue.poll(now).is_empty());
        let late = queue.poll(now + Duration::from_millis(500));
        assert_eq!(late.len(), 1);
        assert_eq!(late[0].0, 2);
        assert_eq!(late[0].1.as_ref().unwrap_err().code, RpcError::BUSY);
        release.send(()).unwrap();
        let answers = wait_for_answers(&queue, &notifications, 1);
        assert_eq!(answers[0].0, 1);
    }

    #[test]
    fn a_request_blocked_past_its_deadline_is_stuck_two_seconds_later() {
        let (queue, release, _notifications) = blocking();
        let now = Instant::now();
        queue.submit(1, 1, now, Duration::from_secs(1)).unwrap();
        queue.submit(2, 2, now, Duration::from_secs(60)).unwrap();
        while queue.shared.lock().running.is_none() {
            thread::yield_now();
        }
        let deadline = now + Duration::from_secs(1);
        assert!(!queue.stuck(deadline));
        assert!(!queue.stuck(deadline + STUCK_AFTER - Duration::from_millis(1)));
        assert!(queue.stuck(deadline + STUCK_AFTER));
        assert_eq!(queue.next_deadline(), Some(deadline + STUCK_AFTER));
        assert_eq!(queue.abandon(), [1, 2]);
        assert!(!queue.stuck(deadline + STUCK_AFTER));
        drop(release);
    }
}
