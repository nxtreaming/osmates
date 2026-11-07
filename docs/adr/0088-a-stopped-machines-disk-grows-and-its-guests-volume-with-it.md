# ADR-0088: A stopped machine's disk grows, never shrinks, and its guest's system volume grows with it

- Status: accepted. Roadmap ST-01.
  - Amends points 2 and 4 of [ADR-0014](0014-machine-bundles.md): `config.json`'s `diskSize` is the disk image's
    size, `partitionGrowth` records a growth its guest has yet to make, and a macOS growth leaves
    `.disk.img.growing` while it works.
  - Amends point 5 of [ADR-0015](0015-linux-machines-from-cloud-images.md): a disk also grows by truncation after its
    creation.
  - Adds to [ADR-0053](0053-disk-image-copies-take-the-clone-work.md): a macOS disk grows in a copy that is swapped
    in, as a compaction does, and the `grow-disk` job refuses and is refused as a compaction is.
  - Adds `disk/grow` to the guest agent of [ADR-0016](0016-guest-agent.md),
    [ADR-0019](0019-macos-guest-agent.md) and [ADR-0028](0028-windows-guest-agent.md).
  - Amended by part 3 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): a suspended machine is not stopped, so
    its disk does not grow; the refusal names `vm start` and `vm stop --discard`.
  - Adds `vm_grow_disk` to point 1 of [ADR-0036](0036-mcp-surface.md): 38 tools.
  - Adds the operation `grow_disk` to [ADR-0077](0077-agent-permissions-approvals-and-leases.md), in scope
    `lifecycle` and the operator profile.
  - Adds the purpose `diskGrowth` and a `needing` amount to the room checks of
    [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md).
  - Adds the Storage pane and a snapshot's `partitionGrowth` to [ADR-0079](0079-snapshots-and-machine-settings.md); a
    clone of a snapshot takes the snapshot's disk size. Amends its point 6: the disk grows through the `grow-disk` job,
    not `MachineSettingChange`.
  - Adds the step `disk-grow` after `bitlocker` to point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md), 58
    steps in all.
  - Point 12 is added on 2026-10-27, after group run 3 found BitLocker Off right after a growth: Windows encrypts the
    space C: gained by itself, so the agent leaves BitLocker alone and `disk-grow` waits for it.
  - Point 6 is amended on 2026-10-28, after group run 5, where a Windows run cut at the `create` step went on at the
    next start, `reagentc /enable` exited 0, and `reagentc /info` then failed with 0xd (`ERROR_INVALID_DATA`) and read
    as WinRE off, so the try ended with "the enable step left the disk as it was". After each `reagentc` step the agent
    flushes C: (`FlushFileBuffers` on `\\.\C:`) before its journal moves on: `/disable` copies WinRE's image to C:
    and rewrites `ReAgent.xml`, the next step deletes the partition that held the other copy, and a power cut can lose
    what NTFS has not written yet. A `reagentc /info` that fails no longer reads as WinRE off. Where the plan needs
    WinRE's location, to choose between disabling and deleting WinRE's partition, to enable it again or to report it at
    the finish, the try ends as a tool's failure in reagentc's words, with the note that WinRE is off once the growth
    turned it off. Every other plan goes on as before: C: last extends, a disk that fills or that Windows does not see
    grown yet answers so, and the extend, create and format steps run.
  Amended by [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md): a
  start's partition growth comes after the driver pass, once the agent serves.
  - Amended by
    [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
    on 2026-11-03: growth stays with the root disk; the disks an import brought keep their size.
  - Amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 part 8): the Storage pane lives in `OSMatesInterface/MachineSettings`. Grow Disk… asks in
    an alert, "Grow the disk of “ubuntu” to 96 GB?", and its `grow-disk` job starts only once the window's earlier
    changes are answered, on the window's one queue of changes; a growth that waits to start refuses another. Evidence:
    `MachineSettingsModelTests` (`aGrowthWaitsForTheChangesBeforeIt`, `aGrowthWaitingToStartRefusesAnother`),
    `MachineSettingsUITests.testStorageWaitsWhileRunning`.
- Date: 2026-10-26
- Evidence:
  - Unit tests: `DiskGrowthTests`, `GUIDPartitionTableTests` (with the first 34 sectors and the backup header of
    winbase-dd8add0's disk, and a guest's array and backup table anywhere), `MacOSDiskLayoutTests`,
    `FileMachineStoreTests` (in `FileMachineStoreDiskGrowthTests.swift`: a RAW growth in place, the recovery container
    moved by 16 GiB and by 1 GiB over runs a forward copy would overwrite, a system container last, a changed table, a
    cancel, a leftover, a volume that cannot clone), `MachineLibraryDiskGrowthTests`, `VirtualMachineSupervisorTests`
    (in `VirtualMachineSupervisorDiskGrowthTests.swift`), `VirtualMachineRunnerTests` (in
    `VirtualMachineRunnerDiskGrowthTests.swift`), `JobQueueTests` (`growsADiskAsAJob`, `cancelsAGrowth`,
    `failsAGrowthWithTheReason`), `GuestAgentClientTests` (in `GuestAgentClientDiskGrowthTests.swift`),
    `AgentOperationTests.growingADiskIsLifecycleAndTakesTheLease`, `AgentGateTests` (`grow disk`,
    `undoGivesBackTheSizeBeforeAnAgentGrewTheDisk`), `VirtualMachineToolboxDiskTests` (in
    `VirtualMachineToolboxDiskGrowthTests.swift`), `MachineSettingsModelTests` (in `DiskGrowthModelTests.swift`),
    `WindowsSuitePlanTests`, and the agent's `grow` tests: the Linux mounts, sysfs, cloud-init, growpart's exit codes
    and the resizer, diskutil's plists, and the Windows planner, with a run cut after every step, a step that changes
    nothing, a refused layout and free space before C:; for point 6's amendment,
    `a_failed_winre_read_is_a_tools_failure_not_winre_off` and `a_failed_winre_read_stops_only_a_plan_that_needs_it`.
    The flush runs only in a guest: the group run on main cuts a growth on two fresh clones of winbase-dd8add0 and
    records, after the cut and after the start that finishes it, the size of `C:\Windows\System32\Recovery\Winre.wim`,
    `ReAgent.xml` and `dism /Get-WimInfo`.
  - Written, not run yet: `MachineSettingsUITests` (`testStorageIsDisabledWhileRunning`,
    `testGrowsAStoppedMachinesDisk`, `testASmallerSizeIsNotOffered`), which need real input;
    `IntegrationTests.HostStorage.growsADiskThatSharesItsData`; `IntegrationTests.CloudImages`
    (`growsTheDiskAndTheRootFileSystem` for Debian 13, Ubuntu 26.04 with cloud-init's growth off, and Fedora 44); the
    step `disk-grow` of `IntegrationTests.Windows.checksWindows` on a clone of a base; and the growth in
    `IntegrationTests.MacOS`. They run on main after the merge, one guest at a time, and their measures are recorded
    here then: the truncation of a fragmented disk that shares its data, how long after the agent connected C: had
    grown, `/` before and after on each Linux image, and the macOS container and recovery layout.
  - The GPT through UEFI 2.10 chapter 5 and Linux's `block/partitions/efi.c`; the partitions through Microsoft's
    UEFI/GPT partition guidance, KB5028997 and `diskutil(8)`; cloud-utils' `growpart` and cloud-init's
    `cmd/status.py`; the layout of winbase-dd8add0's disk, read on the host on 2026-10-24.
  - Point 12: a probe on a clone of winbase-dd8add0 on 2026-10-27, by CLI on main `626bb90`, which read
    `Get-BitLockerVolume`, `Win32_EncryptableVolume`'s `GetSuspendCount` (ERROR_NOT_SUPPORTED, 0x80070032, in every
    state), `manage-bde -status`, `reagentc /info` and the BitLocker and System event logs before the growth, every
    12 s after it and after two restarts; the step `disk-grow` of `IntegrationTests.Windows`, which waits for On and
    fully encrypted after the growth and reads it again after the restart. On the item's first tree on 2026-10-27,
    before the integration helpers matched a started process by its whole command and the wait began at the growth's
    event, `forwards`, `bitlocker` and `disk-grow` passed in one run on a fresh clone of winbase-dd8add0: BitLocker
    said On and 100% 43 s into the step's wait, which then began after the growth's event and the step's reads of C:
    and WinRE, and at once after the restart; C: grew by 8192 MiB 6 s after the agent connected. Group run 5 on main
    `e11e29d`: `bitlocker` and `disk-grow` passed on a fresh clone; BitLocker On and fully encrypted 49.6 s after the
    growth, and 2.7 s after the restart.

## Context

A machine's disk is a sparse RAW file whose size is fixed when the machine is created. People and agents run out of
room in guests. The common answer on the Mac grows the file and leaves the partition as it was, so the guest never sees
the space.

What a growth touches:

- **The image.** RAW grows with `ftruncate`, which leaves a hole that takes no room until the guest writes it.
  DiskImageKit's `DiskImage.truncate(blockCount:)` grows an ASIF image the same way. It has no block reads or writes.
  OSMates has no ASIF image yet (ST-03).
- **The device.** Virtualization.framework sizes a disk when the machine starts, and no API changes a running one. The
  engine reads the size at start too. Growing a running disk would need NVM Express' Namespace Attribute Changed
  notice, and what Windows' stornvme does with it is not documented. Machines change hardware only while they are off.
- **The partition.** The new space is at the disk's end. The catalog's Linux images end with their root partition,
  which cloud-init's `growpart` grows at every boot. Windows ends with its recovery partition right after C:, as
  Microsoft's layout asks, and a Windows base made by OSMates ends with an 853 MiB WinRE partition. macOS ends with its
  recovery container after the system container. Neither system moves that partition:
  `diskutil apfs resizeContainer` grows a container only into free space that follows it, and Microsoft says Windows
  has no tool for it. Microsoft's KB5028997 deletes WinRE's partition and makes it again with `reagentc` and
  `diskpart`.
- **The GPT.** The backup header stays at the old end until a tool writes it again. `growpart` and `diskpart` do.
  `diskutil` stops at the end of the partition map, and macOS' `gpt` cannot write a new end.
- **Copies.** Snapshots and clones share the disk's blocks (ADR-0053), and a revert or a clone of a snapshot brings back
  a disk of the snapshot's size.

## Decision

1. **Grow only.** A new size is larger than the disk, in whole MiB, at most 2 TiB, the largest a new machine gets. The
   same size asks the guest again to fill the disk. A smaller size is refused: a disk does not shrink under a file
   system, and a revert gives an older, smaller disk back. The CLI (`vm set --disk`), MCP (`vm_grow_disk`), the
   Storage pane and `osmatesd` share the rule, `DiskGrowth.validate`.
2. **Only while stopped.** A running or paused machine is refused on both engines, with the reason. So is a creation,
   and a machine busy with a compaction, a revert or a delete.
3. **One job.** `grow-disk` does the host's part. While it runs, the machine takes no start, clone, snapshot, revert,
   compaction, delete or setting change, and `vm info` names the job. It needs the growth plus what the host writes of
   the volume's space for important use, as a new disk does, after one wait for the trash, and the free space a
   machine needs to run.
4. **The image** grows in place with `ftruncate`, synced with `F_FULLFSYNC`, or `fsync` on a volume without it. ASIF
   images will grow with `DiskImage.truncate(blockCount:)` when they come. `config.json` is written first and put back
   on a failure or a cancel. Every start takes the image's size: it drops a growth the image never got and asks the
   guest for an image that grew, so an interrupted growth is either done or never happened.
5. **macOS' recovery container moves on the host.** `osmatesd` reads the GPT and takes only a disk whose last
   partition is a recovery container of at most 16 GiB, with the system container before it and only free space
   between. A system container last grows without a move. It refuses anything else, and a library volume that cannot
   clone files, before the disk changes. In a clone of the image, `.disk.img.growing`, it grows the file, checks the
   clone's table against the plan, clears the old backup GPT, copies the container's data runs from the end backwards
   to end at the new end with the same size and identifiers, clears what the copy left, writes the protective MBR and
   both GPTs for the new end, checks the data's SHA-256 and both tables, syncs, and swaps the clone in. A failure or a
   cancel leaves the disk as it was. Windows and Linux partitions stay the guest's.
6. **The guest grows its system volume at its next start.** The worker asks the guest agent's `disk/grow` once the
   agent answers, after the clock is set, and again after a sign-in while the guest says not yet. It keeps one call in
   flight, with 10 minutes on the guest's clock, and asks no more in the run after any other answer. The agent runs one
   growth at a time; a second call answers not yet.
   - Linux waits for cloud-init, at most 2 minutes, then runs `growpart` and `resize2fs`, `xfs_growfs` or
     `btrfs filesystem resize max /` unless the volume already fills the disk. Its tools come from `/usr/sbin`,
     `/sbin`, `/usr/bin` and `/bin`, with a clean environment.
   - macOS runs `diskutil apfs resizeContainer <container> 0` on the boot volume's container, read from
     `diskutil info -plist /` through `plutil`. Without the agent the growth waits, and `vm info` and the pane give the
     command to run in the guest.
   - Windows extends C: when free space follows it. When WinRE follows it, the agent runs KB5028997's steps one at a
     time, as LocalSystem, and records each in a journal in its own folder, which only SYSTEM and Administrators
     write: `reagentc /disable` if WinRE was on, then `diskpart` deletes the partition, extends C: by all but WinRE's
     size and a MiB on each side, and makes the partition again a MiB after C:'s end, by its offset, with WinRE's size,
     type and attributes, then `reagentc /enable` if it was on. A run cut at any step goes on from there at the next
     try; a journal of another disk is dropped. A step that leaves the disk as it was ends the try as a tool's failure
     rather than running again.
   - A root on device-mapper or a loop device, a file system other than ext2 to ext4, xfs and btrfs, a C: on more than
     one disk or on a disk without a GPT, a partition after the system partition other than WinRE, or a missing tool
     is refused with the reason before anything runs. A tool that fails is tried again at the next start, three times
     in all, and so is an agent that answers with an error. An agent that does not answer is asked again at the next
     start.
   - Every decision comes from an exit code, an IOCTL, sysfs or a plist. The only text read is the
     `\\?\GLOBALROOT\device\harddiskN\partitionM` path of `reagentc /info`, which is not localized.
7. **The result is checked on absolute values.** A growth counts once the guest sees the expected size, less than
   16 MiB after the system partition is held by no partition, and the volume is at least 9/10 of its partition. So it
   holds whoever grew the volume, cloud-init or the agent, and in however many calls.
8. **A growth the guest has yet to make is recorded** in `config.json` with the size it is for, its last problem and
   its failures. `vm info` and the Storage pane show it and why, and `vm events` says when the guest's volume grew. A
   snapshot records it, and a revert and a clone of a snapshot take the snapshot's, with the snapshot's disk size.
   Asking for the disk's own size starts it over.
9. **Agents** need the operation `grow_disk`, in scope `lifecycle` and the operator profile. It takes the machine's
   lease, so a session's snapshot comes first and Undo gives the old disk back with its size.
10. **The guest is untrusted.** The GPT parser bounds every field (512- or 4096-byte blocks, a header of 92 bytes to a
    block, 1 to 1024 entries of 128 to 4096 bytes in powers of two, the array before the first usable block, the backup
    header and its array after the last usable one, both CRC32s), and refuses partitions outside the usable range or
    overlapping, and a recovery container over 16 GiB. The move hashes the container before it writes anything, and
    writes only ranges the plan computed inside the image, past every partition but the moved one. The agent's reply
    is numbers for the check and a reason shown as the guest's words, at most 512 characters with control characters
    removed.
11. **Built on main.** The design was written while FX-37, UI-04/05 and SF-01 to SF-04 were in flight:
    - `checkRoom` takes the `needing` amount beside its purpose, and the free space check of FX-37 applies too.
    - The store throws the domain's `DiskLayoutProblem`, which the library maps to `diskLayoutNotGrowable` or
      `diskGrowthNeedsClones`, rather than a storage error of its own.
    - A cancel is the task's, through `withTaskCancellationHandler`, rather than an `isCancelled` argument.
    - `diskGrowthStarted` and `diskGrowthEnded` say when the job holds the machine, as a compaction's events do, and
      `partitionGrowthWaits` is apart from `partitionGrowthFailed`.
    - The pane lives in `OSMates/MachineSettings/` with the other panes, asks through the app's sheet as the other
      confirmations do, and says the room the Mac has rather than the volume's name, which `DiskUsage` does not carry.
      The settings model hands the pane every `MachineInfo` it reloads, which it does on each event of the machine.
    - The Windows steps size WinRE's new partition from the journal and keep its own attributes, rather than a fixed
      value, and leave a MiB on each side of it. The partition is made at an offset, as `diskpart` otherwise takes the
      largest free extent of the disk, which need not follow C:.
12. **BitLocker stays Windows'.** Group run 3 read C:'s protection once, right after the growth, and found it not On.
    The probe in the evidence, on a C: encrypted as the suite's `bitlocker` step does it (used space only, a TPM
    protector on PCR 7 and 11), grown by 8 GiB:
    - Before: On, FullyEncrypted, 100%, also after a restart.
    - Right after the growth, 18 s after the boot: Off, EncryptionSuspended, 88%, the old C:'s share of the new;
      `manage-bde` said "Encryption Paused" and "Protection Off", the TPM protector stayed, `GetSuspendCount` answered
      ERROR_NOT_SUPPORTED, which Microsoft documents for a volume whose protection is not suspended, and no event said
      protection was suspended, only `reagentc /enable`'s 840 and 900. WinRE was enabled on its new partition at the
      disk's end.
    - 46 s after the growth, in the same boot, BitLocker encrypted the space C: gained (System events 24646, 24583
      and 24648, 0.04 s apart) and said On, FullyEncrypted, 100%, until the stop.
    - After a restart and after a second one: On, FullyEncrypted, 100%, WinRE enabled, no recovery key asked, no new
      BitLocker event.

    So Windows does not suspend protection for the growth or WinRE's new entry; it finishes the conversion by itself.
    The agent has no BitLocker code. Should a later Windows leave protection suspended after a restart, the agent is to
    resume it after `reagentc /enable`, and only when it was on before the growth; the probe never saw that.
    `disk-grow` waits up to 5 minutes for On and 100% in the boot of the growth, logging the time since it saw the
    growth's event, `Get-BitLockerVolume` and `manage-bde -status C:`, and reads it again after the restart.

## Consequences

- One command gives a bigger system volume on all three systems, at the machine's next start.
- A machine stops to grow. An agent that needs room stops it, grows it and starts it.
- Windows' recovery partition is deleted and made again during a growth. Until the steps finish, WinRE is off, and the
  reason says so, with `reagentc /enable` to put it back on C:.
- On a BitLocker-encrypted C:, protection reads Off and the volume EncryptionSuspended for about a minute after a
  growth, until Windows has encrypted the space C: gained.
- A macOS growth writes the recovery container's data on the host, a few GB, and needs that room. A macOS guest without
  the agent keeps the space unused until the agent is installed or someone runs the command.
- A disk that shares its data with a snapshot may pay ADR-0053's split in the job instead of at its next start.
- An ASIF macOS disk needs a block path for the move, which DiskImageKit lacks. ST-03 decides with that in view.
- A root on LVM, as some images other than the catalog's have, is refused; LX-01's images may meet it.

## Not taken

- Shrinking: the guest's file system would have to shrink first, which the host cannot see or check.
- Growing a running machine on the engine with NVM Express' notice: hardware changes only while the machine is off,
  Windows' handling of the notice is not documented, and Windows might see the size only after a restart anyway.
- A growth as a setting change: a setting change is one request, while a growth can take minutes and can be cancelled.
- Moving WinRE on the host as macOS' container is moved: Microsoft documents deleting it and making it again with
  `reagentc`, which keeps Windows' own record of it right.
- Deleting WinRE or macOS' recovery container to get the space: Microsoft keeps WinRE apart to boot a
  BitLocker-encrypted Windows, and macOS would lose its recovery.
- Leaving Linux to cloud-init alone: it grows `/` at every boot on OSMates' machines, since the seed is attached every
  time, but nothing would check it, and an image without its modules would never grow. The agent's step adds the check
  and the fallback.
- Mounting the image on the host with `hdiutil` to move the container: the Mac would mount the guest's volumes.
- A script the host runs in the guest instead of an agent method: the method returns typed results that tests check.
- `Resume-BitLocker` from the agent after each growth: Windows did not suspend protection, and ended the conversion by
  itself.
