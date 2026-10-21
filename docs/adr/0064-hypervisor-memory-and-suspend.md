# ADR-0064: The engine saves a running machine's processors and memory, for snapshots with memory and to suspend it

- Status: proposed. Part 1 of roadmap WE-03: the day-0 probes, and the save and restore of the vCPUs, the GIC, the
  guest's counter and the memory, which nothing in the product calls yet. Parts 2 to 4 add the devices, snapshots
  with memory and their revert, the VM Generation ID, and suspend, and amend
  [ADR-0029](0029-hypervisor-snapshots.md) point 2's refusal of memory then. Point 2 uses the snapshot hold of
  [ADR-0053](0053-disk-image-copies-take-the-clone-work.md) as it is.
- Date: 2026-10-19
- Evidence: `MachineStateTests`, `GuestCounterTests`, `MemoryImageTests`, `MachineProcessorsTests`,
  `MachineHoldsTests`, `VirtualCPUTests`; `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC`, which
  runs the state probe, `OSMatesStateProbe`, both ways; the day-0 probes of `docs/spikes/probes/we03`. Every run below
  was on 2026-10-19 on an M4 Pro Mac with 24 GB of memory and FEAT_SME2, macOS 27.0.1 (26A434), its internal SSD under
  APFS. The Windows runs were on throwaway clones of `winbase-409f8a5` (Windows 11 build 26300.9457), one with a log
  of each vCPU's timer registers added to `VirtualCPU` for the run and not kept.

## Context

[ADR-0013](0013-live-snapshots.md) saves a Virtualization machine's memory with `saveMachineStateTo` and restores it
into a new machine. The engine of [ADR-0018](0018-hypervisor-engine.md) has nothing to save it with, so
[ADR-0029](0029-hypervisor-snapshots.md) refuses `--memory` and a revert boots the disk. Roadmap WE-03 asks for the
vCPUs, the GIC, the timers, every device and the memory; suspending a machine when its app quits; a VM Generation ID
that changes at a revert; and a snapshot with memory and a revert of an 8 GiB machine, each in under 10 seconds, 50
times in a row. It is done in four parts. This one saves and restores what the processors hold and the memory.

What Hypervisor.framework gives, from the macOS 27 SDK's headers and Apple's documentation:

- `hv_gic_state_create` takes the GIC's state while no vCPU runs, and `hv_gic_state_get_data` gives "the complete
  serialized state of the device, except for the GIC cpu registers", stable and versioned. `hv_gic_set_state`
  restores it after the GIC and the vCPUs exist and before any vCPU runs, and "can fail if a software update has
  changed the host". The distributor's and redistributors' registers can also be read and written one by one, by
  their GICv3 offsets; there is no GICR_WAKER.
- The ICC registers and every vCPU register are read and written on the vCPU's own thread: the general, SIMD and
  system registers, SME's from macOS 15.2, a pending SError from macOS 27. Entering or leaving streaming mode zeroes
  the Z and P registers and sets FPSR's flags.
- `hv_sys_reg_t` has the EL1 registers, the pointer authentication keys, the debug registers, MIDR_EL1, the ID_AA64
  registers, the virtual timer, and the physical timer when the machine has a GIC. It has no PMU register.
- `hv_vcpu_set_vtimer_offset` sets `CNTVCT_EL0 = mach_absolute_time() - offset`, and `mach_absolute_time` counts from
  the host's last boot.
- `hv_vm_map` maps one region made with `mmap` or `mach_vm_allocate`.

The engine already holds its vCPUs out of the guest for a snapshot of its disks, with the guest's counter standing
still ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)), and every vCPU follows one count of the time the
machine was held.

The day-0 probes measured what the design could only assume:

- **Memory to a file.** 8 GiB of memory without zeros, written in 64 MiB stripes with `F_NOCACHE`, then
  `F_FULLFSYNC`: 16.3 s on one thread, 3.9 s on four, 4.5 s on eight. Read back into new memory: 2.2 s on one or four
  threads, 2.7 s on eight. With half the 1 MiB blocks zero and a quarter of the other blocks' 16 KiB pages, leaving out
  the zero pages wrote 3,060 MiB in 50,195 runs in 3.5 s, and reading them back took 2.3 s. APFS had filled 50 MiB of
  the gaps after the sync, and no more 35 s later; punching the 50,181 runs of zeros took 1.3 s on one thread and gave
  that room back. Leaving out only whole zero 1 MiB blocks wrote 4,082 MiB in 2.6 s, which APFS took as 5,053 MiB until
  it was punched, and read back in 0.7 s.
- **What the framework takes.** All 109 EL0 and EL1 registers of `hv_sys_reg_t` that the engine saves read and take
  their value back, 16 breakpoints and 16 watchpoints among them, but ACTLR_EL1 takes only its TSO bit. A vCPU starts
  with a vtimer offset of 0. Every ID_AA64 register takes its own value back, and every one with a field above zero
  takes a lower value too. The vCPU configuration's ID_AA64PFR0_EL1 leaves out the GIC (bits 27:24 at 0) that a vCPU
  of a machine with a GIC reads as 1. The GIC has SPIs 32 to 1019, and its data takes 126,529 bytes. SME's largest
  vector is 64 bytes.
- **Restoring in another process.** The state probe saved two vCPUs running a small guest and restored them into a new
  VM in another process, through the GIC's data and through its registers alone. Both ways every register read back
  as saved: the system, ICC, SME, debug and timer registers, the running priority, the SError and every register of
  the GIC. The GIC's data, read again after the registers alone restored it, equalled the saved data. The guest then
  took its pending SPI and SGI, its virtual timer and its physical timer on both vCPUs. Its virtual count when it
  unmasked interrupts was within 0.1 ms of the saved count plus the time since the probe let it run.
- **The physical counter.** The guest's CNTPCT_EL0, read right after CNTVCT_EL0, was 8 to 78 µs above it, while it
  trailed `mach_absolute_time` by the 56 to 60 ms the saving process held its machine before the guest ran, and by
  0.16 s and 3.8 s in one run's restoring processes. Hypervisor.framework offsets the guest's physical counter by the vtimer offset
  too, on this Mac.
- **Windows.** Build 26300.9457 ships `wgencounter.inf`, which binds `VM_Gen_Counter` on Arm64 to `vmgencounter.sys`,
  the service `gencounter`. The log read each vCPU's CNTV_CTL_EL0, CNTP_CTL_EL0 and CNTP_CVAL_EL0 as it powered off,
  at the restart of a clone's first start and at its shutdown 3 minutes later, after a pause and a resume, and at its
  thread's end. Each time each of the 4 vCPUs had CNTP_CTL_EL0 at 4, disabled, and CNTP_CVAL_EL0 at 0: Windows did
  not set the physical timer. CNTV_CTL_EL0 was 2, masked and disabled, at the shutdown. The log would also have
  counted the timers at each WFI the engine handled, but the engine handled none: with the GIC, Hypervisor.framework
  waits at WFI inside `hv_vcpu_run` ([ADR-0046](0046-hypervisor-disk-io.md)). So it has no count of the timers' use
  in between.
- **Not checked.** The counter's base across a sleep of the host: the development Mac is in use and is not put to
  sleep.

## Decision

1. **A saved state.** A folder with two files:
   - `memory.bin`: the guest's RAM from `0x4000_0000`, a sparse file of the machine's memory size;
   - `machine.plist`: a binary property list of `MachineState`, with its format number, when it was saved, the host's
     macOS build, the processor the guest saw, the guest's virtual counter, the machine's reset count, the GIC and
     each vCPU. Parts 2 to 4 add the machine's shape, its devices and its VM generation.

   A property list keeps the GIC's data and the registers raw, where JSON would need base64. Both files are the user's
   only and on permanent storage (`F_FULLFSYNC`) when the save returns. Nothing is released, so the format stays 1
   whatever its shape, and no older shape is read. After 1.0, each release resumes the previous release's saved
   state, with a test at each change of the format.

2. **Holding.** A save takes the snapshot hold of [ADR-0053](0053-disk-image-copies-take-the-clone-work.md): no vCPU is
   in the guest, and the guest's counter stands still from when the last one left, so the value saved is the one the
   guest reads. Each vCPU has a mailbox. Work posted to it runs on the vCPU's own thread, which Hypervisor.framework
   requires for its registers, while the vCPU waits out the hold at the machine's gate or waits to power on. Whoever
   posts holds the machine first. A vCPU whose thread has ended fails the work. The gate, `MachineGate`, has the
   holds, the count of vCPUs in the guest and the stop; the engine's machine and the state probe both hold their
   vCPUs with it.

3. **vCPUs.** Each vCPU saves, on its own thread:
   - X0 to X30, PC, CPSR, FPCR, FPSR and Q0 to Q31;
   - every EL0 and EL1 register of `hv_sys_reg_t` that it read and took back at its creation. That leaves out the ID
     registers, MPIDR_EL1 and CNTP_TVAL_EL0, which is CNTP_CVAL_EL0 seen from the count;
   - the ICC registers SRE, CTLR, IGRPEN0, IGRPEN1, PMR, BPR0, BPR1, AP0R0 and AP1R0, and the read-only RPR to compare;
   - a pending SError, the vtimer's mask, and whether the engine injected the timer's interrupt;
   - with SME, PSTATE.SM and PSTATE.ZA; the Z and P registers while streaming, and ZA and ZT0 while ZA is on, at the
     largest vector length;
   - whether it is on and since which reset, or the CPU_ON start it has not taken yet.

   vCPU 0 also gives the ID registers its guest reads. With its MIDR_EL1 and the host's CTR_EL0, CLIDR_EL1 and
   DCZID_EL0 they are the processor's identity.

   A restore first writes the ID registers into every vCPU on its thread and reads them back to check them, but
   ID_AA64DFR0_EL1, which stays as at creation like MPIDR_EL1. After the GIC it writes, on each vCPU's thread, in this
   order:
   1. the system registers;
   2. the SME state, which zeroes Z and P and sets FPSR's flags, then Z, P, ZA and ZT0;
   3. Q, unless streaming, where Q is the low bits of Z; then the general registers;
   4. the ICC registers that differ;
   5. the SError, the counter's offset, the vtimer's mask.

   The vCPU then starts where it was, without the warm reset's registers: on, or with the CPU_ON start it had not
   taken, as of the restoring machine's last reset, which stands for the saved machine's. A start of an earlier reset
   is dropped, as the saved machine would have. A running priority that differs after the restore is logged.

4. **GIC.** It is saved both ways:
   - `hv_gic_state`'s data, which leaves out the CPU interfaces;
   - the registers: GICD_CTLR and, for every SPI of the host, IGROUPR, ISENABLER, ISPENDR, ISACTIVER, IPRIORITYR,
     ICFGR and IROUTER; and for each vCPU, on its thread, its redistributor's IGROUPR0, ISENABLER0, ISPENDR0,
     ISACTIVER0, IPRIORITYR0 to 7, ICFGR0 and ICFGR1.

   A restore calls `hv_gic_set_state` after the vCPUs exist and before any runs. When the framework refuses it, or the
   save had no data, the registers go back: GICD_CTLR, then each redistributor on its vCPU's thread, then the
   distributor. Each register's interrupts are disabled first; then come their group, route and configuration, their
   priority, their pending and active state, and their enables last. The ICC registers follow either way. A refusal
   on both paths fails the restore with the framework's result code. The engine has no ITS, so no LPI tables are
   missing from the registers.

5. **The guest's counters.** The machine saves one value of the virtual counter. A restore reads `mach_absolute_time`
   once and gives every vCPU the same offset, `now &- saved`. The subtraction wraps: after a host restart `now` is
   usually below the saved counter. The machine's holds keep that offset apart from the time the counter stood still,
   which the guest agent's reply deadlines leave out, and stand the counter still until the restored machine runs, so
   the guest's counter goes on from the saved value then. Each vCPU enters the guest with the two added.

   The guest's physical counter reads as its virtual one, so both timers' compare values are saved and restored as
   they are, and each deadline keeps its distance. The state probe checks that the two counters agree, so a Mac or a
   macOS on which the physical count were the host's fails `restoresEveryRegisterAndTheGIC`.

6. **Memory.** Four threads of `DispatchQueue.concurrentPerform` write `memory.bin` in 64 MiB stripes with `pwrite` to
   a file opened with `F_NOCACHE`. They leave out the 16 KiB pages of zeros. A page that `mincore` finds neither in
   memory nor paged out was never touched, and is left out without being read, as a read would have the host fill
   it. XNU reports a page its compressor holds as paged out, so such a page is read. After `F_FULLFSYNC` they punch the runs between the data they wrote into holes, as APFS fills some of the
   gaps, and `F_FULLFSYNC` again. A failed write removes the file, and a full volume is named as such.

   A restore reads the regions that `SEEK_DATA` and `SEEK_HOLE` give, cut at the stripes, with four threads and
   `F_NOCACHE`, into memory nothing has written since it was mapped. Holes stay zero there and are not even touched.

7. **Checks.** A restore refuses a state, naming what differs, when it has:
   - another format;
   - another processor model: MIDR_EL1, CTR_EL0, CLIDR_EL1 or DCZID_EL0;
   - an ID register field above this host's, at the field widths of Arm's ID scheme: a bit for most of SME's features,
     8 bits for the debug counts, 4 bits elsewhere, the fields Arm makes signed compared as signed;
   - an ID register the framework does not take back;
   - another number of vCPUs, registers missing or of another size, a system register the vCPUs here do not take, or
     SME on a host without it or at another vector length;
   - a vCPU on from an earlier reset than the machine's last, or no vCPU on or about to start, as in a save during a
     reset;
   - a GIC of other interrupts;
   - a file that does not decode.

   Nothing is written into the machine before these pass, but the ID registers, which only their writes check. Every
   vCPU's are written and read back before the GIC or any other register. A restore that fails after them leaves a new
   machine, which is discarded.

8. **The state probe.** `OSMatesStateProbe` is an executable of the package. It imports the engine for testing, so it
   builds in Debug only, and `make integration` signs it ad hoc with the hypervisor entitlement.
   - `save` runs a small guest on two vCPUs of a machine that counts two resets. It gives every register it can a value
     of its own, the GIC SPIs and SGIs enabled, pending, active and routed to either vCPU, SME's registers, and both
     timers. Then it holds the machine and saves it with the engine's code, its gate included, and lists what the
     framework accepts.
   - `restore` restores into a new VM in another process, of a machine that never reset, preferring the GIC's data or
     with its registers alone. It reads everything back and compares it, the GIC's data included, then lets the guest
     run: the guest takes the pending interrupts and both timers, on counters that went on from the save.

   `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC` runs both ways on every `make integration`. A
   macOS update that takes away a register the engine saves, SME or the GIC's data shows up there.

## Consequences

- Saving and restoring the processors and memory works across processes on this Mac, through either way of restoring
  the GIC. Nothing in the product calls it yet: parts 2 to 4 add the devices, snapshots with memory, their revert,
  the VM Generation ID and suspend.
- Writing 8 GiB of memory takes about 4 s and reading it about 2 s on the development Mac, inside WE-03's 10 seconds
  with the devices and a worker's start still to come. A guest whose memory has many scattered pages of zeros writes
  a smaller file and reads its data back at about a third of the dense rate, so reading it takes about as long as a
  dense guest's memory.
- Saved memory takes the room of the guest's pages that hold data. Pages the guest never touched stay out of the
  host's memory through a save, and pages a restore leaves as holes until the guest touches them.
- The PMU is not saved: a guest that counted with it finds its counters started over.
- A state saved while the guest reset is refused at its restore. Part 2, which saves running machines, keeps a save
  from overlapping a reset.
- A state saved on one Mac model is refused on another. After a macOS update that changes the GIC's data, the
  registers restore it; an update that takes away a feature the guest saw, or no longer takes an ID register back,
  makes the state unusable.
- The guest's physical counter follows its virtual one, and Windows does not set its physical timer, so nothing of
  the physical timer needs rebasing on this Mac. If another Mac's physical count were the host's, the probe's
  integration test shows it, and its deadline would then need rebasing.
- Windows 11 has the driver for the VM Generation ID's device that part 2 adds.
- Whether the guest's counters behave across a sleep of the host is still to check, with WE-08.
- The state probe needs ad hoc signing with the hypervisor entitlement on the Mac that runs the integration tests.
