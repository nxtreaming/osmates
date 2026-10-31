# ADR-0065: A Windows machine's real-time clock keeps local time in the zone its agent reports

- Status: accepted. Roadmap FX-26. Amends point 1 of [ADR-0014](0014-machine-bundles.md): a worker also writes the
  machine's `clock`. Amends point 4 of [ADR-0016](0016-guest-agent.md): the worker sets the guest's clock at the
  agent's first answer of every run and after each restart of the guest. Amends decision 2 of
  [ADR-0018](0018-hypervisor-engine.md): the PL031 keeps its time in the machine's bundle. Amends point 3 of
  [ADR-0024](0024-windows-machines.md): the answer file sets the time zone in specialize too. Amends points 2 and 3 of
  [ADR-0029](0029-hypervisor-snapshots.md): a snapshot holds the clock, and a revert puts it back. Amends point 1 of
  [ADR-0033](0033-clones-and-runs.md): a clone copies the clock. Amends point 3 of
  [ADR-0034](0034-signing-in.md): Windows' `session/state` also gives its offset from UTC. Amends point 1 of
  [ADR-0049](0049-shut-down-through-the-guest-agent.md): for Windows on the engine the worker reads `session/state`
  before `power/off`, within the same 5 seconds. Adds the step `clock` after `smbios` to point 1 of
  [ADR-0055](0055-windows-suite-on-a-base-install.md), 45 steps in all. Part 2 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves the PL031's offset from the Mac's clock with a snapshot's
  memory, and a restore takes it back.
  Decision 3 is amended by
  [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md): a
  new machine's clock starts at the offset of the zone chosen.
- Date: 2026-10-19
- Evidence: `RealTimeClockOffsetTests`, `RealTimeClockTests`,
  `WindowsAnswerFileTests.setsTheTimeZoneInSpecializeAndOOBE`,
  `MachineConfigurationTests.runsWindowsOnItsOwnFirmwareWithATPM`,
  `VirtualMachineSpecTests.decodesAFirmwareSpecWithAndWithoutTheClocksFile`, `FileMachineStoreTests`
  (`keepsTheClockWithASnapshotAndRevertsIt`, `clonesCopyTheClock`,
  `stagesAWindowsMachineAndKeepsSetupsDiscsOutOfTheLibrary`, `restagesAnInstallationsDiskAndFirmwareState`),
  `GuestAgentClientTests.readsWindowsZone`, `VirtualMachineRunnerTests` (`setsTheClockAtTheAgentsFirstAnswer`,
  `setsTheClockOnAHeartbeatAfterAFailure`, `keepsWindowsZoneInTheClock`,
  `readsWindowsZoneAtTheFirstAnswerAndBeforeAStop`, `pressesThePowerButtonWhenTheZoneIsNotRead`,
  `leavesTheClockWhenWindowsReportsNoZone`, `leavesTheClockForAnOffsetBeyondAnyZone`, `leavesALinuxClockAtUTC`,
  `setsTheClockAgainAfterTheGuestRestarts`),
  `WindowsSuitePlanTests`, the agent's `turns_windows_biases_into_seconds_east_of_utc`; `IntegrationTests.Windows`
  steps `clock`, `install` and `snapshot-revert`, `IntegrationTests.HypervisorEngine` (`reportsTheMacsBattery`, whose
  Ubuntu reads its clock). Before the change, Windows installed on a Mac at UTC+7 ran 7 hours ahead of UTC until
  oobeSystem, where one Kernel-General 1 moved its clock back by 25,200,004 ms, and Kernel-Boot 238 read "EFI time
  zone bias: 2047. Daylight flags: 0." On main's build, on a clone of the suite's base with W32Time stopped, Windows
  11 26H2 never wrote its clock: after `Set-Date` an hour ahead and a restart, which keeps the PL031 in the worker,
  Kernel-Boot 238's firmware time was the Mac's UTC; after `tzutil /s "SE Asia Standard Time"` and a restart it was
  the Mac's UTC again and Windows came up 25,201.5 s behind, as it did after a stop and a start. Each change logged a
  Kernel-General 1 with the clock's new "RTC time", and no load reached the PL031. With the PL031 of decision 2 and
  no worker setting it, no load came either from a W32Time resync, 5 idle minutes or a clean shutdown, while Ubuntu's
  `RTC_SET_TIME`, through the firmware's `SetTime`, moved the PL031 by 3,599 s and the bundle's `clock` within a
  second. With this decision, on a clone of the base with W32Time disabled: a cold start's first `clock/set` moved
  Windows' clock by 784 ms and left it 0.4 s from the Mac's UTC; `tzutil /s "SE Asia Standard Time"` reached the
  bundle's `clock` as 25200 within 2.7 s while Windows ran; a restart in the same run booted from a firmware time 7
  hours ahead of the Mac's UTC, and the set after the agent answered again moved the clock by 727 ms; a stop and a
  start in that zone, 167 ms; Pacific time, which the stop read, gave -25200; with Windows' time set 30 s before
  daylight saving time began in March 2027, the clock read -28800 and then -25200 once Windows crossed it.

## Context

Windows keeps a PC's real-time clock in local time. It reads the clock at boot as the time in its own zone. Windows
on Arm laptops do the same. `RealTimeIsUniversal` in the registry has Windows read the clock as UTC. Microsoft Learn
does not document it, and Microsoft's support articles about it were fixes for Windows hanging at a daylight saving
change while it was set.

Windows reaches the engine's clock through the firmware's `GetTime` and `SetTime`; the ACPI tables have no clock. EDK2's
PL031 library hands over the PL031's count as it is while its stored time zone is `EFI_UNSPECIFIED_TIMEZONE` and its
daylight flag is clear, both defaults, which Windows logs at boot as a bias of 2047 and daylight flags 0. EDK2 hides the
PL031 from the operating system, so Linux reads the same count through its EFI clock driver, as UTC, and writes it
through `SetTime`. Windows 11 on the engine never calls `SetTime`: not when its time is set, not when its zone changes,
not at shutdown. Kernel-General 1 names the clock's new time each time, which only Windows' own copy holds.

The engine's PL031 counted the Mac's UTC plus what the guest had set it to, and forgot that at the end of each run. A
guest that loaded a time before 1970, or a 64-bit store with its top bit set, stopped the worker. The answer file set
the time zone, UTC, in oobeSystem only. Until then Windows ran in the zone Setup gives an en-US installation, Pacific
time, read the UTC count as Pacific time and ran 7 hours ahead in October, so events of the specialize pass and of
OOBE were stamped in the future. oobeSystem's time zone step kept the wall clock and moved UTC back. With any zone but
UTC, every start would read the UTC count in that zone.

An answer file sets the time zone in specialize, oobeSystem and auditSystem, not in windowsPE. Windows PE runs in the
zone of Microsoft's image, which only a change to that image would set.

QEMU documents `-rtc base=localtime` as required for Windows (its default is UTC), and libvirt keeps what a guest set
its clock to between runs in its `variable` mode. Windows gives the offset of its zone through
`GetDynamicTimeZoneInformation`: UTC is local time plus the bias, and the standard or daylight bias is added for the
part of the year it returns.

## Decision

1. **Local time for Windows.** A Windows machine's clock holds local time in the machine's own zone, as on a PC.
   Other machines on the engine count UTC.
2. **The clock outlives the run.** The PL031 keeps its offset from the Mac's UTC clock in the bundle's `clock`, a
   decimal number of seconds and a line end (`RealTimeClockOffset`). It reads the file at start; a missing file is 0.
   After the guest or the worker loads the clock it writes the file at most once a second, off the vCPU thread, the
   last value winning, and logs a change of more than a second from there. Before the machine reports stopped it
   closes: a write still waiting is dropped and the current offset is written once, also when the file is missing. A
   write that fails is logged and tried again at the next change of the offset and at the stop; the clock keeps
   counting. A file that does not read as a number of seconds a 32-bit PL031 can hold starts the clock at UTC and is
   replaced. The counter is 32 bits and wraps, so no value the guest loads or the file holds stops the worker. A spec
   without the file keeps the offset for the run, as before.
3. **A new machine.** Its clock starts at UTC, local time in the zone the answer file installs, and its installation
   run writes `clock`.
4. **The zone in specialize.** The answer file sets the same zone in specialize and oobeSystem, so Windows reads the
   clock in its own zone from specialize's time zone step on.
5. **The host keeps Windows' zone.** The Windows agent adds `utcOffset` to `session/state`: Windows' local time less UTC
   in seconds, from `GetDynamicTimeZoneInformation`. Other agents leave it out. The worker of a Windows machine on the
   engine reads it at the agent's first answer, on each heartbeat, and before each `power/off` of a stop, within the 5
   seconds the worker waits for that answer, takes only an offset within 14 hours of UTC, and loads the PL031 with it.
   The PL031 ignores the offset it already counts and keeps a new one as decision 2 says. A zone change in Settings or
   with `tzutil`, and a daylight saving change, reach the clock within a heartbeat. The engine never works out a zone
   itself.
6. **Windows' time.** The worker sets the guest's clock at the agent's first answer of every run, and again after
   the guest restarts in the same run, as it did after a restore, a pause and a snapshot's hold. Windows reads the
   clock's whole seconds at boot, and the set puts its time right to the millisecond.
7. **Snapshots and clones.** A snapshot holds `clock` with the variables and the TPM's state, and a revert puts it
   back, or removes the bundle's when the snapshot has none: it goes with the zone Windows keeps on that disk. A
   clone copies it, and an installation started over discards it.
8. **The Mac's zone.** The PL031 counts from the Mac's UTC clock, so the Mac's own zone and daylight saving time do
   not reach the guest. The guest keeps its zone when the Mac moves to another; the person changes it in Windows.
9. **The suite.** The Windows suite's `clock` step, after `smbios`, checks Setup's clock from the ISO and on a base's
   clone, then with W32Time disabled a cold start, a change of zone, which the bundle's clock takes while Windows
   runs, a restart and a start in that zone, and puts the zone and W32Time back, also when a check fails. It leaves
   the machine stopped.

Not chosen:

- `RealTimeIsUniversal`: undocumented, and it could not be in the registry of Windows PE or of Setup's first start
  without changing Microsoft's image.
- Leaving the clock to Windows' own writes: Windows on the engine makes none.
- The clock at UTC, with Windows' time set at each first answer: Windows would run off by its zone from every boot
  until its agent answers.
- The firmware's time zone: only the operating system's `SetTime` stores one in EDK2's own variable, which Windows
  never calls here, and Linux ignores the field.
- The Mac's local time at each start, as QEMU's `-rtc base=localtime` gives: wrong for a guest in another zone than
  the Mac.
- The guest's zone set to the Mac's at every start through the agent: it would follow a travelling Mac, but override
  a zone the person chose in Windows.
- A windowsPE command that sets Windows PE's zone: no answer file setting does, and Microsoft documents no `tzutil`
  in Windows PE.
- A new machine's clock at Pacific time, with the zone left in oobeSystem only: Windows PE and specialize would read
  it right, but the clock would jump twice, at oobeSystem's time zone step and at the first logon's `clock/set`, and
  stay wrong when the agent does not answer then. Microsoft documents Setup's default zone only as a rule with two
  examples (en-US, en-AU), and Windows PE's not at all, so other languages could not be staged.

## Consequences

- From specialize's time zone step on, Windows' time is right at every start, before the agent answers. The clock
  counts whole seconds, so a start is less than 2 s behind until the agent's first `clock/set`.
- Windows PE, and Setup's first start up to specialize's time zone step, still run in Pacific time, as on any PC
  installed from Microsoft's media. Files written then are stamped by the difference between the machine's zone and
  Pacific time: 7 or 8 hours for UTC.
- A person who changes the guest's zone, or whose guest goes through a daylight saving change, gets the right time
  at the next start, as long as the agent answered after the change. A zone changed while no agent of the app's build
  runs reaches the clock once one answers. A machine left stopped across a daylight saving change starts an hour off,
  as Windows reads the clock in the new offset, until its agent's first answer.
- The guest keeps its zone when the Mac moves to another; its clock stays right in that zone.
- A worker that ends without stopping loses at most the last second of the clock's changes; the agent's first answer
  in the next run loads the zone again.
- A guest that loads the clock in a loop costs one small write and one log line a second; an agent that reports an
  offset beyond 14 hours leaves the clock as it is, and the worker logs it once.
- A Windows stop on the engine reads the zone within the 5 seconds it gives `power/off`: an agent that does not
  answer the read gets the power button as one that does not answer `power/off`, and a pause ends the wait as before.
- Agents see UTC: `clock/set` takes UTC and the agent reports UTC, whatever the clock holds. Windows' offset shows
  only in the session of `vm info --json`.
- Every machine, Linux and macOS ones on Virtualization.framework too, gets one `clock/set` at its agent's first
  answer of a run, and a machine on the engine another after each restart of its guest.
- Linux on the engine reads UTC, as before, and its own `SetTime` still reaches the clock.
- A base made before this answer file is stale for the suite, which refuses it.
