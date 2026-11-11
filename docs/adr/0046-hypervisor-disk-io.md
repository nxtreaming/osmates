---
status: accepted
date: 2026-10-11
---

# ADR-0046: The engine's NVMe disks work off the vCPU threads, flush to permanent storage, and pause the machine while the host's volume is full

## Context

The NVMe controller of ADR-0020 did its work on the vCPU that rang a doorbell, under one lock:

- A submission doorbell read the commands, ran `pread` or `pwrite` on the disk image and wrote the completion
  before the vCPU went back to the guest. One disk command ran at a time for the whole machine, and the vCPU that
  rang waited for the disk. A `sample` of the worker during 4 KiB random reads in Windows found each vCPU in that
  work for 41 to 46 percent of the time, most of it waiting for the controller's lock.
- Every completion sent its MSI-X message.
- Flush, and writes with the write cache off, called `fsync`. macOS's fsync(2) says the drive may keep that data in
  its cache and write it late or out of order; `F_FULLFSYNC` asks the drive to flush. Virtualization.framework's
  disk images default to `VZDiskImageSynchronizationMode.full`, which moves data out of the disk's cache. The FUA
  bit was ignored.
- Some guest input was not checked. A starting LBA near 2^64 overflowed the range check. A PRP list whose last entry
  points at itself never ended. Queue sizes, IDs and vectors were taken as given, and a Get Log Page could ask the
  worker for gigabytes. Abort was answered as an unknown opcode.

NVMe 1.4 sets what a faster controller must keep:

- Commands complete in any order, each with the submission queue's head at the time it is posted. A Flush commits
  what completed before it was submitted (6.8). A Write with FUA is on non-volatile media before it completes.
- A PRP list pointer may have an offset within its page. Data entries and the pointer to the next list page may
  not (4.3).
- Number of Queues is set once, before any I/O queue, and does not change until a reset (5.21.1.7). The firmware,
  EDK2, never sets it.
- Interrupt Coalescing (08h) and Interrupt Vector Configuration (09h) must be accepted. Their values are
  recommendations, and how a controller aggregates is its own choice (5.21.1.8, 5.21.1.9, 7.5).
- With CC.EN cleared the controller neither processes commands nor posts completions, and CSTS.RDY clears once it
  can be enabled again (3.1.5, 3.1.6). Delete I/O Submission Queue completes after the queue's commands (5.6). The
  host finds new completions by their phase tag (4.6).

What the guests do, from the controller's log on the development machine: EDK2 creates two queue pairs without
Number of Queues. StorNVMe asks for 8 submission and 4 completion queues, sets Interrupt Coalescing to 0 and no
Interrupt Vector Configuration, and puts two submission queues of 1024 entries on each completion queue, on vectors
1 to 4. Linux never sets Features 08h or 09h.

NVMe 1.3 added Doorbell Buffer Config (7Ch, OACS bit 8) for emulated controllers: the driver writes its doorbells
to memory as well, and writes the register only when the controller's event index asks for it. Microsoft's command
table lists 7Ch for StorNVMe as neither supported nor issued by the driver. With the controller offering it on the
development machine, StorNVMe sent none over a boot and a restart, while Linux sent it for each disk. Every
submission and every completion queue head update of Windows stays a trapped register write.

macOS has three ways to keep file I/O off a thread:

- POSIX AIO, which the kernel serves with `kern.aiothreads` threads, four on the development machine;
- Dispatch I/O, which reads into buffers of its own;
- `preadv` and `pwritev` on the caller's own threads, with up to `IOV_MAX` (1024) ranges of guest memory.

With the GIC, Hypervisor.framework waits at WFI inside `hv_vcpu_run`, and wakes a vCPU itself when a device sends a
message or raises a line. A sample of the worker running Windows shows the vCPU threads waiting there and none in
the engine's own WFI path. A device thread needs no wake.

`F_FULLFSYNC` works on APFS, and on ExFAT and FAT volumes of disk images too. On the development machine's SSD a
4 KiB write and `F_FULLFSYNC` take about 4 ms, against 34 µs with `fsync`.

Disks are sparse files and APFS clones ([ADR-0014](0014-machine-bundles.md),
[ADR-0033](0033-clones-and-runs.md)), and a snapshot clones the running disk. When the volume is full, a write into
a hole fails with ENOSPC or EDQUOT. An overwrite of blocks a clone shares succeeds, and the error comes from the
next `fsync` or `F_FULLFSYNC`. Once there is room, the same call succeeds and the data is kept. The controller
answered a failed write with a data transfer error, and Windows retried until it hung. The serial console
wrote its log with a call that raises on failure, on a vCPU thread, on the same volume.

The engine never moved the guest's virtual counter, so a guest whose vCPUs are held for minutes would see every
outstanding request as old as the pause. Linux times an NVMe request out after 30 seconds.

[ADR-0042](0042-virtio-net.md) moves virtio queue work off the vCPU threads. A doorbell only schedules work, what
the device reads is copied first, and guest memory is written only under the device's lock and in the reset
generation the work started in.

## Decision

1. **Doorbells.** A submission doorbell stores the tail and, unless a pass over the queue runs, starts one. A
   completion doorbell stores the head. No command runs on a vCPU thread. Admin commands run in order on the
   controller's serial queue. An I/O queue's pass runs on one of the controller's I/O threads: it takes one command,
   starts the next pass for the rest on another thread, and carries out its own, so that a command waits for one
   thread, not two. An access to a BAR finds its function in a table of where each BAR decodes, which the host bridge
   updates after every configuration write and the vCPUs read without a lock. A function takes its own lock only for
   its MSI-X table, and sends a message after it, so that a doorbell never waits for another thread's interrupt. Bus
   Master Enable and MSI-X Enable are read from copies that configuration writes and resets update.
2. **Fetching.** Each 64-byte command and each PRP list entry is copied before it is used. PRPs become host ranges
   of guest memory, with adjacent pages joined. Checks:
   - LBA ranges are checked without overflow, and a transfer, or a log page, stays within MDTS.
   - PRP1 is dword aligned. PRP2 as a list pointer is qword aligned and may have an offset. PRP2 as data, every data
     entry in a list and every pointer to the next list page have offset 0, or the command gets PRP Offset Invalid.
     An address outside memory gives Data Transfer Error.
   - The walk reads entries until the command's pages are covered, so a list that points back at itself still ends.
   - Queue creation checks the ID against the allocation, a size from 2 to 1024, contiguous memory, a 4 KiB aligned
     base inside memory and a vector below 32. A submission queue's completion queue ID of 0h or past the allocation
     gets Invalid Queue Identifier, and one in range without a queue Completion Queue Invalid.
   - A completion queue with submission queues on it cannot be deleted.
   - A doorbell value outside its queue, or for a queue that does not exist, is ignored.
   - Abort completes with "not aborted".
3. **Queues.** The allocation is 64 of each kind from a reset until the first Set Features Number of Queues, which
   fixes it at what was asked, up to 64, until the next reset. Later requests get the same value, and one after an
   I/O queue was created gets Command Sequence Error. Each queue has its own lock, so commands from different guest
   CPUs run at the same time.
4. **I/O.** Each controller has 32 I/O threads, started by its first command, that run `preadv` and `pwritev` on
   those ranges. A thread waits on a semaphore, so a command wakes one. Data moves once, between the disk image and
   guest memory. The device never reads it, so it is not copied first; resets wait for it instead (point 8). POSIX
   AIO is rejected for its four kernel threads, and Dispatch I/O for its own buffers.
5. **Completions.** Entries are posted as commands finish, in any order, each with the submission queue's head at
   that moment. The first 12 bytes are written, then a releasing fence, then the word with the phase tag. This
   happens only under the completion queue's lock, in a queue the controller's current generation created: every
   reset moves that counter of its own on and drops the queues. A full queue keeps its entries until a head
   doorbell frees room.
6. **Interrupts.** Whoever posts the first entry after an interrupt sends the next one, and the entries posted while
   it is being sent share the one after it. Once an I/O queue's message is out, the driver is taking its entries
   until it writes that queue's head doorbell, so entries posted meanwhile send none of their own (5.21.1.8); the
   doorbell sends one when entries are left past the new head. The Admin queue's interrupts and those of failed
   commands are never held back (7.5, 5.21.1.8). No timer delays an interrupt. Interrupt Coalescing is kept as one
   value for the controller and Interrupt Vector Configuration per vector; a vector without an I/O completion queue
   gets Invalid Field. Get Features returns them, and a reset clears them. The aggregation time and threshold are not
   applied: Linux and EDK2 never set them, and StorNVMe sets 0.
7. **Durability.** The disk image goes through the host's cache, and a write completes when `pwritev` returns. A
   Flush, for namespace 1 or FFFFFFFFh, and a Read with FUA complete only after an `F_FULLFSYNC` that started after
   they were fetched. A Write with FUA, and any write while Set Features 06h has the cache off, complete only after
   one that started after the write. One call serves every command waiting when it starts. A call that fails with
   ENOSPC or EDQUOT keeps its commands pending (point 10); another error fails them with Write Fault, or Internal Error for a
   read. A file system that answers
   `F_FULLFSYNC` with ENOTSUP or ENOTTY gets `fsync`, and the worker says so in its log once.
8. **Reset, shutdown, stop.** Clearing CC.EN, a PCI reset or a machine reset moves the generation on. It drops the
   queues and what is held for space, and stops fetching. CSTS.RDY clears, and a machine reset goes on, once no
   transfer is in flight; their completions are dropped. CC.SHN reports SHST 01b, waits for the commands, calls
   `F_FULLFSYNC`, then reports 10b; it stays at 01b while that call waits for space. Delete I/O Submission Queue
   completes once its commands have, and entries of it still waiting for room in a full completion queue are
   dropped with it. A stopping machine drains every controller before its memory is unmapped.
9. **Snapshots and clones.** Holding the vCPUs out of the guest becomes a set of pauses, one for a snapshot and one
   for space. Once the vCPUs are held, each writable disk's controller stops taking commands, waits for those it
   took and calls `F_FULLFSYNC` on its own descriptor. The files are cloned, the controllers take commands again,
   then the pause goes. If a write or that call finds the disk full, the snapshot fails with the reason and the pause
   for space takes over. While the machine waits for space, snapshots and clones of it are refused.
10. **Host volume full.** A write or a sync that fails with ENOSPC or EDQUOT is held, a write with the part a short
    write left. The machine adds the pause for space and reports state `paused`: "the volume holding <path> is full;
    the machine continues once there is room". Every 2 seconds the controller tries what it keeps again, in order,
    until something still finds no room. Once all of it has gone through, the pause goes and the state is `running`
    again.
    - The vCPUs are held, so only commands already taken go on.
    - The guest's virtual counter stands still for this pause from the moment the last vCPU has left the guest, so it
      never goes back. Before a vCPU enters the guest again, it adds that time to its timer offset on its own thread.
    - The guest agent then sets the guest's clock. The worker does it off its event loop, so a pause while the agent
      answers is reported at once, and tries again on the next heartbeat when the agent does not answer.
    - With more than one disk waiting for room, the reason names the one that filled first until it has room. The
      machine reports under the lock that pauses the vCPUs, so the worker hears each change in the order it happened.
    - Stopping happens at once and is a power cut for the guest, also when the pause comes while a shutdown waits for
      the guest; the state stays `stopping`. New guest commands, input, display waits, sign-in, snapshots and clones
      are refused with the reason, screenshots still work. `vm list`, `vm info`, their MCP tools and the app show the
      reason beside the state, and the machine's window as its subtitle.
    - A program the guest ran before the pause goes on after it. The worker's deadline for each of the agent's replies
      runs on the guest's clock, so a request in flight waits through the pause. Requests about a process already
      started, its input, output, wait, signal and release, are taken while paused and wait for the guest.
    - The serial console drops what it cannot write.
    - Nothing a person or a client waits on asks a paused guest: each such path is refused at its start, and again
      once it gets the input turn it waited for, and what the worker asks of the agent on its own stops or waits, as
      below. A call that was already asking the agent when the pause came waits for the guest, as a request in flight
      does. The worker tells its clipboard and its display of a pause or a resume before osmatesd, so that a request
      meanwhile finds them in step. What later items added is either refused with the reason, as input is, or taken
      and waits for the guest, as a running process's requests do:
      - The guest's clipboard through osmatesd (state, read, buffer transfer and set, `vm_read_clipboard` and
        `vm_write_clipboard`) is refused ([ADR-0045](0045-clipboard.md)).
      - Edit > Paste is refused as input is: the clipboard's channel says the machine is paused, which turns the
        menu item off, and a paste that comes anyway is dropped ([ADR-0045](0045-clipboard.md)).
      - The worker's watch of the guest's clipboard stops and starts again once the guest runs; files the guest
        copied before the pause cross after it, and a copy under way waits ([ADR-0045](0045-clipboard.md)).
      - A setting change, from `vm set` or the Clipboard menu, is taken: the worker changes its clipboard and its
        file server's shares at once, and the guest sees the shares once it runs ([ADR-0043](0043-shared-folders.md),
        [ADR-0045](0045-clipboard.md)).
      - `vm resize` and `vm_resize` are refused ([ADR-0044](0044-display-follows-the-window.md)).
      - A display change under way waits: a device step, a `display/set` or a wait for the size to show that the
        pause cut, or one that would start, waits as for the agent, and runs again once the guest does
        ([ADR-0044](0044-display-follows-the-window.md)). A wait for the size ends at a pause only while the guest is
        still held, so one whose pause ended before it looked again goes on.
      - The window's size requests wait, and the last is asked for once the guest runs; a size the GPU showed
        meanwhile is looked at then too ([ADR-0044](0044-display-follows-the-window.md)).
      - The window's input is dropped without an error. A key or button let go still goes, so that nothing stays
        pressed once the guest runs, and a button goes up where the pointer was before the pause, so that a drag in
        the guest ends there ([ADR-0043](0043-shared-folders.md)).
      - Files dropped on the window and the copy of a dragged file are refused, which the window says in its alert.
        A drag off the window gets no files and no alert, since the guest takes no part in it. A drop already taken
        finishes after the pause, with the pointer's move to its point ([ADR-0043](0043-shared-folders.md)).
      - The library shows `Paused` with the reason in the machine's detail. Its thumbnail, or an installing
        machine's, is taken once, since the screen stands still, and again before it stops
        ([ADR-0047](0047-library-window-and-machine-creator.md)).
      - Show Window and Shut Down, which stops it at once, stay offered; Start and Delete are not
        ([ADR-0047](0047-library-window-and-machine-creator.md)).
      - A creation whose install worker pauses says so with the reason in `vm list`, `vm_list`, the library and its
        job's progress, which `vm create` and `vm_create` follow. It goes on by itself once there is room, and the
        wait does not count against the installation's two hours
        ([ADR-0047](0047-library-window-and-machine-creator.md)).
11. **Measuring.** `IntegrationTests.Windows` installs fio 3.43 from a pinned SHA-256. It is the x64 build, since
    fio publishes none for Arm64, and Windows runs it emulated ([ADR-0041](0041-programs-on-the-users-desktop.md)).
    It reads a 4 GiB file on C: with direct I/O and `windowsaio`. It lays the file out and reads it once first, so
    that the state of the host's page cache, which the disk image goes through, does not decide the result. Then it
    makes three runs of 10 seconds per job, and asserts the best:
    - 1 MiB sequential reads at a depth of 8 reach at least 1.5 GB/s;
    - 4 KiB random reads from four jobs at a depth of 8 each, 32 in all, reach at least 60,000 IOPS, the criterion (Consequences).

    Both thresholds are asserted on every Mac. They need a quiet host with memory to spare.

    `IntegrationTests.HypervisorEngine` puts a machine's files and a cloned data disk on an APFS volume of 2 GB in a
    disk image. Four CPUs overwrite the cloned blocks, which fills the volume at the flush, then a write into holes
    fills it again. The machine pauses each time, stays paused past Linux's I/O timeout without one firing,
    continues when room is made, and its data lands intact. Across the first pause of 40 seconds or more, the
    guest's uptime grows at least 30 seconds less than the host's time.

Identify Controller reports what 1.4 requires of it: an I/O controller, one firmware slot, read only, as log page
03h shows it, and VWC 07h. The LBA size stays 512 bytes and MDTS 128 KiB. Dataset Management stays as it is until discard support is added.

## Consequences

- Disk commands from different guest CPUs run at the same time, and a vCPU no longer waits in a disk system call.
  In Windows on the development machine fio reads 1 MiB blocks in order at 4.1 to 4.5 GB/s, from 1.6, and 4 KiB at
  random, 32 outstanding, at 67,000 to 86,000 IOPS, from 68,500, in Debug builds; a Release build gets 4.9 to 7.8 GB/s
  and 77,000 to 86,000 IOPS. Runs differ by up to a tenth, and other work on the host takes time from the vCPU
  threads, which run at the default QoS until thread priority is changed. With other projects' builds holding the host's load average at
  60 to 90, a Debug build read 1.0 GB/s in order and 21,000 to 31,000 IOPS at random, and one run of the Windows
  suite measured 14,000 to 30,000, so the suite's checks need a quiet host.
- The first target was 100,000 IOPS, which Windows does not reach on this engine with Hypervisor.framework on the
  development machine. The criterion became what the platform reaches: 4 KiB at random, 32
  outstanding, at 60,000 IOPS or more in a Debug build on a quiet host, as `IntegrationTests.Windows` asserts.
  Interrupts are not held back to reach more, since StorNVMe asks for none. During the random reads the four vCPU threads
  are busy 98 percent of the time, about 46 µs for each command in a Release build, and DiskSpd for Arm64, without
  fio's emulation, gets no more. By `hv_vcpu_get_exec_time` the guest runs for 44 to 48 percent of the vCPU threads'
  time, Hypervisor.framework's work inside `hv_vcpu_run`, its world switches and its GIC, PMU and IPI traps, takes 39
  to 46, and the engine's exits 5.5, or 14 in the Debug build `make integration` measures. Those exits come 1.67 times
  for each read, all of them NVMe doorbells, and the engine's part of one is 2 µs, 1.5 of them waking an I/O thread.
  Without a doorbell buffer in StorNVMe nothing the controller offers removes them. Each queue's vector reaches the
  CPU that submits on it. Waiting for the head doorbell brings interrupts from one per completion to about 0.7.
  Holding each interrupt back about 20 µs more brought them to 0.3 and reached 114,000 to 116,000 IOPS in a Release
  build and 93,000 in a Debug build, but StorNVMe sets the aggregation time to 0, and the engine delays no
  interrupt the guest did not ask it to. Without the PMU, Windows' boot manager stops with a Synchronous Exception, so
  its trapped counter reads stay ([ADR-0018](0018-hypervisor-engine.md)).
- The controller does not offer Doorbell Buffer Config. Linux would use it, but Windows, whose disk is measured here,
  does not.
- A flush, a write with FUA and every write with the cache off cost a drive cache flush, about 4 ms on the
  development machine's SSD, as with Virtualization.framework's default. StorNVMe sent neither for fio's
  write-through writes at a depth of 1, which stayed at 5,700 to 9,500 IOPS.
- What the guest reads or writes stays in the host's cache while memory allows. fio's numbers include that, and
  depend on the host's memory pressure: from a cold cache a Debug build read 1.1 GB/s in order and 35,000 IOPS at
  random, which is why the suite reads its file once before it measures.
- After a snapshot, or in a clone, the first write to each block takes new space and can find the disk full, at the
  write or at the next flush.
- A machine whose host volume fills waits instead of hanging, and goes on by itself. Its guest sees no time pass,
  and its clock is set again once the agent answers. The variable store, mapped from its file, and the TPM's state
  are not covered.
- Each disk has 32 threads in the worker.
- Dataset Management can use the same path, memory snapshots can save a controller once it is quiet, and host sleep can pause
  the vCPUs over host sleep with the same counter rule.
- The integration suite downloads fio, a GPLv2 program, for the Windows test. It is not in the repository or the
  app.

## Amendments

- Amends [ADR-0020](0020-hypervisor-devices.md) point 4 and its third consequence, and [ADR-0029](0029-hypervisor-snapshots.md) points 1 and 2. Follows the rules
  of [ADR-0042](0042-virtio-net.md) for guest memory. Point 10 settles what a paused machine does with the shares and drops of
  [ADR-0043](0043-shared-folders.md), the display of [ADR-0044](0044-display-follows-the-window.md), the clipboard of [ADR-0045](0045-clipboard.md) and the library and creations of
  [ADR-0047](0047-library-window-and-machine-creator.md).
- Point 10 is amended by [ADR-0048](0048-the-machine-window.md): the person's pause is a second reason, a machine the person paused
  takes snapshots, and Shut Down and `vm stop` resume it first.
- The consequence on the TPM's state is amended by [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): a save of it that fails pauses the machine
  too.
- Points 4, 7 and 8 are amended by [ADR-0052](0052-nvme-resets-without-host-waits.md): data moves through a buffer of the I/O thread with
  `pread` and `pwrite`, a write completes when `pwrite` returns, and CSTS.RDY and resets no
  longer wait for transfers in flight.
- Points 9 and 10 are amended by [ADR-0053](0053-disk-image-cloning-and-compaction.md): the snapshot's pause stops the guest's counter too, and gives
  each copy its own data before it ends.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves each NVMe controller's registers, queues and outstanding event requests once it has
  quiesced.
- Points 4 and 11 and the consequence on the vCPU threads' QoS are amended by [ADR-0070](0070-engine-threads-use-user-initiated-qos.md): the vCPU and I/O
  threads run at user-initiated QoS, and `IntegrationTests.Windows` reads at random once more with every processor of the
  Mac busy.
- [ADR-0046](0046-hypervisor-disk-io.md): Point 10 now says that a wait for a display's size ends at a pause only while the guest is
  still held.
- Point 10 is amended by [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): a request about a program waits for a held guest through its
  follower, which asks again.
- Point 10 is amended by [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): a Virtualization.framework machine pauses for room before its volume
  fills, with `volumeLow`, and shuts down on the room it kept; the engine's serial console appends to a log
  that a thread of its own writes.
- The closing paragraph's Dataset Management is amended by [ADR-0075](0075-disks-give-freed-blocks-back.md): it and Write Zeroes punch holes in
  the disk image.
- [ADR-0079](0079-snapshots-and-machine-settings.md): a machine paused for disk space is reverted without the snapshot before, and the result says
  so.
- Point 7 is amended on 2026-11-11: a waiter for a sync is answered by one that started after every change to the
  image that returned before the waiter came, which need not start after the waiter. The controller counts each write,
  Write Zeroes and deallocation as its host call returns, whatever it returned. A waiter is answered at once when
  nothing changed since a sync went through, shares the sync under way when nothing changed since it started, and
  otherwise waits for the next, which serves every waiter that came meanwhile. A sync that fails or finds the volume
  full proves nothing: each waiter it served gets that result, and the next waiter syncs again. Of
  Virtualization.framework's `VZDiskImageSynchronizationMode`, only `full` keeps what a Flush and FUA promise, so
  `F_FULLFSYNC` stays, and a write the guest did not ask to be durable still completes without a sync. When a sync
  ends a minute or more after the first one it counts, and when the disk closes, the worker logs the count if one of
  its syncs took a second or more: how many did, of how many, in the seconds the line names, the longest, and how many
  waiters needed no sync of their own. Writing the image back with `fsync` after every 16 MiB, so that a Flush finds
  less to write, was measured and rejected: on the development machine at a load of 10 to 21, eight parallel 128 KiB
  writes into a punched 256 MiB region and then `F_FULLFSYNC`, three rounds of 25 seconds each way, took a median of
  441 to 473 ms a sync against 354 to 411 without, moved 293 to 370 MiB/s against 337 to 419, and its longest 1 MiB
  write took 785 to 1,459 ms against 241 to 931. Tests:
  `BlockStorageTests.neverAnswersAWaiterWithASyncThatStartedBeforeAChangeItFollows`,
  `sharesASyncWithWaitersThatCameAfterTheLastChange`, `answersEveryWaiterWithTheResultAndSyncsAgain`,
  `reportsAMinuteWithSlowSyncs`, `NVMeTests.groupsConcurrentFlushes`,
  `neverAnswersAFlushWithASyncThatStartedBeforeAWriteItFollows`, `flushesAnImageNothingChangedWithoutASync`,
  `syncsAgainAfterAFailedFlush`.

Tests: `NVMeTests`, `BlockStorageTests`, `MachineHoldsTests`, `PCISlotsTests`, `VirtualMachineRunnerTests`, `reportsAPauseWhileTheHostDiskIsFull`, `stopsAPausedMachineAtOnce`, `refusesSnapshotsAndInputWhilePaused`, `setsTheGuestClockAfterAPause`, `reportsThePauseAgainAfterARejoin`, `reportsAPauseWhileTheClockIsBeingSet`, `setsTheClockOnAHeartbeatAfterAFailure`, `stopsAtOnceWhenTheMachinePausesWhileShuttingDown`, `refusesThePersonsPasteWhilePaused`, `stopsWatchingTheGuestsClipboardWhilePaused`, `refusesTheGuestsClipboardRequestsWhilePaused`, `appliesSettingChangesWhilePaused`, `refusesDropsAndDragsWhilePaused`, `dropsTheWindowsInputWhilePaused`, `refusesInputThatWaitedForItsTurnThroughAPause`, `finishesADropTheGuestTookBeforeThePause`, `VirtualMachineRunnerDisplayTests`, `refusesAResizeWhilePaused`, `asksForTheWindowsSizeOnceResumed`, `takesTheSizeShownDuringAPauseOnceResumed`, `setsTheDisplayAgainAfterAPauseCutItsGuestStep`, `waitsForTheGuestWhenAPauseCutsTheDeviceStep`, `waitsForTheGuestWhenAPauseComesBeforeTheSizeShows`, `showsTheSizeWhenAPauseEndsWithinOneReadOfTheDisplay`, `leavesTheDeviceAloneForAChangeQueuedThroughAPause`, `resizesOnceResumedBeforeOsmatesdHears`, `ClipboardSyncTests`, `copiesFilesPendingBeforeAPauseOnceItEnds`, `letsACopyUnderWayGoOnThroughAPause`, `VirtualMachineSupervisorTests`, `stopsAPausedMachine`, `showsWhyAMachineIsPaused`, `showsTheScreenOfAPausedMachine`, `refusesGuestCommandsWhilePaused`, `letsAProcessThatRunsWaitForTheGuest`, `refusesClipboardRequestsWhilePaused`, `thumbnailsPausedMachines`, `showsAPausedInstallationInItsCreation`, `finishesAnInstallationPausedPastItsTimeLimit`, `JobQueueCreationTests.jobProgressShowsThePauseOfAnInstallation`, `LibraryModelTests`, `showsAPausedInstallation`, `thumbnailsAPausedInstallationOnce`, `GuestAgentClientTests`, `waitsThroughAHoldOfTheGuest`, `runsTheDeadlineOnTheGuestsClock`, `looksAtTheDeadlineRarelyDuringAHold`, `VirtualMachineToolboxTests.listsWhyAMachineIsPaused`, `IntegrationTests.HypervisorEngine`, `pausesWhileTheHostDiskIsFull`, `joinsItsNetworkThroughVirtioNet`, `IntegrationTests.Windows`, `measuresTheDisk`.
