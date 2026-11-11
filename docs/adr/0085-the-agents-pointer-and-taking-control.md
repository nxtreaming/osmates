---
status: accepted
date: 2026-10-26
---

# ADR-0085: The window shows the agent's pointer, and the person's touch takes the machine from the agent

## Context

[ADR-0077](0077-agent-permissions-approvals-and-leases.md) gives one agent session at a time a machine's lease. The
person's click, scroll or key in the machine's display pauses it: the worker's local monitor counts the input and
pauses its copy of the lease, the agent's next action and the rest of its batch are refused, and what the agent held
goes up once the action in flight is done. The window needs more:

- the person sees where the agent acts: its pointer, named after the client, reaches the target before the button
  goes down, and agents' screenshots never show it;
- the person's click, also from another app, stops the agent within a second, the keys it held go up, and its next
  command gets a pause error;
- the agent's own input, parallel MCP calls included, never counts as the person's, and a modifier or IME key the person
  holds never pauses the agent for ever;
- a throwaway run's clone the person holds outlives the run until they give control back;
- the library shows the agent and takes control too.

What the platform gives:

- A local monitor sees an event before `NSApplication.sendEvent` dispatches it, and returning nil drops it.
  `beginGesture` and `endGesture` events are no longer delivered; `allTouches` is only valid for `.gesture`.
- The object assigned to a tracking area gets `mouseMoved` while the pointer is within its area, by geometry,
  not hit testing. A view
  takes indirect touches only when its `allowedTouchTypes` says so; the default is direct only.
- Agents' input on Virtualization.framework is AppKit events sent straight to `VZVirtualMachineView`'s responder
  methods, never through `sendEvent` or hit testing ([ADR-0011](0011-display-capture-and-input.md) point 4). On the
  engine it goes through the runner to the USB devices.
- Captures and the frame stream on Virtualization.framework leave child windows and the Mac's pointer out; the
  engine's screenshots are its framebuffer.
- How `VZVirtualMachineView` shows the Mac's pointer over itself is not documented.
- An agent's action in flight on main ran to its end after the person's input: 1000 characters of typing went on for
  up to 25 seconds. [ADR-0066](0066-keys-at-a-measured-pace.md) made every key change a cancellation point.
- `withRunningMachine` turns every error that is not a `ServiceError` into `controlFailed`, a `CancellationError`
  included.
- `input_actions` sends each of its steps to the runner as a call of its own.

The HIG asks for brief motion that people can do without, with Reduce Motion a fade, and for information not given by
colour alone.

The choices are: a press on the display takes control also in a window that is not key, makes it key and reaches no
guest, and a key, scroll or gesture takes control the same way and reaches nothing; the commands are Take Control,
Resume Agent and End Agent Session.

## Decision

1. **One mechanism.** ADR-0077's lease, its copy in the runner (`ControlState`), its accessory, the Machine menu and
   `controlPausedByPerson`. No new MCP tool and no new XPC request.
2. **The person's touch.** While an agent drives the running machine (the lease is active), the window watches:
   - a button pressed over the display, in the key window and in one that is not, takes control; in one that is not
     key it also makes the window key. Over the bars, the title bar, the toolbar or the accessory a press, and a scroll,
     pass as before, so a title bar click only activates;
   - a scroll that moves, over the display of any window, takes control once per gesture: phase began to the end of
     its momentum, and for a wheel without phases until 0.3 seconds pass without one. Magnify, rotate, swipe and smart
     magnify take control once per gesture too. In a window that is not key neither makes it key;
   - a key the guest would get while the keyboard is captured takes control: a key down that is not a repeat, or a
     Command tap that would reach a Windows or Linux guest. Modifiers alone, Caps Lock, the release chord, a repeat of
     a key held from before, and keys while released, which go to the menus, never do;
   - Edit > Paste into the guest, Send Keys and files dropped on the engine's display take control, then run.

   Moves, drags without a counted press, entering and leaving, pressure, quick look, tablet events and touches never
   take control or count; AppKit gives a trackpad's touches, a finger that only moves the pointer among them, as
   `.gesture` events. `SharedControl` (pointer) and `KeyRouter`'s watching mode (keys) in `OSMatesPresentation` decide;
   `InputCapture` feeds them. The same input while the person drives counts for the 30 seconds of ADR-0077, a repeat
   not included.
3. **The touch reaches nothing.** The takeover press, its drags and its release reach no guest; in the key window it
   still captures the keyboard as `CaptureState` says. The takeover key and its release reach nothing; a takeover
   gesture is dropped to its end. The person repeats the input once they have control.
4. **Nothing of the person's reaches the guest while an agent drives.** The monitor drops moves and touches over the
   display, and the router routes for itself but delivers nothing. On Virtualization.framework a `WatchCover`, a clear
   view over `VZVirtualMachineView`, takes every hit-tested event and does nothing with it, so an event the monitor does
   not name never reaches the framework; it takes indirect touches too. A pointer event `PersonInput` posts again is
   dropped, unless it releases a button the guest got from the person before watching began. When watching starts, the
   keys and buttons the guest holds of the person's go up there, and capture of the Mac's system shortcuts is
   off until the person has control. The Mac's arrow shows over the display: through the cover's cursor rect on
   Virtualization.framework, through `FramebufferView`'s `showsMacPointer` on the engine.
5. **The stop.** Every change of the lease away from the agent driving, the person's touch, Take Control from the
   window, the library or `osmates vm control --pause`, End Agent Session, release and expiry, goes the same way in the
   runner:
   1. the runner's copy changes at once, so it refuses the agent's next input;
   2. with it, the agent's input in its input turn, a task of its own, is cancelled, and ends at the next key change,
      drag step or wheel, or at once during the pointer's approach;
   3. the machine lets go of every key, modifier and button it holds (`RunningMachine.releaseHeldInput`): on
      Virtualization.framework keys, then modifiers with their device flags, then after the handover the buttons where
      the pointer is, Caps Lock left as it is; on the engine one report a device, with nothing down, in place of the
      reports the guest has yet to read. A cancelled action does no cleanup of its own;
   4. a touch, or Take Control in the window, is reported to osmatesd;
   5. the window learns of the change and stops watching; its capture then presses the modifiers the person still
      holds, so that their next key has them.

   The agent's call keeps its input turn until the release of step 3 and waits for the rest of the stop without it, so
   that a stop before it, which may wait for the turn, ends; then it fails with the stop's error, not the engines'
   error of a cancelled task:
   "The person took control of “dev” at 10:41:03; this action stopped part way, and the keys and buttons it held were
   let go." for a pause, or the lease's end for the others. A call whose actions had all gone returns as usual. An
   element action whose approach ended as the stop came sends no request. osmatesd pauses the lease on that error as
   on the report, whichever comes first. A lease that starts within 30 seconds of the person's input starts paused in
   the runner too, so the window never sees it drive.
6. **What the agent reads next.** Every later change of the paused session is refused: "The person took control of
   “dev” at 10:41:03 and paused this session. Keys and buttons this session held were let go. Input and changes are
   refused until they choose Resume Agent; reading the screen, files and events still works. Wait for controlResumed
   with vm_events, then take a screenshot before acting again." Times are the Mac's, HH:mm:ss. Programs the session
   started keep running. The guide, `input_actions`' description and the Claude Code skill say so.
7. **Giving control back.** Resume Agent in the accessory, the Machine menu or the library, or `osmates vm control
   --resume`. Nothing resumes by itself. End Agent Session ends it.
8. **The agent's pointer.** `AgentPointerOverlay`, a borderless child window over the display that ignores the mouse,
   draws a purple arrow with a white outline and a shadow, its tip on the target, a capsule with the client's short
   name, and a ring at the target that pulses once per press; an element the guest listed gets a dashed box instead,
   labelled "Element reported by the guest". Shape, name and colour together, the same in light and dark. It shows
   while an agent drives the running machine and the window is on screen, follows the window, full screen and the
   shown size, and dims to 60% after a second at rest so that the guest's own pointer shows through. VoiceOver and the
   UI tests reach `agent.pointer`, `agent.target` and `agent.element`.
9. **Its motion.** Before each pointer action of an agent the runner awaits the window's pointer
   (`AgentPointerPresenter`): a glide of 0.12 seconds plus 1 second for 2000 points, at most 0.4, easing out, none
   under 2 points; a rest of 0.15 seconds before a press or a drag; a 0.1 second fade with Reduce Motion, the rest kept;
   nothing while the window is not on screen, miniaturized or covered. The guest gets no moves along the glide: its
   pointer jumps to the target as the action's own move. The window logs the pointer's arrival and the end of its
   rest, and the engines log each press, at debug level, so that their order reads on one clock.
10. **Its limits.** The runner waits at most 1 second an action, through a deadline that does not wait on the window,
    and an agent's approaches within any 30 seconds take at most 3 seconds in all; then the pointer only takes its
    place. A request or an MCP call that moves the pointer counts those 3 seconds within its 30 (ADR-0031, ADR-0066),
    and osmatesd's wait for the worker counts them too.
11. **Which actions.** Moves, clicks, presses, releases, drags and scrolls of agents, one cue before each action of a
    batch. Keys, typing and pastes show nothing, and a paste stopped between its text and its shortcut presses no
    shortcut. The person's input and the window's never wait. An element action on a ref the runner's last tree listed
    shows the element's box, clamped to the display, before the request; a takeover then stops the call before its
    request, and once the request is with the guest agent it completes there.
12. **Screenshots.** The overlay is a child window and the cover draws nothing, so agents' screenshots, waits, frame
    counts and thumbnails never show the agent's pointer, its target, the notices or the Mac's pointer.
13. **Notices.** As watching starts, "“claude-code” is using dev. Click, scroll or type in it to take control." shows for
    2.5 seconds; at a takeover, "You have control. “claude-code” is paused."; VoiceOver reads both. The capture notice
    waits for the first capture after the person took control.
14. **The library.** A row's state names the agent ("Running, used by “claude-code”", "Running, “claude-code”
    paused"), which the search finds. The detail's Agent section says since when the agent has used the machine or
    since when the person has it, with Take Control, which then shows the machine's window as Show Window does, Resume
    Agent and End Agent Session.
15. **A run's clone.** A throwaway run that ends while the person has its clone keeps the clone, and its accessory
    says that resuming the agent or closing the window deletes it; either does, and so does a stop. The worker, which
    knows whether the window shows, tells osmatesd once nobody sees the clone: the person closed the window before the
    run ended, or the lease ends, by End Agent Session, expiry or the session's end, while the window does not show.
    The worker hands the mark to a restarted osmatesd at its rejoin. A kept clone's workspace follows its run
    ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 12): the workspace of a run that took its diff,
    or that was cancelled, goes as the clone is kept; one whose diff the run did not take stays, and the stop that ends
    the clone, the person's own included, takes the diff first, ending a pause of the person's for it, and keeps the
    clone with its workspace when it cannot. After Resume Agent the window shows the agent driving while that diff
    runs, as osmatesd's lease says.

## Consequences

- Watched agents are slower: up to 0.55 seconds a press and 3 seconds within 30. Only a window on screen costs
  anything, but a lease brings the window forward, so most sessions pay it.
- A click meant only to bring the window forward takes control from the agent, and the first key typed after it
  reaches nothing.
- The agent's input stops within one key change (10 ms) or drag step, and its keys go up within about 0.1 seconds on
  Virtualization.framework; on the engine the key down the guest had yet to read is replaced, never followed.
- Programs the agent started keep running and can drive the guest by its own means; a paste stopped part way may leave
  the agent's text on the guest's clipboard, and an element action already with the guest agent completes.
- If a locked screen still reports the window as visible, an unattended agent waits for nobody, at most 3 seconds in
  30.
- A run's clone the person holds stays running after the run until they resume the agent, close the window or stop it,
  or the agent's session ends while its window does not show; a workspace diff its run did not take comes only then.
- Capture Pointer, when available, takes control first and is released as watching starts.
- Whether `VZVirtualMachineView` hides the Mac's pointer in a way the cover's cursor rect does not override is not
  documented; the worker logs the view's touch types once, and a guest check must verify it. On a macOS guest the trackpad's
  gestures and touches are kept from the guest by the cover and the monitor; no macOS machine ran it here.

## Alternatives

- Moving the Mac's pointer, or the guest's along the glide: the first takes the person's pointer, the second changes
  what an open menu or a hover-driven interface shows before the agent's click.
- Drawing in the window's content: captures would show it.
- Passing the touch on to the guest after the takeover: a click meant to stop the agent could land on the button it
  was heading for.
- Only activating on the first click while an agent drives: the agent goes on until a second click.
- Letting hover through: on Virtualization.framework it moves the guest's pointer under the agent's.
- Holding the machine against the person, resuming by itself, or suspending the agent's programs.
- A cover over the engine's own view: `FramebufferView` takes no gestures or touches and is the file drop target.
- A per-call budget for the approach: `input_actions` sends each step on its own, so a budget per runner call would not
  bound the MCP call.
- Each caller's own release of what its cancelled action pressed: a cancelled task's sleeps return at once, which
  would skip the handover, and the runner's book of callers' keys does not see a text's held Shift.
- A setting to turn the pointer off.

## Amendments

- Amends point 1 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): the window's Take Control is the worker's report of the person's touch, and
  Resume Agent, End Agent Session and Undo stay requests; its point 9: what counts as the person's touch, that
  it reaches no guest, that the agent's input in flight stops at it, and that a key repeat counts for nothing;
  and its point 12: the commands are Take Control, Resume Agent and End Agent Session, and the library's
  detail has them.
- Amends points 5, 8 and 18 of [ADR-0048](0048-the-machine-window.md): while an agent drives, the person's keys and pointer reach
  nothing (5), a press on the display also takes control in a window that is not key and the Mac's pointer
  shows over the display (8), and the agent's pointer is one more child window (18).
- Amends point 4 of [ADR-0035](0035-frames-events-and-input.md): an agent's pointer action waits for the window's pointer, and the person's
  touch cancels the agent's input in flight.
- Amends point 7 of [ADR-0066](0066-keys-at-a-measured-pace.md): a cancelled drag on Virtualization.framework leaves its button down for the
  canceller, as on the engine; and its point 8: a request or a call that moves the pointer counts 3 seconds
  more within its 30.
- Amends point 4 of [ADR-0074](0074-input-lifetime-and-background-windows.md): a lease that stops driving lets go through the machine's own release of what
  it holds, and point 5: the takeover stops input in flight.
- Amends point 7 of [ADR-0033](0033-clones-and-runs.md): a throwaway run's clone the person has taken from the agent stays until they
  give control back, close its window or stop it, or the agent's session ends while the window does not show.
- Amends point 12 of [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): such a clone keeps its workspace only while the run's diff is still to
  take, and the stop that ends the clone takes it.
- Amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): a suspended machine has no agent to take control from or resume, so Take Control
  and Resume Agent are refused with how it resumes and are off in the library and the window, End Agent
  Session still ends the lease, and a quit suspends a machine the person holds as any other.
- Points 1 and 12 are amended by [ADR-0101](0101-recording-and-exporting-agent-sessions.md): `ControlState` says the session is recorded and the window's
  accessory shows it; OSMates' own screens carry no overlay.
- Step 2 of point 5 is amended by [ADR-0074](0074-input-lifetime-and-background-windows.md) point 13 (2026-10-28): on Virtualization.framework the
  cancelled input also ends at once in the handover between the keyboard and the pointer, sending nothing.
- Points 2 and 5 are amended by [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md): Machine > Capture Pointer takes control too, and the pointer is
  held once watching ends; at step 5, in Mac Style a lone Control the person still holds waits for their next
  event instead of going down in the guest.
- Point 15 is amended by [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md): a run's clone the person held when its `osmatesd` ended is kept for
  them while their control outlives the restart.
- Points 1, 8 and 9 are amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07): the agent's pointer, still a borderless child
  window and the window's one custom drawing, takes the accent color instead of purple, with the client's name
  in system type on a standard material and no shadow, the name truncated within the display; every motion
  honours Reduce Motion, a drag stepping at once. The accessory is an `NSStackView` of standard text and
  buttons that wraps its sentence ("Claude Code is using this machine.", Recorded, Take Control; "You have
  control. “Claude Code” is paused." with Resume Agent, End Agent Session and Undo Agent Session…); a button
  that no longer fits the window's width stays in the Machine menu only.
- Points 2 and 8 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-10: a view on a paired Mac is an input caller of
  the person's, so its press, scroll, key or text takes control as a touch on the window does; the view gets the
  lease and the agent's pointer position as messages and draws the pointer itself, over the video it shows.
- The remote window of [ADR-0174](0174-remote-view-and-control.md) offers Take Control and Resume Agent too, on
  2026-11-11: they follow the lease its view gets and go to the host as the paired Mac's `personControl`. It doesn't
  draw the agent's pointer yet.
- Point 8 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: the worker sends each view the
  agent's pointer from the cues the window's pointer takes, with or without a window, in the display's pixels of the
  cue's epoch, a drag's end once it went, and none once the agent no longer drives. A paired Mac may also end the
  agent's session and undo it, under the machine window's rules.
- The remote window of [ADR-0174](0174-remote-view-and-control.md) draws the agent's pointer, on 2026-11-11: point
  8's arrow and name from the view's `agentPointer`, as a view over its video and not a child window, since agents'
  screenshots read the host's display. It offers End Agent Session and Undo Agent Session… too, the undo asking the
  machine window's question first.
- Point 4 is amended by [ADR-0175](0175-accelerated-linux-input-through-the-agent.md) on 2026-11-11: a Linux machine
  with 3D acceleration has no `WatchCover`. The view under the scanout shows the Mac's arrow through its
  `showsMacPointer` while an agent drives, and the monitor drops the person's pointer as on the engine.

Tests: `SharedControlTests`, `KeyRouterTests`, `watchingDeliversNothing`, `theFirstKeyForTheGuestTakesControl`, `aCommandTapTakesControlOnWindowsAndLinux`, `modifiersAloneAndTheReleaseChordDoNotTakeControl`, `pasteGoesToTheMenusWhileWatching`, `watchLiftsWhatThePersonHeld`, `takeOverKeepsTheModifiersThePersonHolds`, `takeOverDropsModifiersNoLongerDown`, `takeOverLeavesCommandToTheRouter`, `countsKeysForTheGuest`, `aKeyHeldAcrossTheResumeNeverTakesControl`, `aModifierHeldAcrossTheResumeNeverTakesControl`, `captureEndingWhileWatchingLiftsNothing`, `AgentPointerMotionTests`, `AgentPointerCueTests`, `DisplayLayoutTests.placesAGuestPixelOnTheView`, `CaptureStateTests.noCaptureNoticeWhileWatching`, `MachineCommandsTests.commandsFollowTheControlState`, `MachineWindowModelTests`, `takeControlTellsTheRunner`, `resumeAgentAndEndAgentSessionForward`, `closingTheWindowOfAKeptCloneTellsOsmatesd`, `aKeptCloneWhoseWindowShowsWaitsForItsClose`, `LibraryModelTests`, `theRowNamesTheAgentAndItsPause`, `takeControlPausesAndShowsTheWindow`, `commandsFollowTheLease`, `VirtualMachineRunnerTests`, `anAgentsClickWaitsForThePointer`, `eachPointerActionOfABatchWaitsInTurn`, `aPersonsInputDoesNotWaitForThePointer`, `keysAndTypingShowNothing`, `aTakeoverDuringTheGlideSendsNoClick`, `aTakeoverStopsTypingAtTheNextKeyChange`, `aStopRunsInOrder`, `aCancelledActionLeavesItsCleanupToTheRelease`, `theInterruptedCallSaysSoExactly`, `aCallThatFinishedBeforeTheStopReturns`, `aTakeoverLetsAKeyHeldBetweenCallsUp`, `aPresenterThatDoesNotAnswerHoldsInputAtMostItsLimit`, `theApproachBudgetEnds`, `theApproachBudgetComesBackOnceItsWindowHasPassed`, `aTakeoverBehindAnEarlierStopEndsTheCallItInterrupts`, `anEndedLeaseStopsInputInFlight`, `aPasteInFlightPressesNoShortcutAfterATakeover`, `thePausedLeaseRefusesTheNextAgentInputAtOnce`, `parallelAgentCallsNeverTakeTheMachine`, `takeControlStopsTheAgentAsATouchDoes`, `letsGoOfWhatTheAgentHeldWhenThePersonTakesOver`, `reportsThePersonsInputOncePerPause`, `aLeaseThatBeginsWithinThirtySecondsOfThePersonsInputStartsPaused`, `aKeptCloneWhoseWindowWasClosedGoesOnceItIsKept`, `aKeptCloneWhoseLeaseEndsUnseenGoes`, `aKeptCloneShownStaysPastItsLeaseUntilItsWindowCloses`, `rejoinsWithAKeptClone`, `VirtualMachineRunnerAccessibilityTests`, `anActOnAListedElementShowsItsBoxFirst`, `aTakeoverDuringTheElementsApproachStopsTheCallBeforeItsRequest`, `anUnknownRefOrNoAgentShowsNothing`, `VirtualMachineSupervisorLeaseTests`, `theNextChangeIsRefusedWhicheverArrivesFirst`, `aPersonsRefusedInputPausesNothing`, `aRunsCloneGoesAtOnceWhileTheAgentHasIt`, `aRunsCloneStaysWhileThePersonHasItAndGoesWhenTheyResume`, `aKeptCloneGoesWhenThePersonClosesItsWindow`, `aKeptCloneOutlivesItsSessionUntilItsWorkerSaysNobodySeesIt`, `aRejoiningWorkerSaysItsCloneIsKept`, `closingTheWindowOfAMachineNotKeptStopsNothing`, `VirtualMachineSupervisorWorkspaceTests`, `aKeptCloneTakesTheDiffItsRunLeftWhenThePersonResumes`, `aResumedKeptCloneLetsTheAgentDriveWhileItsStopTakesTheDiff`, `aKeptCloneOfARunThatLeftNoDiffLetsItsWorkspaceGo`, `aKeptCloneThePersonPausedTakesTheDiffWhenItsWindowCloses`, `aKeptCloneWhoseDiffFailsStaysWithItsWorkspace`, `TypingTests.aCallWithAPointerActionCountsTheApproachBudget`, `USBInputTests`, `releaseAllReplacesWhatTheGuestHasNotRead`, `aCancelledClickLeavesNoButtonDown`, `typingStopsWhenCancelledAndTheUnreadKeyIsReplaced`, `InputSynthesizerTests`, `aCancelledShiftClickLeavesShiftForTheRelease`, `releaseHeldLetsAHeldLetterUp`, `releaseHeldLetsButtonsAndModifiersUp`, `aCancelledDragLeavesItsButtonForTheRelease`, `releaseHeldWithNothingDownSendsNothing`, `VirtualMachineToolboxTests`, `aTakeoverInABatchSaysWhatRanAndWhatDidNot`, `aHoldKeyAcrossATakeoverSaysTheKeysWereLetGo`, `thePauseTextNamesTheNextStep`, `ToolSchemaTests`, `MCPApprovalTests.rendersEachDenialWithItsNextStep`, `VirtualizationAgentControlUITests`, `EngineAgentControlUITests`, `testParallelAgentCallsDoNotPauseTheAgent`, `testResumeWhileAModifierIsHeldLetsTheAgentGoOn`, `LibraryAgentControlUITests`, `LibraryUITests.testShowsTheAgentAndTakesControl`, `aPresenterThatDoesNotAnswerHoldsInputAtMostASecond`, `theApproachBudgetEndsAfterThreeSeconds`, `USBInputTests.typingStopsWhenCancelled`, `AgentPointerMotionTests.nothingWaitsOffScreen`, `nothingWaitsOffScreenOrOnceTheBudgetIsSpent`, `VirtualMachineSupervisorTests.aPauseErrorFromTheWorkerPausesTheLease`, `VirtualMachineSupervisorLeaseTests.theNextChangeIsRefusedWhicheverArrivesFirst`, `WindowRulesTests`, `MachineWindowModelTests.commandsFollowTheControlState`, `AgentPointerReduceMotionTests.aDragStepsAtOnceWithReduceMotion`, `MachineWindowChromeViewsTests`, `theAgentsNameTruncatesWithinTheDisplay`, `thePausedLeaseOffersItsButtons`, `theNarrowestWindowsKeepTheSentenceWholeAndCutNoButton`, `aNarrowPausedLeaseNeverTruncatesItsSentence`, `MachineWindowScreenshots`, `RemoteMachineModelTests.theAgentsPointerShowsOnTheFrameOfItsEpochWhileTheAgentDrives`, `RemoteMachineModelTests.endAndUndoAgentSessionFollowTheLeaseAndUndoAsksThePersonFirst`.
