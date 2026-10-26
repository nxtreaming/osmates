# ADR-0027: The Hypervisor.framework engine's machines have an ACPI power button

- Status: accepted. Point 2 and the first consequence are amended by
  [ADR-0049](0049-shut-down-through-the-guest-agent.md): a Windows whose display is off only turns it on at the
  press, so `vm stop` asks the guest agent first. Point 1 is amended by [ADR-0050](0050-hypervisor-battery.md): the
  generic event device reads QEMU's event selector, whose bit 1 is the press. Point 3 is amended by
  [ADR-0060](0060-stops-wait-for-windows-servicing.md): a Windows at work on its shutdown is not turned off at the
  grace, and the pointer turns a Windows display on before each press. Point 1 is amended by part 2 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md): bit 11 of the event selector notifies the VM generation counter.
  Part 3 of ADR-0064 amends the context: `vm stop` asks the worker's session to stop the machine, and a worker asked to
  quit suspends it.
- Date: 2026-10-08
- Evidence: `IntegrationTests.HypervisorEngine` (Debian powers off), `IntegrationTests.Windows` (opt-in),
  `ACPITablesTests`; the DSDT disassembles with ACPICA's `iasl` 20260930 without errors; Windows 11 binds its ACPI
  Power Button and ACPI0013 drivers and shows "Shutting down" within a second of the press

## Context

`vm stop` asks the worker to quit, and the worker asks the machine to stop, waits, then stops it. On the engine of
[ADR-0018](0018-hypervisor-engine.md) the ask stopped the machine at once, so Windows lost what it had not written.

The machine is hardware-reduced ACPI ([ADR-0021](0021-hypervisor-acpi.md)): it has no fixed power button. On such a
platform Windows takes a Control Method Power Button (`PNP0C0C`) in its place, which an event notifies (Microsoft's
Hardware Requirements for SoC-based Platforms). ACPI 6.1 added the Generic Event Device (`ACPI0013`), whose `_EVT` method runs when one of its
interrupts fires; QEMU's virt machine presses its power button that way, and Linux and Windows both have drivers for
it.

Windows takes about 7 seconds to shut down from its desktop, and more than 10 right after a logon.

## Decision

1. **Devices.** The DSDT has `\_SB.PWRB`, a Control Method Power Button, and `\_SB.GED`, a Generic Event Device with
   one edge-triggered, active-high interrupt, SPI 9 (GSI 41) as on QEMU's virt machine. Its `_EVT` notifies the
   button with 0x80, pressed.
2. **Press.** `requestStop` raises the interrupt. The firmware ignores it; the OS shuts down as its power button
   setting says, which is the default on Windows, Debian and Ubuntu.
3. **Grace.** A worker waits 30 seconds for the machine to stop before stopping it, on both engines; the supervisor
   waits 45 for a worker it stopped.

## Consequences

- `vm stop` and `vm_stop` shut Windows and Linux on the engine down as their own menus would.
- A guest that ignores the button, such as the firmware or the test guest, stops 30 seconds after `vm stop`.
- The button cannot wake a machine: the engine has no sleep states.
