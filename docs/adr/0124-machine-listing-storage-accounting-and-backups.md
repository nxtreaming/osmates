---
status: proposed
date: 2026-10-30
---

# ADR-0124: A listing opens no disk, space is counted as du counts it, and machine bundles stay out of backups

## Context

On macOS 27.0.1, a running Virtualization.framework machine's read-write disk image refused other processes' `flock`,
shared or exclusive, and a POSIX read lock, with EAGAIN; the framework's documentation says nothing about such a lock.
With an exclusive `flock` held on an image, `diskutil image info` fails with EAGAIN, so a tool that sizes disks that way
fails for as long as the machine runs, and a listing that lets that failure end it lists nothing. OSMates' disks are RAW
today and its listings read sizes with `stat`, so none fails; no rule or test kept it that way, and future disk format support may bring
ASIF, whose file length is not the disk's size.

People on small Macs cannot tell what machines take. [ADR-0075](0075-disks-give-freed-blocks-back.md) showed a library
machine's disk size and what its image takes in the library, `vm info` and `vm_info`. `vm list` and snapshots show
nothing, and nothing counts the rest of a bundle: snapshots, saved memory, firmware, TPM state, a workspace's baseline.
Time Machine backs up `~/Library/Application Support`, where the library is, so each backup copies disks that change
while their machines run.

A throwaway clone, and other work cut short, can outlive what made it. `osmatesd` deletes a stopped ephemeral machine
at its next start ([ADR-0033](0033-clones-and-runs.md) point 5), but:

- a clone cut short leaves its staging bundle, `.<identifier>.creating`, without `creation.json`, which no listing
  shows and nothing removes;
- a snapshot, or a clone of a running machine, cut short leaves `snapshots/.<uuid>.creating` in its machine's bundle,
  which listings hide;
- a worker that ends mid-suspend leaves `.suspended.saving`, the machine's memory, until its next suspend;
- a machine whose owner exited while `osmatesd` was away runs on when its worker rejoins after the new `osmatesd`
  looked at the owner, or when a worker of another build runs it: the delete is refused while the worker holds the
  bundle, and nothing looks again;
- a throwaway run's clone has no owner, so a run cut by `osmatesd`'s end leaves its clone running.

## Decision

1. **A listing opens no disk.** The library's listing, `vm list`, `vm_list`, `vm info`, `vm_info`, `snapshot list`,
   `vm_snapshots` and the app's windows read `config.json`, each snapshot's `manifest.json`, `stat`, `getattrlist(2)`
   and directory entries. None of them opens a disk image, saved memory or TPM state, or runs `diskutil`, `hdiutil` or
   DiskImageKit, but for point 3's layout count: `vm info`, `vm_info` and the library's detail start it in a task of its
   own, off the request's path, and it opens the `disk.img` of a machine no worker of any build holds, read-only and
   without a lock. The only lock any of them takes is the shared, non-blocking check of a bundle's `worker.lock`: for a
   worker of another build ([ADR-0093](0093-daemon-updates-restore-running-machines.md) point
   14), and, off the request's path, before `vm info` counts a layout (point 3). It never waits for the lock, reads a
   holder's JSON for up to a second while the holder writes it, and never touches a disk.
2. **A disk's size is never read from inside its image.** The size a guest sees is the configuration's `diskSize`,
   written before the image grows ([ADR-0088](0088-growing-machine-disks-and-guest-volumes.md)),
   and a snapshot's is its manifest's `hardware.diskSize`. `st_size` is that size only for RAW; a disk format whose
   file length differs keeps these sources.
3. **A layout is counted only while nothing runs the machine.** `vm info` starts the count of a disk's pieces
   ([ADR-0053](0053-disk-image-cloning-and-compaction.md)) only when no worker of any build holds the machine, not
   only when this `osmatesd` runs none, and checks it in the count's own task.
4. **One machine's failure stays in its row.** A bundle whose space cannot be read is listed without it; an unreadable
   configuration is skipped and logged, as before.
5. **What a machine and a snapshot take.** A library machine's bundle and each snapshot in it are counted over every
   entry of the folder, walked with fts(3) without following symbolic links, a file with several hard links once, an
   entry that goes during the walk skipped. Allocated is `st_blocks` times 512, as `du` counts. Logical is the sum of
   `st_size`, which `du -A` rounds up to 512 bytes per entry. A snapshot's part is its own folder; the bundle's figure
   includes it.
   - `vm info`, `vm_info` and the library's detail show the disk's size, what the disk image takes (ADR-0075), what the
     bundle takes and the snapshots' part of it. `snapshot list`, `vm_snapshots` and the Snapshots window give each
     snapshot's disk size and what its files take. `vm list` gives the disk's size, what the bundle takes and the
     snapshots' part. JSON and structured content carry the bytes; text in the command line and MCP uses GiB, `frees
     about` included, and the app uses the sizes Finder shows.
   - Blocks a snapshot or a clone shares with the disk count in each file that holds them, as Finder and `du` count
     them. What deleting a snapshot frees stays ADR-0079's figure, where it already is; `vm_snapshots` says that a
     snapshot's files count shared blocks.
   - A listing and a description count only when asked (`includingSpace`), as ADR-0079 point 9 asks for what deleting
     frees. `vm list`, `vm info`, `vm_info` and the library's detail ask, the detail not on its 5-second poll; the
     app's listing, `vm_list` and every other caller do not. A snapshot listing counts each snapshot's folder.
6. **Bundles stay out of backups.** While backups are off, `osmatesd` sets `NSURLIsExcludedFromBackupKey` on each
   creation's and clone's staging bundle as it makes it, so the bundle enters the library with it, and on every bundle
   at each start, since the key's documentation says operations on documents can clear it. This is the item exclusion
   `tmutil addexclusion` makes without `-p`: it follows the bundle when it moves, stays on a copy, and `tmutil
   isexcluded` reports it for the bundle and everything in it. Switching backups off sets it on every bundle; switching
   them on clears it on every bundle. A switch, the one at start included, waits for the switch before it and for the
   staging bundles under way, and a staging bundle for the switch under way, so that every bundle ends with the last
   setting. The library's trash is always out.
7. **The setting.** One setting, kept in `osmatesd`'s defaults as `BacksUpMachines`, off until the person turns it on:
   Settings > General > Backups, and `osmates backups include` and `exclude`; `osmates status` shows it.
   `ServiceStatus` carries it. Only the app and the person's command line may change it, and the audit trail records
   each change. No MCP tool.
8. **Leftovers at start.** Before the supervisor resumes, `osmatesd` moves into the library's trash what an earlier
   `osmatesd` or its workers left, born before this `osmatesd` started: each `.<identifier>.creating` folder without
   `creation.json`, each `snapshots/.<uuid>.creating` folder in a bundle, a bundle's `.suspended.saving` while no worker
   holds the bundle, and the copy a revert, a compaction or a growth left in a bundle (ADR-0053,
   [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md)). Only names that parse as ones
   OSMates makes. A creation's staging bundle with its record stays for Resume and Delete.
9. **Owners after a restart.** An owner that ends while no record of its machine exists is noted. When the machine's
   worker rejoins, that end is acted on once; when a worker of another build shows it, that worker is asked to shut it
   down, and an ephemeral machine goes once that worker lets it go. A throwaway run's clone is owned by the `osmatesd`
   that runs it, and its configuration marks it as a run's (`ownedByRun`); nothing watches that owner while it runs. A
   successor takes that owner's end as the run's end ([ADR-0085](0085-the-agents-pointer-and-taking-control.md) point
   15): a clone kept for the person stays so, and one they held when its `osmatesd` ended is kept for them while their
   hold outlives the restart, that is while the agent's session whose lease they paused still runs; either stays until
   nobody sees it. Otherwise it is stopped, its workspace's diff taken first
   ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md)), and deleted. Any other ephemeral machine whose owner
   ends is stopped with its workspace's diff taken, as before.
10. **What stays.** A machine that is not ephemeral; a creation with its record; an ephemeral machine whose workspace's
    diff is outstanding, or that the person holds; a running ephemeral machine with no owner; a half-saved suspension
    a worker holds; anything born after this `osmatesd` started; anything in the library with a name OSMates did not
    make; anything outside the library.
11. **Other volumes.** Each rule holds for a bundle wherever it is. A library on another volume
    applies the setting when a bundle joins it or its volume comes back, keeps the attribute when it moves a bundle,
    and takes up leftovers on each of its volumes at start.

## Consequences

- Listing and describing machines works while Virtualization.framework holds their disks, whatever the disk format.
- `tmutil isexcluded` on a machine's bundle prints `[Excluded]` by default. Backups made earlier keep their copies.
  An exclusion decides what a backup copies; it does not free blocks that APFS snapshots of the volume, Time
  Machine's local ones among them, still hold.
- A person who turns backups on gets each machine's whole bundle in each backup: its disk, snapshots and saved memory,
  as they change, and a running machine's disk as it was mid-write. An exclusion they set on one bundle by hand stays
  until they switch backups on.
- The figures add up as `du` adds them: a machine and its clones and snapshots count shared blocks more than once.
  Deleting a snapshot frees what the Snapshots window and `snapshot list` say, not its whole figure.
- A description that asks for space walks the bundle, so a machine whose workspace holds many files takes longer to
  describe in `vm info`, `vm_info` and the library's detail.
- A run cut by `osmatesd`'s end no longer leaves its clone running; a clone the person has stays until they let it go.
- A switch of the setting waits for clones and creations staging their bundles, for as long as a clone's copy takes.

## Alternatives

- Excluding the library's folder: a bundle moved out of it, through a library move or in Finder, would be backed up.
- A fixed-path or volume exclusion: `tmutil` documents both as needing root and Full Disk Access.
- `CSBackupSetItemExcluded`: the same item exclusion through CoreServices; the recordings already use the URL key
  ([ADR-0101](0101-recording-and-exporting-agent-sessions.md)).
- Setting the exclusion on every bundle at each start whatever the setting: with backups on, it would clear an
  exclusion the person set on one bundle.
- One figure that counts shared blocks once: no API gives it for a set of files, and `ATTR_CMNEXT_PRIVATESIZE`, the
  private part of each file, is too slow for a listing (ADR-0079 point 9).
- Reading a disk's size through DiskImageKit while its machine is stopped, and keeping it: the configuration has it.
- A mark set at the end of the supervisor's resume, for rejoins after it: resume returns early when nothing is
  ephemeral, and a rejoin can come between its look and the mark.
- Holding requests until the start's sweep ends: the birth-time bound needs no ordering at start.
- Stopping running ephemeral machines with no owner at start: a person or an agent may be using them.
- Marking the run on the owner's process identity: sessions, leases, the person's grants and snapshots' session marks
  share that type, and a new field would make an owner unequal to the process `ProcessMonitor` reads.

## Disk format results

`IntegrationTests.DiskFormats` has not run yet. Each row comes from the CSV it writes. Given back is what the image took
after the guest wrote 4 GiB, less what it took after the delete and the trim; the day's growth is what it took after
the loop, less what it took at the start.

| System | Format | Given back of 4 GiB | Trim | Day's growth | In order (MB/s) | Random (4 KiB a second) | Forced stops | macOS |
|---|---|---|---|---|---|---|---|---|
| Debian 13 | RAW | | fstrim | | | | | |
| Debian 13 | ASIF | | fstrim | | | | | |
| macOS | RAW | | restart | | | | | |
| macOS | ASIF | | restart | | | | | |

## Amendments

- Amends points 5 to 7 of [ADR-0033](0033-clones-and-runs.md): an owner that ended while `osmatesd` was away
  stops its machine once its worker rejoins or a worker of another build shows it, and a throwaway run's clone
  is owned by the `osmatesd` that runs it.

- Amends point 15 of [ADR-0085](0085-the-agents-pointer-and-taking-control.md): a run's clone the person held
  when its `osmatesd` ended is kept for them while their hold outlives the restart.

- Adds to the leftovers [ADR-0053](0053-disk-image-cloning-and-compaction.md) takes up at `osmatesd`'s
  start, takes up its copies only when born before that start, and counts a disk's layout only while no worker
  of any build holds its machine.

- Amends point 14 of [ADR-0093](0093-daemon-updates-restore-running-machines.md):
  `osmatesd` also sends `end(.shutDown)` to a worker of another build that runs a machine whose owner ended
  while `osmatesd` was away, and deletes such an ephemeral machine once that worker lets it go.

- Amends point 6 of [ADR-0075](0075-disks-give-freed-blocks-back.md): `vm list`, the bundle and each snapshot
  get sizes.

- Amends point 9 of [ADR-0079](0079-snapshots-and-machine-settings.md): `vm_snapshots` gives what each
  snapshot's files take, still not what deleting it frees, and `snapshot list` gives what deleting frees in
  GiB.

- [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md):
  Point 6 has a note of 2026-11-03: on macOS 27.0.1 the key's setter, `CSBackupSetItemExcluded`, writes the
  attribute before it returns and again from a queue of the process through `MDItemSetAttribute` and
  `MDItemRemoveAttribute`. A folder switched on and off within milliseconds can show the first value again,
  for a few milliseconds in `FileMachineStoreTests` and for about 10 seconds for a folder alone, before the
  last one; a bundle ends with the last setting once `osmatesd` outlives that second write. If `osmatesd` ends
  within it, a bundle switched just before can keep the earlier setting: with backups off until the next
  start, with them on until the next switch. `putsBundlesBackInBackups` and `keepsTheTrashOutOfBackups` read a
  folder switched back at each change of its attributes until it shows the last setting.

- Amended by
  [ADR-0147](0147-importing-machines-and-exporting-disks.md)
  on 2026-11-03: the start's sweep also takes an export's clone, `.export-<job>.img`, left between its clone
  and its unlink, and `vm info` lists each disk an import brought with what it takes.

- The library's figures are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): the detail's sizes are Overview > Storage (Disk, and Total on This Mac with a help tag on
  shared blocks) and the Info inspector's Disk; the Snapshots window's are the Snapshots view's Size column
  and inspector, which says what deleting the snapshot frees.

- Points 6 and 8 are amended by [ADR-0159](0159-machine-libraries-on-any-volume.md) on 2026-11-09: the switch and the start's sweep cover every attached library,
  a library that comes back gets both at the listing that finds it, and a move carries the bundle's exclusion and
  then takes the current setting.

- Point 2 is amended on 2026-11-10, pending the numbers in Disk format results: machine disks stay RAW, and each
  system's format follows this rule once `IntegrationTests.DiskFormats` has run on it.
  - Windows stays RAW: the engine reads and writes its disks with `pread` and `pwrite`, and DiskImageKit has no block
    I/O.
  - A Linux or macOS machine on Virtualization.framework gets ASIF only if, against RAW on the same system, ASIF:
    gives back at least 90% of what RAW gives back after the guest deletes 4 GiB and trims (fstrim on Linux, a
    restart on macOS, whose APFS trims its free space as it mounts); grows by no more than RAW plus 1 GiB over the
    day's loop; and writes at least 90% as fast, in order and at random. `IntegrationTests.ForcedStops` must also
    pass on it with `OSMATES_DISK_FORMAT=asif`.
  - Any other result keeps that system on RAW. A report says ASIF keeps what a macOS guest frees; a macOS row that
    shows it keeps macOS on RAW.
  - What ASIF would bring, an image whose length is what it takes when copied off APFS and a base DiskImageKit can
    stack layers on, counts only once all of these hold.
  - The ADR that switches a system also gives ASIF what RAW has today: a macOS disk's growth moves its recovery
    container on the host and needs block I/O (ADR-0088 point 5), a growth truncates with
    `DiskImage.truncate(blockCount:)`, and compaction, layout counts (ADR-0053) and exports (ADR-0147) read RAW.
    Sizes already come from the configuration (point 2).
  - `TestASIFRootDisks`, a Debug worker's default of machine identifiers to an image's path, attaches that image in
    place of the machine's root disk, `cached` with `.full` synchronization, through
    `VZDiskImageStorageDeviceAttachment(diskImage:)`; Release builds have none. The suites write the RAW's data
    ranges into a blank ASIF attached without mounting: on 2026-11-10 `diskutil image create from --format ASIF`
    turned a sparse 1 GiB RAW holding 4 MiB into an ASIF that took 1 GiB.

Tests: `IntegrationTests.LibrarySpace`, `IntegrationTests.Leftovers`, `BackupsUITests`, `FileMachineStoreTests`, `OverviewWordsTests`, `SnapshotWordsTests.deleteSaysWhatItFreesWhenKnown`, `BundleSpaceTests`, `BundleSpaceTests.countsAllocatedAsDuDoes`, `BundleSpaceTests.countsLogicalAsTheSumOfSizes`, `BundleSpaceTests.givesEachSnapshotItsPart`, `BundleSpaceTests.skipsAnEntryThatWentAway`, `BundleSpaceTests.aSnapshotThatWentMidWalkLeavesTheRestCounted`, `BundleSpaceTests.anUnreadableFolderLeavesNoFigure`, `BundleSpaceTests.aMissingFolderHasNoSpace`, `FileMachineStoreTests.describesAMachineWhoseDisksAreLockedExclusively`, `FileMachineStoreTests.keepsBundlesOutOfBackups`, `FileMachineStoreTests.putsBundlesBackInBackups`, `FileMachineStoreTests.aStagingBundleCarriesTheExclusionIntoTheLibrary`, `FileMachineStoreTests.followsAStagingBundleThatJoinedMeanwhile`, `FileMachineStoreTests.keepsTheTrashOutOfBackups`, `FileMachineStoreTests.reclaimsACloneCutBeforeItJoined`, `FileMachineStoreTests.reclaimsStagedSnapshotsLeftBehind`, `FileMachineStoreTests.reclaimsAHalfSavedSuspension`, `FileMachineStoreTests.keepsAHalfSavedSuspensionAWorkerHolds`, `FileMachineStoreTests.keepsACreationsStagingBundle`, `FileMachineStoreTests.leavesWhatOSMatesDidNotName`, `FileMachineStoreTests.leavesWhatThisOsmatesdStaged`, `DefaultsLibrarySettingsTests`, `MachineLibraryTests`, `MachineLibraryTests.stagesNewBundlesOutOfBackupsByDefault`, `MachineLibraryTests.stagesNewBundlesPlainOnceBackupsAreOn`, `MachineLibraryTests.appliesTheExclusionAtStartOnlyWhileOff`, `MachineLibraryTests.switchingOnIncludesEveryBundle`, `MachineLibraryTests.aSwitchThatFailsSaysSo`, `MachineLibraryTests.aSwitchWaitsForAStagingBundleUnderWay`, `MachineLibraryTests.stagingAndTheNextSwitchWaitForTheSwitchUnderWay`, `VirtualMachineSupervisorTests`, `VirtualMachineSupervisorTests.listsSpaceOnlyWhenAsked`, `VirtualMachineSupervisorTests.describesSpaceOnlyWhenAsked`, `VirtualMachineSupervisorTests.describesWhatTheBundleAndEachSnapshotTake`, `VirtualMachineSupervisorTests.oneUnreadableMachineLeavesTheListingWhole`, `VirtualMachineSupervisorTests.countsNoLayoutOfAMachineAnotherWorkerHolds`, `VirtualMachineSupervisorTests.stopsAnOwnedMachineWhoseOwnerEndedWhileOsmatesdWasAway`, `VirtualMachineSupervisorTests.asksAnOwnedMachineToStopOnce`, `VirtualMachineSupervisorTests.asksAnOwnedMachineWhoseOwnerEndedWhileOsmatesdWasAwayToStopOnce`, `VirtualMachineSupervisorTests.endsAnOwnedMachineAWorkerOfAnotherBuildHolds`, `VirtualMachineSupervisorTests.endsARunsCloneLeftByItsOsmatesd`, `VirtualMachineSupervisorTests.keepsARunsCloneThePersonKeptAcrossARestart`, `VirtualMachineSupervisorTests.keepsARunsCloneThePersonHeldWhenItsOsmatesdEnded`, `VirtualMachineSupervisorTests.endsARunsCloneWhoseHoldWentWithItsAgent`, `VirtualMachineSupervisorTests.stopsASessionBoundCloneAsBefore`, `FileMachineStoreTests.listsMachinesByNameAndSkipsUnreadableBundles`, `DisposableRunQueueTests.aRunsCloneIsOwnedByOsmatesd`, `AgentGateTests.refusesChangingBackups`, `PeerRoleTests.anAgentCannotChangeBackups`, `DaemonRequestAuditTests.recordsAChangeOfBackups`, `MessageEnvelopeTests.roundTripsBackupsAndSpace`, `VirtualMachineToolboxDiskTests`, `VirtualMachineToolboxDiskTests.saysWhatTheBundleAndEachSnapshotTake`, `VirtualMachineToolboxDiskTests.saysARunsCloneGoesWithItsRun`, `VirtualMachineToolboxSnapshotTests.snapshotsSayWhatEachSnapshotsFilesTake`, `LibraryModelTests`, `LibraryModelTests.turnsBackupsOnThroughOsmatesd`, `LibraryModelTests.saysWhyBackupsDidNotChange`, `LibraryModelTests.refreshesTheBackupSettingWhenSettingsShows`, `LibraryModelTests.asksSpaceOnlyOutsideThePoll`, `LibraryModelTests.thePollLeavesTheSpaceRequestToAnswer`, `SnapshotsModelTests.aRowSaysWhatItsFilesTake`, `IntegrationTests.DiskFormats`, `IntegrationTests.ForcedStops`, `VirtualMachineRootDiskImageTests`.
