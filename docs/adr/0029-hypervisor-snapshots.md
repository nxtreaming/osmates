---
status: accepted
date: 2026-10-08
---

# ADR-0029: Snapshots on the Hypervisor.framework engine hold the disks, the variables and the TPM, not the memory

## Context

[ADR-0013](0013-live-snapshots.md) takes a snapshot of a running machine by pausing it, flushing and cloning its
files, and resuming it, with the memory only when asked. Virtualization.framework pauses a machine and saves its
state; the engine of [ADR-0018](0018-hypervisor-engine.md) has neither. Saving its memory would also mean saving
the state of every vCPU, the interrupt controller and each device.

A Windows machine keeps more than its disk: its variable store and the TPM's state, which has measured the
firmware and seals secrets for Windows ([ADR-0022](0022-hypervisor-tpm.md)). A snapshot of the stopped machine
copied the disk and the variables only.

Booting a disk copied while Windows ran looks to Windows like booting after a power cut. After the second such boot
in a row, Windows Boot Manager starts Windows Recovery instead of Windows. Microsoft's instructions for preparing
a Windows virtual machine for Azure set the boot manager's `bootstatuspolicy` to `IgnoreAllFailures` and
`recoveryenabled` to `Off`.

## Decision

1. **Pause.** Each vCPU passes a gate before it enters the guest and leaves it once it has handled the exit. The
   engine pauses a machine by closing the gate and kicking every vCPU out of the guest, then waits until none is
   in it. Disk and TPM writes come only from the exits the vCPUs handle, so they stop too.
2. **Snapshot.** While paused, the engine flushes each writable disk and the variable store with `F_FULLFSYNC`
   and clones them, and the TPM's state directory, into the snapshot's directory with `clonefile`, then reopens the
   gate. It refuses a snapshot with memory.
3. **Stopped machines and reverting.** The library copies the TPM's state with the disk and the variables, and
   puts it back on reverting.
4. **Windows.** The answer file's first logon commands set `bootstatuspolicy IgnoreAllFailures` and
   `recoveryenabled Off` for the default boot entry ([ADR-0024](0024-windows-machines.md)).

## Consequences

- `snapshot create` and `snapshot revert` work with Windows machines, running or not; a snapshot of a running one
  takes under a second, and a revert boots it in about 15 seconds.
- A snapshot of a running machine keeps what the guest has written to its disk, as after a power cut: files still
  in Windows' cache are not in it. `Write-VolumeCache` in the guest writes them first, as `sync` does in Linux.
- `--memory` fails for machines on this engine.
- Windows no longer offers its recovery environment after failed boots; it boots again.

## Amendments

- Points 1 and 2 are amended by [ADR-0046](0046-hypervisor-disk-io.md): disk writes no longer come only from the vCPUs' exits, so each
  disk stops taking commands and syncs its own image before the clone.
- Points 1 and 3 are amended by [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): TPM commands run on their own queue, so a snapshot waits for
  the one in flight, and a revert swaps the TPM's state folder whole.
- Point 2 is amended by [ADR-0053](0053-disk-image-cloning-and-compaction.md): the pause clones the disks and the variable store with `COPYFILE_CLONE_FORCE`,
  gives each copy its own data before it ends, and stops the guest's counter.
- Point 4 is amended by [ADR-0060](0060-stops-wait-for-windows-servicing.md): new machines set `bootstatuspolicy DisplayBootFailures` and leave Windows RE on, since two
  reverts in a row of snapshots taken after the sign-in screen boot Windows under that policy; machines made
  before keep their settings.
- Point 2's refusal of memory, and the consequence that `--memory` fails, are superseded by [ADR-0064](0064-hypervisor-memory-and-suspend.md):
  a snapshot saves the memory and every device when asked.
- Points 2 and 3 are amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): a snapshot keeps the real-time clock's file, and a revert puts
  it back.
- Points 2 and 3 are amended by [ADR-0172](0172-firmware-updates-between-bitlocker-suspend-and-resume.md) (2026-11-10): a snapshot holds `firmware.fd` and its
  record, which a revert and a clone of it take back.

Tests: `IntegrationTests.Windows`, `FileMachineStoreTests`.
