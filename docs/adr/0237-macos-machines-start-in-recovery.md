---
status: accepted
date: 2026-12-06
---

# ADR-0237: A shut-down macOS machine starts once in macOS Recovery

## Context

- A person asked on 2026-12-06 to start a macOS machine in macOS Recovery, where a Mac goes when its power button is
  held at startup: Disk Utility, Terminal, Startup Security Utility and a reinstall of macOS. OSMates had no way there.
- Apple's way is `VZMacOSVirtualMachineStartOptions.startUpFromMacOSRecovery` (macOS 13), passed to
  `VZVirtualMachine.start(options:completionHandler:)`. OSMates passed start options only for a macOS creation's
  set-up boot, whose provisioning takes the same object ([ADR-0080](0080-macos-creation-installs-guest-agent.md)).
- One start's choices are `StartOptions`: no window, no network, a wait in line, the basic display and a driver pass
  ([ADR-0078](0078-network-start-and-readiness.md), [ADR-0104](0104-shared-errors-and-recovery-actions.md),
  [ADR-0114](0114-windows-driver-updates-and-display-recovery.md)). Start with Basic Display is Start's Option
  alternate in the library's and the machine window's Machine menus (ADR-0114 point 11).
- macOS Recovery runs no OSMates Agent, a launch daemon of the installed system. What reads the agent after a start:
  - `vm start --wait agent` and `vm_start` with `wait_for` `agent` wait for it (ADR-0078).
  - A Linux or imported machine whose agent never answered is told how to install it, after a start's timeout or a
    wait that ended ([ADR-0090](0090-linux-machines-from-arm-disk-images.md),
    [ADR-0147](0147-importing-machines-and-exporting-disks.md) points 3 and 5).
  - A run whose agent answered is marked, and a macOS guest gets the tools share again after a run without the mark
    ([ADR-0093](0093-daemon-updates-restore-running-machines.md) point 13).
  - The heartbeat's `agentLost` and `guestUnresponsive`, and the watchdog built on them, start only once an agent
    answered ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md),
    [ADR-0158](0158-watchdog-restarts-unresponsive-machines.md) point 3). The disk growth, the network check and the
    clock wait for an agent that answers; a stop without one presses the power button
    ([ADR-0049](0049-shut-down-through-the-guest-agent.md)).

## Decision

1. **One start.** `StartOptions.inRecovery` starts a library macOS machine once in macOS Recovery. osmatesd sets
   `MacOSBoot.startsInRecovery` in that run's spec and the worker passes `startUpFromMacOSRecovery`. The configuration
   never keeps it: a start from the disk after that run boots macOS, also a Restart, which takes the run's window and
   network only ([ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md)), and an update that brings the
   machine back from its disk. Memory saved in macOS Recovery, by Suspend or an update, resumes there, as saved
   memory resumes where it was ([ADR-0064](0064-hypervisor-memory-and-suspend.md)). A spec file sets
   `startsInRecovery` in its macOS boot; the spec refuses it with saved memory, an installation or a set-up boot.
2. **Only a shut-down macOS machine.** osmatesd refuses with `recoveryRefused` and its `RecoveryRefusal` before
   anything is saved or launched:
   - `notMacOS`, a Windows, Linux or FreeBSD machine: "ubuntu runs Linux, and only a macOS machine starts in macOS
     Recovery.", wrong input, no action.
   - `running`, a machine that starts, waits to start, runs, is paused or stops, with Shut Down.
   - `suspended`, an update's saved memory too, with `startFromDisk(machine:inRecovery:)`: the stop that discards the
     memory, then the start in Recovery, which each surface confirms or names as destructive. Saved memory never goes
     by itself.
   The words are osmatesd's, so the app, the command line and MCP say the same and each runs the action its way
   (ADR-0104).
3. **Nothing waits for the agent.** A start in Recovery is no run of the agent's: the mark of the run before it
   stands, so the next start gets the tools share only if that run lacked its agent. While the run is in Recovery,
   osmatesd gives no install hint and keeps a wait's own error. A job that would wait for the agent is refused with
   `waitsForAgent` before it starts. The rest waits for an agent's first answer already, and a stop presses the power
   button, then turns the guest off after its 30 seconds, as for any guest without an agent.
4. **Surfaces.** `osmates vm start <vm> --recovery`, refused at once with `--wait agent` and with a spec file. MCP's
   `vm_start` takes `recovery`, under a start's permission ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)),
   and the SDKs' `start` passes it. In the app, Start in Recovery (Option-Command-R) is Start's Option alternate for a
   macOS machine where Start with Basic Display is a Windows machine's: the app's and the machine window's Machine menus
   and, with this ADR, the library's context menu, which leaves out an alternate that is off. The window's start
   button and its stopped page have no menu. The window's subtitle says macOS Recovery from the start until the agent
   answers, as after a restart into macOS; the library shows the machine running. `vm info` and `vm_info` say "This run
   started in macOS Recovery, where the guest agent doesn't run.", or only "This run started in macOS Recovery." once
   an agent answers, and a start's audit detail has `inRecovery`.

## Consequences

- The guest first shows Startup Options, as a Mac whose power button is held at startup: Options, then Continue,
  opens macOS Recovery with Restore from Time Machine, Reinstall macOS, Web Browser, Disk Utility and its Utilities
  menu. The person does it in the window; agents through the screen and input tools, which need no guest agent.
- macOS Recovery didn't take the power button, so Shut Down and `vm stop` turn the machine off after their 30
  seconds, as a power cut. Its own Shut Down, in Startup Options or the Apple menu, is the guest's.
- A restart inside Recovery is the guest's own: Virtualization.framework restarts it in place, unseen by OSMates, and
  the subtitle says macOS Recovery until the agent of the macOS it restarted into answers.
- A run that resumes memory saved in macOS Recovery is a resume, not a start there: its subtitle and `vm info` don't
  name Recovery.
- The guest check on 2026-12-06, on this Mac's macOS 27.0.1 with a throwaway machine made from the cached macOS
  27.2.1 restore image, as no macOS test base was left: `vm start --recovery` ran in 2 s and the window, subtitled
  macOS Recovery, showed Startup Options 15 s later, then macOS Recovery after Options and Continue. `vm info` said
  the run started there. `vm start --recovery` while it ran was refused with Shut Down; `vm stop` turned it off after
  30 s; `vm start --wait agent` booted macOS and its agent answered 15 s later, without the line. Suspended, the start
  in Recovery was refused, the saved memory stayed, and the command it offered started it in Recovery. A Linux
  machine was refused with exit status 65, and `--recovery --wait agent` with 64, before anything launched.

## Alternatives

- **A setting in `config.json`.** One start is what the person asks for. A setting would boot Recovery until someone
  turned it off, and would need its key, its migration and a place in Machine Settings.
- **Discarding a suspension by itself.** What was open in the guest would go without a word. The refusal names the
  step instead.
- **A Start in Recovery item of its own beside Start.** Every macOS machine's menus would gain a second start for a
  rare need; the Option alternate keeps the menus as they are and follows ADR-0114.
- **A longer wait for the agent.** It never answers in Recovery, so any wait ends in a false failure.
