# ADR-0152: A disc goes in and out while the machine runs

- Status: proposed. Roadmap FX-04. Accepted once the Windows suite's `disc` step passes on a clone of a Windows base
  made after this change, `IntegrationTests.HypervisorEngine.changesDiscsWhileUbuntuRuns` on Ubuntu 26.04 on the
  engine, and `IntegrationTests.Discs` on a library Debian 13 machine, a spec file's Linux machine and a clone of the
  macOS base, in one group run on main. Amends:
  - point 1 of [ADR-0023](0023-optical-discs.md): discs are in drives of the spec, apart from its disks; it supersedes
    the first bullet of that ADR's point 4 and its consequence that discs cannot change while a machine runs, and
    amends its consequence on who opens an image;
  - point 12 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): the shape counts DVD drives, and a disc of another
    size or none restores as a change or a removal (part 2's DVD drive bullet);
  - point 13 of [ADR-0079](0079-snapshots-and-machine-settings.md): a macOS machine, a Linux machine with a display and
    a Linux machine that starts with a disc get an xHCI controller of the configuration; a memory snapshot's manifest
    names its disc and whether its run had that controller;
  - point 6 of [ADR-0100](0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md):
    `machine.json` says `hasDisc`, never the disc;
  - [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md): an imported Windows machine's guest
    tools disc is a second, required drive on the engine; on Virtualization.framework an imported Linux machine's stays
    a read-only disk ([ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)).
  - Point 10 is amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 parts 5 and 15): the window's Insert Disc… or Change Disc… and Eject are in the I/O
    menu's Disc submenu, beside the person's input. The library's Disc row is Overview's Discs section, Drive 1 with the
    engine's Insert Disc… or Change Disc… and Eject, and the drop of one ISO or CDR file on it; the library's Machine
    menu has the same two items. Evidence: `LibraryWordsTests.aDiscInTheDriveIsChanged`,
    `OverviewWordsTests.eachDiscReasonHasWords`, `MachineOverviewUITests.testInsertsADiscIntoAShutDownMachine`,
    `EngineDiscMenuUITests.testInsertsAndEjectsADisc`.
- Date: 2026-11-04
- Evidence: `OpticalDriveTests`, `OpticalDiscTests`, `USBMassStorageTests`, `USBMassStorageReaderTests`,
  `MachineStateTests`, `DeviceStateTests`, the `usb-storage` fuzz target (`HypervisorFuzzTests`),
  `HypervisorMachineDiscTests`, `HostDiscImagesTests`, `VirtualMachineSpecTests`, `DiscDriveTests`,
  `MachineSettingChangeTests`, `MachineConfigurationTests`,
  `SnapshotPolicyTests.aMemorySnapshotKeepsItsDisc`, `ExplanationTests`, `ExplanationTextTests`,
  `DiagnosticsMachineTests.namesNoDiscPath`, `VirtualMachineSupervisorTests` (disc),
  `VirtualMachineSupervisorDiscControllerTests`, `VirtualMachineRunnerTests` (disc), `MachineLibraryTests` (disc),
  `BundleSpaceTests.leavesTheDiscsFolderOut`, `FileMachineStoreTests.movesALeftoverDiscsFolderToTheTrash`,
  `aCloneAndASnapshotCopyNoDiscs`, `VirtualMachineDiscDeviceTests`, `AgentGateTests.refusesDiscChanges`,
  `DaemonRequestAuditTests`, `MessageEnvelopeTests`, `VirtualMachineToolboxDiscTests`, `CommandLineRecoveryTests`,
  `MCPRecoveryTests`, `DiscCommandLineTests`, `DiscCommandReferenceTests`, `FrameworkDrivesTests`,
  `MachineCommandsDiscTests`, `MachineWindowModelTests` and `LibraryModelTests` (disc). Sources read on 2026-10-31:
  Linux `drivers/scsi/sr.c` and `drivers/cdrom/cdrom.c`; systemd's `60-cdrom_id.rules`, `60-block.rules` and
  `cdrom_id.c`; the CD-ROM class driver in Windows-driver-samples' `storage/class/cdrom` at f20a01318d (`autorun.c`,
  `common.c`, `ioctl.c`, `cdrom.c`, `zpodd.c`); QEMU's `hw/scsi/scsi-disk.c`; the macOS 27.0 SDK's Virtualization
  headers; open(2) and clonefile(2). Probes on 2026-11-04 (M4 Pro, macOS 27.0.1): V1 (Virtualization.framework hot plug
  and saved state), W1 (Windows' lock and Explorer's Eject) and P1's command-line steps (where macOS asks), below. The
  group run's numbers join this line when it passes.

## Context

ADR-0023's drive holds its disc for the machine's life: the tray locks, a load or eject fails, the image opens with the
drive, and a saved state with another disc size is refused. The xHCI controller's ports are fixed for a run.
Virtualization.framework puts a disc on a USB disk of the configuration. Library machines have no disc at all.

What guests do with a drive whose disc changes:

- Linux's `sr` polls GET EVENT STATUS NOTIFICATION's media class, every 2 seconds once systemd turns the block layer's
  polling on. New Media and Media Removal are a media change, Eject Request an eject request, and TEST UNIT READY
  decides whether a disc is in: events it does not confirm 8 times in a row make `sr` ignore events. udev locks the
  tray of a drive with a disc so that the button reaches it, and on an eject request unlocks and ejects with START STOP
  UNIT, stopping the mounts bound to the drive. The kernel locks the door on an open for data too.
- Windows' CD-ROM class driver marks a mounted volume to verify on New Media, reports a removal on Media Removal, and
  only broadcasts an Eject Request to user mode. A lock through IOCTL_STORAGE_MEDIA_REMOVAL counts for the whole device
  and outlives the handle that set it. IOCTL_STORAGE_EJECT_MEDIA sends START STOP UNIT's eject without allowing removal
  first. A slot drive without Load is also what a zero-power drive looks like, but that support needs SATA signals a
  USB drive does not have.
- Virtualization.framework has no optical drive. Since macOS 15 a `VZUSBMassStorageDevice` attaches to and detaches from
  a `VZUSBController` of the configuration while the machine runs, on the machine's queue. The framework says nothing
  when the guest ejects. Images are RAW, given by URL, and the framework opens them itself.
- A real drive whose disc a program locks answers its button with a request to the program, and only a forced eject
  takes the disc then.

What the Mac side must keep:

- A guest that writes a shared folder can leave symbolic links in it ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md)).
  Copies to and from the Mac open a path without following any link, and the command line resolves the person's path
  before it sends it ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 6). A path recorded today and
  opened at every start can be a link by then.
- open(2)'s O_NOFOLLOW_ANY fails on a link anywhere on the way. `fclonefileat` clones the file a descriptor names,
  atomically, on the same APFS volume only.

Probe V1, a program of its own (`docs/spikes/probes/fx04-disc`) that boots a library machine's bundle with an explicit
`VZXHCIControllerConfiguration`, attaches a clone of a 4 MiB ISO labelled OSMV1 with a fixed UUID, and saves and
restores in new processes:

| Machine | Run before the save | Restored with | Outcome |
|---|---|---|---|
| Debian 13, no display | the controller, a hot plug, detach, a hot plug | the device in the configuration, same UUID | refused, "invalid argument" |
| | | the controller alone | resumed; the guest sees the disk gone |
| | | the device with another UUID | refused |
| | | no controller | refused |
| | | the controller, the device attached before the resume | resumed; a disconnect, then a new `sdX` |
| Debian 13, no display | the controller, one hot plug, mounted | the device in the configuration | resumed; the mount goes on |
| | | the controller, the device attached before the resume | resumed; a disconnect, then `sdb` |
| Debian 13, no display | a hot plug, detach, another disc as a new UUID | the new device in the configuration | refused |
| Debian 13, no display | the controller, never a device | a device in the configuration | refused |
| | | the controller alone | resumed |
| Debian 13, no display | the disc in the configuration from the start | the same | resumed; reads |
| | | the controller alone | resumed; the disk gone |
| Debian 13, no display | the disc from the start, detached | the controller alone | resumed |
| | | the disc in the configuration | refused |
| Debian 13 with a display | the controller, one hot plug | the device in the configuration | resumed; reads |
| | | the controller alone | resumed; the disk gone |
| macOS 27 clone of the base | the controller, never a device | the same | resumed |
| macOS 27 | a hot plug, detach, a hot plug | the controller, the device attached before the resume | resumed; `/Volumes/OSMV1` again in 0.5 s |
| | | the controller alone | resumed; no volume |
| | | the device in the configuration | refused |

A hot plug showed the disc to Debian in 1 to 1.5 s and to macOS in 1 s, and a detach took it away at once. With a
display, Debian has two xHCI controllers, the framework's for its keyboard and pointer and this one, which changes
nothing. A guest's `eject` or `diskutil eject` leaves the device listed on the controller.

Probe W1 part A, a clone of the Windows base on the engine with this change's drive and a log line for each PREVENT
ALLOW MEDIUM REMOVAL and START STOP UNIT it got:

| In the guest | What the drive got |
|---|---|
| booted with OSMDATA in the drive, D: mounted as CDFS | nothing |
| 60 s idle with the disc mounted | nothing |
| `[IO.File]::OpenRead('D:\hello.txt')` held 30 s | nothing |
| a restart of the guest | START STOP UNIT `1B 01 00 00 00 00` (Stop, Immediate) |
| the person's eject from the Mac | the disc left in 0.29 s; Windows showed no media |
| an insert of OSMV2 while it runs | Windows read the label in 252 ms |

Part B, on a second clone with the same build, through the agent, Explorer's Eject in the signed-in session through
`Shell.Application`'s `InvokeVerb('Eject')`:

| In the guest or on the Mac | What the drive got | Outcome |
|---|---|---|
| the boot | START STOP UNIT `1B 01 00 00 00 00` | the disc stays |
| Explorer's Eject, nothing locked | START STOP UNIT `1B 00 00 00 02 00` (eject) | out; `vm info` empty within 0.1 s of the verb's return, an event that the guest ejected it |
| `IOCTL_STORAGE_MEDIA_REMOVAL`, PreventMediaRemoval = 1 | PREVENT ALLOW `1E 00 00 00 01 00` | locked |
| Explorer's Eject of the locked disc | START STOP UNIT eject, no PREVENT ALLOW before it | refused (MEDIUM REMOVAL PREVENTED); the disc stays 15 s later |
| the person's `vm disc eject` | Eject Request; nothing from Windows | exit 75 after 10.3 s |
| `vm disc eject --force` | nothing | out in 0.24 s; an event that it was forced |
| PreventMediaRemoval = 0, the drive empty | PREVENT ALLOW `1E 00 00 00 00 00` | unlocked |

Probe P1, where macOS asks about a disc's folder, on that clone with nothing reset. Only the command-line steps ran;
the rest need the owner's hand:

| Step | How | Outcome |
|---|---|---|
| `vm disc insert` of an ISO in `~/Downloads` into the running clone, from a terminal | observed | tccd prompted for `kTCCServiceSystemPolicyDownloadsFolder`, accessing process the worker, responsible one the app (`com.osmates.OSMates`); `osmates` raised no request |
| the same insert's answer | observed | exit 75 after 15.4 s, "macOS is asking whether OSMates may read Downloads: answer it, then insert the disc again"; nothing recorded |
| a shut-down and a start after it | observed | started with drive 1 empty |
| the prompt answered, the insert again | owner check | |
| the window's Open panel, the library's Open panel and a drop on its Disc row, with both decisions reset | owner check | |
| the Windows clone and the library Debian 13 machine shut down and started again with their disc in Downloads | owner check | |
| a disc on another volume for the library Debian 13 machine | owner check | |

## Decision

1. **Model.** A machine has disks and DVD drives apart. `VirtualMachineSpec.discDrives` lists drives of at most one disc
   each, 5 at most; a drive's disc can be required. `DiskSpec.media` goes. A library machine has one drive on both
   engines, whose disc `config.json` records by path as `disc`. Required drives are OSMates' own, an installation's
   discs and an imported Windows machine's guest tools disc after the person's, and no command of the person's changes
   them. The worker opens a required drive's disc inside the library only by an exact path osmatesd names for that
   machine, its bundle's or its creation's `unattend.iso`, `install.iso` or `agent.iso`. A macOS machine's installation
   and set-up have no drive. On Virtualization.framework an imported Linux machine's guest tools disc stays the
   read-only disk ADR-0147 made it.
2. **The engine's drive** stays on its root hub port for the run and is a slot-loading DVD-ROM drive whose disc can be
   missing. MMC-6's Removable Medium feature names a caddy or slot mechanism, Eject and Lock, and no Load.
   - Without a disc, TEST UNIT READY and the commands that read the disc fail NOT READY, MEDIUM NOT PRESENT - TRAY
     CLOSED; GET CONFIGURATION has no current profile, and the features that need the disc are not current. The media
     status of GET EVENT STATUS NOTIFICATION has Media Present exactly while a disc is in, and never Door Open.
   - An insert or a change is New Media with a unit attention NOT READY TO READY CHANGE, MEDIUM MAY HAVE CHANGED; a
     removal is Media Removal. The media class keeps one event, the latest.
   - START STOP UNIT's eject takes the disc out unless the guest prevents removal, which fails ILLEGAL REQUEST, MEDIUM
     REMOVAL PREVENTED. A load is an invalid field, as before.
   - The person's Eject of a disc the guest prevents is the button of a real drive: Eject Request, and nothing else. A
     forced eject takes the disc out and leaves the guest's lock as it set it.
   - GET CONFIGURATION's features of the disc are current only while one is in and never persistent; RT 1 lists only
     the current features.
   - A reset keeps the disc. The saved state names the disc's size or none; a restore reconciles with the disc there is
     now, as a removal or a change, and never refuses for it, but refuses a size past 2^32 sectors. The shape counts
     the drives.
   - A read holds the image it reads, so an eject never closes a descriptor under the reader; a read whose disc left or
     changed mid-phase fails with the matching sense, and a short read is a medium error.
3. **Opening a disc.** The person names an image in an Open panel or on the command line. The client refuses a link or a
   Finder alias as the chosen file, resolves its folder, keeps its own name and sends that path, so that a link put in
   its place later fails the worker's open; both Open panels leave aliases unresolved. The worker opens it through one
   routine, `DiscImages`, at an insert and at every start, resume and memory revert, before the machine is made: no link
   anywhere on the way, a regular file, outside the library and the image cache by its path without firmlinks, at least
   one 2048-byte sector, a multiple of 512 bytes. The engine reads that descriptor. Virtualization.framework gets a
   clone of it in the folder osmatesd names in the assignment, `discClones`, which no share reaches: the machine's
   bundle's `discs`, or for a spec file's machine its own folder in `~/Library/Caches/OSMates/Discs`, which osmatesd
   keeps out of shares with its other folders. It never gets the person's path or a folder beside the disc, which a
   share of the disc's volume could reach. The clone and its device are made off the main queue, and a run first
   removes what an earlier one left in its folder; a disc on another volume, which cannot be cloned, is refused for
   Linux and macOS machines. osmatesd records a shut-down machine's disc after checking the path against the library
   and the image cache, and opens nothing.
4. **Virtualization.framework.** A macOS machine, a Linux machine with a display, and a Linux machine that starts with a
   disc get an xHCI controller of the configuration, which osmatesd decides at a cold start and a suspension and a
   memory snapshot keep for their restore; memory saved without that record is not resumed, and its revert starts from
   the disk. A disc is a read-only, cached USB mass storage device on it with a UUID named after the machine and the
   drive. A cold start has its discs in the controller's devices. A restore's configuration has the controller without
   devices, and the machine attaches the discs it opened between the restore and the resume: the framework refuses a
   saved device in the configuration once the run detached one, and loads every save without them (probe V1). An insert
   attaches a device, an eject detaches it at once and deletes its clone. A Linux machine without a display that starts
   empty gets no controller, since a Linux guest without an xHCI driver cannot load saved memory with one: its disc goes
   in while it is shut down. OSMates does not see a guest's eject there, and lists the disc until the person ejects it.
5. **Eject.** A disc the guest does not hold leaves at once. A held one gets the request, and OSMates waits 10 seconds
   for the guest; a guest that keeps it is an error whose action, Eject Anyway or Change Anyway, forces it.
   Virtualization.framework detaches at once. The wait is in place before the guest is asked, so that an answer that
   comes at once answers it, and each wait ends only by its own timer. A guest's own eject on the engine is honoured
   and recorded, as a PC's drive does, unless it names a disc that left already; during a creation only the event is
   kept.
6. **Insert.** One budget of 15 seconds covers the open, the engine's preparation, Virtualization.framework's clone
   and device, and its attach; what answers later is closed, removed or detached. A change opens and prepares the new
   disc before it ejects the old one, so a refused image or one that cannot be cloned leaves the old one in. The drive
   changes in the run's lifecycle turn, so no pause, suspend or snapshot overlaps it, and the machine is checked again
   once the image opened.
7. **Start.** A disc that cannot be opened, or whose path became a link, leaves its drive empty, with an event that
   says why, and the record goes. A required drive's disc, an installation's or OSMates' own guest tools disc, still
   fails the start, on Virtualization.framework also when it cannot be cloned, which removes the clones made before
   it; a restore whose required disc does not attach again is not restored, so a suspension stays. macOS may ask the
   person once, for the worker, about a disc in Documents, Desktop, Downloads or on another volume, and the start
   waits, as for a share there. The run's discs close when it ends, a failed start too: a window kept after the stop
   holds its runner and no descriptor, and the drives keep their paths.
8. **When.** A disc changes while the machine runs, or is recorded while it is shut down. It does not change while the
   machine is suspended, paused, starting or stopping, during a creation, or for a spec file's machine that does not
   run.
9. **Records.** The worker's drives are the run's. After any disc event, after a change that failed and at a rejoin,
   osmatesd asks the worker for them in a settings turn, so that a late event never undoes a change made since, and
   records drive 1's disc. A worker that does not answer leaves only a guest's eject or a disc that did not open to
   clear the disc osmatesd knew of then, if the drive still has it. The disc event comes before that record, so a
   record of drive 1's disc, there or after a live change, is followed by `settingsChanged`, on which the library's Disc
   row reads `config.json` again; the worker's callback never waits for the turn.
10. **Surfaces.** `osmates vm disc insert` and `osmates vm disc eject`, with `--drive` and `--force`, whose image
    `DiscCommandLine` checks and resolves against the command's folder before anything reaches osmatesd; the machine
    window's Insert Disc…, Change Disc… and Eject “name”; a Disc row in the library with Insert…, Change…, Eject and a
    drop target for one ISO or CDR file inside the library's own drop; all of them for a running or a shut-down machine.
    A window kept after the stop shows drive 1 as osmatesd records it, which the library and the command line change
    too, and the run's reports replace what a change from the window said, as after the guest's own eject. A line in
    `vm info` and `vm_info` with the disc's Mac path, as shares name their folders; events for an insert, an
    eject and a disc that could not be opened. Agents get no tool: changing a disc is the person's, as every setting is,
    and an agent mounts an image it pushed in the guest.
11. **Snapshots, clones and diagnostics.** A memory snapshot records drive 1's disc as the worker had it at the save,
    and its revert puts it back. A clone keeps the disc, a memory snapshot's clone the snapshot's; an agent's clone and
    a throwaway run's clone get none, as they get no shares. Diagnostics say whether a disc is in, never which.

## Consequences

- Every library Windows machine shows an empty DVD drive, the one Setup's answer disc used, with its drive letter: the
  default of the design's one question. EDK2 may add a boot option for it at the first boot after this; the boot order
  Setup wrote still comes first. The `Windows Setup` option that booted the answer disc stays in each machine's
  variable store and now names the person's drive: it runs only if Windows Boot Manager fails, and then boots a
  bootable disc in the drive, as a PC does.
- Windows bases made before this list one device fewer; the suite marks them stale and `make windows-base` makes a new
  one. A clone of an older base restarted once after its agent first answered in W1.
- Linux guests always hold a disc, so the person's eject is a request that udev answers within a few seconds; a program
  reading the disc then loses it, as on a PC.
- Windows does not lock a mounted disc by itself, so the person's Eject takes it at once, as a PC's button does. A
  program that locks the drive keeps the disc: Explorer's Eject is then refused, Windows answers no eject request, and
  only Eject Anyway takes it.
- A disc on Virtualization.framework is a USB disk, not a drive: the guest unmounts it before Eject, or loses the mount.
  macOS shows that a disk was not ejected properly.
- A resume or a memory revert on Virtualization.framework puts the disc back as a new USB disk: a Linux guest loses a
  mount of it from before and sees it again as another `sdX`, and macOS mounts it again by itself.
- Linux and macOS machines take a disc only from the Mac's own volume. Windows machines take one from any volume, and
  keep it open, so Finder cannot eject that volume until the disc is ejected or the machine stops.
- A Linux machine without a display that starts empty takes a disc only while shut down. One that runs with a disc
  keeps its controller for that run, and saves memory only once its agent says the guest drives the USB controller, as
  one with a display already does.
- A chosen link is refused even where the person made it; they choose the file it names.
- A disc the Mac cannot read at a start leaves the machine running with an empty drive.
- A guest's eject recorded just after a memory snapshot is taken can leave the snapshot naming the disc; the revert's
  restore then reports it inserted.
- A read stuck on a hung volume holds the drive's one reader thread, and the next disc's reads wait for it.

## Not taken

- Plugging and unplugging the engine's drive for each disc: the guest would see a new device every time, and the boot
  option of ADR-0051 names a drive that would come and go.
- A tray: it needs a load command and a door state, and Linux closes an open tray on its own.
- Restoring Virtualization.framework's saved disc devices through the configuration: probe V1 shows it refused once a
  run detached a device, whatever its UUID, which a machine whose disc changed would meet at every resume.
- Handing Virtualization.framework the person's path, checked before and after it opens it: a guest that swaps the
  file for a link in a loop wins that race. The clone has no window.
- Cloning a spec file's machine's disc into the item replacement folder of the disc's volume: a writable share of that
  volume reaches it, and the guest could replace the clone before the framework opens it.
- Copying an image from another volume at each insert and start, for Linux and macOS machines: a full copy of a DVD
  image every time, where moving it once is the person's choice.
- Handing the image as a descriptor: Virtualization.framework takes an image only by URL, its block device attachment
  documents block devices only, and a later start needs the path anyway.
- Recording the file's device and inode: past O_NOFOLLOW_ANY only a regular file the guest wrote, which it could read
  anyway, can stand at the path, and the person's new download under the same name would be refused.
- An MCP tool: agents can push an image and mount it, and a tool costs the budget of ADR-0120 for what a person does.
- Unmounting through the guest agent before Virtualization.framework detaches: per-system code for what the guest's own
  Eject does.
