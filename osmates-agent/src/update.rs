// Updates (ADR-0040). The host writes a new agent beside this one with update/write and has this one put it in its
// place with update/apply. These methods, their limits and the names below stay as they are from the first release
// on: an agent of any build takes an update from a host of any other.

use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Condvar, Mutex, MutexGuard, OnceLock};
use std::thread;

use serde::Deserialize;

use crate::identity::{self, Failure, Identity};
use crate::protocol::RpcError;

pub const MAX_CHUNK: usize = 512 * 1024;
pub const MAX_SIZE: u64 = 64 << 20;

#[cfg(target_os = "linux")]
pub const STAGED: &str = "osmates-agent.update";
#[cfg(target_os = "macos")]
pub const STAGED: &str = "osmates-agent-update.pkg";
#[cfg(windows)]
pub const STAGED: &str = "osmates-agent-update.exe";

pub const FAILURE_RECORD: &str = "update-failure.json";

#[derive(Debug, Deserialize)]
pub struct WriteParams {
    pub offset: u64,
}

// `build` is the build of the agent the staged file installs, which a failure names.
#[derive(Debug, Deserialize)]
pub struct ApplyParams {
    pub size: u64,
    pub sha256: String,
    pub build: String,
}

// How a system puts a checked and flushed update in the agent's place.
pub trait Replace: Send + Sync {
    // Before update/apply answers, whose answer an error becomes. Linux renames the update over the agent here.
    fn prepare(&self, _staged: &Path) -> io::Result<()> {
        Ok(())
    }

    // After the answer, while no one is served. It ends the process once the new agent is in place, and otherwise
    // returns why it is not.
    fn replace(&self, staged: &Path, build: &str) -> String;

    // After the first hello this process answers: Windows' `install` waits for it before it keeps the new agent.
    fn commit(&self) {}

    // What an update may leave beside the agent besides the staged file.
    fn leftovers(&self) -> &[&str] {
        &[]
    }
}

// Ends a connection from another thread, so that its reader returns.
pub type HangUp = Box<dyn Fn() + Send>;

pub struct Updates {
    identity: Identity,
    directory: PathBuf,
    replace: Box<dyn Replace>,
    state: Mutex<State>,
    serving: Condvar,
}

#[derive(Default)]
struct State {
    connections: BTreeMap<u64, HangUp>,
    next_connection: u64,
    // One update at a time, owned by the connection that wrote its offset 0.
    session: Option<Session>,
    failure: Option<Failure>,
    replacing: bool,
    committed: bool,
}

struct Session {
    owner: u64,
    file: File,
    length: u64,
}

impl Updates {
    // Removes what an earlier update left, and reads why it failed if it did.
    pub fn new(identity: Identity, directory: PathBuf, replace: Box<dyn Replace>) -> Updates {
        let updates = Updates {
            identity,
            directory,
            replace,
            state: Mutex::new(State::default()),
            serving: Condvar::new(),
        };
        updates.remove_leftovers();
        updates.lock().failure = Failure::read(&updates.directory.join(FAILURE_RECORD));
        updates
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        self.state
            .lock()
            .expect("the update lock is never poisoned")
    }

    fn staged(&self) -> PathBuf {
        self.directory.join(STAGED)
    }

    // A file still in use, such as the image of Windows' updater, stays until the next time.
    fn remove_leftovers(&self) {
        for name in [STAGED].iter().chain(self.replace.leftovers()) {
            let _ = std::fs::remove_file(self.directory.join(name));
        }
    }

    pub fn identity(&self) -> Identity {
        Identity {
            failed_update: self.lock().failure.clone(),
            ..self.identity.clone()
        }
    }

    // None while the agent is being replaced: then it serves no one.
    pub fn open(&self, hang_up: HangUp) -> Option<u64> {
        let mut state = self.lock();
        if state.replacing {
            return None;
        }
        state.next_connection += 1;
        let connection = state.next_connection;
        state.connections.insert(connection, hang_up);
        Some(connection)
    }

    // An update its connection did not apply is deleted.
    pub fn close(&self, connection: u64) {
        let mut state = self.lock();
        state.connections.remove(&connection);
        if state
            .session
            .take_if(|session| session.owner == connection)
            .is_some()
        {
            let _ = std::fs::remove_file(self.staged());
        }
    }

    pub fn greeted(&self) {
        let mut state = self.lock();
        if !state.committed {
            state.committed = true;
            self.replace.commit();
        }
    }

    pub fn write(&self, connection: u64, params: WriteParams, data: &[u8]) -> Result<(), RpcError> {
        if data.len() > MAX_CHUNK {
            return Err(RpcError::invalid_params(format!(
                "a chunk is at most {MAX_CHUNK} bytes"
            )));
        }
        let mut state = self.lock();
        if params.offset == 0 {
            if state
                .session
                .as_ref()
                .is_some_and(|session| session.owner != connection)
            {
                return Err(RpcError::new(
                    RpcError::BUSY,
                    "another connection is writing an update",
                ));
            }
            state.session = None;
            self.remove_leftovers();
            state.failure = None;
            let _ = std::fs::remove_file(self.directory.join(FAILURE_RECORD));
            let file = create(&self.staged()).map_err(|error| {
                RpcError::system(
                    &format!("cannot create {}", self.staged().display()),
                    &error,
                )
            })?;
            state.session = Some(Session {
                owner: connection,
                file,
                length: 0,
            });
        }
        let Some(session) = state
            .session
            .as_mut()
            .filter(|session| session.owner == connection)
        else {
            return Err(RpcError::invalid_params("an update starts at offset 0"));
        };
        if params.offset != session.length {
            return Err(RpcError::invalid_params(format!(
                "the next chunk of the update is at offset {}",
                session.length
            )));
        }
        if session.length + data.len() as u64 > MAX_SIZE {
            return Err(RpcError::invalid_params(format!(
                "an update is at most {MAX_SIZE} bytes"
            )));
        }
        session.file.write_all(data).map_err(|error| {
            RpcError::system(&format!("cannot write {}", self.staged().display()), &error)
        })?;
        session.length += data.len() as u64;
        Ok(())
    }

    // Checks and flushes the update. After the answer, `Handover::start` ends every connection and replaces the agent.
    pub fn apply(
        &'static self,
        connection: u64,
        params: ApplyParams,
    ) -> Result<Handover, RpcError> {
        if !is_sha256(&params.sha256) || !is_sha256(&params.build) {
            return Err(RpcError::invalid_params(
                "sha256 and build are SHA-256 digests in lowercase hexadecimal",
            ));
        }
        let mut state = self.lock();
        let Some(session) = state.session.take_if(|session| session.owner == connection) else {
            return Err(RpcError::invalid_params(
                "this connection has written no update",
            ));
        };
        if let Err(error) = self.check(session, &params) {
            let _ = std::fs::remove_file(self.staged());
            state.failure = Some(Failure::new(&params.build, &error.message));
            return Err(error);
        }
        state.replacing = true;
        Ok(Handover {
            updates: self,
            build: params.build,
        })
    }

    fn check(&self, session: Session, params: &ApplyParams) -> Result<(), RpcError> {
        let staged = self.staged();
        if session.length != params.size {
            return Err(RpcError::invalid_params(format!(
                "the update has {} bytes, not {}",
                session.length, params.size
            )));
        }
        session.file.sync_all().map_err(|error| {
            RpcError::system(&format!("cannot flush {}", staged.display()), &error)
        })?;
        drop(session.file);
        let digest = identity::sha256(&staged).map_err(|error| {
            RpcError::system(&format!("cannot read {}", staged.display()), &error)
        })?;
        if digest != params.sha256 {
            return Err(RpcError::invalid_params(format!(
                "the update's SHA-256 is {digest}, not {}",
                params.sha256
            )));
        }
        self.replace
            .prepare(&staged)
            .map_err(|error| RpcError::system("cannot put the update in place", &error))
    }

    #[cfg(test)]
    pub fn is_replacing(&self) -> bool {
        self.lock().replacing
    }

    // Windows keeps DTR low meanwhile; a Unix agent closes what it accepts.
    #[cfg(any(windows, test))]
    pub fn wait_until_serving(&self) {
        let mut state = self.lock();
        while state.replacing {
            state = self
                .serving
                .wait(state)
                .expect("the update lock is never poisoned");
        }
    }
}

// An update that update/apply has answered for.
pub struct Handover {
    updates: &'static Updates,
    build: String,
}

impl Handover {
    pub fn start(self) {
        let Handover { updates, build } = self;
        for hang_up in updates.lock().connections.values() {
            hang_up();
        }
        thread::spawn(move || {
            let reason = updates.replace.replace(&updates.staged(), &build);
            eprintln!("The update to {build} failed: {reason}");
            let _ = std::fs::remove_file(updates.staged());
            let mut state = updates.lock();
            state.failure = Some(Failure::new(&build, &reason));
            state.replacing = false;
            updates.serving.notify_all();
        });
    }
}

// The running agent's updates, staged beside its executable.
pub fn this_agent() -> &'static Updates {
    static UPDATES: OnceLock<Updates> = OnceLock::new();
    UPDATES.get_or_init(|| {
        let executable = executable().unwrap_or_else(|error| {
            eprintln!("Cannot find the agent's own executable: {error}");
            std::process::exit(1)
        });
        let directory = staging_folder(&executable);
        #[cfg(target_os = "linux")]
        let replace = Rename { executable };
        #[cfg(target_os = "macos")]
        let replace = Install;
        #[cfg(windows)]
        let replace = Updater {
            directory: directory.clone(),
        };
        Updates::new(Identity::current(), directory, Box::new(replace))
    })
}

// Beside the app bundle that holds the executable, as macOS's does, else beside the executable: nothing is written
// inside a signed bundle (ADR-0081).
fn staging_folder(executable: &Path) -> PathBuf {
    executable
        .ancestors()
        .skip(1)
        .find(|folder| {
            folder
                .extension()
                .is_some_and(|extension| extension == "app")
        })
        .unwrap_or(executable)
        .parent()
        .map(Path::to_path_buf)
        .unwrap_or_default()
}

// proc(5) appends " (deleted)" to the path of an executable something has renamed over since it started.
#[cfg(target_os = "linux")]
fn executable() -> io::Result<PathBuf> {
    let path = std::env::current_exe()?;
    Ok(
        match path
            .to_str()
            .and_then(|path| path.strip_suffix(" (deleted)"))
        {
            Some(original) => PathBuf::from(original),
            None => path,
        },
    )
}

#[cfg(not(target_os = "linux"))]
fn executable() -> io::Result<PathBuf> {
    std::env::current_exe()
}

fn is_sha256(text: &str) -> bool {
    text.len() == 64
        && text
            .bytes()
            .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte))
}

// Only administrators can write the agent's folder, and the update is executable where it is the agent itself.
fn create(path: &Path) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.write(true).create(true).truncate(true);
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o755);
    options.open(path)
}

// Linux: the update is the executable. A rename puts it in place while the old one runs on, and systemd starts the
// new one when the old one exits.
#[cfg(any(target_os = "linux", all(test, unix)))]
pub struct Rename {
    pub executable: PathBuf,
}

#[cfg(any(target_os = "linux", all(test, unix)))]
impl Replace for Rename {
    fn prepare(&self, staged: &Path) -> io::Result<()> {
        std::fs::rename(staged, &self.executable)?;
        let directory = self.executable.parent().unwrap_or(Path::new("/"));
        File::open(directory)?.sync_all()
    }

    fn replace(&self, _: &Path, _: &str) -> String {
        std::process::exit(0)
    }
}

// macOS: the update is OSMates Agent.pkg, which installs as the first time did (ADR-0019). `installer` hands it to
// installd, whose postinstall boots this agent out and the new one in. A process group of its own keeps installer
// from launchd's end of this job's processes. Its output goes to a file with no name, which installer still writes
// after postinstall has ended this agent, where a pipe would be closed.
#[cfg(target_os = "macos")]
pub struct Install;

#[cfg(target_os = "macos")]
const INSTALLER_OUTPUT: &str = "osmates-agent-update.log";

#[cfg(target_os = "macos")]
impl Replace for Install {
    fn replace(&self, staged: &Path, _: &str) -> String {
        use std::io::{Read, Seek};
        use std::os::unix::fs::OpenOptionsExt;
        use std::os::unix::process::CommandExt;
        use std::process::{Command, Stdio};
        let path = staged.with_file_name(INSTALLER_OUTPUT);
        let output = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(&path);
        let _ = std::fs::remove_file(&path);
        let status = output.and_then(|output| {
            let status = Command::new("/usr/sbin/installer")
                .arg("-pkg")
                .arg(staged)
                .args(["-target", "/"])
                .stdin(Stdio::null())
                .stdout(output.try_clone()?)
                .stderr(output.try_clone()?)
                .process_group(0)
                .status()?;
            Ok((status, output))
        });
        match status {
            Ok((status, _)) if status.success() => std::process::exit(0),
            Ok((status, mut output)) => {
                let mut text = Vec::new();
                let _ = output.rewind().and_then(|()| output.read_to_end(&mut text));
                let text = String::from_utf8_lossy(&text);
                let last = text.lines().rev().find(|line| !line.trim().is_empty());
                format!(
                    "installer failed ({status}): {}",
                    last.unwrap_or("it said nothing").trim()
                )
            }
            Err(error) => format!("installer did not start: {error}"),
        }
    }

    fn leftovers(&self) -> &[&str] {
        &[INSTALLER_OUTPUT]
    }
}

// Windows: the update is the executable, whose `install` replaces the service's (install.rs). It runs outside this
// process, which it stops, and puts this agent back if the new one does not answer.
#[cfg(windows)]
pub struct Updater {
    pub directory: PathBuf,
}

#[cfg(windows)]
impl Replace for Updater {
    fn replace(&self, staged: &Path, build: &str) -> String {
        use std::os::windows::process::CommandExt;
        use std::process::{Command, Stdio};
        let status = Command::new(staged)
            .arg("install")
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(windows_sys::Win32::System::Threading::CREATE_NO_WINDOW)
            .status();
        match status {
            Ok(status) => Failure::read(&self.directory.join(FAILURE_RECORD))
                .filter(|failure| failure.build == build)
                .map(|failure| failure.reason)
                .unwrap_or_else(|| format!("the new agent's install exited with {status}")),
            Err(error) => format!("Windows did not start the new agent: {error}"),
        }
    }

    // The new agent answers, so `install` keeps it.
    fn commit(&self) {
        let _ = std::fs::remove_file(self.directory.join(crate::install::PREVIOUS));
    }

    fn leftovers(&self) -> &[&str] {
        &[crate::install::NEXT]
    }
}

#[cfg(test)]
pub mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering};

    // Counts its calls; a failure is what `replace` returns. It never ends the test's process.
    #[derive(Default)]
    pub struct FakeReplace {
        pub prepared: AtomicUsize,
        pub replaced: AtomicUsize,
        pub committed: AtomicUsize,
        pub prepare_error: Option<i32>,
        pub release: Mutex<Option<std::sync::mpsc::Receiver<String>>>,
    }

    impl Replace for Arc<FakeReplace> {
        fn prepare(&self, _: &Path) -> io::Result<()> {
            self.prepared.fetch_add(1, Ordering::SeqCst);
            match self.prepare_error {
                Some(errno) => Err(io::Error::from_raw_os_error(errno)),
                None => Ok(()),
            }
        }

        fn replace(&self, _: &Path, _: &str) -> String {
            self.replaced.fetch_add(1, Ordering::SeqCst);
            let receiver = self.release.lock().unwrap().take();
            receiver
                .and_then(|receiver| receiver.recv().ok())
                .unwrap_or_else(|| "the fake did not replace the agent".into())
        }

        fn commit(&self) {
            self.committed.fetch_add(1, Ordering::SeqCst);
        }
    }

    pub fn directory(name: &str) -> PathBuf {
        let directory =
            std::env::temp_dir().join(format!("osmates-update-{}-{name}", std::process::id()));
        let _ = std::fs::remove_dir_all(&directory);
        std::fs::create_dir_all(&directory).unwrap();
        directory
    }

    pub fn identity() -> Identity {
        Identity {
            version: "0.2.0".into(),
            build: "3fa2c1d0".repeat(8),
            os: "linux".into(),
            arch: "aarch64".into(),
            failed_update: None,
        }
    }

    pub fn updates(name: &str, replace: Arc<FakeReplace>) -> &'static Updates {
        Box::leak(Box::new(Updates::new(
            identity(),
            directory(name),
            Box::new(replace),
        )))
    }

    fn sha256(data: &[u8]) -> String {
        use sha2::{Digest, Sha256};
        identity::hex(&Sha256::digest(data))
    }

    fn apply(
        updates: &'static Updates,
        connection: u64,
        data: &[u8],
    ) -> Result<Handover, RpcError> {
        updates.apply(
            connection,
            ApplyParams {
                size: data.len() as u64,
                sha256: sha256(data),
                build: "b".repeat(64),
            },
        )
    }

    fn open(updates: &Updates) -> u64 {
        updates.open(Box::new(|| {})).unwrap()
    }

    #[test]
    fn macos_stages_beside_the_bundle() {
        let bundle = Path::new(
            "/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-agent",
        );
        assert_eq!(
            staging_folder(bundle),
            Path::new("/Library/Application Support/OSMates")
        );
        assert_eq!(
            staging_folder(Path::new("/usr/local/bin/osmates-agent")),
            Path::new("/usr/local/bin")
        );
        assert_eq!(
            staging_folder(Path::new("/opt/x.app")),
            Path::new("/opt"),
            "an executable named like a bundle"
        );
    }

    #[test]
    fn writes_append() {
        let updates = updates("append", Arc::default());
        let connection = open(updates);
        let staged = updates.staged();
        updates
            .write(connection, WriteParams { offset: 0 }, b"abc")
            .unwrap();
        updates
            .write(connection, WriteParams { offset: 3 }, b"de")
            .unwrap();
        assert_eq!(std::fs::read(&staged).unwrap(), b"abcde");

        for offset in [0u64, 4, 6] {
            let outcome = updates.write(connection, WriteParams { offset }, b"x");
            if offset == 0 {
                outcome.unwrap();
                assert_eq!(std::fs::read(&staged).unwrap(), b"x");
            } else {
                assert_eq!(outcome.unwrap_err().code, RpcError::INVALID_PARAMS);
            }
        }
        let error = updates
            .write(
                connection,
                WriteParams { offset: 1 },
                &vec![0; MAX_CHUNK + 1],
            )
            .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);

        let chunk = vec![7u8; MAX_CHUNK];
        let mut offset = 1;
        while offset + (MAX_CHUNK as u64) <= MAX_SIZE {
            updates
                .write(connection, WriteParams { offset }, &chunk)
                .unwrap();
            offset += MAX_CHUNK as u64;
        }
        let error = updates
            .write(connection, WriteParams { offset }, &chunk)
            .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        updates.close(connection);
        assert!(!staged.exists());
    }

    #[test]
    fn one_connection_owns_the_update() {
        let updates = updates("owner", Arc::default());
        let (owner, other) = (open(updates), open(updates));
        updates
            .write(owner, WriteParams { offset: 0 }, b"abc")
            .unwrap();
        let error = updates
            .write(other, WriteParams { offset: 0 }, b"x")
            .unwrap_err();
        assert_eq!(error.code, RpcError::BUSY);
        let error = updates
            .write(other, WriteParams { offset: 3 }, b"x")
            .unwrap_err();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        assert_eq!(
            apply(updates, other, b"abc").err().unwrap().code,
            RpcError::INVALID_PARAMS
        );

        updates.close(owner);
        assert!(!updates.staged().exists());
        updates
            .write(other, WriteParams { offset: 0 }, b"x")
            .unwrap();
    }

    #[test]
    fn apply_checks_size_and_digest() {
        let replace = Arc::new(FakeReplace::default());
        let updates = updates("apply", Arc::clone(&replace));
        let connection = open(updates);
        updates
            .write(connection, WriteParams { offset: 0 }, b"agent")
            .unwrap();
        let error = apply(updates, connection, b"agent!").err().unwrap();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        assert_eq!(
            updates.identity().failed_update.unwrap().build,
            "b".repeat(64)
        );
        assert!(!updates.staged().exists());

        updates
            .write(connection, WriteParams { offset: 0 }, b"agent")
            .unwrap();
        assert!(updates.identity().failed_update.is_none());
        let error = apply(updates, connection, b"agenT").err().unwrap();
        assert_eq!(error.code, RpcError::INVALID_PARAMS);
        assert!(error.message.contains("SHA-256"));
        assert_eq!(replace.prepared.load(Ordering::SeqCst), 0);

        updates
            .write(connection, WriteParams { offset: 0 }, b"agent")
            .unwrap();
        let handover = apply(updates, connection, b"agent").unwrap();
        assert_eq!(replace.prepared.load(Ordering::SeqCst), 1);
        assert!(updates.is_replacing());
        handover.start();
        updates.wait_until_serving();
        assert_eq!(replace.replaced.load(Ordering::SeqCst), 1);
        let failure = updates.identity().failed_update.unwrap();
        assert_eq!(failure.reason, "the fake did not replace the agent");
    }

    #[test]
    fn a_failure_to_prepare_is_applys_answer() {
        let replace = Arc::new(FakeReplace {
            prepare_error: Some(1),
            ..Default::default()
        });
        let updates = updates("prepare", Arc::clone(&replace));
        let connection = open(updates);
        updates
            .write(connection, WriteParams { offset: 0 }, b"agent")
            .unwrap();
        let error = apply(updates, connection, b"agent").err().unwrap();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(!updates.is_replacing());
        assert_eq!(replace.replaced.load(Ordering::SeqCst), 0);
        assert!(updates.identity().failed_update.is_some());
    }

    #[test]
    fn replacing_ends_every_connection() {
        let (release, receiver) = std::sync::mpsc::channel();
        let replace = Arc::new(FakeReplace {
            release: Mutex::new(Some(receiver)),
            ..Default::default()
        });
        let updates = updates("handover", replace);
        let hung_up = Arc::new(AtomicUsize::new(0));
        let mut connections = Vec::new();
        for _ in 0..2 {
            let hung_up = Arc::clone(&hung_up);
            connections.push(
                updates
                    .open(Box::new(move || {
                        hung_up.fetch_add(1, Ordering::SeqCst);
                    }))
                    .unwrap(),
            );
        }
        updates
            .write(connections[0], WriteParams { offset: 0 }, b"agent")
            .unwrap();
        apply(updates, connections[0], b"agent").unwrap().start();

        assert_eq!(hung_up.load(Ordering::SeqCst), 2);
        assert!(updates.open(Box::new(|| {})).is_none());
        release.send("installer failed".into()).unwrap();
        updates.wait_until_serving();
        assert!(updates.open(Box::new(|| {})).is_some());
        assert_eq!(
            updates.identity().failed_update.unwrap().reason,
            "installer failed"
        );
    }

    #[test]
    fn removes_leftovers_at_start() {
        let directory = directory("leftovers");
        std::fs::write(directory.join(STAGED), b"old").unwrap();
        Updates::new(
            identity(),
            directory.clone(),
            Box::new(Arc::new(FakeReplace::default())),
        );
        assert!(!directory.join(STAGED).exists());

        // One it cannot delete stays, and the agent starts all the same.
        std::fs::create_dir(directory.join(STAGED)).unwrap();
        Updates::new(
            identity(),
            directory.clone(),
            Box::new(Arc::new(FakeReplace::default())),
        );
        assert!(directory.join(STAGED).is_dir());
    }

    #[test]
    fn reports_and_clears_a_failed_update() {
        let directory = directory("failure");
        let fixture: serde_json::Value =
            serde_json::from_str(include_str!("../tests/fixtures/bootstrap.json")).unwrap();
        let record = serde_json::to_vec(&fixture["failureRecord"]).unwrap();
        std::fs::write(directory.join(FAILURE_RECORD), record).unwrap();
        let updates: &'static Updates = Box::leak(Box::new(Updates::new(
            identity(),
            directory.clone(),
            Box::new(Arc::new(FakeReplace::default())),
        )));

        let reported = serde_json::to_value(updates.identity()).unwrap();
        assert_eq!(reported["failedUpdate"], fixture["failureRecord"]);
        let connection = open(updates);
        updates
            .write(connection, WriteParams { offset: 0 }, b"x")
            .unwrap();
        assert!(updates.identity().failed_update.is_none());
        assert!(!directory.join(FAILURE_RECORD).exists());
    }

    #[test]
    fn commits_at_the_first_hello_only() {
        let replace = Arc::new(FakeReplace::default());
        let updates = updates("commit", Arc::clone(&replace));
        updates.greeted();
        updates.greeted();
        assert_eq!(replace.committed.load(Ordering::SeqCst), 1);
    }

    #[cfg(unix)]
    #[test]
    fn linux_renames_before_it_answers() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let directory = directory("rename");
        let executable = directory.join("osmates-agent");
        std::fs::write(&executable, b"old").unwrap();
        let inode = std::fs::metadata(&executable).unwrap().ino();
        let updates: &'static Updates = Box::leak(Box::new(Updates::new(
            identity(),
            directory.clone(),
            Box::new(Rename {
                executable: executable.clone(),
            }),
        )));
        let connection = open(updates);
        updates
            .write(connection, WriteParams { offset: 0 }, b"new")
            .unwrap();
        drop(apply(updates, connection, b"new").unwrap());
        assert_eq!(std::fs::read(&executable).unwrap(), b"new");
        let metadata = std::fs::metadata(&executable).unwrap();
        assert_ne!(metadata.ino(), inode);
        assert_eq!(metadata.mode() & 0o777, 0o755);

        let updates: &'static Updates = Box::leak(Box::new(Updates::new(
            identity(),
            directory.clone(),
            Box::new(Rename {
                executable: executable.clone(),
            }),
        )));
        let connection = open(updates);
        updates
            .write(connection, WriteParams { offset: 0 }, b"newer")
            .unwrap();
        std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o555)).unwrap();
        let outcome = apply(updates, connection, b"newer");
        std::fs::set_permissions(&directory, std::fs::Permissions::from_mode(0o755)).unwrap();
        let error = outcome.err().unwrap();
        assert_eq!(error.code, RpcError::SYSTEM_ERROR);
        assert!(!updates.is_replacing());
        assert_eq!(std::fs::read(&executable).unwrap(), b"new");
        assert!(updates.open(Box::new(|| {})).is_some());
    }
}
