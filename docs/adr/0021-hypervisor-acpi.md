---
status: accepted
date: 2026-10-08
---

# ADR-0021: The Hypervisor.framework engine describes the machine to the OS with ACPI

## Context

Windows on Arm boots only from ACPI tables. Linux takes ACPI or a device tree. EDK2's ArmVirtQemu firmware installs
the ACPI tables that fw_cfg's table loader describes, as QEMU's virt machine provides them, and then keeps the
device tree from the OS (`PlatformHasAcpiDtDxe`); the firmware itself still reads the device tree (ADR-0018).

## Decision

1. **Tables.** The engine writes the tables QEMU's virt machine has for the same hardware:
   - FADT 6.3 of a hardware-reduced platform whose CPUs start through PSCI over HVC;
   - MADT with a GIC CPU interface for each CPU, whose MPIDR has the CPU's index in Aff0 and whose performance
     interrupt is the PMU's PPI 23, the GICv3 distributor, the redistributor range and the MSI frame with its SPIs
     ([ADR-0020](0020-hypervisor-devices.md));
   - GTDT with the timers' private interrupts 29, 30, 27 and 26, level-triggered, active high, always on;
   - MCFG for the enhanced configuration space of buses 0 to 15;
   - SPCR naming the PL011 as the console;
   - TPM2, when the machine has a TPM ([ADR-0022](0022-hypervisor-tpm.md));
   - a DSDT.
2. **DSDT.** A processor device (`ACPI0007`) for each CPU, the PL011 (`ARMH0011`), and the PCI Express root bridge
   (`PNP0A08`) with:
   - its bus, memory and I/O windows, the I/O window reached through memory;
   - `_CCA`, as devices see memory coherently;
   - `_PRT` through four PCI interrupt link devices, whose level-triggered, active-high SPIs 3 to 6 (GSIs 35 to 38)
     follow the device tree's swizzle, since legacy PCI interrupts are otherwise active low;
   - `_OSC` granting the OS the PCI Express features it asks for, as QEMU's does;
   - the enhanced configuration space reserved by a `PNP0C02` device;

   the TPM (`MSFT0101`) when there is one, and the power button of [ADR-0027](0027-power-button.md).
3. **Delivery.** A small AML encoder in the engine writes the DSDT. The tables reach the firmware as the fw_cfg
   files `etc/acpi/tables` and `etc/acpi/rsdp`, with ALLOCATE, ADD_POINTER and ADD_CHECKSUM commands in
   `etc/table-loader` (QEMU `hw/acpi/bios-linker-loader.c`).

## Consequences

- Debian 13's cloud kernel boots through ACPI: its console from SPCR, its CPUs, the root bridge with `_OSC`, and its
  root file system on the NVMe disk with the interrupt from `_PRT`.
- PCI devices interrupt through MSI-X, or through legacy INTx and `_PRT` when the OS does not enable it.
- No PPTT, IORT or DBG2 yet.

## Amendments

- [ADR-0050](0050-hypervisor-battery.md) adds a battery, an AC adapter and their registers to the DSDT of
  point 2.
- Point 2 is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): the DSDT has the VM generation
  counter, `VGEN`, and `VGIA`, when the machine has a generation.
- Point 1 and the last consequence are amended by [ADR-0076](0076-processors-caches-and-activity.md): a PPTT
  follows the MADT and a DBG2 the SPCR, there is no IORT, and the MADT's MPIDRs put 16 CPUs in each Aff1
  value.
- Point 1 is amended by [ADR-0205](0205-nested-virtualization-at-el2.md) for a machine with nested virtualization: the
  FADT's CPUs start through PSCI over SMC, and each GICC structure of the MADT has the VGIC maintenance interrupt, 25.

Tests: `IntegrationTests.HypervisorEngine`, `ACPITablesTests`.
