// KB5028997 a step at a time, with a journal only SYSTEM and Administrators write, so a cut run goes on (ADR-0088).

use serde::{Deserialize, Serialize};

use super::{Growth, Outcome, Recovery, SPACE_LEFT, Sizes};

pub const RECOVERY_TYPE: &str = "de94bba4-06d1-4d40-a16a-bfd50179d6ac";
const MIB: u64 = 1 << 20;
// Plan, step and plan again, a step at a time.
const MOST_STEPS: usize = 12;

#[derive(Debug, Clone, PartialEq)]
pub enum Kind {
    Recovery,
    // The partition type's GUID.
    Other(String),
}

#[derive(Debug, Clone, PartialEq)]
pub struct Partition {
    pub number: u32,
    pub start: u64,
    pub length: u64,
    pub kind: Kind,
    pub attributes: u64,
}

impl Partition {
    fn end(&self) -> u64 {
        self.start + self.length
    }
}

#[derive(Debug, Clone, PartialEq)]
pub struct Layout {
    pub disk: u32,
    pub disk_id: String,
    pub length: u64,
    pub partitions: Vec<Partition>,
    pub system: u32,
}

impl Layout {
    fn system(&self) -> Option<&Partition> {
        self.partitions
            .iter()
            .find(|partition| partition.number == self.system)
    }

    fn after(&self, system: &Partition) -> Vec<&Partition> {
        let mut after: Vec<&Partition> = self
            .partitions
            .iter()
            .filter(|partition| partition.start >= system.end())
            .collect();
        after.sort_by_key(|partition| partition.start);
        after
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Step {
    Disable,
    Delete,
    Extend,
    Create,
    // A partition made at a cut create is formatted again; it holds nothing yet.
    Format,
    Enable,
}

impl Step {
    // The step after this one succeeded; past the partition's making, the next plan says whether WinRE goes on.
    fn next(self) -> Step {
        match self {
            Step::Disable => Step::Delete,
            Step::Delete => Step::Extend,
            Step::Extend => Step::Create,
            Step::Create | Step::Format | Step::Enable => Step::Enable,
        }
    }

    fn name(self) -> &'static str {
        match self {
            Step::Disable => "disable",
            Step::Delete => "delete",
            Step::Extend => "extend",
            Step::Create => "create",
            Step::Format => "format",
            Step::Enable => "enable",
        }
    }
}

// What a cut run needs to go on: the disk, C:, WinRE's partition as it was, and the step it started.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub struct Journal {
    pub disk: String,
    pub system: u32,
    pub recovery_size: u64,
    pub recovery_attributes: u64,
    pub was_enabled: bool,
    pub step: Step,
}

impl Journal {
    // Whole MiB, as diskpart takes sizes.
    fn recovery_mib(&self) -> u64 {
        self.recovery_size.div_ceil(MIB)
    }
}

#[derive(Debug, PartialEq)]
pub enum Next {
    Fills,
    Wait(String),
    Refuse(String),
    // All the space after C:, with no partition after it.
    Extend,
    // Record the journal, then run its step.
    Run(Journal),
    // WinRE's partition is at the end and as it was; the journal goes.
    Finish,
    // A journal of another disk, as a disk the guest swapped.
    Forget,
    // reagentc /info failed where the plan needs WinRE's location: read as off, it would have the enable run again.
    Fail(String),
}

// `winre` is the partition `reagentc /info` names as WinRE's location on C:'s disk, or /info's failure.
pub fn plan(
    layout: &Layout,
    winre: &Result<Option<u32>, String>,
    journal: Option<&Journal>,
    expected: u64,
) -> Next {
    if layout.length < expected {
        return Next::Wait(format!(
            "Windows sees a disk of {} bytes, not {expected}",
            layout.length
        ));
    }
    if journal.is_some_and(|journal| journal.disk != layout.disk_id) {
        return Next::Forget;
    }
    let Some(system) = layout.system() else {
        return Next::Refuse("C: is not one of its disk's partitions".into());
    };
    let after = layout.after(system);
    let unused = unused_after(layout, system);
    let enabled_on = |recovery: &Partition| match winre {
        Ok(location) => Ok(*location == Some(recovery.number)),
        Err(reason) => Err(Next::Fail(reason.clone())),
    };
    let Some(journal) = journal else {
        return match after.as_slice() {
            [] if unused <= SPACE_LEFT => Next::Fills,
            [] => Next::Extend,
            [recovery] if recovery.kind == Kind::Recovery => {
                if unused <= SPACE_LEFT {
                    return Next::Fills;
                }
                let was_enabled = match enabled_on(recovery) {
                    Ok(enabled) => enabled,
                    Err(failed) => return failed,
                };
                Next::Run(Journal {
                    disk: layout.disk_id.clone(),
                    system: system.number,
                    recovery_size: recovery.length,
                    recovery_attributes: recovery.attributes,
                    was_enabled,
                    step: if was_enabled {
                        Step::Disable
                    } else {
                        Step::Delete
                    },
                })
            }
            others => Next::Refuse(format!(
                "C: is followed by partitions other than Windows' recovery partition: {}",
                others
                    .iter()
                    .map(|partition| match &partition.kind {
                        Kind::Recovery => "Windows recovery".to_string(),
                        Kind::Other(kind) => kind.clone(),
                    })
                    .collect::<Vec<_>>()
                    .join(", ")
            )),
        };
    };
    let recovery = after
        .iter()
        .find(|partition| partition.kind == Kind::Recovery);
    let grown = layout.length.saturating_sub(system.end()) <= journal.recovery_size + SPACE_LEFT;
    let step = match (grown, recovery) {
        (false, Some(recovery)) => match enabled_on(recovery) {
            Ok(true) => Step::Disable,
            Ok(false) => Step::Delete,
            Err(failed) => return failed,
        },
        (false, None) => Step::Extend,
        (true, None) => Step::Create,
        // The finish reports whether WinRE is on, so it reads the location too.
        (true, Some(recovery)) if journal.step == Step::Enable => match enabled_on(recovery) {
            Ok(false) if journal.was_enabled => Step::Enable,
            Ok(_) => return Next::Finish,
            Err(failed) => return failed,
        },
        (true, Some(_)) => Step::Format,
    };
    Next::Run(Journal {
        step,
        ..journal.clone()
    })
}

fn unused_after(layout: &Layout, system: &Partition) -> u64 {
    let held: u64 = layout
        .after(system)
        .iter()
        .map(|partition| partition.length)
        .sum();
    layout
        .length
        .saturating_sub(system.end())
        .saturating_sub(held)
}

pub fn sizes(layout: &Layout, volume: (u64, u64)) -> Sizes {
    let Some(system) = layout.system() else {
        return Sizes {
            disk: layout.length,
            volume: "C:".into(),
            ..Sizes::default()
        };
    };
    Sizes {
        disk: layout.length,
        volume: "C:".into(),
        partition: system.length,
        volume_size: volume.0,
        volume_free: volume.1,
        space_after: unused_after(layout, system),
    }
}

pub fn script(step: Step, layout: &Layout, journal: &Journal) -> Option<String> {
    let disk = format!("select disk {}\n", layout.disk);
    let system = layout.system()?;
    let recovery = layout
        .after(system)
        .into_iter()
        .find(|partition| partition.kind == Kind::Recovery);
    let make_ready = format!(
        "gpt attributes=0x{:016x}\nformat quick fs=ntfs label=\"Windows RE tools\"\n",
        journal.recovery_attributes
    );
    Some(match step {
        Step::Delete => format!(
            "{disk}select partition {}\ndelete partition override\n",
            recovery?.number
        ),
        Step::Extend => {
            // WinRE's partition and a MiB on each side of it stay free, the backup table's among them.
            let free = layout.length.saturating_sub(system.end()) / MIB;
            let grow = free
                .checked_sub(journal.recovery_mib() + 2)
                .filter(|grow| *grow > 0)?;
            format!(
                "{disk}select partition {}\nextend size={grow}\n",
                system.number
            )
        }
        // At an offset, as diskpart otherwise takes the disk's largest free extent, which need not follow C:.
        Step::Create => format!(
            "{disk}create partition primary size={} offset={} id={RECOVERY_TYPE}\n{make_ready}",
            journal.recovery_mib(),
            (system.end().div_ceil(MIB) + 1) * MIB / 1024
        ),
        Step::Format => format!("{disk}select partition {}\n{make_ready}", recovery?.number),
        Step::Disable | Step::Enable => return None,
    })
}

// The partition on `disk` that `reagentc /info` names in WinRE's location, \\?\GLOBALROOT\device\harddisk0\partition4.
pub fn winre_location(info: &str, disk: u32) -> Option<u32> {
    let lower = info.to_ascii_lowercase();
    let marker = "\\\\?\\globalroot\\device\\harddisk";
    let rest = &lower[lower.find(marker)? + marker.len()..];
    let digits = |text: &str| -> Option<(u32, usize)> {
        let count = text.chars().take_while(char::is_ascii_digit).count();
        Some((text[..count].parse().ok()?, count))
    };
    let (number, count) = digits(rest)?;
    let (partition, _) = digits(rest[count..].strip_prefix("\\partition")?)?;
    (number == disk).then_some(partition)
}

pub trait Disk {
    // The inner error is a layout the agent does not grow.
    fn layout(&mut self) -> Result<Result<Layout, String>, String>;
    // The inner error is reagentc's failure in its words.
    fn winre(&mut self, disk: u32) -> Result<Result<Option<u32>, String>, String>;
    fn volume(&mut self) -> (u64, u64);
    fn journal(&mut self) -> Option<Journal>;
    fn record(&mut self, journal: &Journal) -> Result<(), String>;
    fn forget(&mut self) -> Result<(), String>;
    // The tool's failure in its words.
    fn run(&mut self, step: Step, layout: &Layout, journal: &Journal) -> Result<(), String>;
    fn extend(&mut self, layout: &Layout) -> Result<(), String>;
}

// An error is the guest's, not a tool's.
pub fn drive(disk: &mut impl Disk, expected: u64) -> Result<Growth, String> {
    let mut last = None;
    for _ in 0..MOST_STEPS {
        let layout = match disk.layout()? {
            Ok(layout) => layout,
            Err(reason) => {
                let read = Sizes {
                    volume: "C:".into(),
                    ..Sizes::default()
                };
                return Ok(Growth::because(Outcome::CannotGrow, reason, &read));
            }
        };
        let winre = disk.winre(layout.disk)?;
        let journal = disk.journal();
        let read = sizes(&layout, disk.volume());
        match plan(&layout, &winre, journal.as_ref(), expected) {
            Next::Fills => return Ok(Growth::new(Outcome::AlreadyFills, &read)),
            Next::Wait(reason) => return Ok(Growth::because(Outcome::NotYet, reason, &read)),
            Next::Refuse(reason) => return Ok(Growth::because(Outcome::CannotGrow, reason, &read)),
            Next::Fail(reason) => return Ok(tool_failed(reason, journal.as_ref(), &read)),
            Next::Forget => disk.forget()?,
            Next::Extend => {
                if let Err(reason) = disk.extend(&layout) {
                    return Ok(Growth::because(Outcome::ToolFailed, reason, &read));
                }
                let layout = disk
                    .layout()?
                    .map_err(|reason| format!("after extending C:, {reason}"))?;
                return Ok(Growth::new(Outcome::Grown, &sizes(&layout, disk.volume())));
            }
            Next::Finish => {
                disk.forget()?;
                let recovery = layout
                    .system()
                    .and_then(|system| {
                        layout
                            .after(system)
                            .into_iter()
                            .find(|partition| partition.kind == Kind::Recovery)
                    })
                    .map(|recovery| Recovery {
                        size: recovery.length,
                        enabled: winre == Ok(Some(recovery.number)),
                    });
                return Ok(Growth::new(Outcome::Grown, &read).with_recovery(recovery));
            }
            Next::Run(journal) => {
                let failed = |reason: String| Ok(tool_failed(reason, Some(&journal), &read));
                // The tool succeeded, yet the disk is as it was before it ran.
                if last == Some(journal.step) {
                    return failed(format!(
                        "the {} step left the disk as it was",
                        journal.step.name()
                    ));
                }
                disk.record(&journal)?;
                if let Err(reason) = disk.run(journal.step, &layout, &journal) {
                    return failed(reason);
                }
                last = Some(journal.step);
                disk.record(&Journal {
                    step: journal.step.next(),
                    ..journal
                })?;
            }
        }
    }
    Err(format!("the growth did not settle in {MOST_STEPS} steps"))
}

// Once the growth turned WinRE off, the reason says so and how to turn it on.
fn tool_failed(reason: String, journal: Option<&Journal>, read: &Sizes) -> Growth {
    let reason = if journal
        .is_some_and(|journal| journal.was_enabled && journal.step > Step::Disable)
    {
        format!("{reason}; Windows RE is off until the growth finishes, or run reagentc /enable")
    } else {
        reason
    };
    Growth::because(Outcome::ToolFailed, reason, read)
}

#[cfg(windows)]
pub use guest::grow;

#[cfg(windows)]
mod guest {
    use std::fs;
    use std::io::{self, Write};
    use std::path::PathBuf;

    use windows_sys::Win32::Foundation::{
        CloseHandle, ERROR_MORE_DATA, GENERIC_READ, GENERIC_WRITE, HANDLE, INVALID_HANDLE_VALUE,
    };
    use windows_sys::Win32::Storage::FileSystem::{
        CreateFileW, FILE_SHARE_READ, FILE_SHARE_WRITE, FlushFileBuffers, GetDiskFreeSpaceExW,
        IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS, OPEN_EXISTING,
    };
    use windows_sys::Win32::System::IO::DeviceIoControl;
    use windows_sys::Win32::System::Ioctl::{
        DRIVE_LAYOUT_INFORMATION_EX, GET_LENGTH_INFORMATION, IOCTL_DISK_GET_DRIVE_LAYOUT_EX,
        IOCTL_DISK_GET_LENGTH_INFO, PARTITION_INFORMATION_EX, PARTITION_STYLE_GPT,
        VOLUME_DISK_EXTENTS,
    };
    use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;
    use windows_sys::core::GUID;

    use super::{
        Disk, Journal, Kind, Layout, Partition, RECOVERY_TYPE, Step, drive, script, winre_location,
    };
    use crate::grow::{Growth, run};
    use crate::protocol::RpcError;
    use crate::service::wide;

    const JOURNAL: &str = "disk-grow.json";
    // Room for 128 entries, as a GPT holds.
    const LAYOUT_BUFFER: usize = 64 * 1024;

    pub fn grow(expected: u64) -> Result<Growth, RpcError> {
        let mut guest = Guest::new()
            .map_err(|error| RpcError::system("cannot find the agent's folder", &error))?;
        drive(&mut guest, expected).map_err(|reason| RpcError::new(RpcError::SYSTEM_ERROR, reason))
    }

    struct Guest {
        folder: PathBuf,
        system32: PathBuf,
    }

    impl Guest {
        fn new() -> io::Result<Guest> {
            let executable = std::env::current_exe()?;
            let folder = executable
                .parent()
                .ok_or_else(|| io::Error::other("the agent's executable has no folder"))?
                .to_path_buf();
            Ok(Guest {
                folder,
                system32: system_directory()?,
            })
        }

        fn tool(&self, name: &str, arguments: &[&str]) -> Result<crate::grow::Ran, String> {
            let windows = self
                .system32
                .parent()
                .unwrap_or(&self.system32)
                .to_string_lossy()
                .into_owned();
            let path = self.system32.to_string_lossy().into_owned();
            run(
                &self.system32.join(name),
                arguments,
                &[
                    ("SystemRoot", &windows),
                    ("windir", &windows),
                    ("PATH", &path),
                ],
            )
            .map_err(|error| format!("cannot run {name}: {error}"))
        }

        // Beside the journal, never in a folder Users can write.
        fn diskpart(&self, step: &str, script: &str) -> Result<(), String> {
            let file = self.folder.join(format!("disk-grow-{step}.txt"));
            fs::write(&file, script)
                .map_err(|error| format!("cannot write {}: {error}", file.display()))?;
            let ran = self.tool("diskpart.exe", &["/s", &file.to_string_lossy()])?;
            let _ = fs::remove_file(&file);
            if ran.succeeded() {
                Ok(())
            } else {
                Err(ran.failure("diskpart"))
            }
        }
    }

    impl Disk for Guest {
        fn layout(&mut self) -> Result<Result<Layout, String>, String> {
            read_layout().map_err(|error| format!("cannot read C:'s disk: {error}"))
        }

        fn winre(&mut self, disk: u32) -> Result<Result<Option<u32>, String>, String> {
            let ran = self.tool("ReAgentc.exe", &["/info"])?;
            if !ran.succeeded() {
                return Ok(Err(ran.failure("reagentc /info")));
            }
            Ok(Ok(winre_location(
                &String::from_utf8_lossy(&ran.stdout),
                disk,
            )))
        }

        fn volume(&mut self) -> (u64, u64) {
            let (mut total, mut free) = (0u64, 0u64);
            // SAFETY: the root path is NUL-terminated and the outputs are writable.
            unsafe {
                GetDiskFreeSpaceExW(
                    wide("C:\\").as_ptr(),
                    std::ptr::null_mut(),
                    &mut total,
                    &mut free,
                );
            }
            (total, free)
        }

        fn journal(&mut self) -> Option<Journal> {
            let path = self.folder.join(JOURNAL);
            let text = fs::read(&path).ok()?;
            match serde_json::from_slice(&text) {
                Ok(journal) => Some(journal),
                Err(_) => {
                    let _ = fs::remove_file(&path);
                    None
                }
            }
        }

        // Written whole and flushed, then put in place, so that a cut leaves the old journal or the new one.
        fn record(&mut self, journal: &Journal) -> Result<(), String> {
            let path = self.folder.join(JOURNAL);
            let staged = self.folder.join(format!("{JOURNAL}.new"));
            let write = || -> io::Result<()> {
                let mut file = fs::File::create(&staged)?;
                file.write_all(&serde_json::to_vec(journal)?)?;
                file.sync_all()?;
                fs::rename(&staged, &path)
            };
            write().map_err(|error| format!("cannot write {}: {error}", path.display()))
        }

        fn forget(&mut self) -> Result<(), String> {
            let path = self.folder.join(JOURNAL);
            match fs::remove_file(&path) {
                Err(error) if error.kind() != io::ErrorKind::NotFound => {
                    Err(format!("cannot remove {}: {error}", path.display()))
                }
                _ => Ok(()),
            }
        }

        fn run(&mut self, step: Step, layout: &Layout, journal: &Journal) -> Result<(), String> {
            match step {
                Step::Disable | Step::Enable => {
                    let switch = if step == Step::Disable {
                        "/disable"
                    } else {
                        "/enable"
                    };
                    let ran = self.tool("ReAgentc.exe", &[switch])?;
                    if !ran.succeeded() {
                        return Err(ran.failure(&format!("reagentc {switch}")));
                    }
                    // reagentc rewrote ReAgent.xml, and at /disable copied Winre.wim to C:, whose other copy the
                    // next step deletes: the journal moves on once they are on the disk, not in Windows' cache.
                    flush_system_volume().map_err(|error| {
                        format!("cannot flush C: after reagentc {switch}: {error}")
                    })
                }
                _ => {
                    let text = script(step, layout, journal).ok_or_else(|| {
                        format!("the layout leaves the {} step nothing to do", step.name())
                    })?;
                    self.diskpart(step.name(), &text)
                }
            }
        }

        fn extend(&mut self, layout: &Layout) -> Result<(), String> {
            self.diskpart(
                "extend",
                &format!(
                    "select disk {}\nselect partition {}\nextend\n",
                    layout.disk, layout.system
                ),
            )
        }
    }

    fn system_directory() -> io::Result<PathBuf> {
        let mut buffer = [0u16; 260];
        // SAFETY: the buffer is writable for its length.
        let length =
            unsafe { GetSystemDirectoryW(buffer.as_mut_ptr(), buffer.len() as u32) } as usize;
        if length == 0 || length >= buffer.len() {
            return Err(io::Error::last_os_error());
        }
        Ok(PathBuf::from(String::from_utf16_lossy(&buffer[..length])))
    }

    struct Handle(HANDLE);

    impl Drop for Handle {
        fn drop(&mut self) {
            // SAFETY: the handle is open and owned here.
            unsafe { CloseHandle(self.0) };
        }
    }

    // FlushFileBuffers on a volume's handle writes every file of that volume, which takes an administrator.
    fn flush_system_volume() -> io::Result<()> {
        let volume = open("\\\\.\\C:", GENERIC_READ | GENERIC_WRITE)?;
        // SAFETY: the handle is open for writing.
        if unsafe { FlushFileBuffers(volume.0) } == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    fn open(path: &str, access: u32) -> io::Result<Handle> {
        // SAFETY: the path is NUL-terminated.
        let handle = unsafe {
            CreateFileW(
                wide(path).as_ptr(),
                access,
                FILE_SHARE_READ | FILE_SHARE_WRITE,
                std::ptr::null(),
                OPEN_EXISTING,
                0,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return Err(io::Error::last_os_error());
        }
        Ok(Handle(handle))
    }

    fn control(
        handle: &Handle,
        code: u32,
        output: *mut core::ffi::c_void,
        size: usize,
    ) -> io::Result<()> {
        let mut returned = 0;
        // SAFETY: `output` is writable for `size` bytes, and the call is synchronous.
        let answered = unsafe {
            DeviceIoControl(
                handle.0,
                code,
                std::ptr::null(),
                0,
                output,
                size as u32,
                &mut returned,
                std::ptr::null_mut(),
            )
        };
        if answered == 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    // A layout the agent does not grow is the inner error.
    fn read_layout() -> io::Result<Result<Layout, String>> {
        let spans = || Ok(Err("C: spans more than one disk".to_string()));
        let volume = open("\\\\.\\C:", GENERIC_READ)?;
        // SAFETY: VOLUME_DISK_EXTENTS is plain data, for which zeros are valid.
        let mut extents: VOLUME_DISK_EXTENTS = unsafe { std::mem::zeroed() };
        // Room for one extent: a volume on more than one answers ERROR_MORE_DATA.
        match control(
            &volume,
            IOCTL_VOLUME_GET_VOLUME_DISK_EXTENTS,
            (&raw mut extents).cast(),
            size_of::<VOLUME_DISK_EXTENTS>(),
        ) {
            Err(error) if error.raw_os_error() == Some(ERROR_MORE_DATA as i32) => return spans(),
            result => result?,
        }
        drop(volume);
        if extents.NumberOfDiskExtents != 1 {
            return spans();
        }
        let number = extents.Extents[0].DiskNumber;
        let offset = extents.Extents[0].StartingOffset as u64;
        let disk = open(&format!("\\\\.\\PhysicalDrive{number}"), GENERIC_READ)?;
        let mut length = GET_LENGTH_INFORMATION::default();
        control(
            &disk,
            IOCTL_DISK_GET_LENGTH_INFO,
            (&raw mut length).cast(),
            size_of::<GET_LENGTH_INFORMATION>(),
        )?;
        let mut buffer = vec![0u64; LAYOUT_BUFFER / 8];
        control(
            &disk,
            IOCTL_DISK_GET_DRIVE_LAYOUT_EX,
            buffer.as_mut_ptr().cast(),
            LAYOUT_BUFFER,
        )?;
        let base = buffer.as_ptr().cast::<u8>();
        // SAFETY: the buffer holds the layout the call wrote, aligned for it.
        let layout = unsafe { &*base.cast::<DRIVE_LAYOUT_INFORMATION_EX>() };
        if layout.PartitionStyle != PARTITION_STYLE_GPT as u32 {
            return Ok(Err("C:'s disk has no GUID partition table".into()));
        }
        let count = layout.PartitionCount as usize;
        let first = std::mem::offset_of!(DRIVE_LAYOUT_INFORMATION_EX, PartitionEntry);
        if count > (LAYOUT_BUFFER - first) / size_of::<PARTITION_INFORMATION_EX>() {
            return Ok(Err(
                "C:'s disk has more partitions than the agent reads".into()
            ));
        }
        // SAFETY: the call wrote `count` entries from the first one's offset, within the buffer.
        let entries = unsafe {
            std::slice::from_raw_parts(base.add(first).cast::<PARTITION_INFORMATION_EX>(), count)
        };
        let mut partitions = Vec::new();
        let mut system = None;
        for entry in entries {
            // SAFETY: a GPT disk's entries are GPT's.
            let gpt = unsafe { entry.Anonymous.Gpt };
            let kind = guid(&gpt.PartitionType);
            let start = entry.StartingOffset as u64;
            if start == offset {
                system = Some(entry.PartitionNumber);
            }
            partitions.push(Partition {
                number: entry.PartitionNumber,
                start,
                length: entry.PartitionLength as u64,
                kind: if kind == RECOVERY_TYPE {
                    Kind::Recovery
                } else {
                    Kind::Other(kind)
                },
                attributes: gpt.Attributes,
            });
        }
        let Some(system) = system else {
            return Ok(Err("C: starts at no partition of its disk".into()));
        };
        // SAFETY: a GPT disk's layout is GPT's.
        let disk_id = guid(&unsafe { layout.Anonymous.Gpt }.DiskId);
        Ok(Ok(Layout {
            disk: number,
            disk_id,
            length: length.Length as u64,
            partitions,
            system,
        }))
    }

    fn guid(guid: &GUID) -> String {
        let tail: String = guid.data4[2..]
            .iter()
            .map(|byte| format!("{byte:02x}"))
            .collect();
        format!(
            "{:08x}-{:04x}-{:04x}-{:02x}{:02x}-{tail}",
            guid.data1, guid.data2, guid.data3, guid.data4[0], guid.data4[1]
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GIB: u64 = 1 << 30;
    const SECTOR: u64 = 512;
    const DISK_ID: &str = "1ec090c8-d065-4a3b-831b-192919e1fd57";
    const RECOVERY_ATTRIBUTES: u64 = 0x8000_0000_0000_0001;

    fn other(number: u32, first: u64, last: u64, kind: &str) -> Partition {
        Partition {
            number,
            start: first * SECTOR,
            length: (last - first + 1) * SECTOR,
            kind: Kind::Other(kind.into()),
            attributes: 0,
        }
    }

    // winbase-dd8add0's disk, read on the host: EFI, MSR, C: and an 853 MiB WinRE last, grown to `length`.
    fn winbase(length: u64) -> Layout {
        Layout {
            disk: 0,
            disk_id: DISK_ID.into(),
            length,
            partitions: vec![
                other(1, 2048, 534_527, "c12a7328-f81f-11d2-ba4b-00a0c93ec93b"),
                other(2, 534_528, 567_295, "e3c9e316-0b5c-4db8-817d-f92df00215ae"),
                other(
                    3,
                    567_296,
                    132_466_687,
                    "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7",
                ),
                Partition {
                    number: 4,
                    start: 132_466_688 * SECTOR,
                    length: (134_213_631 - 132_466_688 + 1) * SECTOR,
                    kind: Kind::Recovery,
                    attributes: RECOVERY_ATTRIBUTES,
                },
            ],
            system: 3,
        }
    }

    // The guest as the steps leave it, with a step that fails at a call, as a tool's failure, or a step cut halfway,
    // as a power cut: its work done and the journal not advanced.
    struct Guest {
        layout: Layout,
        enabled_on: Option<u32>,
        journal: Option<Journal>,
        steps: Vec<Step>,
        fails_at: Option<usize>,
        cut_at: Option<usize>,
        // reagentc /enable exits 0 and leaves WinRE where it was.
        enable_has_no_effect: bool,
        refusal: Option<String>,
        // reagentc /info's failure, as after a cut that lost ReAgent.xml.
        info_fails: Option<String>,
    }

    impl Guest {
        fn new(layout: Layout, enabled_on: Option<u32>) -> Guest {
            Guest {
                layout,
                enabled_on,
                journal: None,
                steps: Vec::new(),
                fails_at: None,
                cut_at: None,
                enable_has_no_effect: false,
                refusal: None,
                info_fails: None,
            }
        }

        fn recovery(&self) -> Option<Partition> {
            self.layout
                .partitions
                .iter()
                .find(|partition| partition.kind == Kind::Recovery)
                .cloned()
        }

        // What diskpart and reagentc do.
        fn apply(&mut self, step: Step, journal: &Journal) {
            match step {
                Step::Disable => self.enabled_on = None,
                Step::Delete => self
                    .layout
                    .partitions
                    .retain(|partition| partition.kind != Kind::Recovery),
                Step::Extend => {
                    let grow = script(step, &self.layout, journal).unwrap();
                    let size: u64 = grow.rsplit('=').next().unwrap().trim().parse().unwrap();
                    let system = self
                        .layout
                        .partitions
                        .iter_mut()
                        .find(|partition| partition.number == 3)
                        .unwrap();
                    system.length += size * MIB;
                }
                Step::Create => {
                    let create = script(step, &self.layout, journal).unwrap();
                    let offset: u64 = create
                        .split_whitespace()
                        .find_map(|word| word.strip_prefix("offset="))
                        .unwrap()
                        .parse()
                        .unwrap();
                    self.layout.partitions.push(Partition {
                        number: 4,
                        start: offset * 1024,
                        length: journal.recovery_mib() * MIB,
                        kind: Kind::Recovery,
                        attributes: journal.recovery_attributes,
                    });
                }
                Step::Format => {}
                Step::Enable if self.enable_has_no_effect => {}
                Step::Enable => self.enabled_on = self.recovery().map(|recovery| recovery.number),
            }
        }
    }

    impl Disk for Guest {
        fn layout(&mut self) -> Result<Result<Layout, String>, String> {
            Ok(match &self.refusal {
                Some(reason) => Err(reason.clone()),
                None => Ok(self.layout.clone()),
            })
        }

        fn winre(&mut self, disk: u32) -> Result<Result<Option<u32>, String>, String> {
            if let Some(reason) = &self.info_fails {
                return Ok(Err(reason.clone()));
            }
            Ok(Ok(if disk == self.layout.disk {
                self.enabled_on
            } else {
                None
            }))
        }

        fn volume(&mut self) -> (u64, u64) {
            let system = self.layout.system().unwrap();
            (system.length - 4 * MIB, 20 * GIB)
        }

        fn journal(&mut self) -> Option<Journal> {
            self.journal.clone()
        }

        fn record(&mut self, journal: &Journal) -> Result<(), String> {
            if self.cut_at.is_some_and(|cut| self.steps.len() > cut) {
                return Err("cut".into());
            }
            self.journal = Some(journal.clone());
            Ok(())
        }

        fn forget(&mut self) -> Result<(), String> {
            self.journal = None;
            Ok(())
        }

        fn run(&mut self, step: Step, _: &Layout, journal: &Journal) -> Result<(), String> {
            let call = self.steps.len();
            self.steps.push(step);
            if self.fails_at == Some(call) {
                return Err("diskpart exited with 2".into());
            }
            self.apply(step, journal);
            Ok(())
        }

        fn extend(&mut self, _: &Layout) -> Result<(), String> {
            let length = self.layout.length;
            let system = self
                .layout
                .partitions
                .iter_mut()
                .find(|partition| partition.number == 3)
                .unwrap();
            system.length = length - MIB - system.start;
            Ok(())
        }
    }

    fn ends_with_winre(guest: &Guest, enabled: bool) {
        let layout = &guest.layout;
        let recovery = guest.recovery().unwrap();
        let last = layout
            .partitions
            .iter()
            .max_by_key(|partition| partition.start)
            .unwrap();
        assert_eq!(last, &recovery);
        assert_eq!(
            recovery.length.div_ceil(MIB),
            (134_213_631 - 132_466_688 + 1) * SECTOR / MIB
        );
        assert_eq!(recovery.attributes, RECOVERY_ATTRIBUTES);
        assert_eq!(guest.enabled_on.is_some(), enabled);
        assert!(
            sizes(layout, (0, 0)).space_after <= SPACE_LEFT,
            "{layout:?}"
        );
        assert_eq!(guest.journal, None);
    }

    #[test]
    fn makes_winre_again_at_the_end_as_kb5028997_does() {
        let mut guest = Guest::new(winbase(72 * GIB), Some(4));
        let growth = drive(&mut guest, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::Grown);
        assert_eq!(
            guest.steps,
            [
                Step::Disable,
                Step::Delete,
                Step::Extend,
                Step::Create,
                Step::Enable
            ]
        );
        ends_with_winre(&guest, true);
        let json = serde_json::to_value(&growth).unwrap();
        assert_eq!(json["recovery"]["enabled"], true);
        assert!(json["spaceAfter"].as_u64().unwrap() <= SPACE_LEFT);
    }

    // WinRE off before stays off: reagentc runs neither way.
    #[test]
    fn leaves_winre_off_when_it_was() {
        let mut guest = Guest::new(winbase(72 * GIB), None);
        assert_eq!(
            drive(&mut guest, 72 * GIB).unwrap().result(),
            Outcome::Grown
        );
        assert_eq!(guest.steps, [Step::Delete, Step::Extend, Step::Create]);
        ends_with_winre(&guest, false);
    }

    #[test]
    fn plans_the_kb_steps_with_their_sizes() {
        let layout = winbase(72 * GIB);
        let Next::Run(journal) = plan(&layout, &Ok(Some(4)), None, 72 * GIB) else {
            panic!()
        };
        assert_eq!(journal.step, Step::Disable);
        assert_eq!(journal.recovery_mib(), 853);
        assert!(journal.was_enabled);
        let deleted = Layout {
            partitions: layout.partitions[..3].to_vec(),
            ..layout.clone()
        };
        let free = (72 * GIB - 132_466_688 * SECTOR) / MIB;
        assert_eq!(
            script(Step::Extend, &deleted, &journal).unwrap(),
            format!(
                "select disk 0\nselect partition 3\nextend size={}\n",
                free - 853 - 2
            )
        );
        // A MiB after C:'s end, in KB.
        let offset = (132_466_688 * SECTOR / MIB + 1) * 1024;
        assert_eq!(
            script(Step::Create, &deleted, &journal).unwrap(),
            format!(
                "select disk 0\ncreate partition primary size=853 offset={offset} \
                 id=de94bba4-06d1-4d40-a16a-bfd50179d6ac\n\
                 gpt attributes=0x8000000000000001\nformat quick fs=ntfs label=\"Windows RE tools\"\n"
            )
        );
        assert_eq!(
            script(Step::Delete, &layout, &journal).unwrap(),
            "select disk 0\nselect partition 4\ndelete partition override\n"
        );
    }

    #[test]
    fn extends_c_when_free_space_follows_it() {
        let mut layout = winbase(72 * GIB);
        layout.partitions.truncate(3);
        assert_eq!(plan(&layout, &Ok(None), None, 72 * GIB), Next::Extend);
        let mut guest = Guest::new(layout, None);
        assert_eq!(
            drive(&mut guest, 72 * GIB).unwrap().result(),
            Outcome::Grown
        );
        assert!(guest.steps.is_empty());
    }

    #[test]
    fn fills_already_under_16_mib() {
        let mut filled = winbase(72 * GIB);
        filled.partitions.truncate(3);
        filled.partitions[2].length = 72 * GIB - 10 * MIB - filled.partitions[2].start;
        assert_eq!(plan(&filled, &Ok(None), None, 72 * GIB), Next::Fills);
        // The disk the base had: WinRE ends it, and nothing is free.
        assert_eq!(
            plan(&winbase(64 * GIB), &Ok(Some(4)), None, 64 * GIB),
            Next::Fills
        );
    }

    #[test]
    fn waits_for_windows_to_see_the_size() {
        let Next::Wait(reason) = plan(&winbase(64 * GIB), &Ok(Some(4)), None, 72 * GIB) else {
            panic!()
        };
        assert!(reason.contains("not 77309411328"), "{reason}");
    }

    #[test]
    fn refuses_partitions_it_does_not_know_after_c() {
        let mut layout = winbase(72 * GIB);
        layout.partitions.push(other(
            5,
            134_213_632,
            140_000_000,
            "ebd0a0a2-b9e5-4433-87c0-68b6b72699c7",
        ));
        let Next::Refuse(reason) = plan(&layout, &Ok(Some(4)), None, 72 * GIB) else {
            panic!()
        };
        assert_eq!(
            reason,
            "C: is followed by partitions other than Windows' recovery partition: Windows recovery, \
             ebd0a0a2-b9e5-4433-87c0-68b6b72699c7"
        );
    }

    // diskpart makes a partition without an offset in the disk's largest free extent, here 2 GiB before C:.
    #[test]
    fn makes_winre_after_c_with_free_space_before_it() {
        let mut layout = winbase(72 * GIB);
        layout.partitions.remove(1);
        layout.partitions[1].start += 2 * GIB;
        layout.partitions[1].length -= 2 * GIB;
        let mut guest = Guest::new(layout, Some(4));
        assert_eq!(
            drive(&mut guest, 72 * GIB).unwrap().result(),
            Outcome::Grown
        );
        let system = guest.layout.system().unwrap().clone();
        assert_eq!(guest.recovery().unwrap().start, system.end() + MIB);
        ends_with_winre(&guest, true);
    }

    // reagentc /enable that exits 0 and leaves WinRE off its partition fails the try, rather than running 12 times.
    #[test]
    fn a_step_that_changes_nothing_is_a_tools_failure() {
        let mut guest = Guest::new(winbase(72 * GIB), Some(4));
        guest.enable_has_no_effect = true;
        let growth = drive(&mut guest, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert_eq!(
            growth.reason(),
            Some(
                "the enable step left the disk as it was; Windows RE is off until the growth finishes, or run \
                 reagentc /enable"
            )
        );
        assert_eq!(
            guest.steps,
            [
                Step::Disable,
                Step::Delete,
                Step::Extend,
                Step::Create,
                Step::Enable
            ]
        );
        assert_eq!(guest.journal.as_ref().unwrap().step, Step::Enable);
    }

    // Group run 5: after a cut at create and the next start's format, reagentc /enable exited 0 and /info failed with
    // 0xd. Read as WinRE off, the plan asked for the enable again; the failure is reagentc's, and nothing runs.
    #[test]
    fn a_failed_winre_read_is_a_tools_failure_not_winre_off() {
        let mut layout = winbase(72 * GIB);
        let recovery = layout.partitions.pop().unwrap();
        let journal = Journal {
            disk: DISK_ID.into(),
            system: 3,
            recovery_size: recovery.length,
            recovery_attributes: RECOVERY_ATTRIBUTES,
            was_enabled: true,
            step: Step::Enable,
        };
        let mut guest = Guest::new(layout, None);
        guest.apply(Step::Extend, &journal);
        guest.apply(Step::Create, &journal);
        guest.journal = Some(journal.clone());
        guest.info_fails =
            Some("reagentc /info exited with 13: REAGENTC.EXE: Operation failed: d".into());
        let growth = drive(&mut guest, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert_eq!(
            growth.reason(),
            Some(
                "reagentc /info exited with 13: REAGENTC.EXE: Operation failed: d; Windows RE is off until the \
                 growth finishes, or run reagentc /enable"
            )
        );
        assert!(guest.steps.is_empty());
        assert_eq!(guest.journal, Some(journal));

        // Before any step, the reason is reagentc's alone, and nothing runs either.
        let mut fresh = Guest::new(winbase(72 * GIB), Some(4));
        fresh.info_fails = Some("reagentc /info exited with 2".into());
        let growth = drive(&mut fresh, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert_eq!(growth.reason(), Some("reagentc /info exited with 2"));
        assert!(fresh.steps.is_empty() && fresh.journal.is_none());
    }

    // Only the plans that read WinRE's location stop at a failed /info: the others answer or run their steps.
    #[test]
    fn a_failed_winre_read_stops_only_a_plan_that_needs_it() {
        let failed = || Some("reagentc /info exited with 2".to_string());
        let mut last = winbase(72 * GIB);
        last.partitions.truncate(3);
        let mut guest = Guest::new(last, None);
        guest.info_fails = failed();
        assert_eq!(
            drive(&mut guest, 72 * GIB).unwrap().result(),
            Outcome::Grown
        );

        let mut filled = Guest::new(winbase(64 * GIB), Some(4));
        filled.info_fails = failed();
        assert_eq!(
            drive(&mut filled, 64 * GIB).unwrap().result(),
            Outcome::AlreadyFills
        );
        assert_eq!(
            drive(&mut filled, 72 * GIB).unwrap().result(),
            Outcome::NotYet
        );
        assert!(filled.steps.is_empty());

        // After the delete, the extend, the create and a cut create's format run; the enable's plan reads WinRE.
        let mut layout = winbase(72 * GIB);
        let recovery = layout.partitions.pop().unwrap();
        let journal = Journal {
            disk: DISK_ID.into(),
            system: 3,
            recovery_size: recovery.length,
            recovery_attributes: RECOVERY_ATTRIBUTES,
            was_enabled: true,
            step: Step::Extend,
        };
        let mut deleted = Guest::new(layout.clone(), None);
        deleted.journal = Some(journal.clone());
        deleted.info_fails = failed();
        let growth = drive(&mut deleted, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert_eq!(deleted.steps, [Step::Extend, Step::Create]);
        assert_eq!(deleted.journal.as_ref().unwrap().step, Step::Enable);

        let mut cut = Guest::new(layout, None);
        cut.apply(Step::Extend, &journal);
        cut.apply(Step::Create, &journal);
        cut.journal = Some(Journal {
            step: Step::Create,
            ..journal
        });
        cut.info_fails = failed();
        let growth = drive(&mut cut, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert_eq!(cut.steps, [Step::Format]);
    }

    #[test]
    fn refuses_a_layout_it_does_not_grow() {
        let mut guest = Guest::new(winbase(72 * GIB), Some(4));
        guest.refusal = Some("C: spans more than one disk".into());
        let growth = drive(&mut guest, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::CannotGrow);
        assert_eq!(growth.reason(), Some("C: spans more than one disk"));
        assert!(guest.steps.is_empty());
    }

    // A power cut at each step: its work done, the journal still at it. The next call goes on and ends as an uncut one.
    #[test]
    fn a_run_cut_at_any_step_goes_on_at_the_next_call() {
        for cut in 0..5 {
            let mut guest = Guest::new(winbase(72 * GIB), Some(4));
            guest.cut_at = Some(cut);
            assert!(drive(&mut guest, 72 * GIB).is_err(), "cut at {cut}");
            guest.cut_at = None;
            assert_eq!(
                drive(&mut guest, 72 * GIB).unwrap().result(),
                Outcome::Grown,
                "cut at {cut}"
            );
            ends_with_winre(&guest, true);
        }
    }

    // A tool that fails keeps the journal, says WinRE is off once it is, and the next call goes on.
    #[test]
    fn a_failed_step_keeps_the_journal_and_says_winre_is_off() {
        let mut guest = Guest::new(winbase(72 * GIB), Some(4));
        guest.fails_at = Some(2);
        let growth = drive(&mut guest, 72 * GIB).unwrap();
        assert_eq!(growth.result(), Outcome::ToolFailed);
        assert!(
            growth
                .reason()
                .unwrap()
                .contains("Windows RE is off until the growth finishes")
        );
        assert_eq!(guest.journal.as_ref().unwrap().step, Step::Extend);
        guest.fails_at = None;
        assert_eq!(
            drive(&mut guest, 72 * GIB).unwrap().result(),
            Outcome::Grown
        );
        ends_with_winre(&guest, true);
    }

    // A journal left at create with WinRE's new partition at the end formats it again, then turns WinRE on.
    #[test]
    fn a_partition_made_at_a_cut_create_is_formatted_again() {
        let mut layout = winbase(72 * GIB);
        let recovery = layout.partitions.pop().unwrap();
        let journal = Journal {
            disk: DISK_ID.into(),
            system: 3,
            recovery_size: recovery.length,
            recovery_attributes: RECOVERY_ATTRIBUTES,
            was_enabled: true,
            step: Step::Create,
        };
        let mut guest = Guest::new(layout, None);
        guest.journal = Some(journal.clone());
        guest.apply(Step::Extend, &journal);
        guest.apply(Step::Create, &journal);
        assert_eq!(
            drive(&mut guest, 72 * GIB).unwrap().result(),
            Outcome::Grown
        );
        assert_eq!(guest.steps, [Step::Format, Step::Enable]);
        ends_with_winre(&guest, true);
    }

    #[test]
    fn a_journal_of_another_disk_goes() {
        let journal = Journal {
            disk: "00000000-0000-0000-0000-000000000000".into(),
            system: 3,
            recovery_size: 853 * MIB,
            recovery_attributes: RECOVERY_ATTRIBUTES,
            was_enabled: true,
            step: Step::Extend,
        };
        assert_eq!(
            plan(&winbase(72 * GIB), &Ok(Some(4)), Some(&journal), 72 * GIB),
            Next::Forget
        );
        let mut guest = Guest::new(winbase(72 * GIB), Some(4));
        guest.journal = Some(journal);
        assert_eq!(
            drive(&mut guest, 72 * GIB).unwrap().result(),
            Outcome::Grown
        );
        assert_eq!(guest.steps[0], Step::Disable);
    }

    #[test]
    fn reads_winres_partition_from_reagentc() {
        let info = "\r\nWindows Recovery Environment (Windows RE) and system reset configuration\r\nInformation:\r\n\r\n    \
                    Windows RE status:         Enabled\r\n    Windows RE location:       \
                    \\\\?\\GLOBALROOT\\device\\harddisk0\\partition4\\Recovery\\WindowsRE\r\n";
        assert_eq!(winre_location(info, 0), Some(4));
        assert_eq!(winre_location(info, 1), None);
        assert_eq!(
            winre_location("    Windows RE status:         Disabled\r\n", 0),
            None
        );
        let localized = "    Speicherort für Windows RE:     \\\\?\\GLOBALROOT\\device\\harddisk1\\partition12\\Recovery\r\n";
        assert_eq!(winre_location(localized, 1), Some(12));
    }

    #[test]
    fn the_journal_is_the_steps_record() {
        let journal = Journal {
            disk: DISK_ID.into(),
            system: 3,
            recovery_size: 894_435_328,
            recovery_attributes: RECOVERY_ATTRIBUTES,
            was_enabled: true,
            step: Step::Extend,
        };
        let json = serde_json::to_value(&journal).unwrap();
        assert_eq!(json["step"], "extend");
        assert_eq!(json["recoverySize"], 894_435_328u64);
        assert_eq!(serde_json::from_value::<Journal>(json).unwrap(), journal);
    }
}
