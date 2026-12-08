---
status: accepted
date: 2026-11-03
---

# ADR-0147: Linux and macOS machines from other apps come in by their disks, and a machine's disks go out as RAW or qcow2

## Context

ADR-0117 brought Windows 11 for Arm in from another Mac app's folder or disk and left the rest to this ADR.

A Linux machine in another app is a disk with an EFI system partition. Virtualization.framework starts it with a new
variable store and no API to write a boot entry, so the firmware finds only `\EFI\BOOT\BOOTAA64.EFI`. Current Debian,
Ubuntu and Fedora installers write that loader; older Debian installs and hand-made ones may not. Its initramfs may
contain only the drivers of the controller its disk was on. Its network settings may name the old interface or MAC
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
   - The disk must contain `\EFI\BOOT\BOOTAA64.EFI` for `0xAA64`, as ADR-0090's check reads it. The firmware's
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
   - The network settings stay the guest's. Once the worker's check finds no address in the guest (ADR-0078's
     `noAddress`), `vm info` and `vm_info` say its settings may still name the network card it had in its app, and link
     the guide's commands for each distribution:
     `https://osmates.com/docs/known-issues#imported-linux-machine-has-no-network`. OSMates never edits the settings.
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
5. **macOS: identity and processors.**
   - Kept, the identifier comes along; new, none is written and the first start makes one. Its `VirtualMachineID` is
     new either way.
   - A kept identifier is never refused: the survey and `vm info` say not to run it in its app, or another copy here,
     at the same time, in ADR-0132 point 7's words.
   - The password is optional, for `vm sign-in`. The agent installs from the guest tools share, which the machine gets
     at cold starts until its agent answered; its never-answered hint says to run OSMates Agent.pkg from My Shared
     Files.
   - A machine whose app gave it fewer than 4 CPUs gets 4, unless the import names its CPUs. Web pages stay blank in
     macOS 27 with fewer, from a core count check that WebKit has since removed (bug 323881) and macOS 27.2.1 still
     has; the survey doesn't read which macOS the disk holds (point 1). The form starts at 4 and says why while it
     stays at 4, and the check and the import's result say it too, from `ImportRecord.cpuCountInApp`; `vm info`
     doesn't. Nothing is refused or warned about: the person lowers it in the form, with `--cpus` or `cpus`, or in
     the machine's settings.
6. **For every system.**
   - A file another process holds a lock on is still open, as Virtualization.framework holds a running machine's disks
     (ADR-0124) and QEMU the images it opened. The child asks `fcntl(F_GETLK)` whether a write lock over each handed
     file would conflict, which any other process's lock does: `flock`'s, `fcntl`'s or an open file description's,
     shared or exclusive. It takes no lock. A file system that answers no `F_GETLK` gets `flock(LOCK_SH | LOCK_NB)`,
     which only an exclusive lock refuses. QEMU's lock is a read lock on single bytes from byte 100 on, which a shared
     `flock` never meets. An app whose running machine holds no lock is not seen.
   - A `*.vzvmsave` or `*.vmss` entry, or `Data/vmstate` in a config.plist bundle whose Backend is Apple, is
     `suspended`, beside ADR-0117's checkpoint. Below depth 2 the client's walk of a chosen folder lists those names
     alone, to depth 4 and over at most 4,096 names, and hands none of them.
   - A disk with snapshot layers beside it, `<image>.<name>.asif`, RAW or ASIF alike, is refused: its current state is
     in the layers, which neither diskutil nor DiskImageKit reads as blocks.
7. **Other disks.**
   - They are the settings' other disk devices; the other `.hdd` folders; or, when the person chose a folder whose
     settings name no devices, its other disk files at the top and in `Data/`. A chosen disk file brings none.
   - The machine's disk is the settings' first that starts a system, as ADR-0117 picks it; the others come along
     whatever they contain. Among loose disks, two that start a system are `severalSystemDisks`.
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

   Updated 2026-11-05: the import's and the export's writers take `ENOSPC` and `EDQUOT` as a full volume
   wherever they meet them, as ADR-0104 says of every copy: the disk's open, each write, its size, a punched hole and
   the flush, and the import child also Foundation's writes of a Mac's platform files. Only a write did before, and
   a Windows import that filled the Mac said it could not read the files.
10. **Never.** OSMates does not read another app's settings beyond point 4's keys and ADR-0117's, read a format with
    no public description, write into the guest's file systems, regenerate a guest's identity behind its back, or
    change the source files.

## Consequences

- Linux and macOS machines from other apps keep their systems, files and, for macOS, their identifier.
- A Linux whose loader sits only behind a boot entry needs one command in its app first.
- An imported Linux machine has no cloud-init from OSMates: the person's host keys, accounts and network settings stay.
  Its network may stay down until its settings take the new interface or MAC; the agent answers over vsock regardless,
  and `vm info` and `vm_info` link the commands that fix it.
- A macOS machine its app ran on fewer than 4 CPUs takes 4 of this Mac's here, unless the person names fewer.
- An app whose running machine locks no file, or that keeps a saved state more than 4 folders down, still isn't seen
  as running.
- A macOS machine from an app whose layout has no public description cannot come in.
- A machine with snapshots in stacked layers comes in only once its app merged them.
- An ASIF disk takes room for its copy and its RAW while it converts.
- An export's disk goes back in through `vm import`; Windows then needs its system UUID or a new identity, macOS does
  not come back from a disk alone, and Linux gets a new MAC address.
- A bundle may contain more than one disk.

## Alternatives

- Carrying the old app's EFI variable store, even one Virtualization.framework wrote and `VZEFIVariableStore(url:)`
  would open: its boot entries name the old app's devices, nothing measured says they start here, and a machine that
  does not start is worse than a refusal that says what to run.
- Writing `BOOTAA64.EFI` onto the converted disk: a loader moved out of its folder may not find its configuration, and
  it writes into the guest's file system.
- A cloud-init seed for imported Linux: a new instance changes the person's system.
- A step that rewrites an imported Linux machine's network settings for its new card: the settings differ by network
  stack, and it edits a system the person set up (point 10).
- Raising only a macOS 27 machine's CPUs: it needs the system version inside the APFS container, which the survey
  doesn't read (point 1), and a machine on macOS 26 can update to 27 here.
- Walking a chosen folder to its end for saved states: a folder chosen by mistake, such as the home folder, would be
  read whole.
- A Linux preparation script that rewrites the boot loader or the initramfs: the commands differ by distribution.
- Reading other macOS layouts or the auxiliary storage's contents.
- Refusing a macOS identifier another library machine has: refusing a second copy remains undecided, and the other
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

## Amendments

- This decision changes point 1 of [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md): an import is a Windows,
  macOS or Linux machine, told by its boot disk or, for an ASIF disk, by its settings, and its other disks come
  along; point 3: the settings also give a Linux machine's MAC address, a macOS machine's platform files and the
  other disks; point 4: the walk lists saved states below depth 2; points 6, 16 and 18: the survey names the system
  and the other disks, a file another process locks is still open, and `ImportProblem` changes as point 9 below says;
  point 10: a macOS machine gets at least 4 CPUs unless the import names them;
- This decision changes points 8 and 11 of [ADR-0090](0090-linux-machines-from-arm-disk-images.md): an imported Linux disk passes the
  same boot check, and `osmates-install` also runs from the OSMATES disc without touching an account;
- This decision changes point 13 of [ADR-0093](0093-daemon-updates-restore-running-machines.md): an imported Linux
  machine carries the OSMATES disc as its first-run tools, a read-only virtio disk on Virtualization.framework;
- This decision changes point 7 of
  [ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md):
  an imported macOS machine that keeps its machine identifier is a copy and gets that point's warning; whether the start of a second copy is refused remains undecided;
- This decision changes [ADR-0014](0014-machine-bundles.md): a bundle holds `disk-2.img` and on for other disks;
  [ADR-0079](0079-snapshots-and-machine-settings.md) and [ADR-0033](0033-clones-and-runs.md): snapshots, reverts,
  clones and deletes take them; [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md) and
  [ADR-0053](0053-disk-image-cloning-and-compaction.md): growth and compaction stay with the root disk;
- This decision changes [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md):
  the next start sweeps an export's clone, and `vm info` lists other disks with what each takes;
- This decision changes point 7 of [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): `machine-bundle` takes the new
  layouts, and `efi-boot-check` runs the whole system check, the macOS one included;
- This decision changes [ADR-0104](0104-shared-errors-and-recovery-actions.md) and
  [ADR-0130](0130-api-versioning-and-published-json-schemas.md): the new explanations,
  `ServiceError.exportRefused`, `SpacePurpose.export`, `JobResult.exported` and `vm export --json`;
- This decision changes point 1 of [ADR-0036](0036-mcp-surface.md): `vm_import` takes all three systems; no tool exports;
- This decision changes point 11 of [ADR-0047](0047-library-window-and-machine-creator.md): the creator's choice is From Another App…, and
  the Machine menu and the library's context menu have Export Disk….
- Point 8 and the line on ADR-0047 above are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07, point 17): Export Disk… is cut from the app for the first beta, with its save
  panel and its progress in the detail. `osmates vm export` keeps every
  export, with the save panel's replace as `--replace`; still no MCP tool exports. The engine keeps the action and its
  gates, `MachineAction.exportDisk` with `exportRefusal`, in no placement. `LibraryModelTests` (Export Disk…) went
  with the panel.
- The cut above is undone on 2026-11-10 by [ADR-0155](0155-library-window-and-shared-engine.md) point 17's amendment: Export Disk… is in the app's
  Machine menu beside Compact Disk…, its save panel takes the format and the disk, and its progress shows in
  Overview's Storage with Cancel. The context menu keeps no export.
- Point 5 is amended by [ADR-0176](0176-macos-clones-that-keep-the-machine-identifier.md) on 2026-11-11: osmatesd
  refuses to start a macOS machine while a library machine with the same machine identifier runs, so two imports that
  kept one bundle's identifier run one at a time; the import itself is still never refused.
- Points 2 and 3 are amended by [ADR-0204](0204-more-linux-isos-and-installs-by-hand.md) (2026-11-13): Linux the
  person installs by hand from an ISO takes its agent as an imported Linux machine does, with no seed, the OSMATES disc
  and its never-answered hint, and a clone of it is a plain Linux machine with a seed.
