---
status: accepted
date: 2026-10-07
---

# ADR-0018: Windows runs on OSMates' own engine on Hypervisor.framework

## Context

Virtualization.framework runs Windows only with private API, a custom firmware driver and an installation that
avoids the TPM check. QEMU would run it, but as a GPL program in a separate process with control through QMP and
VNC. The plan was a VMM of OSMates' own on Hypervisor.framework, compatible with QEMU's virt
machine so that EDK2 and virtio-win run unchanged, with an estimate of 6 to 12 engineer-months.

EDK2 releases after 2024.08 were found to hang in `wfi` under QEMU's Hypervisor.framework accelerator.

## Decision

1. **Module.** `OSMatesHypervisor` is an adapter that implements the engine ports: `HypervisorEngine` and
   `HypervisorMachine`. A worker runs one machine, because Hypervisor.framework allows one VM per process.
   `EngineRouter` gives each spec the engine its boot method needs: the new `firmware` boot method runs on this
   engine, every other on Virtualization. The worker has the `com.apple.security.hypervisor` entitlement.
2. **Machine model.** QEMU's virt layout: the firmware and its variable store as two 64 MiB CFI flash banks at 0,
   the GICv3 distributor at `0x0800_0000`, a PL011 UART at `0x0900_0000`, a PL031 clock at `0x0901_0000`, and memory
   from `0x4000_0000`. The engine writes a device tree at the start of memory, where EDK2's ArmVirtQemu firmware reads
   it. The GIC's redistributors are not where QEMU's virt machine has them:
   - Hypervisor.framework takes one redistributor base, and its region "will contain redistributors for all vCPUs
     supported by the virtual machine" (`hv_gic_config_set_redistributor_base`), two 64 KiB frames each
     (`hv_gic_get_redistributor_region_size`). On this Mac that is 32 MiB, 256 redistributors for at most 64 vCPUs.
     QEMU's slot at `0x080A_0000` has 15.375 MiB up to the UART, room for 123.
   - The region starts at `0x0A00_0000`, where QEMU's virt machine has its virtio-mmio transports, which no device here
     uses, and has 32 MiB up to the next device, the TPM at `0x0C00_0000`. That is inside the 128 MiB from
     `0x0800_0000` that ArmVirtQemu maps as device memory (`QemuVirtMemInfoLib.c` lines 26 to 27 and 108 to 112 of
     edk2 2025.02-8+deb13u1, whose Debian patches touch neither `ArmVirtPkg` nor `ArmGicDxe`). The firmware takes the
     base from the device tree's `arm,gic-v3` node and ignores the size (`ArmVirtGicArchLib.c` lines 88 to 95).
   - The device tree's `reg` and the MADT's GICR structure (ACPI 6.5, 5.2.12.17) give the whole region, as QEMU's virt
     machine gives its slot and not its vCPUs' frames (`hw/arm/virt.c` lines 980 to 985 and `hw/arm/virt-acpi-build.c`
     lines 1081 to 1083 of QEMU v11.1.2). `GICR_TYPER.Last` marks the last redistributor of a contiguous run (Arm IHI
     0069, `GICR_TYPER` bit 4). Linux maps the size it is given and walks the frames from the base to it
     (`drivers/irqchip/irq-gic-v3.c` lines 1009 to 1046, 2300 and 2369 of v6.12), and the firmware walks them the same
     way (`ArmGicV3Dxe.c` lines 81 to 117), so neither reads past the last vCPU's frame.
   - `HypervisorLimits.addressBits` and `InterruptController` make one start check: from its base the region ends at or
     below the next device. A host whose region does not runs no machine, and the error names the region's size and
     the room. A region of 512 redistributors, 64 MiB, fits no free slot of this map below the PCI window.
   - A saved state records the region, and a restore into a machine whose region differs is refused, not moved, as
     Hypervisor.framework refuses its own data at another base.

3. **CPU and interrupts.** One thread per vCPU, all created before any runs. The interrupt controller is the GICv3
   Hypervisor.framework provides in the kernel. The engine handles:
   - data aborts on device registers, decoded from the syndrome;
   - PSCI 1.0 calls over HVC, to start vCPUs, to power off, and to reset: the vCPUs leave the guest, the GIC and
     the devices start over, the TPM gets _TPM_Init, and the firmware runs again on vCPU 0 with memory kept;
   - WFI, sleeping until the virtual timer's deadline;
   - the virtual timer's activation, which it marks pending in the redistributor and unmasks once the timer stops
     firing.

   A vCPU powering on gets back the system registers the guest can change, as when it was created, which is the
   warm reset state PSCI's CPU_ON starts a core in. It gets back its GIC CPU interface registers too, which
   `hv_gic_reset` leaves as they are: a CPU that a bugcheck or a panic stopped inside an interrupt handler keeps
   that interrupt's active priority. The firmware gives every interrupt priority 0x80 and sets `ICC_BPR1_EL1` to 7,
   which leaves only priority bit 7 to decide preemption, so none of its interrupts preempts a kept active priority:
   after the reset it would get no interrupt on that CPU and stop at its boot countdown. Trapped system register reads
   return 0. The vCPUs report a PMUv3 in `ID_AA64DFR0_EL1`, which Hypervisor.framework then emulates with its
   interrupt, since Windows's boot manager reads the cycle counter.
4. **Flash.** The firmware bank is mapped read-only. The variable bank is the machine's file, shared with the
   guest. It is read in place in read-array mode, and every write traps into Intel's CFI command set, as two
   interleaved 16-bit chips: erase, word and buffered programming, status and lock commands.
5. **Firmware.** Until OSMates builds its own, the firmware is EDK2 as Debian packages it (`qemu-efi-aarch64`),
   fetched from Debian's archive:
   - the `InRelease` file, verified with Debian's archive keys pinned by fingerprint, through the signing subkeys
     they bind;
   - the SHA-256 it lists for `Packages.xz`, and the one `Packages.xz` lists for the package;
   - the package's `data.tar.xz`, which gives `AAVMF_CODE.no-secboot.fd` and the variable store template, or the
     Secure Boot build and its variable store with Microsoft's keys ([ADR-0022](0022-hypervisor-tpm.md)).

   The image cache keeps each as `<variant>-<version>/`, such as `edk2-2025.02-8+deb13u1/`.

## Consequences

- EDK2 2025.02 boots to the UEFI shell in a few seconds, and an idle machine uses almost no CPU. The `wfi` hang
  seen under that accelerator does not happen on this engine.
- [ADR-0020](0020-hypervisor-devices.md) adds a display, disks and USB input,
  [ADR-0021](0021-hypervisor-acpi.md) ACPI tables, and [ADR-0022](0022-hypervisor-tpm.md) a TPM 2.0 and Secure
  Boot with Microsoft's 2011 keys. With them, Windows 11 on Arm, installed in QEMU and moved over with its TPM
  state, boots to its desktop, takes the keyboard and the tablet, and finds its TPM ready.
- [ADR-0023](0023-optical-discs.md) adds DVD-ROM drives for installation media,
  [ADR-0025](0025-secure-boot-keys.md) Microsoft's 2023 keys and [ADR-0026](0026-hypervisor-network.md) a network;
  with them [ADR-0024](0024-windows-machines.md) installs Windows machines into the library, which run on this
  engine.
- [ADR-0029](0029-hypervisor-snapshots.md) adds snapshots of the disks without the memory. The guest cannot type on
  its serial console.
- `requestStop` presses the machine's power button ([ADR-0027](0027-power-button.md)).

## Alternatives

Redistributor placement:

- the region above memory, as QEMU's second redistributor region, which widens the guest's address space for a
  region the low slot fits;
- QEMU's slot with only the machine's vCPUs' frames described, which leaves the rest of the region over the UART,
  the RTC, fw_cfg, the generic event device and the power supply, against the header. QEMU's own Hypervisor.framework
  accelerator does this: it gives the framework `0x080A_0000` (`target/arm/hvf/hvf.c` lines 1357 to 1360 of
  v11.1.2) and refuses a second region (`hw/intc/arm_gicv3_hvf.c` lines 702 to 708). It runs because those
  devices' pages still reach the VMM, as the probe found at the old base;
- `0x0C01_0000` after the TPM, 63.9 MiB up to the PCI window, which splits QEMU's platform bus where the TPM sits
  and fits no 64 MiB region either.

## Amendments

- Decision 2 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): the PL031 keeps the time the
  guest or the worker set it to in the machine's bundle, and its counter wraps at 32 bits.
- Point 3 is amended by [ADR-0070](0070-engine-threads-use-user-initiated-qos.md): the vCPU threads run at
  user-initiated QoS.
- On 2026-10-22, [ADR-0018](0018-hypervisor-engine.md) explains in point 3 why a vCPU gets its GIC CPU
  interface back at power-on; the engine is unchanged. The Windows suite adds `restarts` after `stops` to
  point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md), 47 steps in all.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves and restores the state of decision 2's flash banks,
  PL011 and PL031, for snapshots with memory.
- Decision 2 is amended for the engine's GIC layout (2026-10-26), with point 7 of
  [ADR-0079](0079-snapshots-and-machine-settings.md): the redistributors move from `0x080A_0000` to
  `0x0A00_0000`, where the region Hypervisor.framework documents fits, the device tree and the MADT give the
  whole region, and a saved state with another region is refused, a check added to point 7 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md).
- Decision 1 is amended by [ADR-0187](0187-linux-on-the-engine.md): a Linux machine whose creation chose the engine
  boots EDK2 without Secure Boot from a copy in its bundle, and its agent answers on a virtio socket device.
- Point 3 is amended by [ADR-0205](0205-nested-virtualization-at-el2.md) for a machine with nested virtualization: its
  VM has EL2, its vCPUs start and power on at EL2, PSCI comes through SMC, and its warm reset gives back the EL2
  registers and the GIC's hypervisor interface too.

Tests: `IntegrationTests.HypervisorEngine`, `OSMatesHypervisorTests`, `DebianArchiveTests`, `DebianFirmwareTests`, `IntegrationTests.Windows`, `IntegrationTests.HypervisorEngine.clearsTheActivePrioritiesAResetKeeps`, `WindowsSuitePlanTests.listsTheSuitesSteps`, `HypervisorLimitsTests`, `MemoryMapTests`, `MachineStateTests.refusesAnotherRedistributorRegion`, `MachineProcessorsTests.savesTheGICBothWaysAndEveryVCPU`, `ACPITablesTests`, `IntegrationTests.HypervisorEngine.bringsEveryVCPUOnlineThroughTheRedistributors`, `restoresEveryRegisterAndTheGIC`, `timesStartsAndRestores`, `keyboard-bugcheck`, `restarts`.
