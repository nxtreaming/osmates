# ADR-0050: Machines on the Hypervisor.framework engine see the Mac's battery

- Status: accepted. Amends point 1 of [ADR-0027](0027-power-button.md): the generic event device reads an event
  selector, whose bit 1 is the press; [ADR-0049](0049-shut-down-through-the-guest-agent.md) keeps the press as the
  fallback of `vm stop`, and [ADR-0048](0048-the-machine-window.md) as the window's Shut Down. Adds a battery, an AC
  adapter and their registers to the DSDT of [ADR-0021](0021-hypervisor-acpi.md), point 2. Amends point 3 of
  [ADR-0024](0024-windows-machines.md): the first logon sets the critical battery action on battery. Roadmap WE-10.
  Part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) adds bit 11 to the event selector, for the VM generation
  counter, and saves what the guest saw of the battery.
- Date: 2026-10-13
- Evidence: `ACPITablesTests` (the event device, the battery, the AC adapter and their region are the bytes ACPICA's
  `iasl` 20260930 compiles from the same ASL with `-on`); ACPICA's `acpiexec` 20260930 evaluates `_STA`, `_BIX`,
  `_BST`, `_PSR`, `_BTP` and `_EVT` of the engine's DSDT without a warning; `GenericEventDeviceTests`,
  `PowerSupplyTests`, `HostPowerSourceTests` (`agreesWithPmset`: the reading matches `pmset -g batt`),
  `WindowsAnswerFileTests`; `IntegrationTests.HypervisorEngine` (`reportsTheMacsBattery`: Ubuntu's power supplies
  match the Mac's, and with `OSMATES_PULL_ADAPTER` ADP0's `change` uevent, which only `_EVT`'s notification makes,
  comes within 5 seconds of the pull, and within 5 seconds of `vm resume` for the plug going back in during
  `vm pause`; `bootsLinuxWithSecureBootAndATPM`: Debian still powers off at the press);
  `IntegrationTests.Windows` (`checksThePowerSupply`: WMI and `powercfg /batteryreport` match the Mac's, and the
  critical battery action on battery is Do Nothing; `followsTheAdapter`, with `OSMATES_PULL_ADAPTER` on a Mac with a
  battery: WMI follows the adapter within 5 seconds). On 2026-10-13 on a Mac mini (Mac16,11), which has no battery:
  `reportsTheMacsBattery` took its branch without one, Ubuntu 26.04's kernel having `CONFIG_ACPI_AC` and
  `CONFIG_ACPI_BATTERY` and no power supply; Debian powered off at the press through the selector; windev (Windows 11
  24H2) showed its ACPI Power Button and generic event device working, no battery or adapter device and no
  `Win32_Battery`, and with its agent's service stopped and its display on, `vm stop` pressed the button and Windows
  powered off in 4 seconds, with a User32 1074 from `winlogon.exe` and no new Kernel-Power 41 at the next boot;
  the answer file's `powercfg /setdcvalueindex SCHEME_CURRENT SUB_BATTERY BATACTIONCRIT 0` exited 0 there and WMI read
  the DC index 0 back, which was then set back to its 2; `agreesWithPmset` took its branch without a battery.
  `IntegrationTests.Windows` from a 26300 ISO passed `checksThePowerSupply` (no battery, critical action on battery 0),
  and with the agent's service stopped a press powered the fresh install off in 9 seconds without a Kernel-Power 41;
  the run itself stopped later, at a 0xEF bugcheck after `osmates run --desktop` cloned the machine. No check
  that needs a battery has run yet. The guests are compared with `HostPowerSource`, so on a MacBook `agreesWithPmset`
  is the check that holds `HostPowerSource` to macOS's own `pmset`. ACPI 6.5's chapter 10 is cited through Linux's
  `battery.c` and `ac.c`, ACPICA's predefined names, QEMU and Microsoft's battery guidance.

## Context

Windows and Linux learn about a laptop's power from ACPI (ACPI 6.5, chapter 10):

- A Control Method Battery, `PNP0C0A`, says whether a battery is in its slot in bit 4 of `_STA`, gives its fixed data
  in `_BIX`, and its state, rate, remaining capacity and voltage in `_BST`. `_BTP` sets a level whose crossing the
  platform notifies. Notification 0x80 means `_BST` changed, 0x81 that `_BIX` did.
- A power source, `ACPI0003`, says in `_PSR` whether the machine runs on external power, and gets 0x80 when that
  changes.

Microsoft's firmware guidance for Windows asks for `_BIX` revision 0 in milliwatts; a design and full charge capacity
that do not change while running; a low level, at which Windows shuts down or hibernates, of at most 5%; granularities
of at most 1% and 0.25%; a cycle count above 0 and known; an accuracy of at least 95%; a model and a serial number;
a rate and a remaining capacity above 0 and known; `_BTP`; and a notification for every change of `_BST` or `_BIX`.
Windows binds both devices with its inbox `cmbatt.inf` and `CmBatt.sys`, which Windows 11 for Arm carries too. Linux
binds them with `battery.c` and `ac.c`, and names the power supplies after the devices.

The engine is hardware-reduced ([ADR-0021](0021-hypervisor-acpi.md)), so no GPE block can raise a notification. Its
generic event device has one interrupt, which presses the power button ([ADR-0027](0027-power-button.md)). ACPI lets a
generic event device have several interrupts, and Linux handles that, but Microsoft does not document it for Windows.
QEMU's virt machine keeps one interrupt and adds an event selector at `0x0908_0000`: a 32-bit register of pending
events, which `_EVT` reads and a read clears. Bit 1 is its power button.

QEMU has a proposed battery and AC adapter, not merged, at version 4 in May 2026: registers `BSTA`, `BRTE`, `BCRG` and
`PWRS` on I/O ports of the PC, a capacity normalized to 10,000 mWh, a design voltage of 12,000 mV, `_BIF`, and GPE
bits. Version 4 takes the values from QMP rather than from the host.

The firmware measures the ACPI tables it loads into PCR 1. A DSDT that changed with the Mac would move PCR 1 when a
machine moves between Macs, which [ADR-0039](0039-hypervisor-smbios.md) avoids for SMBIOS.

macOS gives the Mac's battery through IOKit's power sources (`IOPSCopyPowerSourcesInfo`), with notify(3) keys for
changes. Its documented keys give the charge in percent, whether the battery charges, whether the Mac runs on its
battery, whether the battery is present, and macOS's estimates of the time to empty and to full. The design capacity
may be left out, the error is given only when the battery defines one, and no key gives a cycle count. IOKit may take
seconds to find the battery after the Mac starts. A Mac mini, Mac Studio, Mac Pro or iMac has no internal battery.
Virtualization.framework has no API for a guest's battery or power source.

Windows machines have hibernation turned off ([ADR-0043](0043-shared-folders.md)), so Windows' default critical
battery action, hibernate, becomes a shutdown. A Mac sleeps when its own battery runs low, which holds a machine's
vCPUs with its state.

## Decision

1. **Devices.** Every machine's DSDT has `\_SB.BAT0` (`PNP0C0A`) and `\_SB.ADP0` (`ACPI0003`). Their `_STA` reads a
   register that says present when the Mac had an internal battery as the machine started, and absent otherwise, as
   on a desktop PC. The DSDT is then the same on every Mac. A UPS is not a battery. There is no setting.
2. **Registers.** A read-only page at `0x090D_0000`, which QEMU's virt machine leaves free, holds 32-bit words: QEMU's
   proposed `BSTA` (`_BST`'s state in bits 0 to 2, the battery present in bit 4), `BRTE` (rate, mW), `BCRG` (remaining
   capacity, mWh) and `PWRS` (1 on external power), then `PSTA` (both devices' `_STA`). The AML reads them through a
   `SystemMemory` region, since Arm has no I/O space. Without a battery they read 0, 0, 0, 1 and 0.
3. **Battery.** `_STA`, `_BIX` revision 0, `_BST`, `_BTP` and `_PCL`. The battery is normalized: design and full
   charge capacity 10,000 mWh, 12,000 mV, warning 10%, low 0, granularity 1% and 0.25%, accuracy 95%, cycle count,
   sampling times and averaging intervals unknown, model "OSMates Virtual Battery", OEM "OSMates", type "LION", and
   the serial number of `battery/0` by the recipe of [ADR-0039](0039-hypervisor-smbios.md).
4. **State.** The remaining capacity is the Mac's percentage times 100. The battery discharges while macOS says the Mac
   runs on its battery; otherwise it charges when macOS says it does, and does neither on AC without charging. Its rate
   makes the guest's estimate the Mac's: what is left over the minutes to empty, or what is missing over the minutes to
   full, and at least 1 mW. While macOS calculates, the rate stays as it was if the battery kept its direction, and is
   unknown otherwise. Its voltage is the design voltage.
5. **Low battery.** The battery is never critical, and Windows' answer file sets its critical battery action on
   battery to Do Nothing (`BATACTIONCRIT` 0). When the Mac runs low, the Mac's own sleep holds the machine.
6. **Departures from Microsoft's guidance.** The cycle count is unknown: macOS documents none, and a made-up count
   would be false. The rate is 0 when the battery neither charges nor discharges, and unknown from a change of
   direction until macOS's first estimate. The second granularity is the 0.25% the guidance asks for, though the
   charge moves in steps of 1%, each of which notifies.
7. **AC adapter.** `_STA`, `_PSR` and `_PCL`.
8. **Events.** The generic event device gets QEMU's event selector at `0x0908_0000`, and keeps its one interrupt,
   GSI 41. `_EVT` reads the selector and notifies: bit 1 the power button with 0x80, bit 9 the battery with 0x81, bit 8
   the battery with 0x80, bit 10 the AC adapter with 0x80. Bits 0 to 7 keep QEMU's meanings; the engine's own events
   take bits from 8 up, not more interrupts. A reset clears the selector. The press sets bit 1 and raises the interrupt
   only once the OS's driver has taken it: the distributor has it enabled (`GICD_ISENABLER`, read with
   `hv_gic_get_distributor_reg`), or the guest has read the selector since the last reset, which covers Linux masking
   the line while it runs `_EVT`. The firmware does neither, so a press there is dropped, line and all, rather than kept
   for the OS that boots next to take as a shutdown at its first battery event. The worker sets bit 8 for any change of
   the battery's registers, bit 9 as well when the battery comes or goes, and bit 10 when the AC changes, and raises
   nothing when nothing the guest reads changed. Every level `_BTP` could set is then crossed with a notification, so
   `_BTP` keeps nothing. While the vCPUs are held, by the person's pause ([ADR-0048](0048-the-machine-window.md)), a
   full volume or a snapshot, the selector keeps its events and the GIC the edge, so the guest takes them when it runs
   again and reads the registers as they are then. A hold leaves the line enabled, so a press waits it out too.
9. **Host.** The worker reads the power sources as the machine starts and, when the Mac had a battery then, again at
   each notification of `kIOPSNotifyAnyPowerSource`, on a queue of its own, never on a vCPU thread. The narrower keys
   do not promise a change of charging. `HostBattery` is a value of the domain; the worker's composition root hands
   `HostPowerSource` to the engine as closures, so neither adapter imports the other.
10. **Virtualization.framework.** Its Linux and macOS machines get no battery and no power source: it has no API for
    either.

## Consequences

- A Windows machine on a MacBook shows the Mac's percentage, charging and time estimate, and uses its power plan's
  battery settings while the Mac runs on battery: Energy Saver, and a shorter display timeout, after which screenshots
  are black and the power button only wakes the display, so the window's Shut Down then takes a second press
  ([ADR-0048](0048-the-machine-window.md)); `vm stop` still shuts it down through its agent
  ([ADR-0049](0049-shut-down-through-the-guest-agent.md)).
- At the Mac's low battery Windows does nothing; the Mac sleeps and the machine with it. A Windows installed before
  this keeps Windows' default critical action until it is installed again. A Linux desktop on the engine keeps its own
  low-battery policy.
- On a Mac with a battery, Linux on the engine has power supplies `BAT0` and `ADP0`. Work it keeps for AC power, such
  as `unattended-upgrades`, waits while the Mac is unplugged.
- The guest learns the Mac's charge, whether it is plugged in, and from the rate how much power the Mac draws, as
  macOS averages it. It cannot change them: the page is read-only to it, and a read of the selector clears only its
  own events. Capacity, voltage, cycle count and serial number are normalized, so it learns nothing of the battery's
  size, wear or identity.
- `powercfg /batteryreport` shows a 10,000 mWh battery without a cycle count.
- PCR 1 does not change when a machine moves between Macs. A machine started on a Mac without a battery, or before
  IOKit found the battery, has none until its next start; a clone's battery has its own serial number.
- Snapshots with memory will have to keep the pending events and raise the three power events after a restore.
- Linux and macOS machines on Virtualization.framework show no battery.
