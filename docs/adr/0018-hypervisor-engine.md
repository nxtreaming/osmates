# ADR-0018: Windows runs on OSMates' own engine on Hypervisor.framework

- Status: accepted. Decision 2 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): the PL031 keeps the
  time the guest or the worker set it to in the machine's bundle, and its counter wraps at 32 bits. Point 3 is amended
  by [ADR-0070](0070-engine-threads-run-at-user-initiated-qos.md): the vCPU threads run at user-initiated QoS. Point 3
  is also amended for roadmap FX-10 (2026-10-22), with no change to the engine: it records why a vCPU gets its GIC CPU
  interface back at power-on. Adds `restarts` after `stops` to point 1 of
  [ADR-0055](0055-windows-suite-on-a-base-install.md), 47 steps in all. Part 2 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves and restores the state of decision 2's flash banks, PL011 and
  PL031, for snapshots with memory.
- Date: 2026-10-07
- Evidence: `IntegrationTests.HypervisorEngine`, `OSMatesHypervisorTests`, `DebianArchiveTests`, the opt-in
  `DebianFirmwareTests`; spike S6. The opt-in `IntegrationTests.Windows` bugchecks Windows from the keyboard and
  checks that it boots again; on windev, without the GIC CPU interface's reset, it hung at the firmware's boot spinner.
  FX-10: `IntegrationTests.HypervisorEngine.clearsTheActivePrioritiesAResetKeeps` runs the state probe's `reset`:
  after `hv_gic_reset` a vCPU keeps `ICC_AP1R0_EL1` and its running priority while the redistributor has nothing
  active, and a kept priority of 0x10, 0x80 or 0xC0 hides the timer from a guest at EDK2's binary point of 7, with the
  vCPU spinning on WFI; at Linux's binary point 0xC0 does not. With 0x80 kept on vCPU 0 after the UEFI shell's
  `reset`, EDK2 showed "Start boot option" for 60 seconds with no `BdsDxe` line and its worker at about 100% CPU, the
  symptoms of the one Setup hang recorded (WG-03), whose state was not logged; restored, the shell came back in 11 to
  12 seconds, 5 times of 5. Ubuntu reset with sysrq from vCPU 1 left Linux's stop IPI active at 0xC0 on vCPU 0: kept,
  the firmware stopped at "Start boot option"; restored, Ubuntu booted. On a clone of the base, with a temporary log of
  every reset, Windows' restarts left nothing active on any vCPU (22 of 22, each called from any of vCPU 0 to 3), and
  its keyboard bugcheck left 0x10 active on every vCPU it stopped; with the bugcheck on vCPU 2, vCPU 0 powered on with
  0x10 kept, and the engine's restore let Windows boot in 10 seconds. `WindowsSuitePlanTests.listsTheSuitesSteps`
  places the Windows suite's `restarts` step, which restarts Windows 20 times and checks that the firmware starts
  Windows Boot Manager each time. Windows' restarts leave no priority, so it checks the reset path; the probe and
  `keyboard-bugcheck` check the restore.

## Context

Virtualization.framework runs Windows only with private API, a custom firmware driver and an installation that
avoids the TPM check. QEMU would run it, but as a GPL program in a separate process with control through QMP and
VNC. The plan was a VMM of OSMates' own on Hypervisor.framework, compatible with QEMU's virt
machine so that EDK2 and virtio-win run unchanged, and planned it as phase W1, 6 to 12 engineer-months.

Spike S6 found that EDK2 releases after 2024.08 hang in `wfi` under QEMU's Hypervisor.framework accelerator.

## Decision

1. **Module.** `OSMatesHypervisor` is an adapter that implements the engine ports: `HypervisorEngine` and
   `HypervisorMachine`. A worker runs one machine, because Hypervisor.framework allows one VM per process.
   `EngineRouter` gives each spec the engine its boot method needs: the new `firmware` boot method runs on this
   engine, every other on Virtualization. The worker has the `com.apple.security.hypervisor` entitlement.
2. **Machine model.** QEMU's virt layout: the firmware and its variable store as two 64 MiB CFI flash banks at 0,
   the GICv3 distributor at `0x0800_0000` and redistributors at `0x080A_0000`, a PL011 UART at `0x0900_0000`, a
   PL031 clock at `0x0901_0000`, and memory from `0x4000_0000`. The engine writes a device tree at the start of
   memory, where EDK2's ArmVirtQemu firmware reads it.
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
  from spike S6 does not happen on this engine.
- [ADR-0020](0020-hypervisor-devices.md) adds a display, disks and USB input,
  [ADR-0021](0021-hypervisor-acpi.md) ACPI tables, and [ADR-0022](0022-hypervisor-tpm.md) a TPM 2.0 and Secure
  Boot with Microsoft's 2011 keys. With them, Windows 11 on Arm, installed in spike S6 and moved over with its TPM
  state, boots to its desktop, takes the keyboard and the tablet, and finds its TPM ready.
- [ADR-0023](0023-optical-discs.md) adds DVD-ROM drives for installation media,
  [ADR-0025](0025-secure-boot-keys.md) Microsoft's 2023 keys and [ADR-0026](0026-hypervisor-network.md) a network;
  with them [ADR-0024](0024-windows-machines.md) installs Windows machines into the library, which run on this
  engine.
- [ADR-0029](0029-hypervisor-snapshots.md) adds snapshots of the disks without the memory. The guest cannot type on
  its serial console.
- `requestStop` presses the machine's power button ([ADR-0027](0027-power-button.md)).
