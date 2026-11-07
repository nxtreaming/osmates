# ADR-0096: A machine on the engine keeps the processor it was made with

- Status: accepted. Roadmap WE-21. Amends:
  - points 2, 4 and 5 of [ADR-0039](0039-hypervisor-smbios.md), and its consequences on the processor's speeds and
    on another Mac's processor ID: type 4's maker, name, ID and speeds are the machine's processor, and its speeds are
    known;
  - the `0x610F0000` row of [ADR-0057](0057-device-ids.md): the machine's configuration holds it, and the engine sets
    it in every vCPU;
  - point 7 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): the MIDR_EL1 a restore checks is the machine's,
    which the restore's vCPUs get as a start's do;
  - point 2 of [ADR-0076](0076-processors-caches-and-activity.md): type 4's cache handles, type 7 and the PPTT keep
    following the vCPU configuration of the Mac the machine runs on, beside a processor that does not;
  - points 1, 2, 6, 8 and 9 of [ADR-0079](0079-snapshots-and-machine-settings.md): a snapshot's hardware holds the
    processor, which a memory snapshot's revert brings back, and the processor's name changes while the machine is
    shut down, in the Hardware pane and with `vm set --processor-name`;
  - point 3 of [ADR-0033](0033-clones-and-runs.md): a clone keeps its source's processor;
  - point 2 of [ADR-0014](0014-machine-bundles.md): `config.json` holds an engine machine's processor;
  - points 3 and 4 of [ADR-0055](0055-windows-suite-on-a-base-install.md): the inputs' machine holds the standard
    processor, and a base whose `config.json` or manifest has none, or another, is stale.
  - The Hardware pane's part of the ADR-0079 amendment above is amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 part 8): the processor's name is cut from the app for the first beta, a "bring back" task
    in the roadmap; `osmates vm set --processor-name` changes it while the machine is shut down, `vm info` and `vm_info`
    read it, and a memory snapshot's revert still brings it back. Evidence: `MachineSettingsScreenshots`,
    `MachineSettingsUITests`.
- Date: 2026-10-28
- Evidence: `ProcessorModelTests`, `MachineConfigurationTests`, `VirtualMachineSpecTests`, `MachineSettingChangeTests`,
  `MachineLibraryTests`, `VirtualMachineSupervisorTests` (its processor tests), `SMBIOSTablesTests` (the standard
  processor's type 4 byte for byte), `VirtualCPUTests`, `HypervisorRestoreTests`
  (`aMachineWithoutAProcessorNeitherStartsNorRestores`), `MachineSettingsModelTests`, `SnapshotsModelTests`,
  `SnapshotMessageTests`, `VirtualMachineToolboxProcessorTests`, `WindowsSuitePlanTests`.
  A day-0 probe on an M4 Pro (2026-10-28): `hv_vcpu_set_sys_reg` took every MIDR_EL1 written, a guest's MRS read it
  back, and four vCPUs each read their own. Windows 11 build 26300 trapped only `S2_0_C1_C1_4` (OSLSR_EL1), seven times
  per boot (once on vCPU 0, twice on each other vCPU), and no PMU register, in three runs that each went on a minute
  after its agent answered (four boots: the first clone start restarted once). With type 4 at "WE21 Probe CPU" by "WE21
  Maker", 2500 MHz, ID `0x610F0002`, and every vCPU's MIDR_EL1 at `0x610F0001`, `Win32_Processor` and
  `HKLM\HARDWARE\DESCRIPTION\System\CentralProcessor` gave Name, `ProcessorNameString`, Manufacturer and
  `VendorIdentifier` from type 4, `ProcessorId` `00000000610F0002`, `CP 4000` `0x610F0001` on all four CPUs, and
  MaxClockSpeed, CurrentClockSpeed and `~MHz` 3072, as with type 4 unknown. Windows' processor devices are
  `ACPI\<maker>_-_ARMV8_(64-BIT)_FAMILY_8_MODEL_0_REVISION___<n>\0` to `\3`, the maker and the Identifier Windows builds
  from MIDR_EL1; that maker and MIDR_EL1 gave four new devices, named "WE21 Probe CPU", and left the earlier four
  Unknown, which the earlier processor brought back.
  To come, in the group run after the merge, one guest at a time: `IntegrationTests.HypervisorEngine`
  (`describesTheMachineWithSMBIOS`; `keepsTheProcessorItIsGiven`, whether Ubuntu 26.04 reads the MIDR_EL1
  `0x610F0001` it is given on every CPU, live, before and after a suspend and resume from memory, and type 4 as its spec
  names it); `IntegrationTests.Windows` (`smbios`, `stops`, `snapshot-revert`, `memory-snapshot`, `clone`,
  `moved-bundle`) on a clone of `winbase-dd8add0`, whether WMI and the registry give the processor in `config.json`
  and keep it across each step, and a name changed while the clone is shut down;
  `IntegrationTests.Update.suspendsAWindowsCloneAcrossABuild` with an update variant built with another
  `ProcessorModel.standard`, as CONTRIBUTING.md says, whether the clone keeps the processor it was made with.

## Context

- The engine built type 4 at every start from constants of the build and vCPU 0's MIDR_EL1, with every speed unknown
  ([ADR-0039](0039-hypervisor-smbios.md)). A build that changed the name, or a Mac whose vCPUs gave another MIDR_EL1,
  would change what the guest sees, and what programs and licences bound to the processor see.
- Windows fills `Win32_Processor` from type 4: `Name` from Processor Version, `Manufacturer` from Processor
  Manufacturer, `ProcessorId` from Processor ID, `MaxClockSpeed` from Max Speed and `CurrentClockSpeed` from Current
  Speed, by Microsoft's documentation. While the speeds were unknown, WMI and the registry gave 3072 MHz on an M4 Pro.
  Windows keeps each CPU's MIDR_EL1 under `HKLM\HARDWARE\DESCRIPTION\System\CentralProcessor\<n>` as `CP 4000`,
  which LLVM reads to name the host processor.
- SMBIOS 3.9.0 requires a known Max Speed and Current Speed; 0 is unknown. On Arm64 without the SoC ID characteristic,
  Processor ID is MIDR_EL1 and then zero, and Processor Version names the SoC. Strings are UTF-8, and US-ASCII for
  older parsers.
- Hypervisor.framework's `hv_sys_reg_t` has MIDR_EL1, MPIDR_EL1 and the ID_AA64 registers, which
  `hv_vcpu_set_sys_reg` writes on the vCPU's thread. It has no REVIDR_EL1, AIDR_EL1, CTR_EL0, CLIDR_EL1, CCSIDR_EL1 or
  DCZID_EL0; a vCPU configuration only reports the last four. Every Mac's vCPUs give MIDR_EL1 `0x610F0000`, Apple's
  implementer with part 0, which QEMU's hvf code writes too because Apple "deliberately doesn't expose a divergent MIDR
  across systems".
- The vCPUs report a PMUv3, and Hypervisor.framework handles the guest's PMU itself
  ([ADR-0018](0018-hypervisor-engine.md), [ADR-0046](0046-hypervisor-disk-io.md)). A trapped MRS reads 0 on the
  engine, yet Windows shows a speed. macOS has no public API for a core's clock speed.
- `osmatesd` writes `config.json` and has no hypervisor entitlement, so it cannot create a vCPU to read MIDR_EL1.

## Decision

1. **The processor.** `ProcessorModel` in the domain: maker, name, speed in MHz and MIDR_EL1. An engine machine's
   `config.json` has it as `processor`, written when the machine is made, before its first boot. A machine on
   Virtualization.framework has none and may not carry one: the framework sets its guests' processor. Names and makers
   are 1 to 64 characters of printable US-ASCII without a space at either end, the speed is 1 to 65535 MHz, and
   MIDR_EL1's architecture field is `0xF`. A spec file for the engine names it in its firmware boot. A machine or spec
   without one does not start or clone, and says why; the engine checks it again before it makes any vCPU, at a start
   and at a restore.
2. **The standard.** A new machine gets `OSMates`, `OSMates Virtual CPU`, 3072 MHz and `0x610F0000`: the maker, name
   and ID machines had, and the speed Windows showed. A build that changes it changes only machines made after it.
   Nothing takes a processor from the build or the Mac at a start.
3. **SMBIOS.** Type 4 takes the maker, the name, MIDR_EL1 and then zero as Processor ID, and the speed as Max Speed and
   Current Speed. External Clock stays unknown. Its other fields stay as ADR-0039 and
   [ADR-0076](0076-processors-caches-and-activity.md) have them; a test holds the standard processor's structure byte
   for byte, and only an ADR changes it. Types 1 to 3 keep "OSMates".
4. **MIDR_EL1.** Every vCPU is created with the machine's MIDR_EL1, at a start and at a restore of saved memory alike.
   Where Hypervisor.framework does not take it, the machine runs with the Mac's, vCPU 0's log names both, and SMBIOS
   still names the machine's; memory saved with the machine's then does not restore there, since
   [ADR-0064](0064-hypervisor-memory-and-suspend.md) refuses another processor model. MPIDR_EL1 stays the vCPU's index
   (ADR-0076). The engine logs every trapped MRS and MSR at debug level by its encoding, such as
   `Trapped MRS S3_3_C9_C13_0`.
5. **What follows the Mac.** The ID_AA64 registers, CTR_EL0, CLIDR_EL1, CCSIDR_EL1, DCZID_EL0 and REVIDR_EL1, and the
   caches of the PPTT, type 7 and type 4's cache handles. A feature above the Mac's would fault, and the caches cannot
   be written.
6. **Copies and history.** A clone and a throwaway run keep their source's processor: a model many PCs share, which
   the UUID and serial number tell apart. A snapshot's `hardware` holds the processor, a running machine's from its
   run; a memory snapshot's revert puts it back with the processors, memory and display, and a disk snapshot's revert
   keeps today's. A move of the bundle, an update of OSMates and the snapshot before a new version's first start
   ([ADR-0094](0094-a-machines-first-start-on-another-version-saves-it-first.md)) change nothing.
7. **The person's change.** The processor's name changes while the machine is shut down, not suspended and not being
   reverted, as its processors and memory do: `osmates vm set <vm> --processor-name <name>`, and Processor Name in the
   Hardware pane, from the next start. A refused name gives the rule alone. The maker, speed and MIDR_EL1 do not
   change: Windows names its processor devices after the maker and the Identifier it builds from MIDR_EL1, MIDR_EL1
   means something to guest kernels, and decision 8 has no speed setting. MCP gets no tool (ADR-0079 point 9);
   `vm info` and `vm_info` show the processor after the disk.
8. **Speed in Windows.** There is no speed setting. SMBIOS carries the speed in `config.json`. While Windows 11 booted,
   to its agent and a minute on, no PMU register reached the engine, so Hypervisor.framework serves the guest's cycle
   counter. Windows' MaxClockSpeed, CurrentClockSpeed and `~MHz` are its own figure, from that counter, and not type
   4's: 3072 MHz on an M4 Pro with type 4 at 2500 MHz as at 3072. It depends on the Mac and macOS, not on the machine's
   configuration or the build of OSMates.
9. **No compatibility path.** Nothing released wrote an engine machine without a processor. A development bundle from
   before this ADR does not start, clone, take a setting or a display change, or rejoin a worker an earlier build
   started, and a memory revert to a snapshot recorded before it removes the processor. Its `config.json`, its
   snapshot manifests and a Windows test base's manifest get the standard processor by hand; the test base check
   names a missing or other processor.
10. **Layers.** Domain: `ProcessorModel`, `FirmwareBoot.processor`, `MachineConfiguration.processor`,
    `MachineHardware.processor` and `MachineSettingChange.processorName`. Engine: `SMBIOSTables`, `VirtualCPU` and
    `HypervisorMachine.build`'s processor guard. The app, the CLI and the MCP toolbox show it; only the app and the CLI
    change it.

## Consequences

- A Windows machine shows the same processor name, maker, ID and `CP 4000` on every Mac whose Hypervisor.framework
  takes the MIDR_EL1, and after every update.
- SMBIOS gives known speeds, as SMBIOS 3.9 asks.
- A Mac generation or a macOS update can move Windows' processor speed, and OSMates found no public way to set it.
  Each release's soak reads it (roadmap WE-14).
- `L2CacheSize` and the registry's other `CP` values follow the Mac.
- A renamed processor changes the name Windows shows. Its processor devices' instance IDs hold the maker and
  MIDR_EL1, not the name, so Windows should keep them; the probe changed all three at once, and the group run checks a
  name-only change. Microsoft does not document whether activation reads either.
- Machines on Virtualization.framework keep the framework's processor.

## Alternatives not taken

- The Mac's chip name as the default: false after a move, and it tells the guest the host's model.
- Reading MIDR_EL1 from a vCPU when the machine is made: `osmatesd` would need the hypervisor entitlement for a value
  every Mac gives alike.
- Pinning the ID_AA64 registers or the caches: pinned features hide a newer Mac's and fault on an older one, and the
  caches cannot be written. ADR-0064 writes ID registers only to restore saved memory.
- A cycle counter at the machine's speed: Hypervisor.framework handles the PMU, and no PMU register reached the
  engine.
- `_CPC` with a nominal frequency for Windows' speed: ADR-0076 leaves CPPC out so that the guest does not plan for
  performance levels nothing keeps, a CPPC object gives the guest performance registers the engine would have to
  serve, and a Windows on Arm guest elsewhere was reported to ignore CPPC's frequencies.
- A setting for the maker, the speed or the ID, and a change while running: SMBIOS and MIDR_EL1 are read at boot.
- Filling a missing processor at a start: a build's standard would reach an existing machine.
- Refusing the start where Hypervisor.framework does not take MIDR_EL1: the machine would stop working on that Mac
  for a value only some guests read.
