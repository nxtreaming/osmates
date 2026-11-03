# ADR-0097: The engine's guest memory comes from hv_vm_allocate, which the worker's footprint counts once

- Status: proposed. Roadmap WE-22. Accepted once `suspendsLinuxOnTheEngineInARow` has run on this memory with pages
  pushed out (decision 2). Amends [ADR-0064](0064-hypervisor-memory-and-suspend.md):
  - points 6 and 8: a save reads and a restore writes guest memory that `hv_vm_allocate` gives, which no file mapping
    replaces, and the state probe's machine takes its memory the same way and reports the pages it never touched that
    its save or its restore's read brought into memory;
  - its consequence that a restored worker counts each restored page twice.
  - Decision 7 is amended on 2026-11-03 by
    [ADR-0149](0149-a-running-machines-worker-keeps-to-a-memory-budget-and-osmates-says-when-it-passes-it.md): the
    worker's footprint shows against its budget in `vm info`, `vm_info`, the `info` resource and the library.
- Date: 2026-10-28
- Evidence: the day-0 probe (2026-10-28, the rows in the context); `HypervisorRestoreTests` and `FramebufferDropTests`,
  whose machines take `hv_vm_allocate` memory in a test process without the hypervisor entitlement;
  `IntegrationTests.HypervisorEngine.countsGuestMemoryOnce` on the engine before this change (6.02 GiB above boot) and
  with it (3.09 GiB, resumed 2.91 GiB); `restoresEveryRegisterAndTheGIC` with no untouched page brought into memory;
  `suspendsLinuxOnTheEngineInARow` with pages pushed out before its first suspend, and the Windows suite's
  `snapshot-revert`, `memory-snapshot`, `memory-snapshot-loop` and `suspend` on a clone of the suite's base with the
  worker's footprint after them (decision 6), both in the group run on main.

## Context

- The engine gave a machine an anonymous `mmap` of its memory size (`HypervisorMachine`) and mapped it into the VM at
  `0x4000_0000` with `hv_vm_map` ([ADR-0018](0018-hypervisor-engine.md) decision 2). The host reads and writes the same
  pages: a disk read's data, a received frame, the device tree, a restore's read of `memory.bin`, and a save's read of
  every page with data.
- Activity Monitor's Memory column, `top`'s MEM and Xcode's memory gauge show `phys_footprint`, the kernel's ledger of
  a process's dirty memory, which macOS also uses as the process's share of memory pressure (`footprint(1)`).
  `footprint -j` (auxiliary `phys_footprint`) and `proc_pid_rusage` (`ri_phys_footprint`) read the same number.
  `footprint` marks memory deliberately left out of a footprint `(nofootprint)`.
- WE-03 part 4's probe P1 (2026-10-27), on a private mapping of a file: a guest's 256 MiB of writes raised the
  footprint by 256.1 MiB, and the host then writing into those same pages raised it by 256.1 MiB more. Probe P3, on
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
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) part 4 kept the restore a read: mapping `memory.bin` lowered the
  footprint but made the agent answer later and saves of mapped memory slower. Its saves leave out pages `mincore`
  finds neither in memory nor paged out, and read compressed ones, which `MINCORE_PAGED_OUT` marks (its point 21).
- The day-0 probe (2026-10-28, this Mac, an M4 Pro on macOS 27.0.1, a C program on Hypervisor.framework):
  - `hv_vm_allocate` gave 1 GiB and 16 GiB before `hv_vm_create`, and in a process without the hypervisor
    entitlement, whose `hv_vm_create` the framework refused;
  - untouched, the regions raised the footprint by 0.00 MiB, mapped into the VM too; touched, they count in
    `footprint`'s `Untagged` category, not `(nofootprint)`;
  - the host writing 256 MiB, then the guest writing the same pages: +256.1 MiB, then +0.2, against +256.1 and +256.1
    for an `mmap`; the guest writing 256 MiB more, then the host reading them: +256.1, then +0.1, against +256.1 and
    +256.1; 512 MiB that both sides touched counted 512.5 MiB, against 1,024.5 for the `mmap`;
  - a save's `F_NOCACHE` `pwritev` of the region's 576 MiB: +0.0 MiB;
  - a restore's `F_NOCACHE` read of 576 MiB, then the guest writing every restored page: +576.3 MiB, then +0.3, against
    +576.3 and +576.3 for the `mmap`; `pwritev` from and `pread` into the region kept the data;
  - `mincore` gave each of the 16 GiB's untouched pages neither `MINCORE_INCORE` nor `MINCORE_PAGED_OUT`, every touched
    page `MINCORE_INCORE`, and the restore's holes stayed untouched;
  - in a calm window (no input for 11 hours, load 4.4, 2 minutes without memory pressure), a second process pressed
    the Mac's memory until 511.8 MiB of the 512 MiB the guest had written was paged out: every written page was
    `MINCORE_INCORE` or `MINCORE_PAGED_OUT` in each of 8 samples, the untouched half stayed neither,
    `footprint --swapped` counted 511.9 MiB swapped in `Untagged`, and a save and a restore of the region into another
    compared equal over its 1 GiB;
  - the region was not wired (`user_wired_count` 0, nothing in `footprint`'s wired column);
  - a first touch cost 0.75 µs per 16 KiB on the host and 1.30 µs in the guest, against 0.99 and 1.64 µs for the
    `mmap`;
  - `hv_vm_deallocate` after `hv_vm_destroy` returned 0 and the footprint fell by the region's 576.3 MiB; on a region
    the VM still mapped it returned 0 too, the guest still read its data, and the footprint fell at `hv_vm_unmap`.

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
   sides touch twice again (P1), and part 4's times keep the read. Saves work as before: `mincore` finds the pages the
   guest never touched, which are not read, and the compressed ones, which are; `F_NOCACHE` `pwritev` writes the rest.
   `IntegrationTests.HypervisorEngine.suspendsLinuxOnTheEngineInARow` stays the canary of point 21 of ADR-0064, now
   on this memory; this ADR is accepted once it has run with pages pushed out.
3. **The state probe.** `OSMatesStateProbe`'s machine takes its memory from `GuestRAM`. Its save and its restore
   report how many pages from 9 MiB to 63 MiB, which it never writes, `mincore` finds touched after the save and
   after the restore's read, before the restore compares memory: 0. More means `mincore` cannot tell an untouched
   page in this memory, and every save would fill the guest's memory on the host. `restoresEveryRegisterAndTheGIC`
   fails on it.
4. **Every guest alike.** Nothing depends on the guest: Linux machines on the engine, which LX-11 will create, take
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

   On this Mac (2026-10-28), before this change, the worker counted 1.22 GiB at boot, 6.81 GiB after the read and
   7.24 GiB once the guest had written its 3.37 GiB, and the resumed worker, whose restore read 3.80 GiB, 7.27 GiB:
   6.02 and 6.05 GiB above boot, both over the bound. With it: 0.94, 3.63 and 4.03 GiB, and 3.85 GiB after a restore
   that read 3.79 GiB: 3.09 and 2.91 GiB above boot.
6. **Windows.** P3's read-restored workers, 10.3 to 13.5 GiB 30 seconds after a revert, are the number before. With
   this change the worker's footprint is read on the clone the Windows suite ran on (8 GiB, 4 vCPUs, signed in), 60
   seconds after the agent answered, right after `snapshot create --memory`, and 30 seconds after `snapshot revert`.
   Not a gate: how much a Windows guest touches varies from run to run, as P3's spread shows.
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
  the machine boots its disks ([ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md)
  point 12). Nothing is released.
