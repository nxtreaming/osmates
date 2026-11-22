---
status: proposed
date: 2026-11-13
---

# ADR-0205: A machine runs its own hypervisor where the Mac offers it: at EL2 on the engine, in Virtualization.framework's nested mode for Linux

## Context

WSL2, Hyper-V, virtualization-based security and HVCI in Windows, and KVM in Linux, each need the guest to run at EL2.
What Apple gives, from the macOS 27 SDK's headers and Apple's documentation:

- Hypervisor.framework, from macOS 15: `hv_vm_config_get_el2_supported` says whether this Mac gives a VM EL2, and
  `hv_vm_config_set_el2_enabled` asks for it in a VM's configuration. `hv_sys_reg_t` has the EL2 registers "only if
  EL2 was enabled". With EL2 the GIC "supports GIC hypervisor control registers which are used by the guest hypervisor
  for injecting interrupts to its guest", read and written with `hv_gic_get_ich_reg` and `hv_gic_set_ich_reg`, and
  `HV_GIC_INT_MAINTENANCE` and `HV_GIC_INT_EL2_PHYSICAL_TIMER` "are only present when EL2 (nested virtualization) is
  enabled". There is no EL2 virtual timer register and no interrupt for one. With EL2, PMU accesses follow
  `ID_AA64DFR0_EL1.PMUVer`, which the engine sets to 1 ([ADR-0018](0018-hypervisor-engine.md) point 3).
- Virtualization.framework: `VZGenericPlatformConfiguration.isNestedVirtualizationSupported` and
  `isNestedVirtualizationEnabled`, for the generic platform only, so never for a macOS guest.
- On this Mac, an M4 Pro on macOS 27, `hv_vm_config_get_el2_supported` answers true in a process without the
  hypervisor entitlement, a VM configuration takes EL2 and reads it back, and `hv_gic_get_intid` gives 25 for the
  maintenance interrupt and 26 for the EL2 physical timer.

QEMU's Hypervisor.framework series for EL2 (v20, March 2026) found:

- Apple's EL2 is nVHE only on macOS 26.3, and has no SME beside it; QEMU hides SME from the guest.
- The framework traps the guest's accesses to CNTHCTL_EL2, and a nested guest's to MDCCINT_EL1; QEMU reads and writes
  the framework's registers for the guest. PSCI's CPU_ON starts a core at EL2.
- A virtual timer that fires while the VM is at EL2 is never delivered by Apple's GIC (FB21649319, reported with the
  series). Linux guests run, as their kernel leaves EL2 once KVM is set up. ArmVirtQemu's EDK2 uses the virtual timer at
  EL2 and stops responding; the series' workaround is an EDK2 built with `ArmGenericTimerPhyCounterLib`.

QEMU's virt machine with EL2 gives PSCI through SMC, since an HVC at EL2 is the guest hypervisor's own call, the GIC
node's `interrupts` with the maintenance interrupt, PPI 9, and the MADT's GICC structures the same interrupt (ACPI 6.5,
5.2.12.14). The engine's firmware is Debian's EDK2, unchanged ([ADR-0018](0018-hypervisor-engine.md) point 5).

## Decision

1. **One setting.** `nestedVirtualization` in `config.json`, absent and so off on every new machine. The engine table
   of [ADR-0187](0187-linux-on-the-engine.md) point 1 gives it to Windows and Linux on the engine and Linux on
   Virtualization.framework, never to macOS, and `takesNestedVirtualization` reads it there. It changes while the
   machine is shut down, as hardware does ([ADR-0079](0079-snapshots-and-machine-settings.md)).
   - **Where the Mac offers it.** Each engine's `EngineLimits` in `HostCapacity` says whether its machines may have
     it, which osmatesd reads at its start from Virtualization.framework and from `hv_vm_config_get_el2_supported`
     (`HypervisorNestedVirtualization` in OSMatesPlatform, which needs no entitlement). `ResourceLimits` carries the
     machine's engine's. Turning it on where the engine does not give it is refused: "This Mac doesn't offer nested
     virtualization, which needs an M3 chip or later." Turning it off is always taken, as on a Mac a bundle moved to.
     A macOS machine is refused: "Apple offers no nested virtualization for macOS machines."
   - **At a start.** Each engine asks again through the `NestedVirtualizationSupport` port before it makes the
     machine; the engine refuses one it cannot give EL2 before any VM exists, and says to turn the setting off.
   - **Copies and history.** A clone keeps it. A snapshot's `hardware` records it: a revert to a snapshot with memory
     puts it back, as that memory holds the processors' state with or without EL2, and a revert to a disk snapshot
     keeps today's ([ADR-0096](0096-machines-keep-their-processor-model.md) point 6).
   - **Surfaces.** `osmates vm set --[no-]nested-virtualization`, whose `--json` is the machine's info; `vm info` and
     `vm_info` say "Nested virtualization: on" only when it is; `MachineDetails.nestedVirtualization` is in both
     outputs' schemas. The Hardware pane has a toggle where the Mac offers it, and while it is on anywhere, with a note
     where the Mac does not. No MCP tool changes it: settings stay the person's (ADR-0079 point 9).
2. **The VM.** The engine creates a machine with the setting from a configuration with its address size and
   `hv_vm_config_set_el2_enabled`. A machine without it gets the configuration it had, and nothing else in this ADR
   applies to it: its tables, its vCPUs' start and its saved state are byte for byte as before.
3. **The vCPUs.** They start at EL2h with D, A, I and F masked (CPSR `0x3C9`), at the firmware's entry, at a reset
   and at a PSCI CPU_ON, as a reset leaves a core with EL2 and no EL3 at its highest Exception level (ARM DDI 0487) and as
   Linux's boot protocol recommends. The warm reset of ADR-0018 point 3 also gives back every EL2 register and the GIC's hypervisor
   interface as the vCPU was created with them.
   - `ID_AA64PFR1_EL1.SME` and `ID_AA64SMFR0_EL1` read 0, as Apple has no SME beside EL2; vCPU 0's log names
     `ID_AA64MMFR1_EL1.VH`, which the tables assume is 0.
   - A trapped MRS or MSR of CNTHCTL_EL2 or MDCCINT_EL1 reads or writes the framework's register; every other trapped
     register still reads 0, logged at debug level as ADR-0096 point 4 has it.
   - An HVC that leaves the guest is answered as before, and the first of a run is logged.
4. **The GIC and the tables.** The GIC is created as before: Hypervisor.framework has no setting for EL2's interfaces.
   The machine reads the maintenance interrupt and the EL2 physical timer's from `hv_gic_get_intid`:
   - the device tree's GIC node gets `interrupts = <1 9 4>`, a level-triggered PPI 9, and its timer node the EL2
     physical timer's PPI, 10 as before;
   - each GICC structure of the MADT gets the VGIC maintenance interrupt, 25, and no GICV or GICH base, which GICv3
     without GICv2 compatibility has none of; the GTDT's non-secure EL2 timer is the framework's, 26 as before;
   - PSCI comes through SMC: the device tree's `psci` method is `smc`, and the FADT's ARM boot flags are
     PSCI_COMPLIANT without PSCI_USE_HVC. The engine answers SMC as it answers HVC.

   There is no EL2 virtual timer in either: Apple's EL2 has no VHE, and the GTDT stays revision 2.
5. **Saved state.** A save of a machine with EL2 holds, for each vCPU:
   - every EL2 register of `hv_sys_reg_t` the vCPU took back at its creation, CNTHP_TVAL_EL2 aside, which is
     CNTHP_CVAL_EL2 seen from the count; a restore writes them after the EL1 registers, HCR_EL2 last;
   - ICC_SRE_EL2 and the ICH registers: VMCR, AP0R0, AP1R0, the list registers ICH_VTR_EL2 counts, and HCR last, as it
     enables the virtual CPU interface. MISR, EISR and ELRSR follow from them; VTR is the GIC's. A restore writes them
     on the vCPU's thread after its ICC registers, leaving one at its value alone;
   - no SME state.

   The machine's shape ([ADR-0064](0064-hypervisor-memory-and-suspend.md) point 12) records the setting, and a
   restore into a machine with the other setting is refused, naming both; so is a state with a register a vCPU here
   does not take.
6. **The virtual timer at EL2.** A vCPU at EL2 whose virtual timer is enabled and unmasked arms a timer of its own for
   2 ms after the deadline, which kicks it out of the guest. Before it enters the guest again, a vCPU at EL2 whose
   deadline is 2 ms past, and whose redistributor has INTID 27 (PPI 11) neither pending nor active, sets it pending,
   as the engine does for the framework's timer exit at EL1; it then checks again every 5 ms while the deadline stays
   past. A vCPU below EL2 arms nothing, and a machine without EL2 has no such timer. When Apple's GIC delivers the
   interrupt, the guest has taken it or holds it by then, and the engine raises nothing.
7. **What a start logs.** The worker's log, category `hypervisor`:
   - at each start: that the machine runs at EL2, with the two INTIDs; vCPU 0's VH and ICH_VTR_EL2, and how many
     system registers it saves;
   - for each vCPU when its thread ends: how many times the engine raised the virtual timer at EL2, and how many times
     Hypervisor.framework reported it with its timer exit at EL2; the first raise, with how late the timer was;
   - the first HVC that left the guest, with its CPSR and function.

   With them, a machine with the setting shows how long it takes to reach its agent against a start without it, and
   whether Apple's GIC delivered the virtual timer at EL2 on this macOS.

8. **Virtualization.framework.** A Linux machine with the setting gets `isNestedVirtualizationEnabled` on its generic
   platform once `FrameworkNestedVirtualization`, the port's adapter there, says `isNestedVirtualizationSupported`. A
   start where it says no fails before the machine exists, with the engine's words, and a macOS spec with the setting
   is refused before its platform is made. Whether such a machine saves its memory is the framework's answer to
   `validateSaveRestoreSupport`, as for every machine. Only a machine proves that its kernel then has `/dev/kvm` and
   runs a nested guest.

## Consequences

- Unit tests prove the setting's rules and surfaces, the VM's configuration with a fake for the Mac's answer, the
  device tree and the ACPI tables with and without EL2, and the saved state's round trip and checks. Only a machine
  proves the rest: the firmware at EL2, the timer, a nested guest.
- EDK2 runs at EL2 at every start of such a machine. If Apple's GIC drops the timer there, the engine's raise keeps
  the firmware's ticks, up to 2 ms late; a guest hypervisor that uses the virtual timer at EL2 gets the same. Its cost
  is one exit per tick while a vCPU is at EL2, and nothing once the guest's kernel runs at EL1.
- The guest has no SME while the setting is on.
- A snapshot with memory belongs to the setting it was taken with.
- Only a Windows machine shows whether Windows starts Hyper-V on Apple's nVHE EL2; nothing in the engine is specific
  to it.

## Alternatives

- An EDK2 built with the physical counter, as QEMU's series does: a firmware of OSMates' own, a change to another
  project's code ([ADR-0183](0183-third-party-changes-in-forks.md)), and no help for a guest hypervisor that uses the
  virtual timer at EL2.
- Polling every vCPU at a fixed rate for a late timer: an idle machine would wake the Mac hundreds of times a second.
- No watch on the timer: a machine whose firmware may stop at its boot countdown, which a log could only report.
- Starting at EL1 and raising the vCPUs to EL2 later: a core enters EL2 only from reset, and firmware and kernels
  decide what to do with EL2 as they start.
- A setting for each engine: the guest's need is the same, and so are the person's words for it.

## Amendments

- 2026-11-22, point 6. At EL2 the framework masks the virtual timer from the vCPU's second entry and never reports it,
  and `hv_vcpu_get_sys_reg` gives CNTV_CTL_EL0 with ISTATUS clear whatever the count. The engine's raise reached the
  guest: GICR_ISPENDR0 had INTID 27 set after the raise and clear at the next exit, with nothing active, and ELR_EL2 and
  SPSR_EL2 held an IRQ taken at the PC of the raise. EDK2's tick handler reloads CVAL only while ISTATUS is set, so the
  firmware's time stood still at its first wait, with about 240 raises a second.
  - Before each entry at EL2 with the timer enabled, the vCPU sets ISTATUS to whether the count has reached CVAL,
    through `hv_vcpu_set_sys_reg`, as the timer would show it. The raise of point 6 stays as it was.
  - The count at EL2 is the guest's physical count less the guest's own CNTVOFF_EL2, which a guest hypervisor such as
    KVM sets for its guest's timer. Counted without it, KVM's guest timer looked days late at every exit at EL2.
  - With both, Debian 13 with the setting on reaches its agent in about 20 s, starts every CPU at EL2 and runs a nested
    KVM guest. The alternative of an EDK2 built with the physical counter is not needed.
- 2026-11-22, point 5. After a machine with EL2 restored its memory, from a suspend or a revert to a snapshot with
  memory, every call of the guest's KVM, in nVHE mode, into EL2 failed, and its first nested guest panicked the machine
  with an SError that KVM made up from the failed call's result. A cold start ran the nested guest. After the restore
  every register read back as saved, yet ELR_EL2 and ESR_EL2 kept their saved values through the failed calls and no
  vCPU exited at EL2: no call reached the guest's EL2. A new vCPU's CPSR is 0, EL0t, and the restore wrote the system
  registers there. Hypervisor.framework reads back EL2's registers written below EL2, but the guest's calls into EL2
  then fail; its documentation names no order for them.
  - A restore puts a vCPU with EL2 at EL2h, CPSR `0x3C9` as at its start, before it writes the system registers; the
    general registers then give it its saved CPSR. A machine without EL2 restores as before.
  - Measured on Debian 13 with the setting on, reverting to one snapshot with memory three times: with the system
    registers written at EL0t or at EL1h the nested guest panicked the machine; written at EL2h it ran, and vCPU 1
    exited at EL2 562,974 times as KVM ran it. With the change, the nested guest runs after a revert and after a
    suspend and a start.

Tests: `NestedVirtualizationSettingTests`, `NestedVirtualizationRefusalTests`, `MachineSettingsNestedVirtualizationTests`,
`GuestEL2Tests`, `VirtualMachineConfigurationBuilderTests`, `EngineChoiceTests`, `GuestEL2Tests.showsTheTimerConditionInISTATUS`,
`GuestEL2Tests.countsTheTimerFromTheGuestsOwnOffset`, `GuestEL2Tests.writesTheSystemRegistersAtEL2ThenTheSavedCPSR`,
`GuestEL2Tests.aVCPUWithoutEL2WritesOnlyItsSystemRegisters`.
