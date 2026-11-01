# ADR-0039: The Hypervisor.framework engine gives SMBIOS tables, whose system UUID is the machine's identifier

- Status: accepted. Amends [ADR-0020](0020-hypervisor-devices.md), point 1, and the third consequence of
  [ADR-0033](0033-clones-and-runs.md). The VM Generation ID this ADR's consequences leave to WE-03 is part 2 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md). Points 2 and 5 and the consequence on the PPTT are amended by
  [ADR-0076](0076-processors-caches-and-activity.md): a type 7 describes each of the vCPU's caches, type 4 names them,
  `SMBIOSTables` also takes the vCPU's caches, and Windows makes one processor with a core for each vCPU.
  Points 2, 4 and 5, and the consequences on the processor's speeds and on another Mac's processor ID, are amended
  by [ADR-0096](0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md): type 4's maker, name, ID and
  speeds are the machine's processor, from `config.json`, its speeds known, and `SMBIOSTables` takes that processor
  instead of vCPU 0's MIDR_EL1.
  - Its consequence that left a machine made elsewhere to a later ADR is amended by
    [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md): an imported Windows machine's
    identifier is the system UUID Windows saw in the other app.
- Date: 2026-10-09
- Evidence: `SMBIOSTablesTests`, `VirtualMachineSpecTests.refusesAFirmwareMachineWithoutAUsableIdentifier`,
  `IntegrationTests.HypervisorEngine` (`describesTheMachineWithSMBIOS`, `bootsLinuxWithSecureBootAndATPM`),
  `IntegrationTests.Windows` (build 26300: a restart, a revert, a clone),
  `IntegrationTests.AgentCore.clonesRunningMachines`; WMI in Windows 11 build 26100 on an M4 Pro across a stop and
  start, a revert, a move of the bundle and a clone

## Context

Windows learns who made a machine, what it is and which one it is from the firmware's SMBIOS tables:

- `Win32_ComputerSystemProduct.UUID` is the UUID of the System Information structure (type 1). `Win32_ComputerSystem`,
  `Win32_Processor` and `Win32_PhysicalMemory` read types 1, 4 and 17. Microsoft documents no source for
  `Win32_BIOS.SerialNumber`.
- Its computer hardware IDs hash fields of types 0, 1, 2 and 3. Microsoft's SMBIOS guidance for Windows says how to
  fill them:
  - the family does not name the maker;
  - the product is the family, a space and the model;
  - the baseboard product changes when the board does;
  - the SKU may be blank.

  Its list of enclosure types has none for a virtual machine.
- Microsoft does not document what activation hashes. A changed system UUID is commonly reported to cost it.

The engine of [ADR-0018](0018-hypervisor-engine.md) gave no SMBIOS, so EDK2 installed none.

EDK2's ArmVirtQemu takes SMBIOS from fw_cfg as QEMU's virt machine gives it:

- `DetectSmbiosVersionLib` reads `etc/smbios/smbios-anchor` and `etc/smbios/smbios-tables`. It accepts a 24-byte
  SMBIOS 3 entry point whose maximum size is the size of the tables.
- `SmbiosPlatformDxe` adds each structure with its handle until it meets type 127. A structure the firmware rejects is
  only asserted on, and Debian builds for release. With no type 0 in the tables it adds its own: the firmware's
  vendor, version and date, and fixed values for the rest.
- `SmbiosDxe` builds the table the OS reads, with a 64-bit entry point of its own. Nothing measures it into the TPM.

SMBIOS 3.9.0 (DSP0134) requires types 0, 1, 3, 4, 16, 17, 19 and 32. It also requires a system UUID that is set, with
its first three fields little-endian, and known processor speeds.

A machine already has a UUID for its whole life: its identifier, in `config.json` ([ADR-0014](0014-machine-bundles.md)).
It moves with the bundle, snapshots leave it alone ([ADR-0029](0029-hypervisor-snapshots.md)), and a clone or a
throwaway run gets a new one ([ADR-0033](0033-clones-and-runs.md)).

Hypervisor.framework gives the vCPUs of an M4 Pro the MIDR_EL1 610F0000h (Apple, part 0), and only a vCPU that exists
can be asked for it. macOS has no public API for a core's clock speed. Virtualization has no API for the SMBIOS of its
machines.

## Decision

1. **Files.** fw_cfg gets `etc/smbios/smbios-tables` and `etc/smbios/smbios-anchor`, read-only: SMBIOS 3.1.0
   structures, 3.1 being the first version with ARMv8 processors, and a 64-bit entry point whose maximum size is their
   length and whose address is 0.
2. **Structures.** In this order, each with its type in the high byte of its handle:
   - System (1): maker, product, family, serial number and UUID, woken by the power switch. No version or SKU.
   - Baseboard (2): the motherboard in the chassis, with the system's maker, product and serial number.
   - Chassis (3): type Other, safe states, no security, the serial number.
   - Processor (4): one socket with a core for each vCPU, ARMv8, 64-bit, with vCPU 0's MIDR_EL1 as its ID. Its
     speeds are unknown.
   - Memory (16, 17, 19): one array of system memory without error correction, with one device that holds all of the
     machine's memory, mapped from `0x4000_0000`. A size that is not a whole unit of its field rounds up.
   - System boot (32): no errors.
   - End of table (127).

   There is no type 0: the firmware gives its own. No cache outside the processor, slot or OEM string is described.
3. **Identity.** The system UUID is the machine's identifier. The serial number of types 1, 2 and 3 is the first 12 hex
   digits, in capitals, of the version 5 UUID of `<IDENTIFIER>/system` in the namespace
   `0BCB16B9-486F-45F0-8653-C9652321A0CC`, where the engine's disks and USB devices take theirs. The identifier is in
   capitals, as `vm info` and Windows show it: `00112233-4455-6677-8899-AABBCCDDEEFF` gives `489E70FC5533`. Neither is
   stored. A spec for this engine whose identifier is all zeros or all ones, which SMBIOS reads as none, is refused.
4. **Names.** OSMates makes the system, the board, the chassis and the processor. The family is "Virtual Machine". The
   product and the board are "Virtual Machine Arm64". The processor is "OSMates Virtual CPU".
5. **Building.** `SMBIOSTables` is a function of the spec's identifier, CPU count and memory size, and of the
   processor's ID, as `ACPITables` is of its inputs. `MachineIdentity` derives its serial number, and those of the
   machine's devices, from the identifier. The machine builds fw_cfg after its vCPUs exist and before vCPU 0 powers on.

## Consequences

- `Win32_ComputerSystemProduct.UUID` in Windows and `product_uuid` in Linux, in lower case, give the identifier that
  `vm info` shows. `Win32_BIOS.SerialNumber`, `IdentifyingNumber` and the board's and the chassis's serial numbers give
  the serial number.
- A machine keeps its UUID and serial number across starts, resets, snapshots, reverts and moves of its bundle. A clone
  and a throwaway run get new ones, so Windows sees another machine. OSMates does not activate Windows
  ([ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md)).
- The names and the chassis type feed Windows' hardware IDs, and WMI reports the serial number, so none of them changes
  once released. After release, a change to the devices every machine gets is a new board. By Microsoft's guidance it
  then gets a new baseboard product, and that change's ADR says how.
- Type 0 is EDK2's fallback: "Debian distribution of EDK II", the firmware's version and date. It departs from SMBIOS:
  - a BIOS segment of E800h, where SMBIOS wants 0 on UEFI;
  - a 64 KiB ROM;
  - characteristics not supported;
  - release 0.0.

  It changes with the bundle's firmware.
- The processor's speeds are unknown, which SMBIOS' required data does not allow. Windows does not take them: WMI and
  Windows' registry give 3072 MHz on an M4 Pro.
- Without a PPTT (roadmap WE-17), Windows makes each vCPU a processor with one core. The first has type 4's name, ID
  and enabled cores.
- Windows reads a memory device's Size while its Extended Size is 0, so WMI counts all of the machine's memory.
- Another Mac may give another processor ID.
- Windows machines installed before this see their hardware change once.
- Nothing tells Windows that a machine was reverted or cloned. ACPI's VM Generation ID would; roadmap WE-03 adds it for
  reverts.
- Whether a machine made elsewhere keeps its UUID (WG-11) is left to that task's ADR.
- Machines on Virtualization keep the SMBIOS the framework gives them, whose UUID a clone does not share.
