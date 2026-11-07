# ADR-0111: The menu bar extra lists running machines while OSMates runs, once the person turns it on

- Status: proposed. Roadmap UI-08. Accepted once `MenuBarUITests` pass under `make uitest`, with its Windows test on a
  throwaway clone of the Windows base. Amends:
  - [ADR-0047](0047-library-window-and-machine-creator.md) point 3: closing the library quits the app only while the
    extra is off; point 5: the library's model follows osmatesd for the app's life, not the window's;
  - [ADR-0048](0048-the-machine-window.md) point 13: Resume lifts the pauses `PauseReason.personCanLift` names, the
    person's and the Mac's sleep ([ADR-0109](0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md));
    the extra pauses and resumes too;
  - [ADR-0064](0064-hypervisor-memory-and-suspend.md) point 15: the worker tells osmatesd whether it can suspend the
    machine now, and the listing carries it;
  - [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md) point 8: the extra
    asks macOS to make OSMates active before it asks for a machine's window, a request macOS declined waits 30 seconds
    for the person's click, and the library checks that OSMates is still active once osmatesd answered;
  - [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 7: in front means OSMates is active and the
    library shows, not minimized; a question that comes while OSMates is active without the library in front opens the
    library with its sheet, and a notification's click opens the library;
  - [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) points 8 and 17: the update's
    checks follow the app, not the library window; the call to finish is posted unless the library is in front, and
    its click opens the library;
  - [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md) point 3:
    Answer… opens the question's link in this copy of the app through `AppLinkOpener`;
  - the [threat model](../threat-model.md): any app may open `osmates://update`, which only opens the library with the
    update's sheet.
  Point 4 is amended by
  [ADR-0141](0141-the-license-file-is-withdrawn-and-osmates-says-nothing-about-payment-until-paid-editions-are-decided.md):
  an activation no longer reads a license.
  Point 15 is amended by
  [ADR-0144](0144-a-macos-machine-on-virtualization-plays-and-records-with-the-sound-it-started-with.md) (2026-11-03):
  the microphone symbol also for `connected` and `untilStop`, a Virtualization.framework run that can
  record the Mac, and a load asks each running macOS machine on Virtualization.framework once, whatever its setting.
  Point 5 is amended by [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md) (2026-11-06, roadmap UI-17): "the library in front" reads "OSMates active" for an
  agent's question, which opens the Agent Question window instead of the library's sheet; Window > Library (⌘0) brings
  the library back while the extra keeps the app open.
  Points 5, 6, 7, 11, 13 and 17 are amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 parts 1, 10 and 17); the menu, `MenuBarMenu` with `MenuBarWords`, lives in
  `OSMatesInterface/MenuBar` and takes its actions from the engine's `menuBarExtra` placement. Point 5: a question that
  comes while OSMates is active opens the Agent Question window and makes it key; otherwise the Dock bounces once and
  the notification posts, whose click opens that window. Point 6: a machine's symbol is the shared one of its phase
  (`play.circle` while it runs, not a filled circle), or the microphone's while it records; inside, the first line is
  the phase, a paused machine's saying what holds it, then a line for each overlay: the agent, the microphone,
  installing updates. Point 7: Show Window and Open in Terminal where each applies; then Take Control or Resume Agent,
  End Agent Session, Pause, Resume, Suspend, Cancel Start and Shut Down, each where the engine allows it. Show Library
  at the end has ⌘0; the actions still have no key equivalents. Point 11: the questions line counts this Mac's and its
  paired Macs' questions, "<agent> asks for permission…" for one, the agent as its signature names it, "… on “<Mac>”…"
  for a paired Mac's, or "2 questions are waiting…", and opens the Agent Question window at the first, not the library.
  Point 13: a Show Window the person asks for that osmatesd refuses is the library's alert, "The window of <name> could
  not be shown", with its machine selected and a search that hid it cleared, and nothing comes forward
  ([ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md) point 8). Point 17:
  the identifiers name a machine by its ID, which a rename keeps. Evidence: `MenuBarContentTests`
  (`thisMacsQuestionComesFirstAndEveryOneCounts`, `collectsThisMacsQuestionsThenItsPairedMacs`,
  `agentActionsFollowTheLease`, `ordersTheActions`), `MenuBarWordsTests` (`aMachinesFirstLineIsItsPhase`,
  `oneQuestionNamesItsAgentAndMoreSayHowMany`), `LibraryModelTests` (`aRefusedShowWindowFromTheMenuIsItsFailure`,
  `aRefusedShowWindowAfterTheClickSelectsItsMachine`, `aFailureOnAMachineTheSearchHidesClearsTheSearch`,
  `endsTheAgentsSession`), `MenuBarScreenshots`; `MenuBarUITests` (`testAPausedMachinesLinesSayWhatHoldsIt`,
  `testEndsAnAgentsSession`, `testTwoQuestionsSayHowManyWait`, `testAQuestionWithTheLibraryClosedOpensItsWindow`).
- Date: 2026-10-29
- Evidence: `MenuBarContentTests`, `MenuBarPreferenceTests`, the menu bar's tests of `LibraryModelTests`
  (`LibraryModelMenuBarTests.swift`) and its window tests, `ApprovalModelTests.followsOnce`,
  `MachineCommandsTests.resumeFollowsWhatThePersonCanLift` (`WindowRulesTests.swift`),
  `VirtualMachineStateTests.personCanLiftThePersonsPauseAndTheMacsSleep` and
  `whetherTheWorkerCanSuspendCrossesProcesses`, `UpdateModelTests.takesOnlyTheUpdatesLink`,
  `VirtualMachineEventTests.saysWhetherTheMachineCanBeSuspended`,
  `VirtualMachineRunnerSuspendTests.recordsWhenItCanSuspend` and `recordsAMachineThatSavesItsMemoryFromItsStart`,
  `VirtualMachineSupervisorTests.recordsWhetherTheWorkerCanSuspend`. Still to run: `MenuBarUITests` and
  `AgentPermissionsUITests.testAnswerBringsTheQuestionsSheet` under `make uitest` (owner), the Windows test with
  `OSMATES_UITEST_WINDOWS_MACHINE` naming the Windows base.

## Context

OSMates puts nothing of its own among the menu bar's extras:

- The app is a regular app with a Dock icon. Each worker is `LSUIElement` and turns regular when its window shows,
  with its own menus and Dock tile ([ADR-0009](0009-per-vm-dock-identity.md), [ADR-0061](0061-app-icon.md)).
- While a machine records from the Mac's microphone, macOS shows its orange dot and Control Center lists the app that
  uses it. Every worker is named OSMates, so it never says which machine
  ([ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md) point 10).

The library is the app's primary scene, a single `Window`, and SwiftUI quits such an app when that window closes. The
library view also ran what follows osmatesd: the library's model, the questions' model, bringing a worker's window
forward and the update's checks and call to finish. Questions counted as seen whenever OSMates was active, since the
sheet hangs on the library. [ADR-0047](0047-library-window-and-machine-creator.md) point 3 left the extra to UI-08.

The worker knows whether it can suspend its machine now: a place for the memory, an engine that saves this
configuration and, on Virtualization.framework with a display, the guest agent's USB report
([ADR-0079](0079-snapshots-and-machine-settings.md) point 13). Only its window saw that answer.

The HIG: a menu bar extra shows while its app runs; it should be a symbol; it shows a menu unless the function is too
complex for one; the person decides whether it is in the menu bar, usually from the app's settings; nothing may rely on
it showing. SwiftUI's `MenuBarExtra` without `isInserted` is meant as an app's only scene and quits the app when the
person removes it; with `isInserted` it follows a binding the system sets to false. SwiftUI documents a title and a
subtitle for a menu's buttons and toggles, not for a submenu's label.

## Decision

1. **Where it lives.** A `MenuBarExtra` scene of OSMates.app in the menu style, only while the app runs. Not in
   osmatesd, a LaunchAgent with no interface that launchd starts on demand ([ADR-0005](0005-process-model.md)); not in
   workers, one per machine; not in a login-item helper, another signed program and another caller role for osmatesd.
2. **The person turns it on.** Off by default. Settings > General > Menu Bar has Show OSMates in the menu bar, the
   app's default `ShowsMenuBarExtra`. The scene's `isInserted` is bound to it, so a Command-drag out of the menu bar
   turns the setting off. A launch for a command (`--register-daemon`, `--unregister-daemon`, `--finish-update`) never
   shows it.
3. **The app without a window.** While the extra is on, closing the library leaves OSMates running: the app delegate's
   `applicationShouldTerminateAfterLastWindowClosed(_:)` answers no. While it is off, closing the library quits, as
   before. The app keeps its Dock icon and menus, and a click on the icon with no window open shows the library.
4. **Following for the app's life.** Once launching finished, the app delegate starts the library's and the questions'
   models, once each, until the app quits. On each activation the app reads the update's state, the license and the
   background service's registration; when osmatesd of another build answers, it reads the update's state again. The
   library window keeps only what it shows: its thumbnails and the selected machine's details are asked for while it
   shows.
5. **In front.** OSMates is in front when it is the active app and the library shows, not minimized
   (`LibraryModel.isInFront`). A question that comes then shows as the sheet, as before. One that comes while OSMates is
   active without the library in front opens the library with its sheet. Otherwise the Dock icon bounces once and a
   notification is posted, whose click opens the library with the sheet. The update's call to finish is posted unless
   the library is in front, without a bounce, and its click opens the library with the update's sheet through
   `osmates://update`, a link of the app's scheme under a host of its own.
6. **Rows.** A section lists each machine whose worker runs or is on its way: starting, waiting to start, running,
   paused or shutting down; library, temporary and spec-file machines alike; creations not. By name, each a submenu
   with a symbol for its state, or the microphone's while it records. Inside, a first line says the library row's
   status (the state, the agent that drives it or that its agent is paused, Installing Updates), the next "Using the
   microphone" while the Mac's input reaches the guest, and a machine the host holds says why.
7. **Quick actions**, in this order, each only where the library's or the window's rules allow it:
   - Show Window, or Open in Terminal for a headless library machine;
   - Take Control while an agent drives, Resume Agent while its lease is paused
     ([ADR-0085](0085-the-agents-pointer-and-taking-control.md));
   - Pause while it runs, Resume for a pause the person can lift (point 9);
   - Suspend where the worker can suspend now (point 8);
   - Cancel Start while a macOS start waits in line ([ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md));
   - Shut Down where the guest is asked to shut down. A machine the host holds at a failed write keeps Show Window,
     whose window has Force Stop… with its question.

   Force Stop, Delete, snapshots and settings stay in the library and the machine's window. No key equivalents.
8. **Suspend only where the worker can.** The worker records a `suspendable` event when its answer differs from what
   osmatesd holds, which starts at false at each check-in, and again after it rejoins; osmatesd keeps it as
   `canSuspend` in the machine's status until the machine ends or a new worker checks in. The extra offers Suspend for
   a library machine whose status says so, while it runs or the person paused it. A suspend chosen during a snapshot
   waits for it. The guest's agent can only change the offer: the worker checks again when it suspends.
9. **One rule for Resume.** `PauseReason.personCanLift` says which pauses Resume lifts: the person's and the Mac's sleep
   ([ADR-0109](0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md) point 4). The window's commands, its
   paused overlay through them, and the extra read it, so a hold another item adds is lifted everywhere or nowhere. A
   machine held while the Mac slept offers Resume and Shut Down, and no line of the host's hold.
10. **Start.** A Start submenu lists the library machines that can start, stopped, failed or suspended, by name, with
    their state as the subtitle; a suspended one resumes. A start from here does not take the focus: the worker opens
    its window without it, and the window comes forward when the machine runs only while OSMates is active, as a start
    from the library does. No favourites.
11. **Questions and the update.** While an agent's question is open, the menu begins with "“<client>” asks for
    permission…", or "<n> agents ask for permission…", which opens the question's link. While an update can be
    finished, "Finish Updating OSMates…" opens the library with the update's sheet; while it cannot, a dimmed line
    says what holds it.
12. **Windows for the person.** Show Window, Take Control, Show Library and the update item ask macOS to make OSMates
    active (`NSApp.activate()`) and wait up to 1 second for `NSApplication.didBecomeActiveNotification`, then take the
    library's path: osmatesd asks the worker, the library checks that OSMates is still active, then yields activation.
    If macOS declines, OSMates bounces its Dock icon once and keeps the request for 30 seconds: when the person clicks
    the icon and OSMates becomes active, the window comes forward, also while osmatesd answers the update's check. Links
    open in this copy of the app (`NSWorkspace.open(_:withApplicationAt:configuration:)` with OSMates' own bundle,
    `AppLinkOpener`), as a worker's, the notifications' and the Agents window's do.
13. **Failures** ([ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md)). A failed action
    selects its machine and opens the library, whose alert shows the explanation with the actions the library performs;
    a library that opens keeps a selection the model has over the one its scene stored. A failure that was already shown
    before the action does not count. "<name> could not pause", "<name> could not resume" and "<name> could not be
    suspended" join the library's titles.
14. **Requests.** The extra sends only the library's and the questions' requests: `status`, `listTemplates`, `library`,
    `events`, `info`, `thumbnail`, `startMachine`, `stop`, `pause`, `resume`, `suspendMachine`, `showWindow`,
    `personControl`, `sshEndpoint`, `approvals` and `answerApproval`. No new request or caller role. The status gains
    `canSuspend` and the events `suspendable`, which `vm list --json`, `vm events`, MCP and the audit trail show as
    well. osmatesd records the extra's requests as the app's
    ([ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md)).
15. **The microphone.** The library's model keeps each running machine's microphone state from its `microphone`
    events, clears it when the machine starts or ends, and on each load asks `info` once for every running machine whose
    sound setting has the microphone on, since osmatesd keeps only its last 2,000 events across machines. What the
    guest plays is not shown: no event says it, and the Mac plays it aloud.
16. **The symbol.** A custom SF Symbol, `osmates.menubar`: the app icon's stack of three machine windows as one flat
    glyph, the front window whole and the two behind as the parts it leaves, with gaps, without title bars or the
    pointer, drawn on the SF Symbols template in three scales. The system tints it.
17. **Accessibility.** The extra's name is OSMates. Every item is text, with an identifier for tests whose kind comes
    before the machine's name. The menu works from the keyboard as any menu does, also after Control-F8.

## Consequences

- With the extra on, people can close the library and still reach their machines, questions and updates. OSMates then
  runs with no window, holding one wait for events and one for questions open on osmatesd.
- The extra goes when OSMates quits, and after a restart until OSMates opens again. Nothing opens at login.
- macOS can hide the extra, and so can the person in System Settings; everything in it is also in the library or the
  machine's window.
- Control Center still says OSMates for a machine's microphone; the extra names the machine.
- The app keeps its Dock icon while only the extra shows. A Command-drag of the extra while no window shows leaves
  OSMates open with that icon.
- Show Window from the extra makes OSMates active for a moment before the worker's window comes forward.
- A question that comes while the library is closed or minimized brings the library forward with its sheet. A library
  that still shows behind Settings or Snapshots counts as in front: its sheet waits there, with no notification.
- Agents and the command line see when a machine can be suspended: one `suspendable` event at most machines' start,
  after the agent's report on a Virtualization.framework machine with a display, and one at each rejoin.
- If SwiftUI ever quits at the library's close despite the delegate, `MenuBarUITests` fails; the fallback declares the
  extra first and gives the library `.defaultLaunchBehavior(.presented)`.

## Not chosen

- The window style, with screens: the library has them, and a menu is what the HIG asks for unless the function is
  too complex.
- A subtitle on each machine's submenu label: SwiftUI documents subtitles for buttons and toggles only.
- Asking osmatesd for a window without activation when macOS declines: the worker brings its window forward only when
  it becomes active, so nothing would show.
- Leaving Suspend out: suspending to free the Mac's memory is the action people most want from the menu bar.
- Hiding the Dock icon while only the extra shows: questions would lose their bounce and OSMates its place in
  Command-Tab.
- Favourites in Start and an open-at-login choice: Start lists every machine that can start, as the library does, and
  the person can add OSMates to Login Items, which also opens the library.
