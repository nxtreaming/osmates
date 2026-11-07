# ADR-0076: The engine describes its processors and caches, and tells how busy each machine is and what it costs the Mac

- Status: accepted. Amends [ADR-0021](0021-hypervisor-acpi.md) point 1, whose MADT now puts 16 CPUs in each Aff1
  value, and its consequence "No PPTT, IORT or DBG2 yet": the engine adds a PPTT and a DBG2, and no IORT. Amends
  [ADR-0039](0039-hypervisor-smbios.md) points 2 and 5, which described no cache, and its consequence on the PPTT:
  type 7 structures describe the vCPU's caches, type 4 names them, and `SMBIOSTables` also takes the caches. Amends
  point 1 of [ADR-0070](0070-engine-threads-run-at-user-initiated-qos.md): the machine's own queue runs at
  user-initiated QoS too, for the activity meter. Adds `processors` after `smbios` and `activity` after `pause` to
  point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md), 53 steps in all. Records a grey area under
  [ADR-0002](0002-public-apis-only.md). Roadmap WE-15 and the rest of WE-17. Measurements added on 2026-10-27, after
  group run 3: `top` reads a process's CPU below the kernel's CPU time, which point 6 reports.
  Point 2 is amended by [ADR-0096](0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md): type 4's
  maker, name, ID and speeds are the machine's processor; its cache handles, type 7 and the PPTT keep following the
  Mac's vCPU configuration.
  Point 8 is amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 5): the library's Overview has a Usage section while the machine runs, Guest CPU and
  Mac CPU every 5 seconds while the window is active, beside the memory OSMates takes for it
  ([ADR-0149](0149-a-running-machines-worker-keeps-to-a-memory-budget-and-osmates-says-when-it-passes-it.md)). The app
  shows no Power: the watts stay in `vm info` and `vm_info`'s line and in `MachineInfo.activity.watts`, which
  `vm info --json` and `vm_info`'s structured content carry. `LibraryUITests.testShowsTheActivityOfARunningEngineMachine`
  is now `MachineOverviewUITests.testShowsTheUsageOfARunningEngineMachine`, which finds Guest CPU and Mac CPU and no
  Power. Evidence: `LibraryModelTests.followsTheSelectedMachinesActivityWhileActive`,
  `VirtualMachineToolboxTests.describesActivity` and that UI test.
- Date: 2026-10-24
- Evidence: `ACPITablesTests` (`describesTheProcessorTopology`, `chainsTheSharedLevelsWithinThePackage`,
  `describesTheDebugPort`, `placesSixteenCPUsInEachAffinityGroup`, `describesNoCachesWhenTheVCPUReportsNone`,
  `leavesOutAnAssociativityAbovePPTTsRange`, `pointsFromTheRootToEveryTableWithValidChecksums`),
  `SMBIOSTablesTests.describesTheCaches`, `ProcessorCacheTests`, `ActivityMeterTests`,
  `VirtualCPUTests.countsTheTimeTheGateHoldsItAsIdle`, `VirtualMachineRunnerTests`
  (`reportsTheMachinesActivity`, `reportsNoActivityWhilePaused`), `VirtualMachineSupervisorTests`
  (`showsTheActivityOfARunningMachine`, `showsNoActivityOfAStoppedOrPausedMachine`,
  `showsTheRestOfTheInfoWhenTheWorkerDoesNotTellItsActivity`),
  `VirtualMachineToolboxTests.describesActivity`, `MessageEnvelopeTests.roundTripsActivity`,
  `LibraryModelTests.followsTheSelectedMachinesActivityWhileActive`, `WindowsSuitePlanTests.listsTheSuitesSteps`,
  `LibraryUITests` (`testShowsTheActivityOfARunningEngineMachine`, `testStartsAMachineAndShowsItsThumbnail`); `IntegrationTests.HypervisorEngine`
  (`describesItsProcessorsAndCaches`, `reportsWhatTheGuestAndItsProcessDo`, `describesTheMachineWithSMBIOS`),
  `IntegrationTests.Windows` (`processors`, `activity`), `IntegrationTests.CloudImages`; probes of
  Hypervisor.framework's vCPU configuration and GIC on the development Mac (M4 Pro, macOS 27.0), in Context; a process
  spinning on 4 threads, read by `top`, `getrusage` and `ps`, in Measurements

## Context

What the engine told a guest about its processors:

- The tables were the FADT, MADT, GTDT, MCFG, SPCR, TPM2 and DSDT. Each vCPU had a GIC CPU interface in the MADT, with
  its index as its UID and in Aff0 of its MPIDR, and an `ACPI0007` device with the same `_UID`. SMBIOS type 4 named no
  caches, and there was no type 7.
- Without a PPTT, Windows made each vCPU a processor of its own ([ADR-0039](0039-hypervisor-smbios.md)). Linux on
  arm64 takes its topology from a PPTT or a device tree, and otherwise makes each CPU a core of its NUMA node's
  package. It reads cache levels and types from `CLIDR_EL1`, and sizes and sharing only from a PPTT, so it showed no
  sizes.
- A PPTT is a tree of processor nodes, each with flags (physical package, ACPI processor ID valid, thread, leaf,
  identical implementation), a parent and private resources, and of cache nodes with size, sets, ways, attributes and
  line size. A leaf's ACPI processor ID is its MADT UID. The WDK defines the same structures. QEMU's virt machine
  writes revision 2, whose cache nodes are 24 bytes; revision 3 adds a cache ID. Windows reports packages, cores,
  caches and each core's efficiency class through `GetLogicalProcessorInformationEx`; the class is nonzero only on
  heterogeneous systems.
- Hypervisor.framework's vCPU configuration, which needs no VM, reports `CLIDR_EL1` 80000023h and, through
  `CCSIDR_EL1`, a 128 KiB level 1 instruction cache (512 sets, 4 ways, 64-byte lines), a 64 KiB level 1 data cache
  (128, 8, 64) and a 4 MiB unified level 2 (2048, 16, 128). On the M4 Pro these are the efficiency cores' sizes; its 8
  performance cores share 16 MiB level 2 caches in groups of 4. A guest's `CLIDR_EL1` and `CCSIDR_EL1` read the
  configuration's. EDK2's processor driver for Arm hardware describes each cache in an SMBIOS type 7 and links type
  4's level 1 handle to the data cache.
- No API puts a thread on a kind of core; Apple's guidance is QoS ([ADR-0070](0070-engine-threads-run-at-user-initiated-qos.md)).
- An IORT maps a root complex's requester IDs to ITS groups and SMMUs. Hypervisor.framework's GIC has a distributor,
  redistributors and an MSI frame, and no LPIs, so no ITS; the engine has no SMMU. Linux takes the MSI frame from the
  MADT for PCI MSIs without an IORT, and Windows already takes MSI-X from it. QEMU's virt machine has written an IORT
  since 2025 also without an ITS, then with one root complex and no mappings, for its SMMU's data.
- Microsoft requires a debug port and describes it in DBG2, whose port type, subtype and registers its kernel
  debugger reads. The PL011 is serial subtype 0003h.
- A GICv3 SGI's target list covers 16 values of Aff0. Hypervisor.framework's GIC supports range selectors and up to 64
  vCPUs. KVM and QEMU's virt machine put 16 CPUs in each Aff1 group.

What OSMates told about a running machine: nothing. Activity Monitor lists every worker under one name.

- `hv_vcpu_get_wait_for_interrupt_time` (macOS 27) gives the time a vCPU waited at WFI, in `mach_absolute_time`
  units, to the vCPU's own thread, when the VM has a GIC. With the GIC the framework waits at WFI inside
  `hv_vcpu_run` ([ADR-0046](0046-hypervisor-disk-io.md)). A read takes 3.3 ns.
- A vCPU also waits in the engine: while it is off, at a trapped WFI or a PSCI suspend, and at the gate while a
  snapshot, a full disk or the person's pause holds the guest.
- `getrusage` gives a process's CPU time. No Apple document gives a process's energy. `rusage_info_v6.ri_energy_nj`
  from `proc_pid_rusage`, the same counter as `task_power_info_v2.task_energy`, is declared in the SDK and named in
  nanojoules; four busy threads read 11 W on performance cores and 0.5 W on efficiency cores. Nothing gives a
  thread's energy.
- A Virtualization.framework machine runs in the framework's own process, which the worker cannot measure.

## Decision

1. **PPTT.** Revision 2, after the MADT, as QEMU's virt machine writes it:
   - One package node, physical package and identical implementation, without an ACPI processor ID, as no processor
     container device names one; it holds the caches of level 2 and above, and names the lowest level's.
   - One leaf under it for each vCPU, whose ACPI processor ID is the vCPU's index, with its level 1 caches.
   - The caches are the vCPU configuration's: `CLIDR_EL1` gives levels and types up to the first level without one,
     `CCSIDR_EL1` sets, ways and line size, in its 64-bit form when `ID_AA64MMFR2_EL1.CCIDX` says so, and the size is
     their product. They are what the guest's own registers say, not `hw.perflevel0`'s. Each cache points at the next
     level's cache of its kind, or the unified one, within its own node, as Next Level of Cache is private to the
     node: the level 1 caches point at none. Linux takes a cache a leaf links to for the leaf's own, so a link to the
     package's level 2 would make it private to each vCPU and count it again as a level 3. Data and unified caches
     are write-back with read and write allocation, instruction caches allocate on reads; an associativity above 255
     is left out. If the configuration cannot be read, the worker logs it and no cache is described.
   - One cluster of identical cores: every MADT efficiency class stays 0, and there is no `_CPC`. macOS decides where
     a vCPU runs, so calling some vCPUs performance cores, or grouping them as the Mac's clusters are, would have the
     guest's scheduler plan for a placement nothing keeps.
2. **SMBIOS caches.** One type 7 from the same list for each cache, level by level and instruction before data, as
   EDK2's driver writes them on Arm hardware: internal, enabled, write-back but for instruction caches, and
   associativity by SMBIOS' list. The size is the level's total in the socket, as SMBIOS asks, where EDK2 gives one
   core's: a level 1 cache's size times the vCPUs, where the PPTT gives one instance's. It is in KiB, from 32 MiB in
   64 KiB units in both the 16-bit and the 32-bit fields, and above 2047 MiB in the 32-bit fields alone. Type 4's
   level 1 handle names the level 1 data cache, and its level 2 and 3 handles those levels' caches.
3. **DBG2.** Revision 0, after the SPCR: one serial port, subtype Arm PL011, its 4 KiB of registers at `0x0900_0000`
   with 32-bit access as in the SPCR, and the namespace path `\_SB.COM0`.
4. **No IORT.** Without an ITS or an SMMU it would describe a root complex with no mappings, which neither guest
   needs. It comes with an SMMU, an ITS or PCI passthrough.
5. **MPIDR.** vCPU *n* has Aff0 *n* mod 16 and Aff1 *n* / 16, in the MADT, the device tree and PSCI. Machines of up to
   16 vCPUs keep their MPIDRs. The PPTT stays one cluster: the groups are the GIC's addressing, not caches.
6. **Activity.** Every 5 seconds a running engine machine samples itself, from its own queue:
   - The vCPUs that are on are kicked with `hv_vcpus_exit`, so that one in the guest, or waiting at WFI inside the
     framework, leaves it, and each reads `hv_vcpu_get_wait_for_interrupt_time` at its next exit after the request.
     The meter reads the vCPUs' records 20 ms later.
   - A vCPU is idle while the framework counts it at WFI, and while it waits in the engine: off, at a trapped WFI or a
     PSCI suspend, and held at the gate, whatever holds it. Such a wait reads the framework's count as it begins and
     dates the vCPU's record at the read while it lasts. The guest's busy share is the rest of the vCPUs' time.
   - The Mac's side is the worker's, read at the same moment: CPU time from `getrusage` per second, where 1 is one core
     as in Activity Monitor, and watts from `ri_energy_nj`. It is read in the engine beside the vCPUs' samples it has
     to match, as only this engine runs the guest in the worker's process.
   - The machine's queue, which holds the meter's timer, runs at user-initiated QoS, so that the kick and the read
     stay close together on a busy Mac.
7. **A grey area.** `ri_energy_nj` is public, and only its name gives its meaning. The canary is
   `IntegrationTests.HypervisorEngine.reportsWhatTheGuestAndItsProcessDo`, which needs at least 1 W more while the
   guest spins on 4 vCPUs than while it idles. The fallback is no watts, which every surface handles; the same holds
   whenever the counter stands still while CPU time grows.
8. **Surfaces.** `MachineInfo.activity`, for an engine machine that runs and is not paused; the worker answers nil
   while its machine is paused. `vm info` and `vm_info` print "In the last 5 s the guest's 4 CPUs were 3% busy, and the
   machine took 12% CPU and 0.4 W on the Mac.", and `vm_info`'s structured content carries the figures. The library's
   detail shows Guest CPU, Mac CPU and Power with the rest of the detail every 5 seconds. The machine's window,
   `vm list` and the events show none: the guest shows its own load, and a list would ask every worker.

Rejected:

- PPTT revision 3: it adds a cache ID, which Linux uses for resctrl and `/sys` and Windows for nothing documented.
- `hw.perflevel0`'s cache sizes, where vCPUs mostly run: the guest's registers already say the configuration's, and
  sysctl gives no sets or ways.
- Recording the framework's count on every exit, the read, `mach_absolute_time` and the record's lock: about 10 ns at
  up to 100,000 exits a second per vCPU, for a figure read every 5 seconds. `hv_vcpu_get_exec_time` gives the vCPU's
  cumulative execution time in `mach_absolute_time` units: what the Mac ran it for, not what the guest asked for, and
  its header does not say whether the framework's waits at WFI count. A vCPU thread's CPU time is also what the Mac
  gave it.
- `ri_billed_energy` (work other processes do for the worker, measured 0) and per-QoS CPU times (misattributed).

## Consequences

- Windows sees one package with a core for each vCPU, level 1 caches for each core and one shared level 2, in
  `GetLogicalProcessorInformationEx` and WMI; Linux one package and cluster, a core per vCPU and its caches' sizes. The
  PPTT, SMBIOS type 4 and type 7 agree; `Win32_CacheMemory` and `dmidecode` give each level 1 size as the socket's
  total, `GetLogicalProcessorInformationEx` and `/sys` as one core's. Windows machines installed before see their
  processors change once.
- The guest's caches are the vCPU configuration's, not those of the cores a vCPU runs on, and may change on another
  Mac or after a macOS update; a machine sees new ones at its next boot. A machine restored from saved memory keeps the
  tables of its boot, and a restore does not compare `CCSIDR_EL1`, so its tables and its registers can disagree until
  then. Software that sizes buffers from them is cautious, never wrong.
- A machine with more vCPUs than the Mac has performance cores runs some on efficiency cores, which its guest does not
  know.
- Machines of more than 16 vCPUs, which only a Mac with more processors allows, are covered by the byte tests alone.
- An idle vCPU wakes once every 5 seconds for the sample. The interval stays 5 seconds while the worker of an idle
  Windows machine takes at most 0.5% of a core more than without the meter, and becomes 10 seconds above that. Any
  hold at the gate reads as idle: a snapshot, a full disk, the person's pause, and the hold for the Mac's sleep once
  roadmap WE-08 adds it. The Mac's sleep itself is not counted, as `mach_absolute_time` stands still through it.
- The watts are the worker's own: vCPUs, devices, window and display capture. What WindowServer or the kernel does
  for it is not counted, so display-heavy and disk-heavy guests read low.
- Windows' idle loop may spend time outside WFI, which counts as busy here and idle in Windows.
- Machines on Virtualization.framework show no activity.
- Without an SMMU, Windows' Kernel DMA Protection stays off, as before.
- Kernel debugging over the serial port needs a PL011 that takes input, which the engine does not have
  ([ADR-0018](0018-hypervisor-engine.md)).

## Measurements

`top` against the kernel's CPU time, on 2026-10-27 on the development Mac (M4 Pro, macOS 27.0.1): a process spinning
on 4 threads at nice 20, no machine running, a load average of 7.5 to 10.

| Reader | CPU, 100% a core |
|---|---|
| `top -l 2 -s 5 -pid`, 8 samples | 380.2 to 384.4% |
| `getrusage` in the process, each 5 s | 395.0 to 399.8% |
| `ps -o time=` over 20 s | 393.9% |

`top` reads about 3.5% below `getrusage` and `ps`, which give the kernel's CPU time. At 4 busy cores that is 12 to 16
points. Group run 3 compared `vm info`'s Mac CPU, from `getrusage` (point 6), with `top` within 10 points while a
Windows guest spun on 4 vCPUs, and found `top` 3.7% and 3.6% lower in its two runs. A check of the Mac CPU compares
with the worker's `ps -o time=` over the same 5 seconds, and logs `top`'s figure. Group run 4: `vm info` 399.6%, `ps`
399.7%, `top` 385.7% with Windows spinning on 4 vCPUs.
