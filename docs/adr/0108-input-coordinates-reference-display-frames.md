---
status: proposed
date: 2026-10-29
---

# ADR-0108: Input names the frame its points come from, and a display that showed another size since refuses it

## Context

- A screenshot carries the frame count it shows, which MCP printed as `frame_id 1287` and `screen_wait` took back as
  an integer. The count starts at 0 at each start of the machine's worker; on the engine a start from a suspension
  restores the virtio GPU's saved count ([ADR-0064](0064-hypervisor-memory-and-suspend.md)).
- On Virtualization.framework the first frame after a resize is a baseline, so the count stays while the size
  changes. ScreenCaptureKit's samples have the configuration's width and height, and `updateConfiguration` completes
  later through its handler, so samples of the old configuration can arrive after a resize; a screenshot taken in
  that gap found no frame and failed.
- `VZGraphicsDisplayObserver` says when a reconfiguration begins, after which "you can expect new frames with a new
  size or configuration", and when it ends. The guest "may or may not respond" to a requested size.
- On the engine, what the display shows (the ramfb, the GPU's scanout, or its last drawn frame for up to a second
  while the guest has not drawn a new scanout) was decided as it was read, the image and the size each on its own,
  and only the GPU's sizes send `displayChanged`: a Windows restart that ends at the size it started with sends none,
  though the firmware's console showed in between. During that second the tablet's reports are scaled for the last
  size while Windows is already in the new mode.
- `input_actions` reads the display once and converts coordinates against that size; the worker checks points
  against the size when the action runs (ADR-0044 point 11). An agent that clicks from a screenshot taken before a
  resize lands in the new layout, scaled for the old one.
- ADR-0074 point 14 fixes what a call costs: the machines, one display read, one `perform` per step and the wait that
  verifies.
- JSON numbers are exact only within 2^53 (RFC 8259 section 6), and `since_frame` was bounded to Int32.
- `VZVirtualMachineDelegate` reports a stop and an error, never a restart: a guest that restarts inside the
  framework's machine gives no signal there.

`MCPStaticSurfaceTests` checks the tool-list sizes and digests associated with
[ADR-0102](0102-guest-content-is-marked-and-bounded.md).

## Decision

1. **Display epoch.** A running machine's display is in one epoch while it shows one size. A new epoch begins when a
   worker starts the machine (a start, one from a suspension, the start after a revert), when the guest restarts on
   the engine (PSCI `SYSTEM_RESET`), and when the display shows another width or height. A pause and its resume, a
   density change at the same pixels, and a restart of `osmatesd`, whose workers keep running
   ([ADR-0010](0010-workers-rejoin-a-restarted-daemon.md)), keep it. A worker's first epoch is a random 32-bit value;
   each next one adds 1. The engine's and Virtualization.framework's adapters own it beside the size they show, so
   that a size and its epoch are read together. It is not saved in a snapshot or a suspension.
2. **Frame id.** `<epoch>-<number>`: 8 lowercase hexadecimal digits, a hyphen and the frame number in decimal, such
   as `5e0c9b21-1287`; either case of the digits parses, and nothing else. Display states, waits and full screenshots
   carry one; a thumbnail carries none. It is a string in MCP, on the command line, in the audit trail and in
   recordings.
3. **An epoch's start is a frame.** A resize raises the number even when the guest draws nothing new. A wait for a
   change since a frame of another epoch is satisfied at once; within an epoch numbers compare as before.
4. **Resizing.** The display is resizing while it is between two sizes: on the engine while the GPU's last drawn
   frame stands in for a scanout of another size, or none, that the guest has not drawn; on Virtualization.framework
   from `displayDidBeginReconfiguration` to `displayDidEndReconfiguration`, or for 5 seconds when no end comes. No
   frame is accepted meanwhile, and a full screenshot waits for the change to end, at most the engine's second or
   the stream's 3 seconds, so its frame is of the size the display settles at. On Virtualization.framework a change
   that has not ended within the 3 seconds gives the newest frame of the epoch it has not left, which pointer input
   refuses while the change goes on. The end starts an epoch only when the width or height changed.
5. **Engine.** `MachineDisplay` decides the source it shows and its size in one hold of its state, from one read of
   the GPU's scanout and the ramfb's mode just before it (the GPU calls into the display with its own lock held), and
   notes that size: a size other than the last noted starts an epoch. A size the guest's driver draws in, and a mode
   the firmware sets on the ramfb, are noted as they come, so a size shown and left between two reads starts its
   epochs too. Size reads, the window's draws and screenshots all take that decision; a screenshot whose image is not
   of the decided size is decided once more, then fails as one before the firmware draws does. The last drawn frame
   stands in at the same size only while there is one of that size; otherwise the new scanout shows. The window alone
   falls back to another framebuffer's image, for drawing. A guest restart starts an epoch and forgets the last size
   and the kept frame. A screenshot reads its number after the decision and before its image, so a frame never names
   an epoch newer than its pixels.
6. **Virtualization.framework.** The frame counter keeps the epoch, the size and the resizing state in its lock. A
   stream sample counts only once the start or the update made for the current epoch has completed: the start's
   return and the update's handler go to the samples' queue, behind the samples that came by then, and a failed
   update stops the stream, which the next request starts again. ScreenCaptureKit does not say that no sample of the
   configuration before comes later, so that order is best effort, and a stream sample of the previous epoch's size
   is dropped too. A capture counts only in the epoch its configuration was made for, and a sample that does not
   count says nothing of whether macOS draws the window. A screenshot returns the newest frame of the current epoch,
   waiting for one and capturing when the stream gives none.
7. **What is checked.** A pointer action, one with a point (a move, a click, a drag, a scroll, a button down or up,
   and a click at the pointer), runs only while the display is in the epoch of its frame and not resizing. Keys and
   text go regardless: they land where the focus is, at any size. A frame of the current epoch is accepted however
   old it is.
8. **Where.** `osmates mcp` compares the frame with its display read right after the read, before it reads any
   coordinates, and refuses before any input, naming the first action that makes a pointer action or a zoom. Each
   `perform` carries the frame to the worker, which compares again before the agent's pointer approaches its target
   and before it checks the points against the size. The engine and the framework compare once more where they scale
   the points for the device, with the size of the same read. A zoom compares its screenshot's epoch with the call's
   frame. A refusal in the middle of a call stops it there, as any failed action does. A step of the agent's refused
   after its first actions went lets go of the keys and buttons they pressed, and a release is noted as done only once
   it went, so a refused one stays the caller's.
9. **Without a frame id.** `input_actions` passes the frame of its own display read, so the coordinates it converted
   hold for the whole call: a resize during the call refuses its next pointer action or zoom. The command line
   without `--frame`, the machine's window and `osmatesd`'s own input are not checked, and their points stay pixels
   of what the display shows when the action runs.
10. **Coordinates.** The coordinate space is the size of the call's display read, which is the frame's size whenever
    the epochs match; `coordinate_space`, `screenshot_width` and the points' bounds work as before.
11. **Elements.** `screen_elements` reads the display before the tree and names that read's frame when the tree is of
    its size; a tree of another size fails with "The display changed size while its elements were read; read them
    again.", as the worker's own read after the tree does.
12. **The refusal.** `ServiceError.frameOutdated(machine:frame:width:height:isResizing:)`, code `frameOutdated`,
    kind `wrongInput`: "dev's display is not as it was at frame 5e0c9b21-1287: it has shown another size since, or
    the machine started again. It shows 1920 x 1200 now.", or while resizing "dev's display is changing size, so
    points read from frame 5e0c9b21-1287 may land elsewhere.", with "Take a new screenshot and read the coordinates
    from it." and the action `captureScreen(machine:)`, "see what dev's display shows now". MCP gives the call
    `screen_capture` with `{"vm": "dev"}` after "Action i of n failed:", and ends with "Nothing was performed." or with
    the actions not executed; a step that fails mid-call with any error that has an explanation carries `error` too.
    The command line prints `To see what dev's display shows now: osmates vm screenshot dev` and exits 65. The
    adapters throw `InputError.frameOutdated`, which the worker turns into the case, and `osmatesd` names the machine.
13. **Surfaces.** `input_actions` takes `frame_id`; `screen_wait`'s `since_frame` is a frame id; `screen_capture`,
    `screen_text`, `screen_elements`, `screen_wait`, the input's verification and `vm_info` print frame ids, and
    structured content carries them as strings. A malformed frame id is an argument error, refused before the call
    asks `osmatesd` anything. `vm move`, `vm click`, `vm drag` and `vm scroll` take `--frame`; `vm screenshot` and
    `vm wait` print frame ids, and `vm wait --since` takes one.
14. **Cost.** No request is added: the frame rides on `perform` to `osmatesd` and the worker. A call refused in
    `osmates mcp` costs the machines and the display read. The worker's and the adapters' comparisons use reads they
    already make.
15. **Trail and recordings.** A `perform` that names a frame records it in its audit detail. A screenshot's detail and
    a recording's `frame` keep the frame id, and a recording takes no screen while the frame id is the last kept
    screen's. A recording's video takes a frame when the frame id changes, and the window redraws when it does.

## Consequences

- An agent that passes `frame_id` never clicks a layout of another size, nor one between two sizes: it learns the
  size now and the call that shows it.
- After a start, a start from a suspension, a revert, or a guest restart on the engine, every earlier frame is
  refused for pointer input, even at the same size, and a wait since one returns at once. A pause keeps its frames.
- On Virtualization.framework a guest that restarts inside the machine (a macOS restart, a Linux reboot) gives no
  signal through the machine's delegate, so its frames hold while the size does.
- `frame_id` is a string everywhere; an integer `since_frame` is refused with the format.
- `screen_wait` until changed returns after a resize even when the guest draws nothing new. A screenshot taken during
  a resize, or right after one on Virtualization.framework, waits for the new size instead of failing or showing the
  old one.
- `input_actions` without `frame_id` holds to its first display read: a person's resize during the call fails its
  next pointer action, which before landed scaled for the old size.
- A guest that keeps changing what its display shows refuses its own agents' framed pointer input or fails its own
  screenshots; that costs that machine only ([threat model](../threat-model.md)).
- A call refused in `osmates mcp` costs 2 requests and sends nothing; a call that passes costs what it did.
- A frame of an earlier run or of another machine matches the current epoch with odds of about the run's epoch count
  in 2^32.
- `tools/list` grows by the `frame_id` property and its sentences; [ADR-0120](0120-mcp-tool-list-size-budget.md)'s budget counts them.

## Alternatives

- A generation kept in the machine's bundle across runs: the worker would write a file at each size change, a machine
  from a spec file has no bundle, and OSMates does not see the display between runs, so the same size after a start
  says nothing of the firmware's or the login screen's sizes in between.
- A frame id of a boot id, the number and the size: longer for agents to copy, and on Virtualization.framework a
  resize does not move the number, so a frame cannot be placed before or after it; a size that goes and comes back
  passes.
- One integer for the epoch and the number: within 2^53 it leaves too few bits for one of them.
- An epoch the worker counts from `displayChanged`: the engine sends none for the ramfb's sizes.
- A transitional epoch for a change under way: a frame taken during it would pass while the change still runs, and a
  reconfiguration's begin carries no size, so a change of density alone would end every frame.
- Counting only stream samples of the display's pixel size: a size ScreenCaptureKit ever rounded would leave every
  screenshot to captures. Only the previous epoch's exact size is dropped.
- A custom virtio device's reset as the framework's restart signal (macOS 27): nothing shows it fires at a reboot of
  a guest with no driver for that device; this can be checked later.
- Refusing keys and text: they do not depend on the size, and this decision ties the check to the coordinates.
- Checking only in `osmates mcp`: a resize between its display read and the worker's input would pass.
- An age limit on frames of the current epoch: agents act on screenshots seconds old, and this decision refuses on size
  only.
- A request of its own to read the frame's epoch: ADR-0074 point 14's count holds.

## Amendments

- points 1 and 2 of [ADR-0035](0035-frames-events-and-input.md): a frame is named by its display epoch and its
  number, the start of an epoch is a frame, and a wait for a change since a frame of another epoch ends at
  once.

- points 2, 3, 5 and 7 of [ADR-0036](0036-mcp-surface.md): a frame id is a string, `input_actions` takes
  `frame_id`, `screen_wait` takes a frame id as `since_frame`, `screen_elements` names the frame it read
  before its tree, and a call whose frame is of another epoch is refused after its display read, before any
  input.

- points 2 and 11 of [ADR-0044](0044-display-follows-the-window.md) and its consequence on frame coordinates:
  while the last drawn frame stands in for a new scanout, screenshots wait for the scanout and pointer input
  that names a frame is refused; an agent's points are pixels of the frame it names, or of the display its
  call read first.

- point 11 of [ADR-0048](0048-the-machine-window.md): from a reconfiguration's begin to its end, at most 5
  seconds, screenshots wait and pointer input that names a frame is refused, and the frame stream counts a
  sample only once the configuration made for the shown size is in place.

- point 14 of [ADR-0074](0074-input-lifetime-and-background-windows.md):
  the requests stay as they are, each `perform` carries the frame, and a call refused in `osmates mcp` ends
  after the display read.

- [ADR-0104](0104-shared-errors-and-recovery-actions.md): `RecoveryAction` gains
  `captureScreen`, and `wrongInput` covers a frame the display has left.

- points 5, 10 and 13 of [ADR-0101](0101-recording-and-exporting-agent-sessions.md) and the
  input and screenshot details of
  [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): they keep the frame id, and
  a video takes a frame when the frame id changes.

- Points 1 and 4 are amended by
  [ADR-0136](0136-debian-desktop-creation-with-xfce.md): on
  Virtualization.framework a Linux X11 desktop's guest step counts as resizing from the agent's request to its
  answer, for at most the host's 10-second wait, and an answer starts an epoch at the same size.

- Amended by [ADR-0169](0169-api-shapes-before-version-one.md) on 2026-11-10: a screenshot's structured content names
  its frame `frameId`; `input_actions` still takes `frame_id`, an argument.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: a view's points are the display's pixels named by the epoch of the frame
  the viewer showed; the worker drops a point of another epoch, or one made during a resize, as done, closes the view
  for a point outside its epoch's display, and lifts a button for an up of another epoch only where only that view
  holds it, where it last put the pointer.

Tests: `IntegrationTests.DisplayControl.refusesInputFromBeforeAResizeOrARestart`, `IntegrationTests.HypervisorEngine.resetsAndBootsAgain`, `FrameIDTests`, `InputFrameTests`, `InputFrameTests.aPointerActionKeepsToItsFramesEpoch`, `InputFrameTests.noFramePassesWhileTheDisplayResizes`, `MachineDisplayTests`, `MachineDisplayTests.aNewSizeStartsAnEpoch`, `MachineDisplayTests.aReplacedScanoutIsResizingWhileTheLastFrameStands`, `MachineDisplayTests.aReadThatShowsTheRamfbStartsAnEpoch`, `MachineDisplayTests.aGuestRestartStartsAnEpochAtTheSameSize`, `MachineDisplayTests.aSizeThatComesBackBetweenReadsStartsItsEpochs`, `MachineDisplayTests.aFirstScanoutNotDrawnOnIsCaptured`, `MachineDisplayTests.aRestartForgetsTheKeptFrame`, `MachineDisplayTests.aScreenshotNamesTheEpochOfItsImage`, `MachineDisplayTests.aScreenshotWaitsForAResizeToEnd`, `MachineDisplayTests.anImageAndItsSizeComeFromOneDecision`, `MachineDisplayTests.eachEpochIsAFrame`, `MachineDisplayTests.countsFramesOfBothFramebuffers`, `HypervisorMachineFrameTests`, `DisplayStreamTests`, `DisplayStreamTests.aResizeStartsAnEpoch`, `DisplayStreamTests.aDensityOnlyChangeKeepsTheEpoch`, `DisplayStreamTests.aSampleBeforeTheNewConfigurationIsDropped`, `DisplayStreamTests.aStreamSampleOfTheSizeBeforeIsDroppedAfterTheUpdate`, `DisplayStreamTests.aStreamCountsOnceItStarted`, `DisplayStreamTests.aScreenshotRightAfterAResizeWaitsForTheNewSize`, `DisplayStreamTests.aChangeWithNoEndWithinTheWaitGivesTheEpochItHasNotLeft`, `DisplayStreamTests.noFrameOfTheNewSizeWithinTheWaitFails`, `DisplayStreamTests.aCaptureServesWhileTheUpdateHasNotCompleted`, `DisplayStreamTests.aCaptureOfAnEndedEpochIsDropped`, `DisplayStreamTests.aStreamStartedAcrossAResizeIsReconfigured`, `DisplayStreamTests.aFailedUpdateStopsTheStream`, `DisplayStreamTests.aReconfigurationRefusesFramesUntilItEnds`, `DisplayStreamTests.aReconfigurationWithNoEndEndsAfterFiveSeconds`, `VirtualMachineRunnerTests`, `VirtualMachineRunnerTests.anAgentsClickOfTheShownEpochReachesTheEngine`, `VirtualMachineRunnerTests.anOlderEpochIsRefusedBeforeThePointerApproaches`, `VirtualMachineRunnerTests.refusesWhileTheDisplayResizes`, `VirtualMachineRunnerTests.aSizeShownDuringTheApproachIsRefusedAtTheSend`, `VirtualMachineRunnerTests.aStepRefusedPartWayLetsGoOfWhatItPressed`, `VirtualMachineRunnerTests.aRefusedReleaseStaysHeld`, `VirtualMachineRunnerTests.aPersonsFrameOfAnotherEpochIsRefused`, `VirtualMachineRunnerTests.aSmallerDisplayRefusesTheFrameRatherThanThePoint`, `VirtualMachineRunnerTests.aPauseAndResumeKeepTheEpoch`, `VirtualMachineRunnerTests.theWindowAndACallersReleaseNameNoFrame`, `VirtualMachineRunnerTests.aFrameHoldsAcrossARejoin`, `VirtualMachineRunnerTests.anotherEpochMakesNoGuestUnresponsive`, `VirtualMachineSupervisorTests`, `VirtualMachineSupervisorTests.namesTheMachineOfAnOutdatedFrame`, `PeerRoleTests`, `PeerRoleTests.aSessionsInputAndEndReachTheWorkerAsItsCaller`, `XPCWorkerCoordinatorTests`, `VirtualMachineToolboxTests`, `VirtualMachineToolboxTests.aScreenshotsFrameGoesWithItsClick`, `VirtualMachineToolboxTests.aFrameOfAnotherSizeIsRefusedBeforeAnyInput`, `VirtualMachineToolboxTests.aStaleFrameIsRefusedBeforeTheRegionIsRead`, `VirtualMachineToolboxTests.aZoomAfterAResizeMidCallFails`, `VirtualMachineToolboxTests.aResizingDisplayRefusesPointerActions`, `VirtualMachineToolboxTests.keysGoWithAnOldFrame`, `VirtualMachineToolboxTests.aMalformedFrameIdFailsBeforeAnyRequest`, `VirtualMachineToolboxTests.aSizeShownAfterStepOneFailsStepTwo`, `VirtualMachineToolboxTests.withoutAFrameIdEachInputCarriesTheCallsOwnRead`, `VirtualMachineToolboxTests.aWaitSinceAnotherEpochEndsAtOnce`, `VirtualMachineToolboxTests.anIntegerSinceFrameNamesTheFormat`, `VirtualMachineToolboxTests.structuredFrameIdsAreStrings`, `VirtualMachineToolboxTests.readsTheFrameBeforeTheTree`, `VirtualMachineToolboxTests.aSizeChangeBetweenTheReadsFails`, `VirtualMachineToolboxTests.verifiesAnInvokeByAnotherEpoch`, `aScreenshotsFrameGoesWithItsClick`, `VirtualMachineToolboxRequestCountTests`, `VirtualMachineToolboxRequestCountTests.oneKeyIsFourRequests`, `VirtualMachineToolboxRequestCountTests.aKeyWithAFrameIsFourRequests`, `VirtualMachineToolboxRequestCountTests.aFrameAddsNoRequest`, `VirtualMachineToolboxRequestCountTests.anOutdatedFrameEndsAfterTheDisplayRead`, `VirtualMachineToolboxRequestCountTests.aMalformedFrameIdAsksNothing`, `VirtualMachineToolboxRequestCountTests.screenElementsReadsTheDisplayBeforeTheTree`, `MCPRecoveryTests`, `CommandLineRecoveryTests`, `ExplanationTextTests`, `ToolSchemaTests`, `ToolSchemaTests.theFrameIdIsAString`, `DaemonRequestAuditTests`, `DaemonRequestAuditTests.recordsTheFrameAnInputNames`, `SessionRecorderTests`, `SessionRecorderTests.takesAScreenOfAnotherEpochAtTheSameNumber`, `IntegrationTests.DisplayControl`, `IntegrationTests.DisplayControl.inputMovesTheFrameCount`, `MCPStaticSurfaceTests`.
