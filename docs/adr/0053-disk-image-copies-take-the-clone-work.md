# ADR-0053: A disk image's copy pays APFS's clone work, deletes leave in the background, and a fragmented image can be compacted

- Status: accepted. Amends [ADR-0013](0013-live-snapshots.md) points 1 and 4 and
  [ADR-0029](0029-hypervisor-snapshots.md) point 2: holds clone only, and the copy gets its own data inside them; a
  revert swaps the disk. Amends [ADR-0033](0033-clones-and-runs.md) points 2 and 5: a running clone's copy pays in the
  hold, and deleted clones leave in the background, each once its worker has ended. Amends
  [ADR-0046](0046-hypervisor-disk-io.md) points 9 and 10: the snapshot hold stops the guest's counter. Amends
  [ADR-0048](0048-the-machine-window.md) point 15 and [ADR-0049](0049-shut-down-through-the-guest-agent.md) point 4: a
  stop during a snapshot gives the guest its grace after it. Amends the first two consequences of
  [ADR-0052](0052-nvme-resets-without-waiting-for-the-host.md), whose controller rides out what is left. Adds eight
  steps and a need for a fragmented disk to point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md), has its
  revert delete its snapshot, and gives its point 8 and consequences the reasons that remain. Records a grey area under
  [ADR-0002](0002-public-apis-only.md). Fixes roadmap FX-21. Point 5 is amended by [ADR-0056](0056-ssh.md): a delete
  removes the bundle's `ssh/`, the machine's SSH key and pinned host keys, at once, before the bundle goes to the
  trash. Point 5 is extended by [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md) to creations: their staged
  files go once their worker has exited. [ADR-0075](0075-disks-give-freed-blocks-back.md) shows its `DiskUsage` in
  `vm info`'s text and the library.
  [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md) grows a macOS disk in a copy that is
  swapped in, as a compaction is, and its `grow-disk` job refuses and is refused as a compaction is.
  After group run 2, roadmap FX-40 has `IntegrationTests.CloudImages` boot a copy beside its writing Debian machine
  only with `OSMATES_TWO_GUESTS=1`, so a default run no longer holds that boot to point 10's 10 seconds on
  Virtualization.framework. `disk-clone-boot` and `disk-desktop-run` still do on the engine in every Windows run: they
  are the exception [ADR-0055](0055-windows-suite-on-a-base-install.md) point 11 names for the Windows suite, while
  outside it a check that needs two guests at once runs only on request.
  Its leftovers at start and its layout count are amended by
  [ADR-0124](0124-a-listing-opens-no-disk-space-is-counted-as-du-counts-it-and-machine-bundles-stay-out-of-backups.md):
  a start also takes up a cut clone's staging bundle, staged snapshots and a half-saved suspension, takes up a revert's,
  a compaction's or a growth's copy only when born before that start, and no layout is counted while a worker of any
  build holds the machine.
  Amended by
  [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
  on 2026-11-03: compaction stays with the root disk; an export clones a disk in its bundle, opens and unlinks the
  clone, and copies it without the machine's turn.
- Date: 2026-10-14
- Evidence: `DiskImageFileTests`, `FileMachineStoreTests`; `LibraryTrashTests`, `MachineHoldsTests`, `PausedTimeTests`
  and `DiskImageCopierTests`, also under Thread Sanitizer with `NVMeTests` and `BlockStorageTests`;
  `NVMeTests.letsGoOfItsImageWhenClosed`, `VirtualMachineRunnerTests` (the snapshot and shutdown tests among them),
  `VirtualMachineRunnerDisplayTests.asksForTheWindowsSizeOnceASnapshotEnds`, `VirtualMachineSupervisorTests` (a revert
  and a compaction refuse each other; a deleted machine, throwaway or not, goes once its worker has ended and takes no
  other work meanwhile), `MachineLibraryTests`, `JobQueueTests`, `VirtualMachineToolboxDiskTests`, `DiskUsageTests`,
  `LibraryModelTests` (the fragmented disk shows once its count lands; the alert's room left after the copy);
  `IntegrationTests.HostStorage` (at the Windows suite's density too: the copy's sync after its split, the source's long
  syncs after the hold and while the trash removes the copy coming with a file's that shares nothing, and that file's in
  the trash no longer than in the minute before the hold),
  `IntegrationTests.HypervisorEngine.separatesASharedDiskBeforeTheGuestRuns` (the split is logged before the guest's
  first I/O queue), the steps `disk-fragment` to `disk-compact` of `IntegrationTests.Windows.checksWindows` (the guest's
  counter stands still for each logged hold and runs with the host's otherwise;
  `WindowsSuitePlanTests.listsTheDiskSteps` for their order, needs and bounds, `DiskStepBoundsTests` for their windows)
  and `IntegrationTests.CloudImages` (a clone of the stopped machine splits at its first start) with fragmented disks,
  each step's writes within point 10's bounds, and compaction; `IntegrationTests.Snapshots.snapshotsAPausedMachine` and
  the Windows step `pause` (a paused machine's snapshot outside its hold). On 2026-10-14 on the development machine, a
  sparse 1 GiB image given 100,000 random 4 KiB writes, in 113,001 extents: the copier's clone gave the copy its own
  data in 0.66 seconds and the source's next write took 6 microseconds; a clone of it separated in 0.71 seconds, and the
  source's next write took 9 microseconds; the trash took the split copy away in 0.3 milliseconds and removed it in the
  background in 0.7 seconds. On a clone of a Windows disk, running a WriteThrough load beside 12 busy loops at nice 20
  on the host: without an activity every worker thread was at priority 4 after about 90 seconds and the guest's writes
  took up to 11.8 seconds; with a user-initiated one they were at 20 with as little CPU; with it latency-critical too
  they stayed at 31 for 180 and 270 seconds and the longest write took 394 and 129 milliseconds. On a clone of that disk
  in 295,835 extents with the same load and loops, 5 running clones started, stopped and deleted, 3 `osmates run
  --desktop` and 3 snapshots and their deletes held it 1.6 to 3.3 seconds each. The longest writes after them were 92 to
  262, 225 to 1,003, 78 to 387 and 47 to 451 milliseconds, with no storage event and no new boot, and the trash removed
  each 52 GB snapshot in 2.6 to 3.7 seconds. In `IntegrationTests.Windows` on a disk in 814,110 extents the longest
  writes were 664 milliseconds across a snapshot held 11.8 seconds, 49 across its deletion, and 1,098 and 2,289 across a
  running clone's copy, boot and deletion and across a desktop run. Repeated by hand at 670,352 extents, writes of 1.1
  and 5.3 seconds came 8 and 15 seconds after the clone's and the run's holds ended, while the copies' guests booted.
  With windows through each step's checks, two rounds on a clone of windev's disk (295,835 extents, load 9 to 15) gave
  17 and 33 milliseconds across snapshots, 108 and 26 across running clones' copies, 107 and 467 across their start and
  stop, 114 and 95 across their deletes, the trash's 4 and 7 seconds included, 560 and 1,408 across desktop runs, and
  461 and 383 across the snapshots' deletes, the trash's 11 and 18 seconds included; `IntegrationTests.CloudImages` gave
  16 to 273 milliseconds for every step on a Debian disk in 68,176 extents. On 2026-10-15, in `IntegrationTests.Windows`
  on a disk in 809,634 extents, windows through the checks of a snapshot held 10.3 seconds and of its deletion, the
  trash's 36.7 seconds included, held writes of 1.7 and 2.3 seconds while other builds ran on the Mac. On a clone of
  windev's disk fragmented as that suite does, in 968,026 extents, with each second's longest write placed on the
  guest's counter, three rounds gave 89 to 376 milliseconds from the mark through the load's next pass across snapshots
  held 15 to 20 seconds and 155 to 541 across their deletions, the trash's 46 to 71 seconds included; 4 of the 9 windows
  of 40 seconds or more beside them, with nothing of OSMates running, had writes of 1.1 to 1.5 seconds, while a host
  file's sync stalled 0.3 to 1.0 seconds. On the host, a file in 527,653 extents written 1 MiB at a time with
  `F_FULLFSYNC`: the copy's sync right after its split took 6 to 95 milliseconds, the writer's longest in the 5 seconds
  after the hold 32 to 191 with that sync in the hold or without it, and while one throttled unlink removed the split
  copy in 5 to 8 seconds 46 to 260; alone it reached 1.6 seconds while other builds ran. At 811,788 extents, in 4
  rounds, the copy's sync took 13 to 28 milliseconds after splits of 62 to 98 seconds, and each of the source's writes
  and syncs of 0.5 seconds or more, after the hold or before it, came with one of 0.42 to 0.65 seconds of a file that
  shares nothing. In `IntegrationTests.HostStorage` at 837,147 extents the copy's sync took 18 milliseconds after a
  split of 34 seconds; the source's longest write and sync after the hold, 1.4 seconds, came with 1.2 of the file that
  shares nothing, and while the trash removed the copy in 48 seconds they took at most 0.56 and 0.43.
  `IntegrationTests.CloudImages`, each step after its wait for a quiet host, gave 15 to 510 milliseconds on a Debian
  disk in 67,873 extents. On a clone of windev's disk fragmented as the suite does, in 971,771 extents, with its load
  running, an `osmates run --desktop` held writes to 560 milliseconds, and the deletion after it of a snapshot taken 15
  minutes before to 328, with the trash's 57.5 seconds. In two more runs, watched for the processes that held the copy's
  image, only its worker did until the machine stopped, and the trash removed the copy in 5.1 and 6.4 seconds. Later
  that day `IntegrationTests.Windows` from the ISO, on a disk in 798,674 extents, held writes to 688 milliseconds across
  a snapshot held 22.1 seconds, 160 across a running clone's copy held 16.6 seconds, 57 across the copy's deletion and
  the trash's 13.6 seconds, 140 across the snapshot's deletion and the trash's 20.8 seconds, and 3,785 and 475 across
  the copy's boot and a desktop run; compaction took the disk from 832,150 to 48,864 extents in 211 seconds, leaving 21
  GiB free. On 2026-10-16 the eight steps ran on a kept clone of the base, whose disk `disk-fragment` took from 170,320
  extents to 704,343. With the source's logs read inside the window, four windows held writes of 1.1 to 1.8 seconds,
  each before the step's operation began, while PowerShell read the logs for 22 to 50 seconds. With them read before the
  window, on the same machine at 666,664 extents, the longest writes were 317 milliseconds across a snapshot held 11.0
  seconds, 480 across a running clone's copy held 8.6 seconds, 750 across the copy's deletion and the trash's 30.5
  seconds, 308 across the snapshot's deletion and the trash's 30.3 seconds, and 259 and 307 across the copy's boot and a
  desktop run. Run alone, `disk-clone-delete` and `disk-snapshot-delete` fragmented the compacted disk, took their copy
  and snapshot first and held writes to 347 and 581 milliseconds; two more lone runs of `disk-snapshot-delete` held a
  write of 4.3 seconds during a trash of 214 seconds, at host load 3 to 5 with no other load found, and one of 1.5
  seconds during a trash of 95 seconds while other projects' tests and a virtual machine loaded the Mac. Compaction took
  the disk from 774,488 to 40,566 extents with 79 GB free before it and from 761,222 to 30,125 leaving 64 GiB, but from
  692,661 to 134,342, 5.2 a MiB, on a volume 92% full, and from 765,326 to 110,548, 4.0 a MiB, when it left 15 GiB free;
  a new file written in order just before took 0.84 a MiB. Later that day, on a new clone of the base fragmented to
  697,787 extents, while another project's virtual machine, Spotlight and other builds loaded the Mac, a file that
  shares nothing was written 1 MiB at a time with `F_FULLFSYNC` beside the guest, and a build used only for this timed
  the engine's writes and syncs of the image. Four runs of `disk-snapshot-delete` held writes of 704 and 674
  milliseconds across trashes of 35 and 42 seconds, 1.6 seconds across one of 47, with the other file's 0.8 at that
  moment, and 1.7 and 1.1 seconds across one of 270, while other programs read the disk, with the other file's 0.42 and
  0.60; the 1.7-second write waited on a sync of the image of 1.8 seconds. With the load running the image's syncs took
  a second or more 13 to 16 times a minute after the snapshot and before its deletion, 5 to 13 while the trash removed
  it, 12 with no snapshot, and 9 to 13 on the same disk compacted to 32,713 extents; the other file's took that long at
  most 4 times a minute. Writes of 1.0 to 2.6 seconds came before and after those trashes too, with the other file's
  under half as long. In the first of those runs `disk-clone-delete` came first: after its copy, taken 2 minutes after
  the machine started, it waited 5 minutes for a quiet load through writes of 0.5 to 5.3 seconds, with the other file's
  under 0.9, and it held writes to 1.4 seconds across the copy's deletion and the trash's 45 seconds. With the trash in
  a window of its own, also on 2026-10-16, `IntegrationTests.HostStorage`'s density test ran 3 times in a row at host
  load 6 to 16, beside another project's virtual machine, Spotlight and other builds, at 827,992 to 831,137 extents: the
  copy's sync took 8 to 18 milliseconds after splits of 29 to 99 seconds, and while the trash removed the copy in 52, 60
  and 420 seconds the source's longest write and sync took 239, 203 and 977 milliseconds and the other file's 389, 198
  and 936, against 279 to 642 in the minute before the hold. On a kept clone of the base fragmented to 706,676 extents,
  at load 4 to 12, the windows held writes to 445 milliseconds across a running clone's copy held 7.1 seconds, 156
  across the copy's deletion and 524 in its trash of 40 seconds, 698 across the snapshot's deletion and 453 in its trash
  of 42, 1,398 across the copy's boot, and 957 across a desktop run held 59.3 seconds and 1,106 in its trash of 123. A
  snapshot's window held writes of 1.0 to 1.2 seconds, all before its hold, which came 40 seconds after the mark: `vm
  logs` read the worker's holds in between, and the suite now reads them before it waits for a quiet load. Compaction
  took that disk from 776,419 to 40,419 extents in 98 seconds, leaving 55 GiB. Fragmented again to 668,241 extents, at
  load 3 to 5, each step began a second after its mark and the windows held writes to 21 milliseconds across a snapshot
  held 8.2 seconds, 7 across a running clone's copy held 11.3, 41 across the copy's boot, 11 across its deletion and 69
  in its trash of 31 seconds, 478 across a desktop run held 7.6 seconds and 754 in its trash of 17, and 47 across the
  snapshot's deletion and 15 in its trash of 15. `IntegrationTests.CloudImages` then gave 20 to 668 milliseconds in the
  steps' windows and 10 to 66 in the trashes' on a Debian disk in 64,288 extents, whose clones were deleted right after
  their stop, and its compaction took 79,597 extents to 1,684. From the ISO, a snapshot of the machine the person
  paused, on its disk just installed, took 13.9 seconds, 13.8 of them held and 13.7 splitting the copies; once the disk
  was compacted to 52,084 extents, 0.39 and 0.40 seconds, held 0.3 and 0.4. On a clone of the base, the step `pause`
  took its snapshot in 1.0 second, all of it held, and in 14.7 once `disk-fragment` had left 793,977 extents.

## Context

A snapshot, a clone and a throwaway run copy a running machine's disk image with `clonefile` inside a hold
(ADR-0013, ADR-0029, ADR-0033). The library copies stopped machines, snapshots and reverts the same way, and deletes
images when a machine, a snapshot or a run's clone goes. After such a clone a running Windows machine's disk stopped
for 5 to 26 seconds, and deleting a sibling clone on a host at load 28 to 230 stopped it for 9 to 29 seconds.
ADR-0052 makes the controller survive that for about 40 seconds. This ADR removes most of the cause.

Apple's APFS reference gives a file's data a data stream with a reference count, and each physical extent one too;
a clone shares them. `getattrlist(2)` documents the stream's clone-id ("useful for finding which files are pure
clones of each other") and a file's count of full clones. Apple's implementation keeps the original's encryption
state for a clone until the clone is modified, then makes a new one, which is "relatively expensive". Measured on
this Mac (macOS 27.0, APFS with FileVault, 81 to 92% full):

- After a clone both files have one clone-id. The first of them written gets a new one; the other keeps its own,
  and pays nothing afterwards. A write to the other file meanwhile waits. A copy deleted while it still shares the
  stream costs nothing.
- The split takes time that grows with the file's extents: 20 to 23 seconds for a copy of a Windows disk with
  295,835 extents at load 7 to 14 (one pair of runs 9 seconds), 30 to 77 microseconds per extent, against 6 to 15 for
  synthetic files.
- That Windows image is 19 data runs in 295,835 extents. Its pieces are blocks that copy-on-write moved after clones
  and snapshots, and allocation on a volume whose free space comes in pieces of about 1 MiB; holes play no part.
- Deleting a split sibling of it took 12 to 55 seconds. Over the whole delete, a file sharing its blocks and an
  unrelated file each saw a worst synced write of 0.27 to 0.68 seconds at the default I/O policy, 0.15 to 0.18 under
  `IOPOL_THROTTLE` and 0.72 to 0.93 under `PRIO_DARWIN_BG`, against 28 to 97 milliseconds before it. Deleting in
  `ftruncate` steps was no better and took up to 431 seconds. For a split copy of a file in 527,653 extents, steps of
  0.5 GiB took 16 to 25 seconds with the sharing writer's worst at 252 to 643 milliseconds, against 5 to 8 seconds
  and 46 to 260 for one unlink, both under `IOPOL_THROTTLE`. At 836,691 extents a throttled unlink of a split copy
  took 18 to 172 seconds, with an unrelated writer's worst at 370 to 923 milliseconds meanwhile, and in the 90 seconds
  after it that writer was no slower than with nothing deleted in 2 of 3 rounds. A file in 846,149 pieces that shares
  nothing is different: after its unlink returned, another file's 4 KiB writes with `fsync` ran at 40 to 400 a second
  for about a minute, against 20,000 before, while APFS freed its blocks.
- Copying the first 16 GiB of that image's data in 1 MiB units into a new file gave 1.38 extents per MiB, at 105 MiB
  a second. A clone of the copy split in 2.1 seconds, 0.13 seconds per GiB against 0.47 for the original, and was
  deleted in 2.6.
- A new file's pieces follow the volume's free space, not how it is written. 16 GiB written in order took 1.27 to 1.66
  extents per MiB, up to 2.1 in its last GiB, alike with a sync every 64 MiB, `F_NOCACHE` writes of 8 or 32 MiB, or
  `F_PREALLOCATE` with `F_ALLOCATECONTIG` before each write, which APFS refused above 1 to 4 MiB with 63 to 72 GB
  free. The whole Windows image, 50 GB of data, compacted with 71 GB free to 2.01 extents per MiB.
- A worker whose machine was started from the command line shows no window, and App Nap throttles it: under busy
  loops on the host its threads fell to priority 4 after about 90 seconds and the guest's writes took up to 11.8
  seconds, with no clone or snapshot. A user-initiated activity alone left them at priority 20, no better.
- Once the copy has its own stream, the two files still share their blocks. On a host clone of the Windows disk
  (277,156 extents), a load like a booting guest on the copy (8 threads of random 64 KiB reads, a quarter followed by
  a 4 to 64 KiB write, a sync every 100 ms) made 27,000 to 34,000 writes in 30 seconds, against 194,000 to 226,000 on
  an unrelated file in as many pieces: writing blocks the source shares costs the copy. Meanwhile the source's 1 MiB
  writes, each followed by `F_FULLFSYNC`, took at worst 0.34 to 0.90 seconds, against 1.3 to 1.5 beside the
  unrelated load and 0.5 to 1.0 alone. The time is in `F_FULLFSYNC`; `pwrite` stayed under 16 milliseconds.
- On a 4 GiB file in 239,011 extents the same comparison gave 0.19 to 0.54 seconds at the default I/O policy and 0.38
  to 4.0 with the copy's load under `IOPOL_THROTTLE`: the source's syncs wait behind a throttled writer. With no
  copy at all, the source's write and sync took up to 3.6 seconds while other programs used the Mac.
- Those stalls of the host reach a guest. On a clone of a Windows disk in 968,026 extents, with nothing of OSMates
  running beside its write-through load, 4 of 9 windows of 40 seconds or more had a write of 1.1 to 1.5 seconds while
  other builds ran. A copy's split leaves nothing for the next sync: the copy's `F_FULLFSYNC` right after splits of 3
  to 98 seconds took 6 to 141 milliseconds. The source's long syncs after a split come with an unrelated file's at the
  same moment, as they do with no split at all.
- A running guest's image syncs slower than a small file. With the Windows suite's load running on a busy Mac, the
  engine's `F_FULLFSYNC` of the image took a second or more 9 to 16 times a minute, at 760,000 extents and compacted to
  32,713, with a snapshot kept or none, and no more often while the trash removed the snapshot; a file that shares
  nothing, synced after each 1 MiB, took that long at most 4 times a minute. The guest's write-through writes waited on
  few of those syncs, inside the trash and outside it alike.
- A file unlinked while a process holds it is freed when that process closes it. In `IntegrationTests.Windows` a
  throwaway run's copy, in 826,836 extents, was deleted as its machine stopped, 0.1 seconds before its worker exited
  with the image still open: the trash logged 0.0 seconds, and APFS freed it at the worker's exit, at the default I/O
  policy and with nothing waiting for it. For two minutes after, the source's writes took a median of 55 milliseconds
  against 10 before, with stalls of 1.2 to 1.7 seconds, and the next delete, of a snapshot sharing the same blocks, took
  485 seconds under the throttle while writes stalled up to 2.5 seconds; another run had a stall of 2.3 seconds in the
  snapshot's deletion 42 seconds after such a run.
- Allocating whole 1 MiB units on a disk's first write kept synthetic images in few pieces, but after a snapshot it
  wrote 2,235 MiB of new blocks for 195 MiB of guest writes.
- `setiopolicy_np` with `IOPOL_SCOPE_THREAD` fails with EINVAL on a GCD worker thread, and works on a thread of its
  own. It takes that thread's QoS class away, which putting the old policy back does not return: the thread runs at
  the default CPU priority.
- Once the data is written back, on a sync or by itself within about 30 seconds, APFS fills with zeros a gap under
  16 MiB between two writes, and a file's end under 16 MiB after its last write; gaps and ends of 16 MiB or more stay
  holes, and so does a gap punched once the write after it is done.

macOS 27's DiskImageKit stacks ASIF overlay layers for Virtualization.framework, but a running machine's attachment
cannot take a new top layer, and an ASIF host file fragmented like RAW.

## Decision

1. **The copy pays in the hold.** Holds clone files with `COPYFILE_CLONE_FORCE`, then rewrite the copy's first
   4 KiB with its own bytes. The engine does it with every vCPU held, the TPM's command in flight done
   ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md) point 7) and the guest's counter stopped,
   Virtualization.framework inside its pause. Both do the work on a dispatch queue of their own, off the main thread
   and the cooperative pool. On a volume that cannot clone, the snapshot fails at once. The TPM's state folder keeps
   `COPYFILE_CLONE | COPYFILE_RECURSIVE`, which `COPYFILE_CLONE_FORCE` refuses for folders; its files are small.
2. **A shared image pays before its guest runs.** Before a machine starts, each engine rewrites the first 4 KiB of
   every writable disk whose count of full clones is above 1, and logs how long it took. This covers clones of stopped
   machines and snapshots, snapshots of stopped machines, reverts and cloud images; `osmatesd` copies with `clonefile`
   alone. A disk that cannot be separated is logged and left to pay on its first write, as before.
3. **Checked at run time.** The worker reads the source's count of full clones before the clone and after the split,
   and a separated disk's count after its split, and logs a fault, once a process, if the source's went up or the
   disk still shares its data.
4. **The guest's time.** The engine's snapshot hold stops the guest's counter as the holds for space and for the
   person do (ADR-0046 point 10, ADR-0048). Virtualization.framework counts the time a machine is paused, by the
   person or for a snapshot, and its agent's deadlines leave it out. After a snapshot of a running machine the runner
   has the agent set the guest's clock, sends no heartbeat during the snapshot, and a stop that comes meanwhile gives
   the guest its whole grace once the snapshot ends, unless the snapshot holds for more than 2 minutes; no snapshot
   starts once a stop has. A size the window asks for waits for the snapshot as it does for a pause. The window says
   Taking Snapshot after a second, and `vm info` says "Taking a snapshot." too.
5. **Deletes.** Files that still share their stream are unlinked at once. Bundles, snapshots, disk images and
   installation files leave through `.trash` in the library: renamed at once, removed one at a time on a thread of the
   trash's own, which sets `IOPOL_THROTTLE` once and so has no QoS class, and taken up again when `osmatesd` starts,
   with a revert's or a compaction's leftover copies. Each delete is logged with its size and length. A revert swaps
   the disk with `RENAME_SWAP` and trashes the old one. Small files on their own, the answer file and its password
   among them, are removed at once. The engine closes a machine's disk images before it reports the machine stopped,
   and on both engines a machine is deleted once its worker has ended, a throwaway clone at its stop and any other
   when asked, up to 10 seconds after its stop, so that the trash frees its files and not a worker's exit. A worker
   that keeps the stopped machine's window lets go of the machine then and stays, which a later delete does not wait
   for. While a delete waits, the machine cannot start, from that window or elsewhere, be cloned, snapshotted,
   reverted, compacted or deleted again, and it goes only if it is still stopped when the wait ends.
6. **Seeing it.** `osmatesd` counts each library disk's extents and its 1 MiB units with data after a stop, a clone, a
   revert and a compaction, and once for a stopped machine asked about before, off the request path; a throwaway run's
   clone is not counted, and a count that began before a revert, a compaction or a delete is dropped. An event says when
   a count lands, so the library shows it without another request. A disk of 20,000 extents or more and more than 4 per
   allocated MiB is fragmented: `vm info`, `vm_info` and the library say so and point to compaction. `vm info --json`
   carries the disk's size, allocated bytes, extents and units with data.
7. **Compaction.** `osmates vm compact` and the library's Compact Disk… rewrite a stopped machine's disk image: every
   1 MiB unit that holds data is copied in order, in writes of up to 8 MiB, into a new file, whose other units are
   punched back into holes as soon as the unit after them is written; it is synced and swapped in with `RENAME_SWAP`,
   and the old image goes to the trash. `osmatesd` checks first that the volume has room for those units and 1 GiB, the
   figure the library's alert gives too. The bundle, its identifiers, variables, TPM, snapshots and clones stay;
   snapshots and clones keep the old blocks. It runs as a job with progress and cancel; a cancelled or failed copy is
   unlinked at once. The copy is in as many pieces as a new file written on that volume, so a fuller volume leaves more:
   when less than 20 GiB would stay free after the copy, the alert and `vm compact` say before it starts that how few
   pieces it ends in depends on the free space and that the disk may stay fragmented, and the person can go ahead.
   A machine that is not stopped is refused with "Stop windev first: a disk is compacted only while its machine is
   stopped." A machine being compacted cannot start, be cloned, snapshotted, reverted, deleted or compacted again until
   the job ends, and a machine being reverted cannot either until the revert ends, since a compaction that read the disk
   before the revert would swap it back over the reverted one. The listing and `vm info` carry the job and events mark
   its start and end, so the library, `vm list` and `vm info` show it whoever started it. No MCP tool compacts;
   `vm_info` says how to with the CLI, and nothing compacts by itself.
8. **The worker stays awake.** While its machine runs, the worker holds a user-initiated, latency-critical activity,
   which keeps App Nap off it when its window is hidden. The Mac still sleeps when idle.
9. **Grey area.** The cost of the split and who pays it are measured, not documented. The canaries are
   `DiskImageFileTests`' clone-id checks, `IntegrationTests.HostStorage`'s timing and the worker's check of point 3;
   the fallback is ADR-0052's controller, which rides out a split the guest pays after all.
10. **The suites' bound.** On a disk fragmented on the host, while the guest writes, `IntegrationTests.Windows` and
    `IntegrationTests.CloudImages` start each step once the load has run 30 seconds with no write of half the step's
    bound, for up to 5 minutes, since the host's own stalls reach the guest with nothing of OSMates running. On Windows
    each is a named step of ADR-0055's table, from `disk-fragment` to `disk-compact`, between `disk` and `bitlocker`,
    and the table gives each step's bounds: each runs alone and again on the same machine, with a load of its own and
    the copy or snapshot it acts on taken first when an earlier step did not leave one, on a disk in more than 400,000
    extents, which the runner fragments first when it is not. A step's window runs from a mark just before it to its
    return and the load's next pass, on Debian the second after the return; the source's logs and the worker's holds are
    read before the wait for a quiet load, so the step starts about a second after its mark. What a hold or a delete up
    to its return causes stays under a second on the guest's clock: a snapshot, a running clone's copy, and a clone's or
    a snapshot's deletion. A copy's guest booting beside the machine, and a throwaway run, which boots one, get the 10
    seconds of the step on windev's clone, with 2 the target: that boot slows the whole Mac's syncs, shared blocks or
    not. A step that deletes has a second window, from there until the trash has removed what it left, which holds the
    guest to 10 seconds and logs its longest write: the trash runs for up to minutes, and under the load the image's own
    syncs take a second or more 9 to 16 times a minute with it or without it, so a second there measures the engine's
    flush of the image and the host, not the trash (roadmap FX-28). The trash's second is held on the host instead,
    where the writers' own syncs are short: at the suite's density `IntegrationTests.HostStorage` fails on a write and
    sync of the source of a second or more while the trash removes its split copy, unless a file that shares nothing
    stalled at the same moment, and fails when that file's longest there reaches a second and is longer than its longest
    in the minute before the hold. The Windows load logs each second's longest write with the guest's counter at its
    end, and the suite places a write it reports after the mark, the step's return, the load's next pass and the trash,
    and keeps the log.

Not taken:

- Whole 1 MiB units on the engine's first writes: the Windows image's pieces are not holes, and after a snapshot the
  units put up to 11 times the written bytes into new space the snapshot does not give back.
- Splitting in `osmatesd` after every copy: point 2 covers the same paths in one place, and leaves a copy deleted
  unused free to delete.
- Splitting the source instead of the copy, or after the hold: the same cost, and the source's writes wait for it.
- `F_PREALLOCATE`, `F_NOCACHE`, ASIF and DiskImageKit overlays, on the engine and for compaction; a disk of chunk
  files, a format every tool would follow, for a cost the frozen hold already keeps off the engine's guest; refusing
  live snapshots above an extent count, which costs up to a second before every hold.
- Deleting in `ftruncate` steps, or waiting until no machine runs: no better, and agents always run one.
- Syncing the copy inside the hold: its split leaves almost nothing to sync, and the source's writes after the hold
  were alike with it and without it.
- A lower I/O priority for a copy whose source runs: the source's syncs waited longer behind it.
- Compacting by itself in the background: it writes the image's whole data each time.

## Consequences

- A running machine no longer pays for a clone of its disk. The hold lasts as long as the split, which grows with the
  disk's pieces and the host's load: 1.4 to 4.6 seconds for a copy of a Windows disk in 334,613 pieces at host load
  16 to 19, 0.6 to 3.4 once compacted, and 9 to 23 seconds in the measurements above. The engine's guest does not see
  it; the window stands still with Taking Snapshot, and an agent's snapshot, clone or throwaway run waits that long.
  A snapshot of a machine the person paused waits for it too, so the checks that it skips the guest's flush
  (ADR-0048) leave the hold the worker logs out of their 10 seconds.
- A guest's write can still take seconds while a copy's guest boots beside it, which point 10 allows. Without the
  busy loops, one took 3.4 seconds during a desktop run, in a 4-second stall of the whole Mac while it compressed and
  paged out memory for the copy's 8 GiB; the other steps stayed under 0.45 seconds. The host measurements above tie
  such writes to the Mac's load, not to the blocks the copy and its source share.
- While a copy splits, other files on the volume sync slower too: a file that shares nothing took up to 1.2 seconds
  during splits of 62 to 98 seconds at 811,788 extents, against 0.65 before them. Other machines on the Mac see that
  during a hold; the held machine does not.
- A step waits up to 5 minutes for 30 quiet seconds and fails as the host's when none come. A stall of the host's own,
  or a long sync of the image's own, during a step's window of a second still fails it.
- While the trash removes what a delete left, the guest is held to 10 seconds, not 1. With no operation at all the
  guest's flushes wait 1 to 4.5 seconds on the engine's `F_FULLFSYNC` of a busy image, and a trash of 30 to 270
  seconds, longer when other programs' I/O holds it back, puts such waits in its window; roadmap FX-28 looks at the
  engine's flush. The trash's own second rests on `IntegrationTests.HostStorage`, which a stall the trash spread
  across the volume would fail, since a file that shares nothing is held to its own minute before the hold.
- Whether a Virtualization.framework pause stands the guest's counter still is not documented.
  `IntegrationTests.CloudImages` measures it and asserts point 10's bounds when it does, and no I/O error and no hung
  task otherwise. On macOS 27.0 it does: across a 10-second pause the guest's `CLOCK_MONOTONIC` moved 0.06 to 0.14
  seconds.
- A clone of a stopped machine is instant again, and the first start of it, of its source, or of a reverted machine,
  takes the split before the guest runs. Jobs give the agent 180 seconds, which covers it.
- Snapshot, clone, revert and delete calls no longer wait for APFS's frees. A delete still makes APFS work for tens
  of seconds on a fragmented image, and on a loaded host other machines' flushes can slow while it runs; ADR-0052
  rides that out. The trash belongs to no machine, and its space returns as it empties: a creation or a compaction
  that finds too little room while it empties waits up to 2 minutes for it before refusing.
- Unlinking a file that still shares its stream relies on a count read just before; a write to its twin in between
  makes that unlink pay on the request path once.
- Images keep fragmenting as guests write after clones and snapshots, on both engines. The notice and compaction
  are the remedy, and compaction needs room for the image's data while it runs, and takes minutes for tens of GB.
- Compacting a machine that has snapshots or clones adds the space of the blocks they share, until they go.
- On a nearly full volume compaction leaves more pieces. It is held to the bound at which `vm info` calls a disk
  fragmented, not to a count per MiB. What counts is the room left when the copy ends: on the development Mac a new
  file written in order took 0.3 to 0.9 extents a MiB while more than 40 GiB stayed free, and 3.8 to 7.7 in each of
  its last GiBs as free space fell from 21 to 14 GiB. A compaction that left 15 GiB took 4.0 a MiB, which `vm info`
  calls fragmented, and one that left 21 took 1.8. So the alert and `vm compact` warn when less than 20 GiB would stay
  free after the copy, and the suite's `disk-compact` needs room for the disk's data and 20 GiB more, and names the
  room it found when it does not have it.
- A worker holds the Mac's timers and I/O at full precision while its machine runs, as a running machine needs.
- A stop can wait out a snapshot's 2 minutes before the guest's 30 seconds start; a revert of a running machine
  waits that long for its worker before it says the machine did not stop.
- Stopping the engine's counter for every snapshot leaves the guest's clock behind by the hold until the agent sets
  it; a guest without the agent keeps the lag until its own time sync.
- If APFS changes who pays, the rewrite costs one 4 KiB write, and the canaries report it.
