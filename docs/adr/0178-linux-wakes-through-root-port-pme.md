---
status: proposed
date: 2026-11-11
---

# ADR-0178: A Linux guest on the engine wakes from suspend to idle by its keyboard, through a root port's PME

## Context

[ADR-0059](0059-usb-remote-wakeup.md) point 10 left guest sleep out: a Linux guest on the engine can suspend to
idle (`systemctl suspend`, as the FADT is hardware-reduced and not `LOW_POWER_S0_IDLE_CAPABLE`), which halts the xHCI
controller with its ports in U3. A key then moves the keyboard's port to Resume with PLC and USBSTS PCD, and nothing
else happens. [ADR-0109](0109-machine-sleep-and-wake-behavior.md) point 9 left the same for a separate decision.

What Linux does (upstream `master` of 2026-11-11):

- `xhci_suspend` clears Run/Stop, waits for HCHalted and sets CSS. `xhci_resume` sets CRS, then Run/Stop, and
  resumes the root hubs when a port has a change bit or reads Resume (`xhci_pending_portevent`). The controller never
  posts events while halted (xHCI 4.19.2), so the guest hears of the wake only through PME.
- In suspend to idle every device interrupt is suspended but those armed for wake (`enable_irq_wake`). A wake
  interrupt alone ends the idle loop.
- The PCI core gives a function wake capability when its Power Management capability lists PME (`pci_pm_init`), and
  `usb_hcd_pci_probe` then enables it for the USB controller. At suspend, `pci_prepare_to_sleep` puts it in the
  deepest state with PME, writing PME_Status to clear it and PME_En.
- `pcie_pme`, a port service of `portdrv`, binds to Root Ports and Root Complex Event Collectors when `_OSC` grants
  native PME, which the engine's `_OSC` does ([ADR-0021](0021-hypervisor-acpi.md)). With neither MSI nor MSI-X on the
  port it takes INTx. At suspend, `pcie_pme_suspend` arms the port's interrupt for wake when a device on the port's
  secondary bus may wake. An event collector has no secondary bus, so its interrupt is armed only when the collector
  itself was allowed to wake, which no distribution does.
- `acpi_ged` requests its interrupt without arming it for wake, and a hardware-reduced FADT has no GPE, so neither an
  ACPI notify nor `_PRW` reaches a sleeping Linux.
- `usbhid` enables wakeup for keyboards of the boot protocol. The tablet and the mouse wake only once the person
  allows it in their `power/wakeup`.

PCI Bus Power Management Interface 1.2 and PCI Express Base 4.0 give the parts: PMC lists the states with PME;
PowerState writes of a state the function lacks are ignored; PME_Status is set by a wake event whatever PME_En says,
is cleared by writing 1, and a PM_PME message goes upstream when both are set; with No_Soft_Reset the way from D3hot
back to D0 keeps the function's state; in D3hot a function answers configuration accesses alone and sends no
interrupt. A Root Port latches the message's Requester ID with PME Status, holds one more with PME Pending, and
asserts its interrupt while PME Status and PME Interrupt Enable are set (6.1.6, 7.5.3.12 to 7.5.3.14). A type 1
header forwards configuration cycles to its secondary bus and memory inside its window.

The engine's PCI functions were plain functions on bus 0, the USB controller in slot 1, without the Power Management
capability, and each function drove its GIC line by itself: two functions whose pins swizzle onto one line overwrote
each other's level.

## Decision

1. **Topology.** A machine whose guest is not Windows gets a PCI Express Root Port in slot 1, `1b36:000c` as QEMU's
   `pcie-root-port`, class 06:04:00, and the USB controller below it, device 0 of its secondary bus, as a PCI Express
   Endpoint. A Windows machine keeps the controller in slot 1 of bus 0 as before: Windows has no sleep state on the
   engine, and a new place would make its USB devices new to an installed Windows.
2. **The port.** A type 1 header with the bus numbers and a 32-bit memory window, no I/O and no prefetchable window,
   Bridge Control with Secondary Bus Reset, which resets the function below; OSMates' subsystem in a Subsystem ID
   capability ([ADR-0057](0057-device-ids.md)); a PCI Express capability of version 2, a Root Port of one lane at
   2.5 GT/s, no slot, its link up and reported; Root Control's PME Interrupt Enable; Root Status with the Requester
   ID, PME Status and PME Pending. No MSI, so the port's PME interrupt is its INTA, and no Power Management
   capability, so it stays in D0. The ECAM reaches the function below at the port's secondary bus, and its BAR
   decodes only inside the port's window while the port decodes memory.
3. **The controller below.** A PCI Express Endpoint capability and the Power Management capability: D0 and D3hot,
   PME from both, No_Soft_Reset, no aux power, so a reset clears PME_En and PME_Status. In D3hot its BAR decodes
   nothing and an MSI-X message waits as a masked one does, until D0.
4. **The wake.** A remote wakeup (ADR-0059 point 4) while the controller is halted, or not in D0, is a wake event:
   besides Resume, PLC and PCD it sets PME_Status, and with PME_En a PM_PME message goes to the port. Setting PME_En
   while PME_Status is set sends it too. The wake enables still gate nothing, and a device without remote wakeup
   still signals nothing. The worker logs "woke the guest with a PME", or "resumed with the controller halted and
   PME off", within ADR-0059's 16 lines a minute.
5. **Legacy lines.** The four GIC lines are a wired OR of the functions that swizzle onto them, the port and the
   function below it among them: a line stays asserted while one of them asserts it.
6. **Kept.** No PME retransmission: one requester signals again only after software cleared its PME_Status, so the
   port never drops one. No ASPM, no hot plug, no AER, no D3cold. The tablet and the mouse wake Linux once the person
   allows them. Windows' sleep stays out.
7. **Saved state.** The port saves its configuration, the PME held and pending, and the function below
   ([ADR-0064](0064-hypervisor-memory-and-suspend.md)); a restore refuses a PME pending without one held, and a power
   state the function lacks.

## Consequences

- `systemctl suspend` on a Linux machine on the engine suspends to idle, and a key wakes it: the keyboard's port
  resumes 5 ms after the key, the port's INTA wakes the idle loop, Linux brings the controller to D0 and starts it,
  and the Port Status Change Event it posts then resumes the port.
- Linux names the controller `0000:01:00.0` and lists the port at `0000:00:01.0`. The guest agent reads
  controllers by driver, so the memory suspend's check of undriven controllers is unchanged.
- A Linux guest that clears PME_En, or a tablet it does not allow to wake, stays asleep until something else wakes
  it; the worker's line says which.
- A function that asserts a legacy line no longer lets another clear it.
- The engine has two PCI layouts, by the guest's system.

## Alternatives

- A Root Complex Event Collector for the controller on bus 0: `pcie_pme_suspend` arms it only when the collector
  itself may wake, which no distribution allows.
- A generic event device notify, or `_PRW`: the GED's interrupt is not armed for wake, and a hardware-reduced FADT
  has no GPE.
- Posting the event and the interrupt while halted: xHCI 4.19.2 forbids it, and the controller's MSI-X is suspended
  in the idle loop anyway.
- The root port for Windows too: no sleep to wake from, and its installed USB devices would move.
- A Power Management capability on the port: Linux would put it in D3hot only on a platform it trusts for that, and
  the PME then has to reach a port in D3hot.

## Amendments

- 2026-11-15: a Linux machine's virtio functions (GPU, network, file system, socket) also have the Power Management
  capability: D0 and D3hot, No_Soft_Reset, no PME, before `VIRTIO_PCI_CAP_PCI_CFG`. Linux's `virtio_pci_suspend`
  freezes a device only when its function lacks No_Soft_Reset, and virtio-fs refuses the freeze (`-EOPNOTSUPP`), so
  every suspend to idle failed with `virtio_pci_suspend returns -95`: the engine always attaches virtio-fs. Now Linux
  takes the path without a freeze: the PCI core puts each function in D3hot and back in D0, and the device keeps its
  status, features and queues. In D3hot a function's BARs decode nothing, the GPU's host-visible memory leaves the
  guest's space until D0, and an MSI-X message waits until D0; work the host finishes meanwhile still lands in the
  used rings. A Windows machine's functions stay without the capability, as point 1 keeps Windows' layout.
- 2026-11-22: the controller's Save State and Restore State now keep its event ring across the sleep
  ([ADR-0020](0020-hypervisor-devices.md)'s amendment of that date). `xhci_resume` writes ERSTBA, which starts the ring
  over, then sets CRS. Before, nothing gave the ring back: the first event after the wake went where Linux did not
  look, and each ERDP write raised IP again. CPU 0 took 1,635,179 interrupts in 30 s and a resume took 12 s or never
  returned. The function's state across D3hot was right: MSI-X stayed on and unmasked, and Interrupt Disable stayed as
  Linux set it.

Tests: `PCIExpressTests`, `XHCITests.wakesASuspendedGuestWithAPME`, `sendsNoPMEWhileTheControllerRuns`,
`signalsAWakeThatCameWhilePMEWasOffOnceItIsOn`, `hasNoPMEOnBusZero`, `DeviceIdentifiersTests`,
`MachineStateTests.roundTripsEveryDeviceKind`, `IntegrationTests.HypervisorEngine.wakesFromSuspendToIdleByKey`, `VirtioPowerManagementTests`.
