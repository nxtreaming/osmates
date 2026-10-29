# ADR-0059: The engine's USB keyboard and tablet wake their suspended ports

- Status: accepted. Amends [ADR-0020](0020-hypervisor-devices.md) points 5 and 6: the xHCI controller suspends and
  resumes its USB 2.0 ports, and the keyboard and the tablet declare remote wakeup and wake their port when they have
  input. Amends point 4 of [ADR-0035](0035-frames-events-and-input.md): a report waits up to 1 second while the other
  device wakes its port. Amends point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md): `keyboard-bugcheck`
  judges by the boot after the keys and its Kernel-Power 41, and `keyboard-wake` is a new step. Roadmap FX-23.
  Points 6 and 8, and points 5 and 6 of ADR-0020, are amended by roadmap FX-33: an interrupt endpoint moves one TD per
  service interval of the guest's counter (xHCI 4.14.2), an action ends once the guest has taken its reports, and input
  waits for a device while the guest takes them, until 100 ms pass without one taken or since its port returned to U0,
  1 second while it wakes its port; reports lost to a full queue are logged
  (`XHCITests.typesALongTextOneReportPerInterval`). On a Windows clone, a 1000-character string reaches a WinForms text
  box exact, where main delivered 1890 characters; Windows 11 Notepad still drops keys at one report per millisecond
  (roadmap FX-35). Points 6 and 8 are amended by [ADR-0066](0066-keys-at-a-measured-pace.md): the keyboard's next
  report waits until the guest took the one before and for its slot, a key interval after the slot before, within the
  request's keyboard budget; a keyboard the guest reads is waited for without the 100 ms memo; and a cancelled task's
  waits end at once. Part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) holds the devices' wakes while a
  machine is saved, serves every port once a restored one runs, and logs each port restored in U3. Point 11 is amended
  by [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md): `keyboard-wake`
  takes the window's move before, between or after the keys, and low-level hooks must see the move once.
  Guest sleep is not WE-08's: [ADR-0109](0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md) covers the
  Mac's sleep, and a Linux guest's suspend to idle on the engine is roadmap FX-44.
- Date: 2026-10-17
- Evidence: `XHCITests` (`wakesASuspendedPortForInput`, `waitsFiveMillisecondsOfGuestTimeBeforeWaking`,
  `holdsInputOfAPortSuspendedWithoutRemoteWakeup`, `servesAWaitingTDWhenItsPortReturnsToU0`,
  `clearsRemoteWakeupOnAPortReset`, `deliversEachReportOnceAcrossTwoSuspends`, `setsResumeWithoutAnEventWhileHalted`,
  `resetsAPortSuspendedInTheSameWrite`, `neverWakesADisabledPort`, `writesNothingAfterItStops`,
  `boundsChecksAndLinesUnderALinkLoop`, `wakesThePortFromItsOwnQueue`),
  `MachineHoldsTests.standsTheGuestsCounterStillDuringAHold`, `USBHIDDeviceTests`, `USBInputTests`
  (`aShiftClickKeepsItsOrderWhileTheKeyboardWakes`, `stopsWaitingForADeviceThatDoesNotWake`), also under Thread
  Sanitizer; `WindowsSuitePlanTests.listsTheSuitesSteps`;
  `IntegrationTests.HypervisorEngine.wakesTheSuspendedKeyboardAndTablet`; the steps `keyboard-bugcheck` and
  `keyboard-wake` of `IntegrationTests.Windows`. On a kept clone of `winbase-409f8a5`, `keyboard-wake` passed and
  `keyboard-bugcheck` passed four times, two back to back and two 2 minutes apart, around 8 bugchecks by hand that
  probed the misses; the probe ran on this change's build, whose NVMe and serial port code is main's. The Ubuntu test
  failed on the build before this change, Linux logging "remote wakeup needed for autosuspend" for both devices. On
  the final tree a new kept clone passed `keyboard-wake`, both ports resumed by their devices after about 630 s in U3,
  and then `keyboard-bugcheck` twice in a row; the base run passed 37 steps with `install` skipped, and the ISO run
  passed 38 of 38, both before `elements` ([ADR-0058](0058-windows-accessibility-tree.md)).

## Context

QA-08's `keyboard-bugcheck` sets `CrashOnCtrlScroll`, holds Right Ctrl and presses Scroll Lock twice through
`input_actions`, and waited 300 seconds for Windows Error Reporting's event 1001 with bugcheck 0xE2, read through the
guest agent. On a kept clone it missed twice in six runs. `input_actions` reported no error, the keyboard's
`Device Parameters` read `DeviceSelectiveSuspended` 1, and the engine's keyboard declared no remote wakeup, so lost keys
were suspected.

The worker log of those runs shows that the keys arrived. In each of the six, the two misses included, the disk got Set
Features 07h 0 and one I/O queue pair of 32 entries, the setup of Windows' crash dump writer, 26 to 33 seconds after a
rerun started, and the firmware of a new boot came 2 to 3 seconds later. The two misses are the runs whose bugcheck
came 45 and 62 seconds after a boot that itself followed a bugcheck. The step read the count with `try?`, so an agent
that did not answer and an event that was not logged looked the same.

A probe on a kept clone bugchecked Windows 12 times from the keyboard: 4 through the step, 8 by hand, 4 of those back
to back and 4 two minutes apart. It printed each poll of the agent, Windows' events and the worker's lines for every
PORTSC write, port 3's included, and the serial port's DTR. Every bugcheck wrote its minidump (volmgr 162, "Dump file
generation succeeded"), each next boot logged Kernel-Power 41 with BugcheckCode 226, and the agent answered after
each: Windows reset port 3, raised DTR 2 to 9 seconds later, and the agent connected within a second. WER's 1001 went
missing twice, each time for a bugcheck whose boot the next keys followed by 28 and 13 seconds. Of those two boots the
System log kept what the event log service wrote as it started and lost what came after, the 1001 among it, over the
23 and 13 seconds before the next bugcheck; the next boot's records took their numbers. The engine writes to the
image every command it has taken, even when a reset drops its completion, so Windows had not written those records
to the disk. The two runs that followed read the same count before the keys and for 180 seconds after: QA-08's
misses were the previous run's 1001 lost from the event log, not the agent channel or the crash dump on the NVMe
disk.

`DeviceSelectiveSuspended` is not documented. Windows keeps HID selective suspend off unless a Microsoft OS descriptor
or an INF turns it on ("Selective Suspend for HID Over USB Devices"), and the keyboard's `SelectiveSuspendEnabled` was
00. With it set to 1 and the devices restarted, Windows suspends both in D2 (`PD_MostRecentPowerState` 3) about 5
seconds after the last input. `DeviceSelectiveSuspended` reads 1 either way on the base's clones; on a fresh install it
is absent until selective suspend is on. Linux autosuspends a USB device only when its `power/control` is `auto`, which
is not the default, and refuses it for an opened HID device that cannot wake.

The engine still differed from a real keyboard and host controller:

- The keyboard and the tablet declared bus power without remote wakeup (`bmAttributes` 0x80), GET_STATUS always read
  0, and DEVICE_REMOTE_WAKEUP stalled. Microsoft lists keyboards and mice as remote wakeup devices ("Remote Wake-Up of
  USB Devices"), and QEMU's HID devices declare it.
- A report that came while the guest had the port in U3 waited in the device and nothing told the guest. When the guest
  brought the port back to U0, a TD left on a running endpoint waited for the next doorbell or report.

USB 2.0 and xHCI 1.2 say what each side does:

- A device that declares remote wakeup (9.6.3) lets the host set and clear DEVICE_REMOTE_WAKEUP, reports it in
  GET_STATUS and clears it at reset (9.4.5); a request for a feature it cannot set stalls (9.4.9). Suspended, it keeps
  its address and configuration (9.1.1.6), and it may signal resume only with the feature set and after 5 ms of idle
  bus (7.1.7.7).
- Software suspends only an enabled port, stops a device's endpoints before it suspends the port and rings them after
  the resume (xHCI 4.15.1, 4.15.1.1). A USB2 root port in U3 that sees resume signaling goes to Resume and sets PLC,
  with a Port Status Change Event; software drives resume for 20 ms and writes U0, and the port goes to U0 and sets PLC
  again (4.15.2.1). A host-initiated resume writes Resume, then U0 (4.15.2.2). The wake enables do not gate a port
  resume (4.15.2.3), and resume signaling on a disabled port has no effect (Table 4-10). A port's change bits, ORed
  and gated by HCHalted, post a Port Status Change Event when they go from 0 to 1, so bits set while the controller is
  halted post theirs when it starts (4.19.2), as CSC after a reset does (4.19.4); they set PCD either way (5.4.2).

## Decision

1. **Remote wakeup.** The keyboard and the tablet, and later HID devices, declare `bmAttributes` 0xA0: bus powered,
   remote wakeup, 100 mA. The serial port keeps 0x80: Usbser.sys keeps selective suspend off unless the device's
   `IdleUsbSelectiveSuspendPolicy` is set (0 suspends with no handle open, 1 with no transfer active), and nothing sets
   it. The DVD-ROM drives keep 0x80, as Microsoft lists mass storage as not wake-capable. No Microsoft OS descriptor
   turns on Windows' HID selective suspend.
2. **The feature.** Each device keeps DEVICE_REMOTE_WAKEUP in its standard requests. SET_FEATURE and CLEAR_FEATURE of it
   work when the configuration declares remote wakeup and stall otherwise; any other device feature stalls. GET_STATUS
   reports it in bit 1. Any reset of the device clears it; SET_CONFIGURATION keeps it.
3. **Suspend.** A U3 write to an enabled port tells its device that it is suspended; it keeps its configuration and its
   reports. A U0 write from U3 or Resume tells it that it is not, sets PLC as before, and the controller then serves the
   port's slots, so a TD left on a running endpoint gets its report without a doorbell. Disabling the port, a port
   reset, also one in the same write as U3, and a controller reset end the suspension.
4. **Wakeup.** When a suspended device on an enabled port has DEVICE_REMOTE_WAKEUP set and input, the controller moves
   the port from U3 to Resume and sets PLC, as QEMU's `xhci_wakeup` does, no sooner than 5 ms by the guest's counter
   after the U3 write; input queued before the suspend wakes the port at that mark. The port posts a Port Status Change
   Event while the controller runs; while it is halted the port still goes to Resume with PLC and USBSTS PCD set, and
   the event comes when the guest starts the controller again. A start posts one for each port with a change bit set,
   CSC after a reset included. The guest's U0 write finishes the resume as in point 3.
5. **Time and teardown.** The 5 ms count by the guest's counter, which stands still while the machine holds the guest,
   so a pause never shortens them. The machine takes it from one reading of the host's counter under its lock, so it
   reads the same all through a hold, and a check that finds it still comes back in 50 ms. One check per port waits at
   a time, on the controller's own queue, holding the controller weakly. The machine stops the controller with the other
   devices that work off the vCPU threads, before guest memory goes; after the stop no device input or check reaches
   guest memory.
6. **Reports.** Reports wait in the device in the order they came and go to the guest's TDs after it restarts its
   endpoints, each once.
7. **Without remote wakeup.** A device suspended without the feature does not signal. Its reports wait, in order and
   bounded as before, until the guest resumes the port itself, and the worker logs that once per suspension.
8. **Order across devices.** A report waits for the other device's reports up to 100 ms as before, and up to 1 second
   while the other device is waking its port, so a Shift-click keeps its order across a resume.
9. **Log.** The worker logs each suspend with its remote wakeup on or off, each resume a device signalled, and each
   return to U0 with the time spent in U3, at most 16 lines a minute; past that it counts, and its next line says how
   many it left out and since when.
10. **Kept.** No USB2 link power management, HCIVERSION 1.0 without U3 Entry Capability, the wake enables stored and
    unused, no PME and no system wake. Windows has no sleep state on the engine (its FADT is not
    `LOW_POWER_S0_IDLE_CAPABLE`). A Linux guest can suspend to idle, which halts the controller with its ports in U3;
    a key then sets Resume without an interrupt and does not wake Linux; guest sleep and wake are WE-08's. HID idle,
    GET_REPORT and the LEDs are unchanged.
11. **The suite.** `keyboard-bugcheck` judges by Windows' boot: the agent answers with a later boot within 300 seconds,
    then Kernel-Power 41 for that boot carries BugcheckCode 226 (0xE2) within 60 seconds. WER 1001 is a note. A failure
    says whether Windows did not start again or the agent did not answer, with its last error, and prints Kernel-Power
    41, volmgr's events since the keys with their text, MEMORY.DMP and the worker's dump writer lines. The keys are
    never sent again. A new step, `keyboard-wake`, after `click`, opens a window that records keys and where the
    pointer lands on the screen, and sends keys and a move after 10 minutes without input on Windows' defaults; then it
    turns on HID selective suspend for both devices, restarts them, and after 10 more minutes without input expects
    both ports suspended with remote wakeup on, the keys once each and in order and then one move, to the point the
    tablet gave within 2 pixels of Windows' screen, within 5 seconds, and both ports woken by their devices, and that
    again once Windows has suspended them again. It sets `SelectiveSuspendEnabled` to 0, Windows' default, on a device
    it finds otherwise before it starts, and on both at its end. Its notes are `DeviceSelectiveSuspended`, the devices'
    power data and the ports' link lines.

Not taken:

- Windows' HID selective suspend through a Microsoft OS descriptor, as QEMU's devices have: Microsoft keeps it off for
  HID to avoid resume latency, and the engine's controller costs the host nothing while a guest waits for input.
- Waking the port at once on the U3 write when input waits: a device waits for 5 ms of idle bus first, and a guest that
  polls for U3 would read Resume.
- Counting the 5 ms on the host's clock: a pause right after a U3 write would give the guest a resume sooner than 5 ms
  by its own counter.
- Logging every link change: a guest that toggles its ports in a loop would fill the log and push out the lines the
  tests read.
- Dropping reports while suspended without remote wakeup, as a real keyboard loses keys pressed then: an agent's keys
  would vanish without a trace.
- Sending the keys again in `keyboard-bugcheck`.

## Consequences

- A Linux guest that allows autosuspend (`power/control` set to `auto`) suspends the keyboard and the tablet after
  their idle delay, and the first input after it waits for a remote wakeup: Ubuntu 26.04 finishes the resume about
  45 ms after the device signals it. Linux's default keeps them active, as before.
- Windows keeps both devices active on its defaults, as before. With HID selective suspend on, it suspends them about 5
  seconds after the last input, and the first input after that wakes the port, back in U0 about 50 ms later.
- Windows writes U3 to the keyboard's, the tablet's and the serial port's ports, remote wakeup off, before each restart,
  and the worker logs those lines too; a bugcheck writes none.
- Windows and Linux see the keyboard and the tablet as able to wake the system. Guest sleep and its wake are WE-08's.
- Input to a device the guest suspended without remote wakeup still waits, and the worker says so.
- The controller posts a Port Status Change Event from its own queue, off the vCPU threads, as device input already
  does; a RAM snapshot (WE-03) quiesces that queue with the controller.
- `keyboard-wake` adds about 22 minutes to every base and ISO run, 20 of them without input.
