// `install` (ADR-0028, ADR-0040): puts this executable in Program Files as the service OSMatesAgent. Over an existing
// service it keeps the old agent until the new one has answered a hello, and puts the old one back otherwise; a file
// sits under the service's name at every step. Once the service is in place, its folder goes on the machine's Path for
// `osmates-agent host` (ADR-0131). The sequence runs over traits, so that its paths are tested on any system;
// service.rs implements them with Windows' service control manager and registry.

use std::io;
use std::path::Path;
use std::time::{Duration, Instant};

use crate::identity::Failure;
use crate::update::FAILURE_RECORD;

pub const TARGET: &str = "osmates-agent.exe";
pub const PREVIOUS: &str = "osmates-agent-previous.exe";
pub const NEXT: &str = "osmates-agent-next.exe";

const STOP: Duration = Duration::from_secs(30);
const EXIT: Duration = Duration::from_secs(15);
const MOVE: Duration = Duration::from_secs(15);
const TRIAL: Duration = Duration::from_secs(60);
const POLL: Duration = Duration::from_millis(250);

// What Windows answers while a program still runs the file, here the clipboard helper.
const SHARING_VIOLATION: i32 = 32;
const ACCESS_DENIED: i32 = 5;
// What the service control manager answers once Windows shuts down.
const SHUTDOWN_IN_PROGRESS: i32 = 1115;

pub trait ServiceManager {
    type Config;
    type Process;

    fn exists(&self) -> io::Result<bool>;
    fn config(&self) -> io::Result<Self::Config>;
    // The service's process while it runs.
    fn process(&self) -> io::Result<Option<Self::Process>>;
    // Fails unless the service reaches STOPPED within `timeout`.
    fn stop(&self, timeout: Duration) -> io::Result<()>;
    fn wait(&self, process: &Self::Process, timeout: Duration) -> bool;
    fn create(&self, program: &Path) -> io::Result<()>;
    // This build's settings for the service.
    fn configure(&self, program: &Path) -> io::Result<()>;
    fn restore(&self, config: &Self::Config) -> io::Result<()>;
    fn start(&self) -> io::Result<()>;
}

pub trait Files {
    fn create_dir_all(&self, path: &Path) -> io::Result<()>;
    // The copy is flushed to disk.
    fn copy(&self, from: &Path, to: &Path) -> io::Result<()>;
    // Renames over `to`, flushed to disk.
    fn replace(&self, from: &Path, to: &Path) -> io::Result<()>;
    fn exists(&self, path: &Path) -> bool;
    fn remove(&self, path: &Path) -> io::Result<()>;
    fn write(&self, path: &Path, contents: &[u8]) -> io::Result<()>;
}

pub trait Clock {
    fn now(&self) -> Instant;
    fn sleep(&self, duration: Duration);
}

// REG_SZ and REG_EXPAND_SZ.
pub const PLAIN: u32 = 1;
pub const EXPANDING: u32 = 2;

// The machine's Path under HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment.
pub trait MachinePath {
    // As written, without expanding it, and its type; None when there is none.
    fn read(&self) -> io::Result<Option<(String, u32)>>;
    fn expand(&self, text: &str) -> String;
    fn write(&self, value: &str, kind: u32) -> io::Result<()>;
}

// An entry names the folder as written or once expanded, whatever its case and a last backslash. Nothing is broadcast:
// the service's session reaches no one's, and programs started with an environment built from the registry see it.
pub fn put_on_path(path: &impl MachinePath, folder: &Path) -> io::Result<bool> {
    let folder = folder.display().to_string();
    let same = |entry: &str| {
        let entry = entry.trim().trim_end_matches('\\');
        entry.eq_ignore_ascii_case(folder.trim_end_matches('\\'))
    };
    let (value, kind) = path.read()?.unwrap_or_default();
    let kind = if kind == PLAIN { PLAIN } else { EXPANDING };
    if value
        .split(';')
        .any(|entry| same(entry) || same(&path.expand(entry)))
    {
        return Ok(false);
    }
    let kept = value.trim_end_matches(';');
    let value = if kept.is_empty() {
        folder
    } else {
        format!("{kept};{folder}")
    };
    path.write(&value, kind)?;
    Ok(true)
}

#[cfg(windows)]
pub struct SystemClock;

#[cfg(windows)]
impl Clock for SystemClock {
    fn now(&self) -> Instant {
        Instant::now()
    }

    fn sleep(&self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

pub struct Installation<'a, S, F, C, P> {
    pub service: &'a S,
    pub files: &'a F,
    pub clock: &'a C,
    pub path: &'a P,
    pub directory: &'a Path,
    // This executable, and its build.
    pub program: &'a Path,
    pub build: &'a str,
}

impl<S: ServiceManager, F: Files, C: Clock, P: MachinePath> Installation<'_, S, F, C, P> {
    // The reason of a failure is also in update-failure.json, for the agent that serves next. A Path that cannot be
    // changed fails nothing: the full path still works.
    pub fn run(&self) -> Result<(), String> {
        self.install()?;
        if let Err(error) = put_on_path(self.path, self.directory) {
            eprintln!(
                "Cannot put {} on the machine's Path: {error}",
                self.directory.display()
            );
        }
        Ok(())
    }

    fn install(&self) -> Result<(), String> {
        let target = self.directory.join(TARGET);
        let exists = match self.service.exists() {
            Err(error) if is_shutdown(&error) => return Err(self.outlast(None, error)),
            exists => exists.map_err(|error| format!("cannot open the service: {error}"))?,
        };
        self.files
            .create_dir_all(self.directory)
            .map_err(|error| format!("cannot create {}: {error}", self.directory.display()))?;
        if !exists {
            return self
                .files
                .copy(self.program, &target)
                .and_then(|()| self.service.create(&target))
                .and_then(|()| self.service.start())
                .map_err(|error| format!("cannot install the agent: {error}"));
        }
        self.update(&target)
    }

    fn update(&self, target: &Path) -> Result<(), String> {
        let (previous, next) = (self.directory.join(PREVIOUS), self.directory.join(NEXT));
        let _ = self.files.remove(&next);
        let config = match self.service.config() {
            Err(error) if is_shutdown(&error) => return Err(self.outlast(None, error)),
            config => config.map_err(|error| {
                self.fail(format!("cannot read the service's settings: {error}"))
            })?,
        };
        let process = match self.service.process() {
            Err(error) if is_shutdown(&error) => return Err(self.outlast(None, error)),
            process => process.map_err(|error| {
                self.fail(format!("cannot find the service's process: {error}"))
            })?,
        };
        if let Err(error) = self
            .files
            .copy(target, &previous)
            .and_then(|()| self.files.copy(self.program, &next))
        {
            return Err(self.fail_in_place(format!("cannot keep a copy of the agent: {error}")));
        }
        if let Err(error) = self.service.stop(STOP) {
            if is_shutdown(&error) {
                let _ = self.files.remove(&previous);
                let _ = self.files.remove(&next);
                return Err(self.outlast(process.as_ref(), error));
            }
            let reason = self.fail_in_place(format!("the agent did not stop: {error}"));
            let _ = self.service.start();
            return Err(reason);
        }
        // A process that has not ended holds the file, which the move then waits for.
        if let Some(process) = &process {
            self.service.wait(process, EXIT);
        }
        if let Err(error) = self.move_file(&next, target) {
            let reason = self.fail_in_place(format!("cannot replace the agent: {error}"));
            let _ = self.service.start();
            return Err(reason);
        }
        let started = self
            .service
            .configure(target)
            .and_then(|()| self.service.start());
        if started.is_ok() && self.committed_within(&previous, TRIAL) {
            return Ok(());
        }
        let _ = self.service.stop(STOP);
        // The new agent may have answered while it was being stopped.
        if started.is_ok() && !self.files.exists(&previous) {
            return self
                .service
                .start()
                .map_err(|error| format!("cannot start the agent again: {error}"));
        }
        let shutting_down = started.as_ref().is_err_and(is_shutdown);
        let mut reason = match started {
            Err(error) => format!("the new agent did not start: {error}"),
            Ok(()) => format!(
                "the new agent did not answer within {} seconds",
                TRIAL.as_secs()
            ),
        };
        // A copy that could not be put back stays, the only one left of the old agent.
        if let Err(error) = self.move_file(&previous, target) {
            reason += &format!(", and the old one cannot be put back: {error}");
        }
        let _ = self.service.restore(&config);
        if shutting_down {
            return Err(reason);
        }
        let reason = self.fail(reason);
        let _ = self.service.start();
        Err(reason)
    }

    // The shutdown, not the new agent, ends the update: no record, and no exit the old agent could report as a failure.
    fn outlast(&self, process: Option<&S::Process>, error: io::Error) -> String {
        match process {
            Some(process) => {
                while !self.service.wait(process, EXIT) {
                    self.clock.sleep(POLL);
                }
            }
            // The shutdown ends `install` in this sleep.
            None => self.clock.sleep(Duration::MAX),
        }
        format!("Windows is shutting down: {error}")
    }

    // The old agent is still in place, so its copy goes too.
    fn fail_in_place(&self, reason: String) -> String {
        let _ = self.files.remove(&self.directory.join(PREVIOUS));
        self.fail(reason)
    }

    // Before the old agent serves again, which then reads why.
    fn fail(&self, reason: String) -> String {
        let _ = self.files.remove(&self.directory.join(NEXT));
        let record = serde_json::to_vec(&Failure::new(self.build, &reason))
            .expect("a failure always serialises");
        if let Err(error) = self
            .files
            .write(&self.directory.join(FAILURE_RECORD), &record)
        {
            eprintln!("Cannot record why the update failed: {error}");
        }
        reason
    }

    fn move_file(&self, from: &Path, to: &Path) -> io::Result<()> {
        let deadline = self.clock.now() + MOVE;
        loop {
            match self.files.replace(from, to) {
                Err(error)
                    if matches!(
                        error.raw_os_error(),
                        Some(SHARING_VIOLATION | ACCESS_DENIED)
                    ) && self.clock.now() < deadline =>
                {
                    self.clock.sleep(POLL)
                }
                outcome => return outcome,
            }
        }
    }

    // The new agent deletes the copy of the old one once it has answered a hello.
    fn committed_within(&self, previous: &Path, trial: Duration) -> bool {
        let deadline = self.clock.now() + trial;
        while self.files.exists(previous) {
            if self.clock.now() >= deadline {
                return false;
            }
            self.clock.sleep(POLL);
        }
        true
    }
}

fn is_shutdown(error: &io::Error) -> bool {
    error.raw_os_error() == Some(SHUTDOWN_IN_PROGRESS)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::collections::BTreeMap;
    use std::path::PathBuf;

    // The service, the files and the clock of a Windows guest, all in one. Time passes only when the sequence
    // sleeps.
    #[derive(Default)]
    struct Guest {
        state: RefCell<State>,
    }

    #[derive(Default)]
    struct State {
        log: Vec<String>,
        files: BTreeMap<PathBuf, String>,
        service: Option<&'static str>,
        running: bool,
        elapsed: Duration,
        // The new agent answers this long after it starts, and deletes the copy of the old one.
        commits_after: Option<Duration>,
        started_at: Duration,
        commits_while_stopping: bool,
        refuses_moves_for: Duration,
        copy_fails: bool,
        stop_fails: bool,
        refuses_move_back: bool,
        new_fails_to_start: bool,
        // Windows begins to shut down at this call, and the service control manager refuses every call from it on.
        shuts_down_at: Option<&'static str>,
        shutting_down: bool,
        // The old agent's process outlives this many waits.
        outlives_waits: usize,
        // The machine's Path, its type, and how often it was written.
        path: Option<(String, u32)>,
        path_writes: usize,
    }

    impl Guest {
        fn with(configure: impl FnOnce(&mut State)) -> Guest {
            let guest = Guest::default();
            {
                let mut state = guest.state.borrow_mut();
                state.service = Some("old settings");
                state.running = true;
                state.files.insert(directory().join(TARGET), "old".into());
                state.files.insert(program(), "new".into());
                configure(&mut state);
            }
            guest
        }

        fn log(&self, entry: impl Into<String>) {
            self.state.borrow_mut().log.push(entry.into());
        }

        fn file(&self, name: &str) -> Option<String> {
            self.state
                .borrow()
                .files
                .get(&directory().join(name))
                .cloned()
        }

        fn install(&self) -> Result<(), String> {
            Installation {
                service: self,
                files: self,
                clock: self,
                path: self,
                directory: &directory(),
                program: &program(),
                build: "new build",
            }
            .run()
        }

        fn steps(&self) -> Vec<String> {
            self.state.borrow().log.clone()
        }

        fn settings(&self) -> Option<&'static str> {
            self.state.borrow().service
        }

        fn refuses_during_a_shutdown(&self, call: &str) -> io::Result<()> {
            let mut state = self.state.borrow_mut();
            if state.shuts_down_at == Some(call) {
                state.shutting_down = true;
            }
            if state.shutting_down {
                return Err(io::Error::from_raw_os_error(SHUTDOWN_IN_PROGRESS));
            }
            Ok(())
        }
    }

    fn directory() -> PathBuf {
        PathBuf::from("/Program Files/OSMates")
    }

    fn program() -> PathBuf {
        directory().join("osmates-agent-update.exe")
    }

    fn name(path: &Path) -> String {
        path.file_name().unwrap().to_string_lossy().into_owned()
    }

    impl ServiceManager for Guest {
        type Config = &'static str;
        type Process = ();

        fn exists(&self) -> io::Result<bool> {
            self.refuses_during_a_shutdown("exists")?;
            Ok(self.state.borrow().service.is_some())
        }

        fn config(&self) -> io::Result<&'static str> {
            self.log("config");
            self.refuses_during_a_shutdown("config")?;
            Ok(self.state.borrow().service.unwrap())
        }

        fn process(&self) -> io::Result<Option<()>> {
            self.refuses_during_a_shutdown("process")?;
            Ok(self.state.borrow().running.then_some(()))
        }

        fn stop(&self, _: Duration) -> io::Result<()> {
            self.log("stop");
            self.refuses_during_a_shutdown("stop")?;
            let mut state = self.state.borrow_mut();
            if state.stop_fails {
                return Err(io::ErrorKind::TimedOut.into());
            }
            let new = state
                .files
                .get(&directory().join(TARGET))
                .map(String::as_str)
                == Some("new");
            if state.commits_while_stopping && new {
                state.files.remove(&directory().join(PREVIOUS));
            }
            state.running = false;
            Ok(())
        }

        fn wait(&self, _: &(), _: Duration) -> bool {
            self.log("wait");
            let mut state = self.state.borrow_mut();
            if state.outlives_waits > 0 {
                state.outlives_waits -= 1;
                return false;
            }
            true
        }

        fn create(&self, program: &Path) -> io::Result<()> {
            self.log(format!("create {}", name(program)));
            self.state.borrow_mut().service = Some("new settings");
            Ok(())
        }

        fn configure(&self, program: &Path) -> io::Result<()> {
            self.log(format!("configure {}", name(program)));
            self.refuses_during_a_shutdown("configure")?;
            self.state.borrow_mut().service = Some("new settings");
            Ok(())
        }

        fn restore(&self, config: &&'static str) -> io::Result<()> {
            self.log(format!("restore {config}"));
            self.refuses_during_a_shutdown("restore")?;
            self.state.borrow_mut().service = Some(config);
            Ok(())
        }

        fn start(&self) -> io::Result<()> {
            let mut state = self.state.borrow_mut();
            let running = state.files.get(&directory().join(TARGET)).cloned();
            let new = running.as_deref() == Some("new");
            state
                .log
                .push(format!("start {}", running.unwrap_or_default()));
            drop(state);
            self.refuses_during_a_shutdown("start")?;
            let mut state = self.state.borrow_mut();
            if state.new_fails_to_start && new {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
            state.running = true;
            state.started_at = state.elapsed;
            Ok(())
        }
    }

    impl Files for Guest {
        fn create_dir_all(&self, _: &Path) -> io::Result<()> {
            Ok(())
        }

        fn copy(&self, from: &Path, to: &Path) -> io::Result<()> {
            self.log(format!("copy {} {}", name(from), name(to)));
            let mut state = self.state.borrow_mut();
            if state.copy_fails {
                return Err(io::ErrorKind::StorageFull.into());
            }
            let contents = state.files[from].clone();
            state.files.insert(to.into(), contents);
            Ok(())
        }

        fn replace(&self, from: &Path, to: &Path) -> io::Result<()> {
            let mut state = self.state.borrow_mut();
            if state.elapsed < state.refuses_moves_for {
                return Err(io::Error::from_raw_os_error(SHARING_VIOLATION));
            }
            if state.refuses_move_back && name(from) == PREVIOUS {
                return Err(io::ErrorKind::PermissionDenied.into());
            }
            state.log.push(format!("move {} {}", name(from), name(to)));
            let contents = state.files.remove(from).unwrap();
            state.files.insert(to.into(), contents);
            Ok(())
        }

        fn exists(&self, path: &Path) -> bool {
            let mut state = self.state.borrow_mut();
            let answered = state.running
                && state
                    .files
                    .get(&directory().join(TARGET))
                    .map(String::as_str)
                    == Some("new")
                && state
                    .commits_after
                    .is_some_and(|after| state.elapsed >= state.started_at + after);
            if answered {
                state.files.remove(&directory().join(PREVIOUS));
            }
            state.files.contains_key(path)
        }

        fn remove(&self, path: &Path) -> io::Result<()> {
            self.state
                .borrow_mut()
                .files
                .remove(path)
                .map(|_| ())
                .ok_or_else(|| io::ErrorKind::NotFound.into())
        }

        fn write(&self, path: &Path, contents: &[u8]) -> io::Result<()> {
            self.log(format!("write {}", name(path)));
            self.state
                .borrow_mut()
                .files
                .insert(path.into(), String::from_utf8(contents.to_vec()).unwrap());
            Ok(())
        }
    }

    impl MachinePath for Guest {
        fn read(&self) -> io::Result<Option<(String, u32)>> {
            Ok(self.state.borrow().path.clone())
        }

        fn expand(&self, text: &str) -> String {
            text.replace("%ProgramFiles%", r"C:\Program Files")
                .replace("%SystemRoot%", r"C:\Windows")
        }

        fn write(&self, value: &str, kind: u32) -> io::Result<()> {
            let mut state = self.state.borrow_mut();
            state.path = Some((value.to_string(), kind));
            state.path_writes += 1;
            Ok(())
        }
    }

    impl Clock for Guest {
        fn now(&self) -> Instant {
            START.with(|start| *start) + self.state.borrow().elapsed
        }

        fn sleep(&self, duration: Duration) {
            let mut state = self.state.borrow_mut();
            if duration == Duration::MAX {
                assert!(state.shutting_down, "a sleep for good outside a shutdown");
                state.log.push("sleep for good".into());
                return;
            }
            state.elapsed += duration;
        }
    }

    thread_local! {
        static START: Instant = Instant::now();
    }

    fn record(guest: &Guest) -> Failure {
        serde_json::from_str(&guest.file(FAILURE_RECORD).unwrap()).unwrap()
    }

    #[test]
    fn replaces_and_commits() {
        let guest = Guest::with(|state| state.commits_after = Some(Duration::from_secs(3)));

        guest.install().unwrap();

        assert_eq!(
            guest.steps(),
            [
                "config",
                "copy osmates-agent.exe osmates-agent-previous.exe",
                "copy osmates-agent-update.exe osmates-agent-next.exe",
                "stop",
                "wait",
                "move osmates-agent-next.exe osmates-agent.exe",
                "configure osmates-agent.exe",
                "start new",
            ]
        );
        assert_eq!(guest.file(TARGET).as_deref(), Some("new"));
        assert_eq!(guest.file(PREVIOUS), None);
        assert_eq!(guest.file(FAILURE_RECORD), None);
    }

    #[test]
    fn rolls_back_without_a_commit() {
        let guest = Guest::with(|_| {});

        let reason = guest.install().unwrap_err();

        assert_eq!(reason, "the new agent did not answer within 60 seconds");
        assert_eq!(
            guest.steps()[7..],
            [
                "start new",
                "stop",
                "move osmates-agent-previous.exe osmates-agent.exe",
                "restore old settings",
                "write update-failure.json",
                "start old",
            ]
        );
        assert_eq!(guest.file(TARGET).as_deref(), Some("old"));
        assert_eq!(guest.file(NEXT), None);
        assert_eq!(
            record(&guest),
            Failure::new(
                "new build",
                "the new agent did not answer within 60 seconds"
            )
        );
    }

    #[test]
    fn rolls_back_a_new_agent_that_does_not_start() {
        let guest = Guest::with(|state| state.new_fails_to_start = true);

        let reason = guest.install().unwrap_err();

        assert_eq!(reason, "the new agent did not start: permission denied");
        assert_eq!(
            guest.steps()[7..],
            [
                "start new",
                "stop",
                "move osmates-agent-previous.exe osmates-agent.exe",
                "restore old settings",
                "write update-failure.json",
                "start old",
            ]
        );
        assert_eq!(guest.file(TARGET).as_deref(), Some("old"));
        assert_eq!(record(&guest), Failure::new("new build", &reason));
    }

    #[test]
    fn keeps_the_old_agents_copy_when_it_cannot_be_put_back() {
        let guest = Guest::with(|state| state.refuses_move_back = true);

        let reason = guest.install().unwrap_err();

        assert!(
            reason.contains("and the old one cannot be put back"),
            "{reason}"
        );
        assert_eq!(guest.file(PREVIOUS).as_deref(), Some("old"));
        assert_eq!(guest.file(NEXT), None);
        assert_eq!(record(&guest).reason, reason);
    }

    #[test]
    fn a_late_commit_counts() {
        let guest = Guest::with(|state| state.commits_while_stopping = true);

        guest.install().unwrap();

        assert_eq!(guest.steps()[7..], ["start new", "stop", "start new"]);
        assert_eq!(guest.file(TARGET).as_deref(), Some("new"));
        assert_eq!(guest.file(FAILURE_RECORD), None);
    }

    #[test]
    fn retries_a_move_while_the_old_image_is_in_use() {
        let guest = Guest::with(|state| {
            state.refuses_moves_for = Duration::from_secs(3);
            state.commits_after = Some(Duration::from_secs(1));
        });
        guest.install().unwrap();
        assert_eq!(guest.file(TARGET).as_deref(), Some("new"));

        let guest = Guest::with(|state| state.refuses_moves_for = Duration::from_secs(16));
        let reason = guest.install().unwrap_err();
        assert!(reason.starts_with("cannot replace the agent"), "{reason}");
        assert_eq!(guest.steps().last().unwrap(), "start old");
        assert_eq!(guest.file(TARGET).as_deref(), Some("old"));
        assert_eq!(guest.file(PREVIOUS), None);
        assert_eq!(record(&guest).reason, reason);
    }

    #[test]
    fn a_failure_before_stopping_leaves_the_service() {
        let guest = Guest::with(|state| state.copy_fails = true);

        let reason = guest.install().unwrap_err();

        assert!(
            reason.starts_with("cannot keep a copy of the agent"),
            "{reason}"
        );
        assert!(!guest.steps().iter().any(|step| step == "stop"));
        assert_eq!(guest.file(TARGET).as_deref(), Some("old"));
        assert_eq!(record(&guest).reason, reason);
    }

    #[test]
    fn a_stop_that_does_not_finish_moves_nothing() {
        let guest = Guest::with(|state| state.stop_fails = true);

        let reason = guest.install().unwrap_err();

        assert!(reason.starts_with("the agent did not stop"), "{reason}");
        assert!(!guest.steps().iter().any(|step| step.starts_with("move")));
        assert_eq!(guest.steps().last().unwrap(), "start old");
        assert_eq!(guest.file(PREVIOUS), None);
        assert_eq!(guest.file(NEXT), None);
    }

    // FX-31: Windows' shutdown is no failure of the new agent, so the old one serves after the boot naming none.
    #[test]
    fn a_shutdown_at_the_stop_outlasts_the_old_agent_without_a_record() {
        let guest = Guest::with(|state| {
            state.shuts_down_at = Some("stop");
            state.outlives_waits = 2;
        });

        let reason = guest.install().unwrap_err();

        assert!(reason.starts_with("Windows is shutting down"), "{reason}");
        assert_eq!(guest.steps()[3..], ["stop", "wait", "wait", "wait"]);
        assert_eq!(guest.file(TARGET).as_deref(), Some("old"));
        assert_eq!(guest.file(PREVIOUS), None);
        assert_eq!(guest.file(NEXT), None);
        assert_eq!(guest.file(FAILURE_RECORD), None);
    }

    #[test]
    fn a_shutdown_before_the_process_is_known_sleeps_for_good_without_a_record() {
        for call in ["exists", "config", "process"] {
            let guest = Guest::with(|state| state.shuts_down_at = Some(call));

            let reason = guest.install().unwrap_err();

            assert!(
                reason.starts_with("Windows is shutting down"),
                "{call}: {reason}"
            );
            assert_eq!(guest.steps().last().unwrap(), "sleep for good", "{call}");
            assert!(
                !guest.steps().iter().any(|step| step.starts_with("copy")),
                "{call}"
            );
            assert_eq!(guest.file(TARGET).as_deref(), Some("old"), "{call}");
            assert_eq!(guest.file(FAILURE_RECORD), None, "{call}");
        }
    }

    #[test]
    fn a_shutdown_after_the_move_puts_the_old_agent_back_without_a_record() {
        let guest = Guest::with(|state| state.shuts_down_at = Some("start"));

        let reason = guest.install().unwrap_err();

        assert!(
            reason.starts_with("the new agent did not start"),
            "{reason}"
        );
        assert_eq!(
            guest.steps()[7..],
            [
                "start new",
                "stop",
                "move osmates-agent-previous.exe osmates-agent.exe",
                "restore old settings",
            ]
        );
        assert_eq!(guest.file(TARGET).as_deref(), Some("old"));
        assert_eq!(guest.file(PREVIOUS), None);
        assert_eq!(guest.file(NEXT), None);
        assert_eq!(guest.file(FAILURE_RECORD), None);
        assert_eq!(guest.settings(), Some("new settings"));
    }

    #[test]
    fn a_first_install_has_no_trial() {
        let guest = Guest::with(|state| {
            state.service = None;
            state.running = false;
            state.files.remove(&directory().join(TARGET));
        });

        guest.install().unwrap();

        assert_eq!(
            guest.steps(),
            [
                "copy osmates-agent-update.exe osmates-agent.exe",
                "create osmates-agent.exe",
                "start new"
            ]
        );
        assert_eq!(guest.file(PREVIOUS), None);
    }

    fn on_path(configure: impl FnOnce(&mut State)) -> Guest {
        Guest::with(|state| {
            state.commits_after = Some(Duration::from_secs(1));
            state.path = Some((
                r"%SystemRoot%\system32;%SystemRoot%;C:\Tools".to_string(),
                EXPANDING,
            ));
            configure(state);
        })
    }

    #[test]
    fn windows_install_adds_the_folder_to_path_once_and_keeps_its_type() {
        let guest = on_path(|_| {});
        guest.install().unwrap();
        let folder = directory().display().to_string();
        assert_eq!(
            guest.state.borrow().path,
            Some((
                format!(r"%SystemRoot%\system32;%SystemRoot%;C:\Tools;{folder}"),
                EXPANDING
            ))
        );
        guest.install().unwrap();
        assert_eq!(guest.state.borrow().path_writes, 1, "added once");

        let plain = on_path(|state| state.path = Some((r"C:\Windows;".to_string(), PLAIN)));
        plain.install().unwrap();
        assert_eq!(
            plain.state.borrow().path,
            Some((format!(r"C:\Windows;{folder}"), PLAIN))
        );

        let failed = on_path(|state| state.commits_after = None);
        assert!(failed.install().is_err());
        assert_eq!(
            failed.state.borrow().path_writes,
            0,
            "only once the service is in place"
        );
    }

    #[test]
    fn windows_install_leaves_a_path_that_names_the_folder() {
        let folder = Path::new(r"C:\Program Files\OSMates");
        for written in [
            r"C:\Windows;C:\PROGRAM FILES\OSMATES",
            r"C:\Windows;C:\Program Files\OSMates\",
            r"C:\Windows; %ProgramFiles%\OSMates ;",
        ] {
            let guest = on_path(|state| state.path = Some((written.to_string(), EXPANDING)));
            assert!(!put_on_path(&guest, folder).unwrap(), "{written}");
            assert_eq!(guest.state.borrow().path_writes, 0, "{written}");
        }
        let guest = on_path(|state| state.path = None);
        assert!(put_on_path(&guest, folder).unwrap());
        assert_eq!(
            guest.state.borrow().path,
            Some((r"C:\Program Files\OSMates".to_string(), EXPANDING))
        );
    }
}
