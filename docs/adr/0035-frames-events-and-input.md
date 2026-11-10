---
status: accepted
date: 2026-10-08
---

# ADR-0035: Frames are counted, the guest is watched, and input says whether it showed

## Context

After a click an agent took a screenshot and hoped the screen had caught up. It could not tell a click that did
nothing from one whose effect came late, and it learned of a login screen or a system prompt only by looking.
ADR-0011 gave machines a display, screenshots and input; this builds on it.

## Decision

1. **Frames.** A display has a frame count that rises with every change to what it shows.
   - The engine counts the virtio GPU's presents and cursor moves, and changes to the ramfb's pixels, which it
     compares in full at most every 10 ms.
   - Virtualization.framework reports no frames. The worker streams its own window with ScreenCaptureKit, which
     needs no permission for a process's own windows, at up to 30 frames a second in sRGB, and counts a frame
     whose pixels differ from the one before. The stream starts with the first request and stops after a minute
     without one.
   `FrameChange` compares every byte, so no change is missed. A screenshot carries the frame it shows.
2. **Waits.** `waitForDisplay` returns when the frame count has passed a given frame, or has stood still for a
   given time, or after at most 300 seconds. `screen_wait` and `osmates vm wait` use it.
3. **Verification.** An operation's result says `verified`, `unverified` or `failed`, with the evidence:
   - input: the screen changed within a second, by the frame count;
   - a program: the agent reported how it ended;
   - a transfer: both ends have the same SHA-256 (ADR-0032);
   - signing in: what the agent says of the session (ADR-0034).
4. **Input.** An action is a key press, a key or a button down or up, typed text, pasted text, a move, a click
   with held modifiers, a drag along a path, or a scroll by notches and parts of one. Keys and buttons that go
   down stay down until they come up.
   - Order: the keyboard and the pointer are two devices, and a guest may read the later one first. The engine
     sends on one device once the guest has taken the other's reports, for at most 100 ms. The framework's
     devices tell nothing, so the worker pauses 50 ms when input moves between them.
   - The framework's pointing device has three buttons, and its keyboard no Print Screen, Scroll Lock, Pause or
     F21 to F24: those are refused. The engine's tablet has five buttons.
   - The worker runs one caller's actions at a time, so a click of one never lands between another's shift down
     and shift up. A modifier a caller already presses stays held after a keystroke or a click that names it.
5. **Paste.** `clipboard/set` of the agent puts text on the clipboard of the user at the screen: a helper in that
   user's session in Windows and macOS. The worker then presses the paste shortcut.
   Linux guests have no clipboard for it yet and answer that it is not available.
6. **Watching the guest.** The worker asks the agent every 2 seconds what the screen shows and turns changes into
   events: the agent connecting, the agent silent for 10 seconds, a guest whose agent is silent and whose screen
   is still for 30 seconds, the login screen, a user signing in, locking and unlocking, a system prompt showing
   and closing. A system prompt is Windows' elevation prompt, by `consent.exe` in the session, and macOS's
   authorization prompt, by `SecurityAgent`.
7. **Events.** `osmatesd` numbers events as it learns of them, with the machines' state changes, and keeps the
   last 2000. A reader asks for those after a number and may wait up to 30 seconds for one. `vm_events`,
   `osmates vm events --follow` and a subscription to `osmates://{vm}/events` read them. A reader names a machine by
   its name or identifier: a library machine, a machine whose record `osmatesd` keeps, a creation, or else the
   machine of the newest event that carries that name or identifier, so a machine started from a spec file keeps its
   events after `vm list` drops it.
8. **Logs.** `vm_logs` and `osmates vm logs` give the end of a machine's serial console, of what its worker
   logged, read from the worker's own log store, or of its events.

## Consequences

- An agent waits for the screen instead of sleeping, and knows when input had no visible effect. On Windows a
  click shows in a new frame well within 200 ms.
- Counting frames on Virtualization.framework costs a capture stream while someone watches the display.
- A shift-click costs 100 ms more on Virtualization.framework, for the two pauses.
- macOS does not tell whether its screen is locked, and its privacy prompts come from a process that stays, so
  neither becomes an event.
- Events are lost when the daemon restarts; the machines' states are learned again (ADR-0010).

## Amendments

- Point 5 is amended by [ADR-0045](0045-clipboard.md): pasting uses the bounded clipboard methods for text, images and files.
- Point 5 is amended on 2026-11-10 by [ADR-0045](0045-clipboard.md) point 12: a macOS paste goes through the session
  helper, which holds the pasteboard, and starts no `pbcopy`.
- Point 7 is amended by [ADR-0047](0047-library-window-and-machine-creator.md): events say when a machine is created or deleted and when a creation
  starts or is interrupted.
- Point 4 is amended by [ADR-0048](0048-the-machine-window.md) (the person's keys from the machine's window are one more caller).
- Point 4 is amended by [ADR-0054](0054-keyboard-shortcuts-and-layouts.md) (`hold_key` lets its keys go when its call is cancelled, and what
  callers' actions left down goes up when the machine pauses or the worker's session with `osmatesd`
  ends).
- Point 4 is amended by [ADR-0059](0059-usb-remote-wakeup.md): on the engine a report waits up to 1 second while the other device
  wakes its port.
- Point 7 is amended by [ADR-0060](0060-stops-wait-for-windows-servicing.md): events say when the guest restarted, how many quick restarts in a row
  that makes for Windows, and the stop code Windows' screen showed.
- Point 4 is amended by [ADR-0066](0066-keys-at-a-measured-pace.md): the keyboard changes once a key interval, text keeps Shift pressed
  across characters in a row that need it, a request or an MCP call types for at most 30 seconds, and auto
  pastes text that would take longer.
- [ADR-0035](0035-frames-events-and-input.md): Point 7 now says that a reader names a machine by its name or identifier, also once `osmatesd` no longer
  lists it.
- Points 1, 2, 3 and 6 are amended by [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): on Virtualization.framework captures count
  frames while the stream gives none, no wait for a still screen is satisfied and input is unverified while
  macOS does not draw the display, an undrawn display counts toward no unresponsive guest, and the agent is
  silent once a heartbeat is 5 seconds old with nothing heard since.
- Point 4 is also amended by [ADR-0074](0074-input-lifetime-and-background-windows.md): each input request to a worker names its caller, which osmatesd
  gives every client session, and what only that caller keeps goes up when its session ends.
- Points 4 and 7 are amended by [ADR-0077](0077-agent-permissions-approvals-and-leases.md): an agent's input goes one action at a time and stops at the
  person's input in the window, and events record each change of a machine's lease.
- Point 4 is amended by [ADR-0085](0085-the-agents-pointer-and-taking-control.md): an agent's pointer action waits for the window's pointer, and the
  person's touch cancels the agent's input in flight.
- Point 7 and the last consequence are amended by [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): lifecycle, lease, workspace and guest
  network events also go to the audit trail, which a restart of `osmatesd` keeps.
- Point 8 is amended by [ADR-0100](0100-shared-diagnostics-archive-for-all-clients.md): `osmatesd`'s own entries are read with `daemonLog`, by the app and
  the command line only, the worker source prints ADR-0100 point 4's line format, and the end of a console
  is read from the end of `serial.log`.
- Points 1 and 2 are amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): a frame is named by its display epoch and its number, as
  `<epoch>-<number>`, an epoch's start is a frame, and a wait since a frame of another epoch ends at once.
- Point 4 is amended by [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md): the keyboard, the tablet and the relative mouse are three devices, and
  a report on one waits until the guest took the other two's.
- Point 4 is amended by [ADR-0115](0115-windows-installation-media-and-regional-settings.md): the worker turns text into one engine action of runs on the guest's
  layout.
- Amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) on 2026-11-03: the events `egressBlocked`, coalesced per destination, and
  `egressChanged`, and the log source `egress`, read by a machine's name or id.
- Amended by [ADR-0160](0160-proxy-credentials.md) on 2026-11-09: the event `credential`, which only osmatesd records; a
  worker's is refused.

Tests: `FrameChangeTests`, `MachineDisplayTests`, `USBInputTests`, `InputTests`, `VirtualMachineRunnerTests`, `VirtualMachineSupervisorTests`, `IntegrationTests.DisplayControl`, `IntegrationTests.AgentCore`, `describesMachinesAndTheirEvents`, `IntegrationTests.Windows`, `findsAForgottenMachinesEventsByItsNameOrIdentifier`, `findsTheEventsOfACreationByItsName`, `VirtualMachineToolboxTests.describesAStoppedMachineAndItsEventsByName`, `MessageEnvelopeTests.roundTripsEventsOfAMachineByName`.
