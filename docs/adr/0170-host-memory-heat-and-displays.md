---
status: proposed
date: 2026-11-10
---

# ADR-0170: OSMates follows the Mac's memory pressure, heat and displays, and a suite feigns each for one machine

## Context

What macOS tells a process about the Mac it runs on:

- Dispatch's memory pressure source (`DispatchSource.makeMemoryPressureSource`) reports `normal`, `warning` and
  `critical`, the green, yellow and red of Activity Monitor's Memory Pressure, at each change only. No public call reads
  the level now.
- `ProcessInfo.thermalState` is `nominal`, `fair`, `serious` or `critical`, and `thermalStateDidChangeNotification`
  comes at each change. Apple's energy guide asks an app to cut work it can put off from `serious`, and all it can stop
  at `critical`; macOS slows the processors itself.
- `IORegisterForSystemPower` tells a sleep before it happens and lets the process answer within 30 seconds;
  `NSWorkspace.willSleepNotification` delays the sleep only while its handler runs
  ([ADR-0109](0109-machine-sleep-and-wake-behavior.md)).
- AppKit posts `NSApplication.didChangeScreenParametersNotification` when a display is connected or disconnected, the
  arrangement changes, or a display takes another resolution, several times for one change. It moves the windows of a
  display that went to another one, and `constrainFrameRect(_:to:)` can shrink a window taller than its new screen.
- Closing a laptop's lid sleeps the Mac, unless another display, power and a keyboard or mouse keep it awake in
  closed-display mode; then the built-in display goes, which is a change of displays. Keeping the Mac awake does not hold
  through a lid closed without them (ADR-0109 point 10).

What OSMates did:

- Nothing followed memory pressure or the thermal state. ADR-0149 watches OSMates' own part of a worker's memory, not
  the Mac's; the night soak only records the thermal state of each cycle.
- Scheduled snapshots ran at their time on a hot Mac or one short of memory, and a snapshot with memory pages the whole
  guest back in to write it.
- When displays changed, `DisplayWindowSizing` took AppKit's move of a window as any change of bounds and asked the guest
  for the window's new content size 250 ms later ([ADR-0048](0048-the-machine-window.md) point 10): a Windows guest on
  the engine could change its resolution to the shape AppKit left, without the person asking, and a window larger than
  its new screen stayed partly off it.
- No test covered low memory, heat, a closed lid or a display plugged or unplugged. A suite cannot make them on the
  developer's Mac: `memory_pressure` and a heat load hold every app there, and the lid and the cables need a person.

## Decision

1. **Sources behind ports.** `HostMemoryPressure` (`DispatchMemoryPressure`, on a utility queue of its own),
   `HostThermalState` (`ProcessInfoThermalState`: the state at once, then each change) and `HostScreenChanges`
   (`ScreenParameterChanges`) are ports in Application, with adapters in Platform and fakes in Testing. Domain has
   `MemoryPressureLevel`, `ThermalLevel` and `HostCondition`, which counts the Mac as normal until dispatch tells the
   first change. In osmatesd `HostConditions` follows the first two and logs each change in the `host` category; each
   machine window in the worker follows the third.
2. **Guests are left alone.** At no level does OSMates take memory from a guest, as a balloon would, or slow its
   processors, its display or its devices: the guest's work is the person's or the agent's, and macOS slows a hot Mac
   already. A worker's memory budget stays ADR-0149's.
3. **Low memory.** When memory pressure stays `critical` for 30 seconds while library machines run or are paused,
   osmatesd tells the person which hold memory: `host-memory`, in the thread `memory`, with no sound and no action, posted
   whatever window is in front. "Your Mac is low on memory", and "Windows 11 runs with 8 GB and Debian with 4 GB. Shut
   one down or suspend it to give its memory back.": each machine's memory as `ByteCountFormatStyle` with `.memory`
   writes it, largest first, at most three names and "and N more"; "Shut it down" for one. An agent's machine counts, as
   the Mac's memory is the person's (ADR-0149); an installation and a machine from a spec file do not. A shorter spell
   tells nothing. A machine that starts while the pressure is still critical is told at once. The notice stands through
   `warning` and goes at `normal`, or once no library machine holds memory. ADR-0110's half hour holds.
4. **Scheduled work waits.** While the thermal state is `serious` or `critical`, or memory pressure `critical`, a due
   scheduled snapshot waits, up to 30 minutes past its time, and is then taken whatever the Mac; osmatesd logs each wait
   once. Every other snapshot is taken at once: those the person or an agent asks for, and those before a revert, an
   update of OSMates or macOS, drivers or a session. Starts, clones and runs keep their own checks.
5. **Displays.** `ScreenChangeFollower` takes a burst of posts as one change, which settles once none came for 250 ms.
   Outside full screen, from the first post until it settles, a change of the window's content is the displays', not a
   request. Once settled, a window larger than its screen's visible area, or one AppKit resized meanwhile, takes its
   display's size fitted into that area, and the guest keeps its size: the window scales it down, as it does for a size
   the guest chose (ADR-0048 point 10). A window does not grow back on a larger screen; the person's resize asks as
   before. In full screen the window follows its new screen and asks for that size, as any full-screen change does. A
   move to a screen of another scale keeps its rule.
6. **The lid.** Closed without another display, the Mac sleeps and ADR-0109 holds the machines; closed in
   closed-display mode, the built-in display goes and point 5 moves the windows.
7. **Test hooks.** A Debug osmatesd takes `TestMemoryPressure` (`normal`, `warning`, `critical`) and `TestThermalState`
   (`nominal`, `fair`, `serious`, `critical`) from `com.osmates.OSMates.Daemon`'s defaults beside macOS's, observed
   while it runs, changes only, so that a value an earlier run left does nothing. A Debug worker takes `TestScreenSize`,
   a dictionary of machine identifiers to the visible area in points, `800x600`: each change is a change of the Mac's
   displays for that machine's window, which takes the size as its screen's while the key is set. ADR-0109's
   `TestHostSleep` feigns a sleep. Release builds read none of them.
8. **`IntegrationTests.HostStress`.** On a Debian 13 library machine, one at a time, through the hooks alone: critical
   memory names the machine after 30 seconds and goes at normal, a spell of 10 seconds tells nothing; a hot Mac keeps
   its machine running and takes the person's snapshot at once; a screen of 800 x 600 points fits the window and the
   guest keeps 1280 x 800; and all of them in turn with a feigned sleep while the guest streams a numbered line every
   half second. It loads, heats and sleeps nothing, so it runs while the person uses the Mac. A display plugged and
   unplugged, a lid closed both ways and a real hot or short Mac stay the person's hand checks; the adapters'
   tests read the real sources without changing them.

## Consequences

- A Mac in the red for half a minute names the machines that hold its memory, and the person decides which to stop. A
  Mac that swaps while it stays yellow says nothing.
- A scheduled snapshot can come up to half an hour late on a hot or short Mac; one that stays hot gets it then anyway.
- Unplugging a display never changes a guest's resolution behind the person's back; a window that lands on a smaller
  screen shows the guest scaled down until the person resizes it, which asks for the new size. Full screen still
  follows its screen.
- A window fitted to a laptop's screen stays that size when the display comes back and macOS moves it there.
- Nothing about the Mac's condition reaches agents: `vm info` and the tools show no new field.
- The suite proves the reactions to what the ports report, not that macOS reports them; the hand checks do.

## Alternatives

- Inflating a balloon (`VZVirtioTraditionalMemoryBalloonDevice`) under pressure: the guest's own apps would fail first,
  and the engine has no balloon.
- Refusing a start while the Mac is in the red: a short spell would refuse an agent's start that would have worked;
  ADR-0149 left budgets against the Mac's memory to another decision.
- Slowing the display, video or vCPUs when hot: macOS throttles already, and an agent's waits would stretch for nothing.
- A notification for heat: the person can do nothing with it but stop a machine, and macOS says nothing either.
- `NSWorkspace` sleep notifications in place of `IORegisterForSystemPower`: they cannot hold a sleep long enough to
  pause a machine (ADR-0109).
- Asking the guest for the new screen's size after a change of displays: a guest's windows and icons move for a cable,
  and an agent's chosen size is lost.
- `memory_pressure -S` or a heat load in the suite: system-wide, on the developer's Mac.
- Growing a fitted window back on a larger screen: macOS moves windows back on its own terms, and the window would
  change size twice for one cable.

Tests: `HostConditionTests`, `NoticeTests.wordsTheMacLowOnMemory`, `HostConditionsTests`, `NoticesTests`, `NoticesHostMemoryTests.swift`, `AutomaticSnapshotsHostTests`, `HostConditionAdaptersTests`, `DisplayWindowSizingTests`, `ScreenChangesTests.swift`, `ScreenChangeFollowerTests`, `IntegrationTests.HostStress`, `IntegrationTests.HostSleep`, `IntegrationTests.VolumeRoom`.
