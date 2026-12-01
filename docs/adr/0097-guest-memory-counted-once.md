---
status: accepted
date: 2026-10-28
---

# ADR-0097: The engine's guest memory comes from hv_vm_allocate, which the worker's footprint counts once

## Context

- The engine gave a machine an anonymous `mmap` of its memory size (`HypervisorMachine`) and mapped it into the VM at
  `0x4000_0000` with `hv_vm_map` ([ADR-0018](0018-hypervisor-engine.md) decision 2). The host reads and writes the same
  pages: a disk read's data, a received frame, the device tree, a restore's read of `memory.bin`, and a save's read of
  every page with data.
- Activity Monitor's Memory column, `top`'s MEM and Xcode's memory gauge show `phys_footprint`, the kernel's ledger of
  a process's dirty memory, which macOS also uses as the process's share of memory pressure (`footprint(1)`).
  `footprint -j` (auxiliary `phys_footprint`) and `proc_pid_rusage` (`ri_phys_footprint`) read the same number.
  `footprint` marks memory deliberately left out of a footprint `(nofootprint)`.
- A memory probe (2026-10-27), on a private mapping of a file: a guest's 256 MiB of writes raised the
  footprint by 256.1 MiB, and the host then writing into those same pages raised it by 256.1 MiB more. Another probe, on
  the product's anonymous memory: a read-restored 8 GiB Windows worker counted 7.8 to 8.0 GiB right after reading 7.7
  to 7.9 GiB of `memory.bin`, and 10.3 to 13.5 GiB 30 seconds later as the guest ran (nine cycles).
- A thread on Apple's developer forums (`developer.apple.com/forums/thread/851651`, 2026-10) found the same on macOS
  27.0.1: a page only the host wrote counts once, one only the guest wrote counts once, one both wrote counts twice,
  and the Mac's anonymous and compressed memory does not grow, so the second count is the ledger's, not a copy. The
  result was the same with `MAP_SHARED`, `mach_vm_allocate` and a named memory entry mapped twice. The accepted answer:
  "You can use the `hv_vm_allocate()` APIs to create regions that aren't counted per mappings"; the asker confirmed it.
- The SDK's `hv_vm_allocate.h`, macOS 12.1 on Apple silicon: "Allocate anonymous memory suitable to be mapped as guest
  memory", with `VM_PROT_DEFAULT`; "This API enables accurate memory accounting of the allocations it creates"; the
  size is a multiple of `PAGE_SIZE`; the memory goes back with `hv_vm_deallocate`. Its one flag is
  `HV_ALLOCATE_DEFAULT`.
- Apple's page for `hv_vm_map` asks for host memory that is "a single VM region".
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) kept the restore a read: mapping `memory.bin` lowered the
  footprint but made the agent answer later and saves of mapped memory slower. Its saves leave out pages `mincore`
  finds neither in memory nor paged out, and read compressed ones, which `MINCORE_PAGED_OUT` marks (its point 21).
- A probe of `hv_vm_allocate` on macOS 27.0.1 confirmed it. The region can be made before `hv_vm_create`; untouched,
  it counts nothing and `mincore` marks its pages neither in memory nor paged out; a page both the host and the guest
  touch counts once (512 MiB counted 512.5 MiB, against 1,024.5 for an `mmap`); `F_NOCACHE` saves and restores keep
  the data and count once; pages macOS pushes out read `MINCORE_PAGED_OUT` and save and restore whole; the region is
  not wired; a first touch costs no more than on an `mmap`; and `hv_vm_deallocate` gives the memory back.

## Decision

1. **One allocation.** `GuestRAM` takes the machine's memory, its spec's size in whole mebibytes, from
   `hv_vm_allocate` with `HV_ALLOCATE_DEFAULT` when the machine is made. The build maps it whole at `0x4000_0000`,
   read, write and execute, after `hv_vm_create`. It goes back with `hv_vm_deallocate` when the machine goes, after
   the machine's end destroyed the VM. A refusal fails the start with the framework's code, as a failed `mmap` did.
   Devices, the framebuffers, fw_cfg, the device tree and the generation counter reach it through `GuestMemory` as
   before. The firmware's two banks stay mappings of their files: they are files, and `hv_vm_allocate` gives only
   anonymous memory.
2. **Restores read into it; saves ask `mincore`.** `MemoryImage` reads the data of `memory.bin` into the allocation,
   and the holes stay untouched. Nothing maps the file in its place: a private file mapping counts the pages both
   sides touch twice again, and the measured restore times keep the read. Saves work as before: `mincore` finds the pages the
   guest never touched, which are not read, and the compressed ones, which are; `F_NOCACHE` `pwritev` writes the rest.
   `IntegrationTests.HypervisorEngine.suspendsLinuxOnTheEngineInARow` stays the canary of point 21 of ADR-0064, now
   on this memory, and passes with pages pushed out.
3. **The state probe.** `OSMatesStateProbe`'s machine takes its memory from `GuestRAM`. Its save and its restore
   report how many pages from 9 MiB to 63 MiB, which it never writes, `mincore` finds touched after the save and
   after the restore's read, before the restore compares memory: 0. More means `mincore` cannot tell an untouched
   page in this memory, and every save would fill the guest's memory on the host. `restoresEveryRegisterAndTheGIC`
   fails on it.
4. **Every guest alike.** Nothing depends on the guest: Linux machines on the engine, once their creation is supported, take
   the same `HypervisorMachine`. Virtualization.framework machines keep their memory in the framework's own process
   and do not change.
5. **Measuring.** `phys_footprint` as `proc_pid_rusage` gives it, the number Activity Monitor and `footprint` show.
   `IntegrationTests.HypervisorEngine.countsGuestMemoryOnce` starts Ubuntu 26.04 on the engine with 4 vCPUs, 4 GiB
   and a sparse 6 GiB data disk. Once it booted, the guest reads 4 GiB of the data disk through the page cache, then
   writes a byte into every 4 KiB page of an allocation of all its available memory but 128 MiB, and does so again
   every 10 seconds. The worker's footprint:
   - is at most 2 GiB at boot: nothing charges the 4 GiB up front;
   - grows by at most 4.2 GiB from boot to the first full write: a page counts once;
   - grows by at least the bytes the guest wrote less 1 GiB: the pages it writes count at all. The 1 GiB covers pages
     the guest touched and freed before boot ended, which the number at boot already holds.

   The machine then suspends and resumes. Once the guest has written every page again, the new worker's footprint is
   at most 4.2 GiB above the first worker's at boot, and at least what its restore read less 0.25 GiB.
6. **Windows.** The measured read-restored workers, 10.3 to 13.5 GiB 30 seconds after a revert, are the number before. With
   this change the worker's footprint is read on the clone the Windows suite ran on (8 GiB, 4 vCPUs, signed in), 60
   seconds after the agent answered, right after `snapshot create --memory`, and 30 seconds after `snapshot revert`.
   Not a gate: how much a Windows guest touches varies from run to run, as the measured spread shows.
7. **No figure of OSMates' own.** Activity Monitor, `top` and `footprint` now show the worker's real use; `vm info`,
   the library and MCP show no memory figure, as before.

## Consequences

- A worker counts its guest's touched memory once, plus its own: 4.03 GiB for the 4 GiB Ubuntu of decision 5 once it
  had read 4 GiB and written its memory, where it counted 7.24 GiB before.
- A reverted or resumed 8 GiB Windows counts about the memory it read and touched, where the read counted 10.3 to
  13.5 GiB 30 seconds after a revert before.
- A snapshot with memory or a suspend no longer raises a running worker's footprint by the pages it reads.
- Activity Monitor, `top` and macOS's per-process accounting see a worker at its guest's size, not up to twice it.
  The Mac's physical memory use does not change: the second count was the ledger's alone.
- The guest's memory still never shrinks while the machine runs: pages the guest freed stay counted, as before.
- The accounting is the framework's, documented only as "accurate memory accounting". A macOS that counts these pages
  twice again, or not at all, fails `countsGuestMemoryOnce` with its numbers; one that stops marking their compressed
  pages fails `suspendsLinuxOnTheEngineInARow` on a Mac nobody uses.
- The engine's revision changes with its sources, so memory saved by an earlier build is refused at its restore and
  the machine boots its disks ([ADR-0093](0093-daemon-updates-restore-running-machines.md)
  point 12). Nothing is released.

## Amendments

- Amends [ADR-0064](0064-hypervisor-memory-and-suspend.md):
- [ADR-0097](0097-guest-memory-counted-once.md): points 6 and 8: a save reads and a restore writes guest memory that `hv_vm_allocate` gives, which
  no file mapping replaces, and the state probe's machine takes its memory the same way and reports the pages
  it never touched that its save or its restore's read brought into memory;
- [ADR-0097](0097-guest-memory-counted-once.md): its consequence that a restored worker counts each restored page twice.
- Decision 7 is amended on 2026-11-03 by [ADR-0149](0149-worker-memory-budget-and-notifications.md): the worker's footprint shows against its budget in
  `vm info`, `vm_info`, the `info` resource and the library.
