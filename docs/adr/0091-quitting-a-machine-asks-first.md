# ADR-0091: Quitting a machine asks first, and a setting can suspend or shut it down without asking

- Status: accepted. Roadmap UI-11. Point 4 is amended by
  [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): a daemon's `end` to a worker of
  another build during an update is not a quit and asks nothing.
  - Amends point 3 of [ADR-0048](0048-the-machine-window.md) and its consequence on ⌘Q: the worker's Quit has ⌘Q,
    which reaches it while the keyboard is released; and its point 15: a Quit no longer shuts down as `vm stop` does.
  - Amends point 15 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): a person's quit asks or follows the setting,
    and a suspend the person chose that fails keeps the machine; macOS's quit at a logout, restart or shutdown keeps
    suspend-else-shut-down unless the setting is Shut Down. The runner's refusal to suspend is a typed value.
  - Amends point 5 of [ADR-0060](0060-stops-wait-for-windows-servicing.md): a person's quit is answered at once and the
    worker quits once its machine ended; macOS's quit that meets a wait for Windows is still refused.
  - Adds to point 3 of [ADR-0047](0047-library-window-and-machine-creator.md): Settings > General has the choice.
    Its point 1 stays: the library's Quit stops nothing and asks nothing.
  - Amends the first consequence of [ADR-0049](0049-shut-down-through-the-guest-agent.md): a person's Quit asks first
    or follows the setting, and macOS's quit suspends a machine that can, or shuts it down under Shut Down.
  - Takes point 13 of [ADR-0079](0079-snapshots-and-machine-settings.md) into the refusal: a Linux machine whose saved
    memory would not load, or whose agent has not said yet, cannot suspend, and its question offers only Shut Down.
  - Points 8 and 10 are amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 part 15): "Do not ask again" stores the choice only once the quit it chose ended the
    machine; a suspend or a shutdown that fails leaves the machine running and the setting as it was, so the next quit
    asks again. Point 3's pane is Settings > General > Machines, unchanged by part 12. Evidence:
    `MachineWindowModelTests` (`aQuitKeepsItsChoiceOnlyOnceTheMachineEnded`, `theWorkerWaitsForTheQuitToKeepItsChoice`),
    `EngineQuitUITests.testOnlyASuspendThatEndsKeepsTheChoice`.
- Date: 2026-10-27
- Evidence: `QuitPolicyTests`, `QuitPreferenceTests`, `QuitEventTests`, `VirtualMachineRunnerSuspendTests`
  (`aChosenSuspendThatFailsRunsOn`, `aChosenSuspendWhileUnableThrowsTheRefusal`, `aChosenSuspendJoinsOneUnderWay`,
  `aChosenShutDownEndsTheWorker`, `refusalsAreTyped`, `quitShutsDownAGuestWithoutItsUSBDriver`),
  `VirtualMachineRunnerTests` (`aQuitsShutDownEndsAMacOSInstallation`,
  `aQuitsShutDownBeforeTheMachineIsMadeKeepsItFromStarting`), `MachineWindowModelTests` (`quitPlanReadsTheRunner`,
  `aQuitThatShutsDownAsksTheGuestNothing`); the UI tests `EngineQuitUITests`, `TestGuestQuitUITests`,
  `TestGuestMemoryQuitUITests`, `HeadlessQuitUITests` and `QuitSettingsUITests`;
  `IntegrationTests.Suspend.suspendsAndResumesADebianMachine` with each choice,
  `IntegrationTests.Suspend.suspendsAMachineFromASpecFile` with a chosen suspend that fails, and the Windows suite's
  `suspend` step on a clone of `winbase-dd8add0` under Suspend; a logout of the Mac with windev running, which suspended
  it without a question in <measured> seconds, the Mac's log naming macOS's quit.

## Context

- Each machine runs in its own worker app, with its own menu bar and Dock tile, both named OSMates
  ([ADR-0009](0009-per-vm-dock-identity.md)). The library app owns no machine, and its Quit stops nothing
  ([ADR-0047](0047-library-window-and-machine-creator.md)). The library's Linux machines have no display
  ([ADR-0056](0056-ssh.md)), so their workers have a Dock tile and menus but no window.
- The worker's Quit had no shortcut, so that ⌘Q could not stop a machine by accident
  ([ADR-0048](0048-the-machine-window.md) point 3). Part 3 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) made
  every quit, from the menu, the Dock or macOS, suspend a machine that can and shut down any other, without a
  question. That shutdown is [ADR-0049](0049-shut-down-through-the-guest-agent.md)'s: through the agent, which on
  Windows closes apps without asking to save, and cut after 30 seconds. A machine the host holds for a full volume or
  an unsaved TPM state is cut at once.
- While the window holds the keyboard every key goes to the guest, ⌘Q too; Control-Option releases it, and released
  keys reach the worker's menus. Closing the window only hides it, so agents keep the machine.
- `applicationShouldTerminate(_:)` may answer `.terminateLater`; AppKit then runs the run loop in
  `NSModalPanelRunLoopMode` until `reply(toApplicationShouldTerminate:)`, and does not document a second quit during
  that wait. `NSAlert` gives its first button Return, lets a button carry `hasDestructiveAction`, offers a suppression
  checkbox, titled "Do not ask again" when the alert asks for a choice, and runs as a sheet, queued behind one already
  shown, or app-modal through `runModal`. A run loop does not drain the main queue while it runs inside a main-queue
  block, and `stopModal` ends a `runModal` loop also outside an event's callout.
- While a sheet or an app-modal window is open, AppKit refuses every quit without asking the delegate, unless that
  window's `preventsApplicationTerminationWhenModal`, true by default, is false. An inactive app that presents a modal
  panel gets a critical attention request from AppKit, which bounces its Dock icon until the app is activated, and the
  panel is not brought to the front (`requestUserAttention(_:)`); an informational request bounces it once.
  Informational and warning alerts look the same; only the critical style differs, with a caution badge, kept for an
  action that may result in the unexpected loss of data (`NSAlert.Style`).
- The HIG: Cancel is never the default; no default button where people should read first; the destructive style for
  an action that loses data; few settings, with defaults that suit most people; repeating alerts can be suppressed.
- At a logout, restart or shutdown loginwindow quits every app. An app that supports sudden termination gets SIGKILL;
  another gets a quit event and may answer later, and loginwindow aborts the logout when a foreground app has not
  quit 45 seconds later. `NSWorkspace.extendPowerOff(by:)` is not implemented. The quit event's `kAEQuitReason`
  (`AERegistry.h`) is `kAEReallyLogOut`, `kAERestart`, `kAEShutDown` or `kAEQuitAll`, and every Apple event carries
  its sender's pid in the read-only `keySenderPIDAttr`. The menu's Quit sends no event.
  `NSWorkspace.willPowerOffNotification` carries no reason, and no notification says a logout was cancelled.
- The worker does not opt into sudden termination, and its run's activity disables sudden and automatic termination.
- On macOS `UserDefaults(suiteName:)` with another app's bundle identifier reads that app's settings when neither app
  is sandboxed. OSMates and its worker are not.

## Decision

1. **Which Quit asks.** The worker's: Quit OSMates in its app menu, now with ⌘Q, the Dock's Quit, and a quit event
   from another process. The library app's Quit stays silent and stops nothing; its General pane says which Quit does
   what. The worker restores no windows, so it has no Quit and Keep Windows.
2. **⌘Q and the keyboard.** While the window holds the keyboard ⌘Q is the guest's, in full screen too, and while an
   agent drives it takes control ([ADR-0085](0085-the-agents-pointer-and-taking-control.md)). Released, or with the
   display area focused, it reaches the menu. An unattended window drops it as it drops every key
   ([ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md)).
3. **The setting.** Settings > General > Machines: "When you quit a machine", a pop-up with Ask, the default, Suspend
   and Shut Down, and a note on what each Quit does and that logging out never asks. It is `QuitChoice` (`ask`,
   `suspend`, `shutDown`) in the app's defaults. A worker reads it at each quit through `UserDefaults(suiteName:)`
   with the bundle identifier of the OSMates.app it sits in; an unknown value reads as Ask. There is no CLI flag and
   no MCP tool; `defaults write com.osmates.OSMates QuitChoice -string <ask|suspend|shutDown>` serves scripts and
   tests.
4. **Where a quit comes from.** macOS's quit is a quit event that carries `kAEQuitReason`, read as an attribute and
   else as a parameter, or whose sender is loginwindow (`com.apple.loginwindow`). Every other quit is the person's:
   the menu and ⌘Q, which send no event, the Dock, and any other process. Nothing is timed. Each quit is logged with
   its origin, reason and sender.
5. **A person's quit.** `QuitPolicy` decides from the machine's report, the runner's `SuspendRefusal` and the choice:
   - nothing runs (stopped, failed, suspended): the worker quits;
   - a suspend is under way: the quit joins it, and is refused if it fails;
   - a stop is under way, a wait for Windows included: the quit joins it, and the worker quits once the guest is off;
   - the machine starts, runs or is paused: a stop that would cut power always asks the shut-down question; Shut
     Down shuts it down; Suspend suspends it when it can and otherwise asks the shut-down question; Ask asks the
     suspend question when it can suspend and otherwise the shut-down one.

   For a Linux guest whose saved memory needs its USB driver, the refusal asks the guest's agent first, within its
   heartbeat timeout; until the agent answered, the machine cannot suspend (ADR-0079 point 13). So the refusal is read
   only for a plan that uses it: a quit that joins a suspend or a stop, and Shut Down on a machine whose stop would not
   cut power, ask the agent nothing, and the report is read again once the refusal came.
6. **macOS's quit** never asks, and its plan reads no refusal, so its reply is known at once. With Shut Down the
   machine shuts down; otherwise it suspends, and shuts down when it cannot or the save fails, as part 3 of ADR-0064
   does; a stop under way is joined. A stop that waits for Windows refuses the quit, which cancels that logout, and
   the worker quits once the guest powered off (ADR-0060).
7. **Replies.** A person's quit is answered `.terminateCancel` at once; the question and the chosen action follow, and
   the worker ends itself once its machine ended. A shutdown of a machine not made yet keeps it from starting, and
   one of a macOS installation ends the installer, as osmatesd's stop does. macOS's quit is answered `.terminateNow`
   when nothing runs, `.terminateCancel` while a stop waits for Windows, and otherwise `.terminateLater`, replied once
   the machine ended, or refused when its stop comes to wait for Windows. Every path that ends the worker replies to
   that quit when it is pending.
8. **The suspend question.** "Suspend or shut down “<name>”?". The text says that quitting turns the machine off, that
   Suspend saves its memory, up to its size, on this Mac and Start resumes it where it was, that Shut Down can close
   its apps without saving, and that closing the window keeps it running. Buttons: Suspend (Return), Shut Down
   (destructive, no key), Cancel (Escape), and "Do not ask again", which with Suspend or Shut Down stores that choice.
9. **The shut-down question.** For a machine that cannot suspend now: "Shut down “<name>”?", with the reason in the
   window's words: a temporary machine; an installation, which ends with it; a spec file without a place; the
   framework's reason; still starting; paused, and why; a Linux guest whose saved memory would not load, in the words
   of a snapshot's refusal (ADR-0079 point 13). When the stop cuts power the text says so and the alert has
   the critical style, as the loss is one the person did not ask for; Force Stop's question, whose loss is the one
   asked for, keeps the default style (ADR-0048). Buttons: Shut Down (destructive) and Cancel, with no default button
   and no checkbox, so that a choice for machines that can suspend is never made from one that cannot.
10. **After the answer.** A suspend the person chose, in the question or through the setting, that fails keeps the
    worker: the machine runs on, or stays paused, and an alert gives the reason. Cancel stores nothing.
11. **Showing the question.** A machine with a window asks in a sheet on it, queued behind a sheet already shown; one
    without a window, as a headless machine, asks in an app-modal alert, begun outside a main-queue block. Neither
    window holds back macOS's quit: each sets `preventsApplicationTerminationWhenModal` to false, so that a logout
    reaches the delegate and point 12. A quit from the menu or the Dock shows the window and activates the worker; a
    quit from another process brings a hidden window forward without the focus and never activates. A sheet in an
    inactive worker bounces the Dock icon once; an alert in an inactive worker bounces it until the worker is
    activated, as AppKit does for a modal panel, and stays behind the active app. The sheet takes the window's key
    status, so capture ends, and comes back after Cancel unless the person had released.
12. **One quit at a time.** A person's quit while a question shows brings it forward; one while the person's action
    runs adds nothing. macOS's quit while a question shows closes it and runs macOS's plan; while the person's action
    runs it joins that action. A quit while macOS's quit is pending is refused, and the pending one gets its reply. A
    machine that ends while the question shows, by `vm stop`, an agent's `vm_suspend`, the guest or a forced stop,
    closes the question, and the worker quits once a closed alert's modal loop has ended. The alert that says a
    chosen suspend failed closes when the worker ends.
13. **Time.** A save longer than loginwindow's 45 seconds cancels that logout; the save finishes, the worker quits,
    and the next logout goes through.
14. **Sudden termination** stays off in the worker, so macOS always sends the quit that saves.
15. **The close button** keeps ADR-0048 point 2: it hides a running machine's window and asks nothing. A stopped or
    suspended window's close quits the worker.
16. **Layers.** `QuitChoice`, `QuitPolicy` and `QuitPreference` in `OSMatesPresentation`; `SuspendRefusal`, with
    ADR-0079's `SavedMemoryRefusal` as `memoryRefused`, `QuitWay` (`suspend`, `shutDown`, `suspendElseShutDown`) and
    `VirtualMachineRunner.quit(_:)` in `OSMatesApplication`; `QuitEvent` in `OSMatesPlatform`; the alert and its
    text in the worker; the picker in the app. The strings are in the two String Catalogs, in English until UI-15; the
    checkbox's title is AppKit's.
17. **Accessibility.** The alert is AppKit's: VoiceOver reads its title, text, buttons and checkbox, and Return,
    Escape and Tab work with Full Keyboard Access. The picker has its label and the identifier `settings.quitChoice`.

## Consequences

- ⌘Q in a machine's window, once released, asks before the machine turns off; while the guest holds the keyboard it
  stays the guest's.
- A person who chose Suspend or Shut Down quits without a question, unless the machine cannot suspend, or its stop
  would cut power.
- An agent or a script that quits a worker as the Dock does leaves a question under Ask, without taking the focus; a
  machine without a window then bounces its Dock icon until the question is answered or the machine ends. `vm stop`
  and `vm_suspend` are its ways. Tests set `QuitChoice` and put the person's back.
- Logging out or restarting the Mac never waits for a person; a long save can still cancel it once.
- Quitting several machines asks once per machine.
- A caller that waits for the quit event's reply, as AppleScript's `quit`, hears that the quit was cancelled while the
  worker goes on to ask or quit. The Dock and `NSRunningApplication.terminate()` read no reply.
- The worker of a quit that ended is gone, so `vm logs --source worker` no longer reaches its lines; the Mac's log has
  them, under subsystem `com.osmates.OSMates`, category `worker`.

## Not taken

- A question in the library's Quit: it stops nothing.
- A question at a logout or restart: it holds them, overnight updates included, and macOS gives up after 45 seconds.
- Holding a person's quit with `.terminateLater` while the question shows: the run loop then stays in
  `NSModalPanelRunLoopMode`, and how AppKit handles a second quit, the logout's, during that wait is undocumented.
- Telling a logout by `willPowerOffNotification`: it carries no reason and nothing says when a logout was cancelled,
  so a later Dock Quit would pass for macOS's.
- A setting per machine: one choice follows a person's habit; Machine Settings can take one later.
- Asking or suspending on close: closing hides so that agents keep the machine (ADR-0048).
- Keeping the choice in osmatesd: only the app and its workers read it.
- An app group: an entitlement for what the documented read of another app's settings gives two apps without a
  sandbox.
