# ADR-0052: The engine's NVMe controller resets without waiting for the host's disk

- Status: accepted. Amends [ADR-0046](0046-hypervisor-disk-io.md) points 4, 7 and 8: data moves through a buffer of
  the I/O thread with `pread` and `pwrite`, and CSTS.RDY and a reset no longer wait for transfers in flight. Brings
  NVMe under the rule [ADR-0042](0042-virtio-net.md) set for guest memory. Fixes roadmap FX-19; the host's stall itself
  is FX-21. Its first two consequences are amended by
  [ADR-0053](0053-disk-image-copies-take-the-clone-work.md): a clone's or snapshot's copy gets its own data inside the
  hold, whose guest counter stands still, and deletes leave through the library's trash.
  [ADR-0075](0075-disks-give-freed-blocks-back.md) does its last consequence.
- Date: 2026-10-13
- Evidence: `NVMeTests` (`clearsReadyWithinItsTimeoutWhileATransferIsStuck`, `startsAgainWhileATransferIsStuck`,
  `leavesGuestMemoryAloneAfterAReset`, `writesWhatTheCommandHeldWhenItStarted`,
  `ordersALaterWriteAfterOneAResetLeftRunning`, `readsBlocksOfAnAbandonedWriteOnceItEnds`,
  `letsOtherBlocksPassAnAbandonedWrite`, `dropsACommandThatWaitedThroughASecondReset`, `dropsAResumedWriteAfterAReset`,
  `resetsTheFunctionWhileATransferIsStuck`, `clearsReadyWhileAShutdownWaitsForTheHost`,
  `reportsShutdownCompleteOnlyAfterParkedWrites`, `closesWhileAShutdownWaitsForAWrite`, `closesOnceAShutdownsSyncEnds`,
  `quiescesOnlyOnceAnAbandonedWriteEnds`, `readsWhileWritesFillTheirShare`, `dropsAParkedCommandOnClose`,
  `retriesAHeldWriteFromGuestMemory`, `movesAWholeTransferThroughItsPRPs`), `RunningWritesTests`, `BlockIOThreadsTests`,
  `GuestRangesTests`, `BlockStorageTests`, also under Thread Sanitizer; the first,
  `resetsTheFunctionWhileATransferIsStuck` and `clearsReadyWhileAShutdownWaitsForTheHost` fail on the code before the
  change. `IntegrationTests.Windows` (a write-through load on the machine around `osmates run --desktop`, a snapshot of
  it running and `vm clone` with the clone's start, stop and delete, and checks after the pause's snapshot and the
  reverted disk's boot, with no new boot and no disk error after any; fio); `IntegrationTests.HypervisorEngine`, whose
  13 tests passed on the change, `pausesWhileTheHostDiskIsFull` and `bootsLinuxWithSecureBootAndATPM` among them. On
  2026-10-13 on the development machine, on a clone of a Windows 11 24H2 machine with a write-through load and fio
  (4 KiB random reads beside random writes of 4 to 128 KiB with crc32c verification), the host holding the calls inside
  the storage: with every write held for 13 seconds, the code before the change stopped with 0xEF in 2 of 2 runs, and
  the change in none of 3, with one reset each; holds of 30 seconds of writes, three runs, and of 26 and 30 seconds of
  all I/O, two runs each, cost 2 or 3 resets, with stornvme event 129 for each and no other storage event, no new boot
  and no fio error, and through each hold of writes, with up to 16 of them in the kernel, reads went on every second; a
  hold of 50 seconds of all I/O cost 5 resets and failed fio's reads, one of 60 seconds cost 6 and failed both fio jobs,
  each without a bugcheck or a new boot; a 13-second hold of all I/O from power-on cost the firmware two resets and
  Windows reached its login screen; a fresh clone's first boot had a write of 6.3 seconds, through which the firmware
  reset the controller and went on; five clone cycles and three `osmates run --desktop` of the machine under load at
  host load 22 to 147, in which no host call took 5 seconds, ended without a bugcheck; `chkdsk /scan` found no problems.
  Without injection, `vm clone` of the Windows machine itself under the same write-through load, at host load about 20,
  held its reads and writes on the host for up to 23.2 seconds; Windows reset the controller twice and went on, with
  stornvme event 129 for each, no new boot and its load running, as `checksTheSource` checks. On 2026-10-14, three more
  13-second holds of writes with the load running cost one reset each and no bugcheck, and five clone cycles and
  three `osmates run --desktop` at host load 32 to 165 ended without a new boot, one of them through a stall of 24
  seconds on the host. `IntegrationTests.Windows` from the Windows 11 ISO passed on the change, with no reset after
  any step.

## Context

A running Windows machine on the engine stopped with 0xEF (CRITICAL_PROCESS_DIED) seconds after `vm clone` of it or
`osmates run --desktop`, on busy hosts, three times. A trace of the controller on the development machine showed
the chain below in the runs that reproduced it. For two of the three original failures it is inferred from their
dumps, which share the signature; for the third the disk was failing 54 seconds after the clone, while the clone
ran, and what stalled it is not known.

- The snapshot hold clones `disk.img` with `clonefile` ([ADR-0029](0029-hypervisor-snapshots.md),
  [ADR-0033](0033-clones-and-runs.md)). The machine's next `pwritev` and `preadv` calls on it blocked in the kernel
  for 5 to 26 seconds; in one run 4 writes and 10 reads were stuck together. APFS makes the first write to either
  file after a clone, and the deletion of the last other file that shares its blocks, wait for work that grows with
  the file's extents: about 2 seconds for 216,000 extents on a lightly loaded host, 26 seconds for a clone of a
  Windows disk with 331,000 extents on a loaded one. Deleting a sibling clone held a running machine's writes for up
  to 29 seconds, and a fresh clone's first boot had one write of 10.6 seconds. Apple documents none of this; it was
  measured.
- StorNVMe times a command out after 10 seconds (`IoTimeoutValue`) and resets the controller: it clears CC.EN and
  polls CSTS.RDY about 200 times, 2 seconds on a guest that is not starved. This controller's CAP.TO is 2 seconds.
  NVMe 1.4 (3.1.1) makes CAP.TO the worst case for CSTS.RDY to follow CC.EN, and Linux waits that long.
- The controller cleared CSTS.RDY only once every transfer in flight had returned (ADR-0046 point 8), because
  transfers read and wrote guest memory directly, and a late read would land in memory the driver had taken back.
  A blocked call kept CSTS.RDY set for 16 to 17 seconds. StorNVMe gave up, never touched the controller again, and
  failed every request with `SRB_STATUS_NO_DEVICE` and sense 5/25/00, which Windows reports as
  `STATUS_NO_SUCH_DEVICE`. The next paging read of `csrss.exe` or of a critical `svchost.exe` failed.
- Holding every write 10.5 to 13 seconds, with no clone, did the same whenever CSTS.RDY came more than 2 seconds
  after CC.EN, three times of three. When it came within a second, StorNVMe started the controller again, Windows
  logged stornvme event 129 and went on, twice of twice. App Nap, lost interrupts, error completions and host memory
  pressure were ruled out.
- A build that cleared CSTS.RDY at once while the guest's re-issued commands kept waiting showed what Windows does
  once resets are quick. Holds of 13 to 30 seconds, of writes or of all I/O, cost one reset each 10 seconds, 1 to 3
  in all, and Windows went on with only stornvme event 129 logged, also under fio with crc32c verification. Its
  budget is about four resets: a 50-second hold of all I/O failed the reads in flight after the fifth, and a
  60-second one ended two services with `STATUS_IN_PAGE_ERROR`. The firmware rode out a 13-second hold at power-on
  the same way.

QEMU's controller drains its block device inside the register write that clears CC.EN, so its driver never reads
CSTS.RDY set; the vCPU that wrote stays in the device for as long as the host takes.

## Decision

1. **Buffers.** Each of a controller's 32 I/O threads owns a buffer of MDTS, 128 KiB, aligned to the host's page. A
   read fills it with `pread` and then copies it into the command's guest ranges. A write copies its guest ranges
   into it and then calls `pwrite`. No host call is given guest memory. A write held for room copies what is left of
   it again when it is tried.
2. **Guest memory in its generation.** A copy counts itself in, checks that the controller's generation is still
   the command's, copies and counts itself out. A reset moves the generation on first and then waits for the copies
   under way, which take microseconds and never a host call.
3. **Reset.** Clearing CC.EN, a PCI reset and a machine reset drop the queues as before, and wait only for the
   copies and for an admin command under way. CSTS.RDY clears, and the controller can be enabled again, without
   waiting for the host. Transfers still in the kernel keep their thread and buffer until they return, and their
   results are dropped. Commands that waited under point 4 are handed back once the controller's lock is free, and
   drop themselves. The worker logs a reset that leaves transfers running, and any transfer that takes 5 seconds or
   more on the host.
4. **Order and share.** A write registers its byte range and generation before it copies, and unregisters once
   `pwrite` returns. A read or a write of a later generation whose range overlaps a write still running from an
   earlier one waits, without holding a thread, until that write returns, and is dropped if another reset comes
   first. A write the reset abandoned never lands after a newer write to the same blocks, and the guest never sees
   blocks change after it read them. At most 16 of the 32 threads run host writes, abandoned ones included; a write
   past that waits without a thread, so reads always have threads. Flushes do not wait: an abandoned write never
   completed. Reads look at the registered writes only while a reset has left some running.
5. **Shutdown.** CC.SHN waits for the commands, those waiting under point 4 too, and for the sync, on a queue of its
   own, so a later reset never waits behind it. Stopping the machine waits for that queue.
6. **Kept.** CAP.TO stays 2 seconds. Stopping the machine still waits for every transfer before its memory goes. A
   snapshot still waits for every command taken, abandoned ones included, so its files never move under a write.
   Delete I/O Submission Queue still completes once its commands have (point 8 of ADR-0046). Abort still completes
   as not aborted; StorNVMe sent none.

Not taken:

- A longer CAP.TO: it is a longer guest timeout, and the host's stalls have no bound.
- Draining inside the register write, as QEMU does: one vCPU stays out of the guest, inside the guest's reset path,
  for as long as the host takes.
- Clearing CSTS.RDY while transfers use guest memory, or copying reads only: a late `preadv` writes into memory the
  driver reused, and a late `pwritev` reads it onto the disk.
- Stopping the guest's clock while a host transfer is late: the guest's timeouts would never fire for any host
  delay.
- Aborting a deleted queue's commands, which NVMe 1.4 (5.6) allows: point 4 would have to fence per queue as well as
  per generation, since a deleted queue's writes share the generation of later ones.
- Keeping the running machine from paying for APFS's work after a clone: the cost model is not documented, and
  moving it into the hold makes the hold as long. FX-21 works on it.

## Consequences

- A clone, a snapshot or the deletion of a clone can still hold a running machine's disk for tens of seconds on a
  loaded host with a fragmented image, reads as well as writes. Windows times out, resets the controller, which now
  comes back at once, and retries until the host returns: its disk stalls that long, and its System log has
  stornvme event 129 for each reset. Windows fails I/O that stays outstanding through about four resets, so a stall
  past about 40 seconds still fails reads and can end processes, and a critical one is 0xEF again. Stalls measured
  after a clone reached 26 seconds, three resets.
- A snapshot or clone taken while transfers a reset abandoned are still in the kernel holds every vCPU until they
  return, with the guest's clock running. The snapshot or clone takes that long, and the guest's commands in flight
  age by the hold, so it may reset the controller again right after. Before this change the stuck transfer held the
  hold the same way.
- During a host stall, Delete I/O Submission Queue waits for the host. StorNVMe's timeout reset does not use it;
  Windows' shutdown and its dump writer do, and Linux deletes its queues inside a reset, so a stall delays them
  until their own timeout clears CC.EN.
- Every transfer costs one more copy in the worker. fio on the development machine, Debug builds of the code after
  and before the change with the same injection wrapper and no hold, three runs each of ADR-0046's two jobs and of
  64 KiB random writes at a depth of 16, in this order:
  - After, host load rising from 11 to 42: 1 MiB in order at 4.23, 4.40 and 2.22 GB/s; 4 KiB at random at 33,900,
    21,700 and 66,700 IOPS; writes at 0.62, 0.37 and 0.43 GB/s.
  - Before, load 20 to 23: 4.39, 4.38 and 3.41 GB/s; 80,400, 81,400 and 81,700 IOPS; writes at 0.67, 0.32 and
    0.44 GB/s.
  - After, load 19 to 25: 4.42, 4.22 and 4.42 GB/s; 72,700, 75,000 and 75,100 IOPS, about 8 percent fewer than
    before; writes at 0.52, 0.28 and 0.25 GB/s.

  The best of three, which `IntegrationTests.Windows` asserts, met ADR-0046's 1.5 GB/s and 60,000 IOPS in each
  series; single runs fell below 60,000 IOPS as the load rose, as ADR-0046 found on a busy host. A `sample` of the
  worker during the random reads finds the I/O threads in `pread` 25 times as often as in the copies. The writes vary
  by a factor of two between runs of one build, so these runs do not show whether the write share of 16 costs them.
- Each disk keeps 4 MiB of buffers.
- A transfer a reset abandoned keeps its I/O thread until the host returns. Writes take at most 16 threads; when
  reads block in the kernel too, the other 16 can fill, and then commands wait in their queues until the host
  returns, which the guest sees as the same stall.
- Virtualization.framework machines clone their running disks the same way and meet the same APFS cost; how their
  guests behave during it was not measured.
- Commands that write blocks, such as WE-06's deallocation and Write Zeroes, register as writes do. A controller is
  quiet for WE-03 only once its abandoned transfers have returned, which `quiesce` already waits for.
