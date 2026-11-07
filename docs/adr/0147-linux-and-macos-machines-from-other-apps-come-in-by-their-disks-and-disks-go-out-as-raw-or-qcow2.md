# ADR-0147: Linux and macOS machines from other apps come in by their disks, and a machine's disks go out as RAW or qcow2

- Status: proposed. Roadmap ST-05. Accepted once `IntegrationTests.LinuxImport`, `IntegrationTests.MacOSImport` and
  `IntegrationTests.DiskExport` pass in a group run on main, one machine at a time; `ExportCrossCheckTests` passed on
  the host on 2026-11-03. Amends:
  - point 1 of [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md): an import is a Windows,
    macOS or Linux machine, told by its boot disk or, for an ASIF disk, by its settings, and its other disks come
    along; point 3: the settings also give a Linux machine's MAC address, a macOS machine's platform files and the
    other disks; points 6, 16 and 18: the survey names the system and the other disks, a disk another process locks is
    still open, and `ImportProblem` changes as point 9 below says;
  - points 8 and 11 of [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md): an imported Linux disk passes the
    same boot check, and `osmates-install` also runs from the OSMATES disc without touching an account;
  - point 13 of [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): an imported Linux
    machine carries the OSMATES disc as its first-run tools, a read-only virtio disk on Virtualization.framework;
  - point 7 of
    [ADR-0132](0132-a-macos-machine-starts-only-where-its-hardware-model-runs-and-says-when-icloud-may-ask-again.md):
    an imported macOS machine that keeps its machine identifier is a copy and gets that point's warning; whether the
    start of a second copy is refused stays roadmap MG-10's decision;
  - [ADR-0014](0014-machine-bundles.md): a bundle holds `disk-2.img` and on for other disks;
    [ADR-0079](0079-snapshots-and-machine-settings.md) and [ADR-0033](0033-clones-and-runs.md): snapshots, reverts,
    clones and deletes take them; [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md) and
    [ADR-0053](0053-disk-image-copies-take-the-clone-work.md): growth and compaction stay with the root disk;
  - [ADR-0124](0124-a-listing-opens-no-disk-space-is-counted-as-du-counts-it-and-machine-bundles-stay-out-of-backups.md):
    the next start sweeps an export's clone, and `vm info` lists other disks with what each takes;
  - point 7 of [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md): `machine-bundle` takes the new
    layouts, and `efi-boot-check` runs the whole system check, the macOS one included;
  - [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md) and
    [ADR-0130](0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md): the new explanations,
    `ServiceError.exportRefused`, `SpacePurpose.export`, `JobResult.exported` and `vm export --json`;
  - point 1 of [ADR-0036](0036-mcp-surface.md): `vm_import` takes all three systems; no tool exports;
  - point 11 of [ADR-0047](0047-library-window-and-machine-creator.md): the creator's choice is From Another App…, and
    the Machine menu and the library's context menu have Export Disk….
  - Point 8 and the line on ADR-0047 above are amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 part 5, point 17): Export Disk… is cut from the app for the first beta, with its save
    panel and its progress in the detail, and is a bring-back task in the roadmap. `osmates vm export` keeps every
    export, with the save panel's replace as `--replace`; still no MCP tool exports. The engine keeps the action and its
    gates, `MachineAction.exportDisk` with `exportRefusal`, in no placement. `LibraryModelTests` (Export Disk…) went
    with the panel. Evidence: `ActionPlacementTests.noSurfaceExportsADisk`, `MachineActionsTests` (the export's
    gates), `VirtualMachineSupervisorTests` (`exportsAStoppedMachinesDisk`, `exportsADiskAnImportBrought`),
    `DiskExportTests`.
- Date: 2026-11-03
- Evidence:
  - Read only, on 2026-11-02, from the macOS suite's base in this Mac's library: its 64 GiB `disk.img` has a GPT with
    Apple_APFS_ISC (0.49 GiB), Apple_APFS (58.51 GiB) and Apple_APFS_Recovery (5 GiB); `machine-identifier.bin` is
    68 bytes, `hardware-model.bin` 132 bytes, `auxiliary-storage.bin` 33,579,164 bytes.
  - The macOS 27 SDK:
    - `VZMacMachineIdentifier`: two machines running at once should not use the same identifier;
    - `VZMacAuxiliaryStorage`: it moves with the disk image, and the hardware model must be the one it was made for;
    - `VZNVMExpressControllerDeviceConfiguration`: valid only with the generic platform;
    - `VZVirtualMachine`: a saved state restores only on the host that wrote it;
    - `VZMacGuestProvisioningOptions`: evaluated only at the first boot after a restore;
    - DiskImageKit creates, opens and stacks images and gives an image's size, but opens by URL and reads no blocks;
      `diskutil help image create` has no layers.
  - Apple's documentation of its sample "Running macOS in a virtual machine on Apple silicon": `VM.bundle` holds
    `Disk.img`, `AuxiliaryStorage`, `MachineIdentifier`, `HardwareModel` and, once saved, `SaveFile.vzvmsave`.
  - QEMU's `docs/interop/qcow2.rst` for version 3: the header and its length, refcount order, L1, L2 and refcount
    entries, and unallocated clusters reading as zeros without a backing file.
  - Installers, read 2026-11-02: Debian's grub-installer 1.210 (May 2025) writes the removable-media loader by default
    when that path is empty; Ubuntu's grub-install writes it unless told `--no-extra-removable`; Fedora's shim package
    copies its fallback into `\EFI\BOOT`.
  - ADR-0124's probe: a running machine's `disk.img` refuses `flock` from another process. ADR-0090's probe: an
    encrypted Apple image starts with `encrcdsa`.
  - Probes on this Mac's APFS, 2026-11-03: two 64 KiB writes with a gap of up to 15 MiB between them take the gap too
    once synced, and a gap of 16 MiB or more stays a hole. A read-only walk of two library machines' 64 GiB disks
    found 6,450 and 8,147 data extents that start in the 64 KiB cluster where the one before ended; the clusters the
    data touches exceed its bytes by up to 1.2 GB.
  - The writers' published descriptions of a machine folder's files, at pinned commits: the keys of a config.plist
    whose Backend is Apple, snapshot layers kept as `<image>.<name>.asif` beside a drive's image, and a folder that
    keeps Apple's sample's names.
  - Unit tests, written with this ADR: `MachineImportTests`, `MachineImportSurveyTests`, `MachinePlistTests`,
    `VMXFileTests`, `MacOSBootCheckTests`, `EFIBootCheckTests`, `MacPlatformFilesTests`, `ImportChildTests`,
    `MachineLibraryImportTests` (`anASIFFileLargerThanItsDiskIsTheSameMachine`,
    `anASIFOtherDiskBeforeARawOneKeepsTheOrder`), `MachineTemplateTests`, `MachineRequestProblemTests`,
    `GuestToolsDiscTests`, `VirtualMachineSupervisorBringBackTests`, `CloudInitSeedTests`, `AgentDiscTests`,
    `MachineConfigurationTests` (`nvmeOnlyOnTheGenericPlatform`, `dataDisksAreNamedInOrderAndBounded`),
    `FileMachineStoreTests` (`tellsAHardLinkToALibraryFile`), `QCOW2WriterTests`
    (`twoExtentsInOneClusterMakeOneCluster`, `countsTheClustersRangesTouch`), `DiskExportTests`
    (`aSkippedGapIsPunchedAsSoonAsItIsWritten`), `VirtualMachineSupervisorTests` (the export's checks), `JobQueueTests`,
    `AgentGateTests`, `VirtualMachineToolboxImportTests`, `JobStatusOutputTests`, `MachineCreatorModelTests`,
    `LibraryModelTests` (Export Disk…), `SurfaceParityTests`, `MCPStaticSurfaceTests`; fuzz targets `machine-bundle`
    and `efi-boot-check`. The cluster, gap and ASIF tests fail with their fixes reverted.
  - Where the code differs from the design: the import fixtures are built in Swift (`SyntheticDisk`,
    `ImportFixtures`), so `scripts/make-import-fixtures.sh` is unchanged; the command line's open and delete-on-failure
    checks are in `HandedFilesTests`, as there is no command line test target; an imported Linux machine's display is
    1280 by 800 (point 2).
  - `ExportCrossCheckTests` on 2026-11-03 with Homebrew's qemu-img 11.1.2, on a 4,100 MiB disk with a patterned MiB
    every 97 MiB and two 4 KiB extents in the cluster after each: `qemu-img check` found no errors and no leaks in the
    qcow2 export, 731 data clusters of 65,600, `qemu-img convert -O raw` of it and the RAW export gave the source's
    SHA-256; each export took under a second.
  - Results after the merge: `IntegrationTests.LinuxImport`, `IntegrationTests.MacOSImport`,
    `IntegrationTests.DiskExport`.
  - 2026-11-05 (FX-131): `ImageUnpackerTests.theWriterTellsAVolumeThatFillsAsItFinishes` on a 32 MB ExFAT image,
    whose extending `ftruncate` fails with `ENOSPC`; it fails with the writer's old mapping.
    `theWriterTellsAVolumeThatFillsAtAHoleOrAFlush`, `theWriterTellsOtherFailuresAtAHoleOrAFlush` and
    `aHandedFileFallsBackToFsync` fail the punched hole, `F_FULLFSYNC` and the `fsync` fallback through
    `SparseFileWriter.Calls` with `ENOSPC`, `EDQUOT` and `EIO`, which no real volume gives on demand.

## Context

ADR-0117 brought Windows 11 for Arm in from another Mac app's folder or disk and left the rest to this ADR.

A Linux machine in another app is a disk with an EFI system partition. Virtualization.framework starts it with a new
variable store and no API to write a boot entry, so the firmware finds only `\EFI\BOOT\BOOTAA64.EFI`. Current Debian,
Ubuntu and Fedora installers write that loader; older Debian installs and hand-made ones may not. Its initramfs may
hold only the drivers of the controller its disk was on. Its network settings may name the old interface or MAC
address. OSMates' own Linux machines take their account and agent from a cloud-init seed; a seed with a new instance
would regenerate the host keys, add an account and rewrite the network settings of a system the person set up.

A macOS machine needs, besides its disk, three things only Virtualization.framework reads: the hardware model, the
machine identifier and the auxiliary storage. Apple calls the first two opaque data and says the third moves with the
disk. Apple's sample code lays them out in `VM.bundle` under fixed names, and other apps keep the same names. One app
keeps them in a config.plist whose keys its published source describes. Others keep them in formats with no public
description.

Apps built on Virtualization.framework often keep disks as ASIF, which OSMates reads only by converting it with
`diskutil`, and newer ones stack snapshot layers beside a disk, in which the current state lives.

People also want a machine's disk out of OSMates, as RAW for tools that read disks and as qcow2 for QEMU and the apps
built on it.

## Decision

1. **The system.** The survey reads the boot disk in this order:
   - Windows Boot Manager for machine `0xAA64` (ADR-0117 point 12): Windows on the engine;
   - a valid primary GPT with an Apple_APFS_ISC and an Apple_APFS partition: macOS on Virtualization.framework. The
     containers are not read;
   - ADR-0090 point 8's arm64 removable-media loader: Linux on Virtualization.framework.

   Anything else is `nothingStarts`. An ASIF disk is not read before its conversion: its system comes from its
   settings (point 4), and the conversion runs that system's check on the RAW before the import goes on. An ASIF disk
   without such settings is refused. The request names `import`; `osmatesd` takes the template of the system found,
   `windows-import`, `linux-import` or `macos-import`, whose defaults and limits apply. A Linux disk handed alone opens
   the import's form, which also offers Linux from a Disk Image, for a disk to set up anew with cloud-init.
2. **Linux: what boots.**
   - The disk must hold `\EFI\BOOT\BOOTAA64.EFI` for `0xAA64`, as ADR-0090's check reads it. The firmware's
     variables do not come along. A disk that starts only from a boot entry is refused, saying to put the loader at
     the removable-media path in the old app.
   - An x86_64 disk and a machine whose app starts a kernel file directly are refused as such.
   - The disk's bus follows the source: NVMe in its settings is Virtualization.framework's NVMe controller, anything
     else virtio. SATA, SCSI and IDE sources get a note that an initramfs built for that hardware only may not find
     the disk, with dracut's `--no-hostonly` rebuild to run first.
   - It gets a new machine identifier and a display of 1280 by 800 pixels, as a desktop machine's, with the same
     devices. Its identity is its MAC address: kept, it is the one its settings give, unless a library machine has
     it; new, or without one in the settings, a new one.
   - A clone of it is a plain Linux machine, as every clone is: a new MAC address and a seed, whose account is the
     library's default name when the import named none.
3. **Linux: what OSMates sets up.**
   - No cloud-init seed, now or at later starts.
   - The OSMATES disc holds, beside ADR-0117's Windows files, the Linux agent and `osmates-install`. That script, for
     this disc, installs the agent with its systemd unit or OpenRC script and touches no account, password or doas
     rule. It finds its files beside itself or on the volume labelled OSMATES.
   - The disc is attached at each cold start until the agent answered in the run before, as ADR-0093 point 13 says for
     imported Windows. On Virtualization.framework it is a read-only virtio disk, as the cidata seed is.
   - Run first in the old app, the agent answers at the first start here. The never-answered hint gives, as root in
     the guest, `d=$(findfs LABEL=OSMATES) && mount -o ro "$d" /mnt && sh /mnt/osmates-install; umount /mnt`.
   - The account name is the one the person gives, or the first user of a graphical session the agent reports, when
     it is 1 to 32 of POSIX's portable filename characters, not starting with `-`. Until then ssh needs a user and a
     workspace a path, as for imported Windows.
4. **macOS: where its files come from.** Only from:
   - a folder with `HardwareModel`, `MachineIdentifier` and `AuxiliaryStorage` at its top, as Apple's `VM.bundle`; the
     disk is `Disk.img`, else the one disk at its top or in `Data/` that starts a system, as in a folder without
     settings (point 7). The folder says macOS only for an ASIF disk; a disk that starts Linux comes in as Linux and
     its platform files are not read;
   - a config.plist whose Backend is Apple and whose boot system is macOS: its MacPlatform's HardwareModel and
     MachineIdentifier data and AuxiliaryStoragePath under `Data/`; its disks are its writable drives' image names
     under `Data/`. The same Backend with Linux as its boot system names a Linux machine's disks.

   A macOS disk without them is `macOSFilesMissing`. No other settings format is read.
   - The child hands the hardware model and the identifier to `VZMacHardwareModel(dataRepresentation:)` and
     `VZMacMachineIdentifier(dataRepresentation:)`, and refuses a model this Mac does not run. OSMates parses none of
     their bytes itself: it hashes them and copies them with the auxiliary storage. The survey carries
     `platformDigest`, a SHA-256 over each of the two files' length and bytes, and a resume compares it, so the
     machine that comes in has the files it was surveyed with.
   - Bounds: the hardware model at most 64 KiB, the identifier at most 4 KiB, the auxiliary storage a regular file of
     1 to 256 MiB.
   - The disk is RAW, or ASIF converted as ADR-0090 point 6 converts it, from a copy in the staging folder.
5. **macOS: identity.**
   - Kept, the identifier comes along; new, none is written and the first start makes one. Its `VirtualMachineID` is
     new either way.
   - A kept identifier is never refused: the survey and `vm info` say not to run it in its app, or another copy here,
     at the same time, in ADR-0132 point 7's words.
   - The password is optional, for `vm sign-in`. The agent installs from the guest tools share, which the machine gets
     at cold starts until its agent answered; its never-answered hint says to run OSMates Agent.pkg from My Shared
     Files.
6. **For every system.**
   - A disk image another process holds a lock on, as Virtualization.framework does while a machine runs, is still
     open: the child tries `flock(LOCK_SH | LOCK_NB)` on each handed file.
   - A `*.vzvmsave` entry, or `Data/vmstate` in a config.plist bundle whose Backend is Apple, is `suspended`, beside
     ADR-0117's checkpoint and `.vmss`.
   - A disk with snapshot layers beside it, `<image>.<name>.asif`, RAW or ASIF alike, is refused: its current state is
     in the layers, which neither diskutil nor DiskImageKit reads as blocks.
7. **Other disks.**
   - They are the settings' other disk devices; the other `.hdd` folders; or, when the person chose a folder whose
     settings name no devices, its other disk files at the top and in `Data/`. A chosen disk file brings none.
   - The machine's disk is the settings' first that starts a system, as ADR-0117 picks it; the others come along
     whatever they hold. Among loose disks, two that start a system are `severalSystemDisks`.
   - Each goes through the same readers and state rules. One that does not read stays behind, listed, as do those past
     15 and all of them when the person leaves them out.
   - They become `disk-2.img` and on, in the settings' order, attached after the root disk and before any disc. On the
     engine each is an NVMe controller; on Virtualization.framework each takes the root disk's bus.
   - Room counts every disk, and a resume compares every disk's format and size.
   - Snapshots, reverts, clones and deletes take every disk. Growth and compaction stay with the root disk.
   - `vm info`, `vm_info` and the library list each disk with its size, what it takes and where it came from.
8. **Export.**
   - `osmates vm export <machine> <file> [--format raw|qcow2] [--disk <n>] [--replace] [--json]`, and Export Disk… in
     the app. No MCP tool.
   - The client opens the file without truncating it, refusing one that exists without `--replace` or the save
     panel's replace, and hands its descriptor with the job. `osmatesd` never opens the person's path. It refuses a
     file that is not a regular file, one inside the library, by its path or as a hard link to a library file, and a
     volume whose files cannot be that large, and only then empties the file.
   - It runs in `osmatesd` as a job, not in a child: it reads OSMates' own RAW disk and parses nothing a guest or
     another app wrote.
   - The machine must be shut down, not running or suspended, and no compaction, growth, revert or delete may be
     under way. In its settings turn the disk is cloned inside its bundle, opened and unlinked, and the turn ends, so
     the machine may start while the copy runs.
   - RAW: the clone's data ranges, zero blocks skipped, the size set, holes punched where the volume has them. APFS
     fills a gap of up to 15 MiB that a write past the file's end skips, so the writer punches each such gap as soon
     as the write is done, not only at the end.
   - qcow2: OSMates' own writer. Version 3, 64 KiB clusters, 16-bit refcounts, a 112-byte header with no extensions, no
     compression, snapshots or backing file. L1 at cluster 1; for each 512 MiB of the disk, its data clusters and then
     its L2 table; the refcount table and blocks last; the header last of all. Zero clusters stay unallocated. A
     cluster that several data ranges touch, as a guest's writes out of order or a punched hole leave them, is read
     and placed once.
   - Room comes from the descriptor's volume: a RAW file takes what the disk holds and one gap of 16 MiB where the
     volume has holes, else its whole size; qcow2 takes the clusters the data touches and its tables. A volume's
     largest file bounds RAW by the disk's size and qcow2 by what it takes. Too little is refused before writing, and a
     volume that fills ends the job, both as `export`.
   - Cancel stops at the next write and empties the file; the clone goes with its descriptor. The client deletes a
     file it made; a file it was replacing stays, empty. `vm export` handles Control-C before it makes the file, so a
     signal before osmatesd answers cancels the job once it starts.
   - There is no resume. A restart of `osmatesd` loses the job, and the person runs the export again.
   - An exported disk goes back in through `vm import` or, for Linux, Linux from a Disk Image.
9. **Errors.** `ImportProblem` (Explanation each, app, CLI and MCP alike):
   - `nothingStarts(file:)` replaces `notWindows`; `x86System(_:)` replaces `x64Windows`; `severalSystemDisks`
     replaces `severalWindowsDisks`;
   - new: `linuxBootEntryOnly`, `macOSFilesMissing`, `hardwareModelUnsupported`;
   - `unsupported` adds `layeredImage`, `kernelBoot` and `asifAlone` with their own suggestions; `malformed` adds
     `macPlatform` and `auxiliaryStorage`; ASIF is read.

   A system UUID for a Linux or macOS import is `identityNotForSystem`. `ServiceError.exportRefused` takes
   `DiskExportProblem`: running, into the library, too large for its volume, or a disk the machine does not have. A
   suspended machine is `machineSuspended`, as for a disk's growth. `guestAgentNeverAnswered` says whether the machine was imported;
   `SpacePurpose` adds `export`.

   Amended 2026-11-05 (FX-131): the import's and the export's writers take `ENOSPC` and `EDQUOT` as a full volume
   wherever they meet them, as ADR-0104 says of every copy: the disk's open, each write, its size, a punched hole and
   the flush, and the import child also Foundation's writes of a Mac's platform files. Only a write did before, and
   group run 10's Windows import that filled the Mac said it could not read the files.
10. **Never.** OSMates does not read another app's settings beyond point 4's keys and ADR-0117's, read a format with
    no public description, write into the guest's file systems, regenerate a guest's identity behind its back, or
    change the source files.

## Consequences

- Linux and macOS machines from other apps keep their systems, files and, for macOS, their identifier.
- A Linux whose loader sits only behind a boot entry needs one command in its app first.
- An imported Linux machine has no cloud-init from OSMates: the person's host keys, accounts and network settings stay.
  Its network may stay down until its settings take the new interface or MAC; the agent answers over vsock regardless.
- A macOS machine from an app whose layout has no public description cannot come in.
- A machine with snapshots in stacked layers comes in only once its app merged them.
- An ASIF disk takes room for its copy and its RAW while it converts.
- An export's disk goes back in through `vm import`; Windows then needs its system UUID or a new identity, macOS does
  not come back from a disk alone, and Linux gets a new MAC address.
- A bundle may hold more than one disk.

## Not taken

- Carrying the old app's EFI variable store, even one Virtualization.framework wrote and `VZEFIVariableStore(url:)`
  would open: its boot entries name the old app's devices, nothing measured says they start here, and a machine that
  does not start is worse than a refusal that says what to run.
- Writing `BOOTAA64.EFI` onto the converted disk: a loader moved out of its folder may not find its configuration, and
  it writes into the guest's file system.
- A cloud-init seed for imported Linux: a new instance changes the person's system.
- A Linux preparation script that rewrites the boot loader or the initramfs: the commands differ by distribution.
- Reading other macOS layouts or the auxiliary storage's contents.
- Refusing a macOS identifier another library machine has: refusing a second copy is MG-10's decision, and the other
  app's copy is out of sight anyway.
- Reading an ASIF disk's size before its conversion through DiskImageKit: it opens images by URL, and the import's
  child holds descriptors only.
- Taking the base under snapshot layers: it is a state older than the current one.
- A writer from a library: no maintained C or Swift qcow2 writer with an MIT-compatible license was found. The
  maintained Rust one has no C API, and building it into the app costs more than the writer. QEMU is GPL-2.0.
- Running the export in a child: it parses nothing untrusted.
- Resuming an export: it runs at disk speed and starts over cleanly.
- Exporting a running or suspended machine: its disk holds a system that is still running.
- Exporting a snapshot directly: a clone of the snapshot exports the same disk without another path.
- An MCP export tool: it writes a file of the Mac's that an agent names, and costs `tools/list` bytes.
- Adding or removing other disks outside an import.
