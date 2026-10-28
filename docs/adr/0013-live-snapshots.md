# ADR-0013: Live snapshots pause, save, flush and clone, without restarting the machine

- Status: accepted. Points 1 and 4 are amended by [ADR-0053](0053-disk-image-copies-take-the-clone-work.md): the copy of
  a running machine's file gets its own data inside the pause, and a revert swaps the files in. Points 1 and 3 are
  amended by part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): a snapshot with memory first needs the
  machine's memory and 1 GiB more of the volume's space for important use, on either engine. Point 4 holds on the engine
  too since then: a snapshot with memory resumes in a new worker from its folder. Part 3 of ADR-0064 suspends a
  machine with the same `saveMachineStateTo`, once `validateSaveRestoreSupport` takes its configuration, and a
  suspended machine's snapshot with memory clones its suspension. Point 4 is amended by
  [ADR-0078](0078-network-start-and-readiness.md): a revert to memory on a network of the worker's own detaches the
  device for 2 seconds so that the guest renews its address, and memory saved from a run without its network is restored
  without it.
  Points 4 and 6 are amended by [ADR-0079](0079-snapshots-and-machine-settings.md): a revert first snapshots the
  machine as its policy says, a memory snapshot brings back the hardware it was saved with, and saved memory that does
  not load boots the disk. Point 4 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): on
  Virtualization.framework the shares are set before a restored machine resumes.
  Points 1, 3, 4 and 7 are amended by [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md): osmatesd
  refuses a snapshot, also the one a revert takes first, while the library's volume has less than 6 GiB free and checks
  the room for memory before it asks the worker, and a revert that leaves the machine running starts it only with 6 GiB
  free once the files are swapped, else leaves it reverted and stopped.
  Point 1 is amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 13: a running machine's guest agent
  flushes before a snapshot with memory too, so that its disks boot on their own, and on Virtualization.framework a
  Linux guest's memory is saved only while the guest drives its USB controller.
  Point 4 is amended by part 4 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) (point 20): a revert turns the
  running machine off once the snapshot before it is saved, without the guest's shutdown, on either engine; one already
  shutting down is waited for.
  Points 4 and 7 are amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 2 (2026-10-28): a machine the
  revert turns off starts again with its run's window choice, and from its disk without the network device its run
  left out.
- Date: 2026-10-07
- Evidence: [spike S4](../spikes/2026-10-07-s4-live-snapshots.md), `IntegrationTests.Snapshots`

## Context

Agents and people need to snapshot a running machine and return to it: before an agent session, or before
testing an installer. A snapshot can hold:

- **the disk alone.** It is cheap with APFS `clonefile`, and returning to it is a cold boot.
- **the disk and the memory.** Returning to it resumes the machine where it was, at the cost of a state file as
  large as the memory in use.

Spike S4 measured both on Linux and macOS guests. With `synchronizationMode: .full`, a snapshot taken while the
machine is paused keeps every file the guest synced, and needs no stop or restore:
pause → `saveMachineStateTo` → `F_FULLFSYNC` on the disk image → `clonefile` → resume.

## Decision

1. **Taking a snapshot.** The worker:
   1. pauses the machine;
   2. if the snapshot includes memory, saves its state;
   3. flushes each writable disk image with `F_FULLFSYNC`;
   4. clones the disks, the NVRAM or auxiliary storage, and the state into the snapshot's directory with
      `clonefile`;
   5. resumes the same machine.

   It does not stop and restore the machine to take a snapshot.
2. **Disks.** Writable disks use `synchronizationMode: .full`, so that what the guest synced is in the image file
   when it is flushed.
3. **Memory is opt-in.** Snapshots include memory only when asked (`include_memory`). The UI and the
   tools show the state file's size.
4. **Reverting.** Returning to a snapshot stops the machine and clones the snapshot's files back. If the snapshot
   has memory, it restores the state into a new machine with the same configuration and resumes. Otherwise it
   boots the disk, which the guest recovers like after a power cut.
5. **Guest clock.** After restoring memory, the guest agent sets the guest's clock.
6. **Where they live.** Snapshots of a library machine are in its bundle, under `snapshots/<identifier>/`, with a
   `manifest.json` (ADR-0014). A snapshot is assembled under a hidden name and renamed into place once its manifest
   is written, so it appears whole or not at all. A running machine's worker takes it; for a stopped machine the
   daemon clones the files, and memory cannot be included.
7. **Reverting a stopped machine** to a disk-only snapshot leaves it stopped; it boots from the reverted disk when
   it is next started. A machine that was running boots again at once.

## Consequences

- A snapshot stops the guest for about the time its memory takes to save: under a second for a small guest,
  about 3 s for a macOS desktop. A disk-only snapshot stops it only for the flush and clone: 0.02 to 0.65 s in
  the spike, depending on how much the guest had just written.
- Memory snapshots can use gigabytes each. Large restores can take tens of seconds on a host short of memory.
- A memory snapshot can fail to restore after a host update, as the framework warns. Every snapshot can still be
  reverted from its disk.
