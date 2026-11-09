---
status: accepted
date: 2026-10-12
---

# ADR-0049: `vm stop` shuts a guest down through its agent, and presses the power button when it cannot

## Context

[ADR-0027](0027-power-button.md) has `vm stop` press the machine's ACPI power button, wait 30 seconds, then stop the
machine. A press does not shut down a Windows whose power plan has turned its display off, which it does after 5
idle minutes by default (`VIDEOIDLE`). On windev:

- The press arrives as with the display on: `\_SB.GED._EVT` runs, and Kernel-Acpi logs the notification of
  `\_SB.PWRB`.
- With the display off, Windows turns its monitors on (Kernel-Power 566 with MonitorReason 1, the power button in
  the SDK's `POWER_MONITOR_REQUEST_REASON`) and takes no power action: no Kernel-Power 555, no User32 1074. The
  worker cuts power at 30 seconds, and the next boot logs Kernel-Power 41. So at the login screen and on a signed-in
  desktop, three times, with hibernation on and off.
- With the display on, the press leads to power action 6, ShutdownOff, a 1074 from winlogon and a clean stop in 3
  seconds. So does a press after input has turned the display on.
- `shutdown.exe /s /t 0`, run as LocalSystem through the agent with the display off and a user signed in, stops the
  machine cleanly in 4 seconds.

The platform is not the cause. Windows reads an FADT with only `HW_REDUCED_ACPI` set, as QEMU's virt machine builds
it, and not `LOW_POWER_S0_IDLE_CAPABLE`: `powercfg /a` says the firmware does not support S0 Low Power Idle,
`GetPwrCapabilities` gives AoAc 0 and PowerButtonPresent, and the power plan's power button action (`PBUTTONACTION`)
is Shut down. 0x80 is ACPI's notification of a button pressed in S0. Microsoft documents the press turning the
display on for Modern Standby only. SUSE's KB 7021066 and Lenovo's notes report Windows guests of KVM that do not
shut down at the host's request once the display has turned off, and both set the display timeout to Never. Whether
a PC under Windows does the same is not measured.

The mainstream hypervisors shut a guest down through their guest agent when it answers. libvirt prefers QEMU's
agent and falls back to ACPI. Hyper-V has its shutdown integration service; `Stop-VM -Force` gives the guest five
minutes to save data, then forces it.

`ExitWindowsEx` can succeed without shutting down when the caller is not the interactive user, and Microsoft points
such a caller to `InitiateSystemShutdown` and `InitiateSystemShutdownEx`. `InitiateShutdownW` starts the same
shutdown, with flags to force the sessions and to override a scheduled grace. For `InitiateShutdownW`:

- `SHUTDOWN_FORCE_OTHERS` logs the other sessions off by force; without it the call fails with
  `ERROR_SHUTDOWN_USERS_LOGGED_ON` while someone else is signed in.
- Without `SHUTDOWN_FORCE_SELF` the caller's own session, session 0 for the agent, shuts down interactively, "so a
  shutdown is not guaranteed even if the function returns successfully".
- While a shutdown is scheduled but not started, the call succeeds only with `SHUTDOWN_GRACE_OVERRIDE`.
- `ERROR_NOT_READY` can come with fast user switching on and nobody signed in; the page says no more of it. On
  Windows XP and Server 2003, `InitiateSystemShutdownEx` answered it to a request that came as a user logged on, and
  said to wait a short while and call again. At windev's login screen after a cold boot, nobody signed in, the
  agent's call shut Windows down.

The worker reported `stopped` after it stopped the machine, while the run loop reported the engine's own stop, so
a worker could exit before its last report reached osmatesd, and a late report of a lost network could show a
stopping machine as running.

## Decision

1. **Agent first.** The worker's shutdown sends `power/off` to the guest agent when one of the app's build is ready,
   and waits up to 5 seconds of the 30-second grace for its answer, the heartbeat's timeout. It presses the power
   button when no agent is ready, or the agent answers with an error or not at all. After the agent's yes it sends
   nothing more: no press, never a second one. A worker runs one shutdown; a second request waits for it.
2. **`power/off`.** It takes no parameters. In Windows the agent enables `SeShutdownPrivilege` and calls
   `InitiateShutdownW` with `SHUTDOWN_POWEROFF | SHUTDOWN_FORCE_OTHERS | SHUTDOWN_FORCE_SELF |
   SHUTDOWN_GRACE_OVERRIDE`, no grace period and the reason Other (Planned). While Windows answers `ERROR_NOT_READY`
   it calls again every 250 ms for up to 3 seconds. It answers once Windows has taken the call, and a shutdown
   already in progress counts; any other answer is an error with Windows' message. Apps in every session close
   without asking to save. The agent does not ask Windows to install updates; servicing that Windows has already
   started can outlast the grace. The agents for Linux and macOS answer -32007: logind powers Linux off at the
   press, and macOS guests take Virtualization.framework's `requestStop`.
3. **Press.** ADR-0027's devices stay, and the press is the fallback. Claiming S0 Low Power Idle would tell Windows
   the machine has Modern Standby, which it does not.
4. **Report.** Before each step that can stop the machine, the worker reports `stopping` with that step: "Asking the
   guest agent to shut the guest down." or "Pressing the power button.", the latter with "; the guest agent could
   not shut the guest down: <reason>" when the agent failed, but not for -32007. The reason is the agent's error, or
   why it did not answer, cut to 1 KiB of printable characters. A machine still running after the grace is stopped
   and reported `stopped`, not `failed`, with "The guest did not shut down within 30 seconds, so the machine was
   turned off as by a power cut." A machine that does not run when the request comes, as while it starts, restores
   its memory or takes a snapshot, is asked once it runs, within the same grace. One that does not run by its end is
   turned off with "The machine was still starting, restoring or taking a snapshot after 30 seconds, so it was turned
   off as by a power cut." The run loop reports the final state once the engine has let the machine go, and the
   shutdown waits up to 5 seconds for it before the worker exits, also for a guest that stopped on its own as the
   request came; it reports the final state itself only when the run has not ended by then. Once a shutdown has
   started, the worker reports only `stopping` and final states, and nothing but a final state after one. The guest
   monitor ends when the shutdown starts and does not start during one, so the agent going away is not reported as
   lost.
5. **A paused machine.** A machine paused for room on the host's disk ([ADR-0046](0046-hypervisor-disk-io.md))
   gets neither `power/off` nor a press, since its guest answers neither. It reports `stopping` with "Turning the
   paused machine off.", is turned off at once, and its `stopped` state says "The machine was paused, so it was
   turned off as by a power cut: the volume holding <path> is full." A pause that starts while the worker waits for
   the agent's answer or for the guest to stop ends the wait at once, with the same state.

## Consequences

- `vm stop`, `vm_stop`, the worker's Quit, the stop of a clone whose controlling process exited and `snapshot revert` of a running
  machine shut a Windows machine with its agent down whatever its display shows: on the desktop, locked or at the
  login screen.
- A Windows without an answering agent (during Setup, while its agent is being updated after an app update, or with
  the service stopped) shuts down at the press while its display is on. With its display off it is turned off after
  30 seconds, and `vm events` says how the worker asked and that it turned the machine off.
- Apps in a signed-in Windows session close without asking to save. Inside a 30-second grace the alternative is a
  power cut, which loses the same work and risks the disk.
- How long the shutdown takes is Windows' own and grows with the host's load: 3 seconds on windev on a quiet host,
  through the agent as through `shutdown.exe /s /f`, and up to 25 seconds on a busy one. A shutdown past the grace
  is cut, and the machine's `stopped` state says so.
- Linux and macOS guests get one more round trip to the agent before the press, and `vm events` shows both steps.
- The answer file keeps Windows' display timeouts: turning them off would change the person's power plan, and a
  locked screen has its own.
- A guest that ignores the button, such as the firmware or the test guest, stops 30 seconds after `vm stop` and says
  it was turned off.
- With a restart scheduled, the power off wins, and Windows logs no 1074 for it. With nobody signed in, Windows skips
  the grace of a scheduled restart and starts it at once. A guest that restarts while the worker waits has no agent
  to answer and ignores the press, boots again and is turned off after 30 seconds, which its `stopped` state says.
- `vm stop` and `vm_stop` still return at once; `vm info`, `vm_info`, `vm list --json` and the events show how the
  stop went.

## Amendments

- Amends [ADR-0027](0027-power-button.md) point 2 and its first consequence, and adds `power/off` to the protocol of
  [ADR-0032](0032-agent-protocol-2.md). Keeps point 10 of [ADR-0046](0046-hypervisor-disk-io.md) for a paused machine.
- Point 5 is amended by [ADR-0048](0048-the-machine-window.md): the shutdown lifts the person's pause first, also one still being
  applied, and asks the guest as for a running machine; only the host's pause, or a person's pause that
  cannot be lifted, turns the machine off at once. ADR-0048 reads point 4's "once it runs" as once the guest
  can be asked. ADR-0048's window Shut Down sends no `power/off`.
- Point 4 is amended by [ADR-0053](0053-disk-image-cloning-and-compaction.md): a stop during a snapshot waits for it, up to 2 minutes, and the grace
  starts after it.
- Points 4 and 5 and the consequences on the grace are amended by [ADR-0060](0060-stops-wait-for-windows-servicing.md): a Windows machine on the
  engine whose agent has taken the shutdown, or that shows its update work, is not turned off at the grace
  or while the host pauses it, but waits while it makes progress, up to 2 hours; input turns its display on
  before a press; the grace does not count a sleep of the Mac; a stop can be forced.
- The first consequence is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): the worker's Quit suspends a machine that can, and shuts
  down only one that cannot.
- The first consequence is amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md) (point 20): a revert turns a running machine off without
  its guest's shutdown.
- Point 1 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): for Windows on the engine the worker reads `session/state` before
  `power/off`, within the same 5 seconds.
- Point 5 is amended by [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): a Virtualization.framework machine paused before its volume filled is
  resumed for the shutdown on the room it kept, and cut only when that runs out.
- Point 2 is amended by [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): the macOS agent takes `power/off` and runs `shutdown -h now`, since macOS
  did not shut down at `requestStop` within the grace, and since 2026-10-27 answers before it runs it
  (ADR-0073 point 3).
- The first consequence is amended again by [ADR-0091](0091-quitting-a-machine-asks-first.md): a person's Quit asks first or follows the Quit
  setting, and macOS's quit suspends a machine that can, or shuts it down under Shut Down.
- Point 5 does not cover the Mac's sleep, which a stop waits through and leaves out of its grace
  ([ADR-0109](0109-machine-sleep-and-wake-behavior.md)).
- Point 2 is amended by [ADR-0156](0156-omarchy-installs-from-its-signed-iso.md): the Linux agent takes `power/off`
  where systemd runs and runs `systemctl poweroff --no-block` once its answer is out, since Omarchy ignores
  `requestStop`; a Linux guest without systemd keeps the power button.

Tests: `VirtualMachineRunnerTests`, `asksTheAgentToPowerTheGuestOff`, `shutDownAsksTheGuestFirst`, `pressesThePowerButtonWhenTheAgentRefuses`, `pressesThePowerButtonWhenTheAgentDoesNotAnswer`, `pressesThePowerButtonWhenTheAgentDeclines`, `reportsWhatTheAgentSaidPrintableAndShort`, `turnsOffAGuestThatSaidYesAndRunsOn`, `shutDownStopsAGuestThatIgnoresTheRequest`, `reportsTheForcedStopBeforeTheRunEnds`, `waitsForTheReportOfAGuestThatHasJustStopped`, `reportsNothingAfterTheGuestHasStopped`, `pressesThePowerButtonWhileTheAgentIsUpdated`, `pressesThePowerButtonWhenTheAgentIsRefused`, `shutsDownAMachineThatRunsAfterTheStopCame`, `turnsOffAMachineThatDoesNotRunInTime`, `shutsDownOnce`, `pressesThePowerButtonOnce`, `reportsNothingButTheShutdownOnceItStarts`, `stopsWatchingTheGuestOnceItShutsDown`, `stopsAPausedMachineAtOnce`, `stopsAtOnceWhenTheMachinePausesWhileShuttingDown`, `stopsAtOnceWhenTheMachinePausesWhileTheAgentIsAsked`, `GuestAgentClientTests.powersTheGuestOff`, `power_off_takes_no_parameters`, `power::tests::a_guest_without_systemd_keeps_the_power_button`, `power::tests::only_root_can_shut_down`, `every_method_refuses_unknown_fields`, `IntegrationTests.Windows`, `IntegrationTests.CloudImages`, `IntegrationTests.HypervisorEngine`, `osmates-agent tests`.
