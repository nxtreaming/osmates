---
status: accepted
date: 2026-10-22
---

# ADR-0071: Guest programs outlive a silent agent, and waits on the guest or the Mac's display end with a reason

## Context

The guest agent answers each request by a deadline. A request about a program waited 20 seconds for
`process/output`. On a busy host the agent can go silent for longer: on 2026-10-19 and 2026-10-21 two Windows
machines' agents were silent 11 to 41 seconds at a time during CBS servicing, both in the same second, and each time
they answered again on the same connection. The jobs that followed DISM failed at the deadline. Their failure then
released the program, which kills it. The release went out at once, the agent ran it when it woke, and DISM died.
The host killed the program it was following.

The worker's heartbeat was cancelled after 5 seconds, and a reply after that was dropped. A slow agent looked silent,
and every cancelled heartbeat counted toward the 64 unanswered requests that close a connection, about 7.5 minutes
into a silence.

Other waits ended without their caller's bound or without a reason. `readyGuest` gave up at the worker's first
60-second wait for the agent whatever its timeout, so a throwaway clone on a busy host failed with 'Nothing answered
in the guest within 1 minute'. A test slept 5 seconds for a program to set the clipboard and read nothing. `vm exec`
on a guest whose agent never came waited 6 minutes, and no request through XPC had a deadline.

On a Virtualization.framework machine every look at the display goes through ScreenCaptureKit, which captures the
worker's own window (ADR-0011). Its calls had no deadline. While the Mac's screen was locked on 2026-10-20 they did
not return: `vm screenshot` and `vm click` hung for 600 seconds, and the hung look held every later input. A display check also found that the stream gives nothing for a window that is not on screen. Virtualization.framework has no other
public way to read a display. macOS says when displays sleep (`CGDisplayIsAsleep`, 'not drawable') and whether a
session is on the console, but nothing public says the screen is locked.

## Decision

1. **Requests about a program can be sent again.** `process/start` takes the id, 16 hex digits the host picks from 64
   random bits, and `again`. A first start never takes an id in use. A start sent again never runs a program: it
   answers for the one the agent holds, waits for one still starting, and otherwise says the agent does not hold it,
   so nothing runs twice, even across an agent restart. It answers the guest PID. `process/input` takes the offset of
   its first byte, waits for an input still in progress, and answers `taken`, the bytes taken so far. `process/output`
   reads at offsets, and `process/wait` and `process/release` are reads or idempotent. `process/signal` is sent once.
2. **The agent keeps what a follower may ask about.** An ended program is kept 70 minutes after it was last asked
   about, longer than the host follows a silent agent. With 64 programs, the ended one asked about longest ago goes.
   The worker forgets what it knows of a program nobody asked about for as long.
3. **The host checks what the guest says.** A start's answer must name the id sent and a PID under 2^32; `taken` must
   lie between the request's offset and its end. Anything else closes the connection.
4. **The worker hears every answer.** One heartbeat is outstanding at a time and waits up to 5 minutes; the next goes
   2 seconds after its reply. Any message the agent sends, a late reply included, counts as an answer. The agent is
   silent when the heartbeat is 5 seconds old and nothing came since; a heartbeat that ran out its deadline stays the
   one the silence counts from until something comes. An hour of silence leaves at most 12 requests unanswered.
5. **The worker knows how quiet the guest is.** It keeps when the agent last answered and when the guest last wrote to
   its disks: bytes on the engine, and on Virtualization.framework a change of a writable disk image's size or
   modification time, read at most once a second, which follows the guest's writes within 60 ms. Frames are not
   progress: a console cursor blinks every 200 milliseconds. It counts on the suspending clock and leaves the host's
   holds out, as a Windows stop does (ADR-0060).
6. **Nothing is sent into a silent agent.** A request about a program waits up to 10 seconds for a silent agent, or a
   guest the host holds, to answer, then fails with what the worker knows: how long the agent has been silent, when
   the guest last wrote, why the host holds it, the last connection's problem. A deadline or a closed connection after
   the send gives the same answer. A start whose first never left the worker goes as the first.
7. **Followers ask again, and only a cancel kills.** Jobs, throwaway runs, copies, the clipboard's archives and
   `vm exec` ask again until the agent has been silent and the guest has written nothing for 10 minutes, or the agent
   has been silent an hour in all; Windows writes to its disks all the time, so the hour bounds a guest whose agent is
   gone. Meanwhile a job's progress and `vm exec` say so once each 30 seconds of the silence, and a job's progress goes
   back when the agent answers or the job ends. Then they stop following, leave the program running and name its PID.
   They release a program after its exit, in a task that waits for the agent, and kill it on a cancel or Control-C. A
   cancel during the start waits for the start that went out, then kills and releases what it may have started once
   the agent answers. `vm exec` ends with its program, so it asks for the release once, and Control-C before the start
   ended cancels it and exits 130. A helper the host started for one transfer that failed is released once the agent
   answers. `vm exec` and `osmates run` exit 125 for every failure of their own, as timeout(1) does; usage errors found
   before they start keep 64. A paused machine refuses a first start, as it refuses other new guest requests
   ([ADR-0046](0046-hypervisor-disk-io.md) point 10). A start sent again whose first never left the worker would run a
   new program: a hold of the host's, for room or the TPM, refuses it with its reason
   ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md) point 2), and it waits through the person's pause
   and a snapshot's hold. One whose first left the worker may have started its program, and waits for the guest as the
   program's other requests do.
8. **A lost program is named.** When the agent does not hold the program, the worker says why: the guest restarted,
   the agent restarted (on Linux systemd ends its programs with it; on Windows and macOS one may still run,
   unfollowed), the machine stopped or was suspended, or nothing the worker saw. Virtualization.framework does not say
   when a guest restarts itself, so there an agent that connected again is named as its restart or the guest's, which
   may have ended the program. A release of a program the agent no longer holds is done.
9. **Waiting for the agent.** `waitForGuestAgent` answers within 30 seconds with the agent, or with how quiet the
   guest is; a machine still starting is the host's work and counts as no quiet. Callers wait their own time and end
   at its bound, not at their next note: until the agent first answers after a start, only time without disk writes
   counts, at most 10 minutes; after that, the agent's silence counts. `vm start --wait agent`, `osmates run`, ssh,
   every exec job and `vm exec` wait this way, but an exec job and `vm exec` wait for a first answer at most 90
   seconds from the start: a booted guest whose agent is gone writes to its disks as a booting one does, and
   Virtualization.framework refuses the agent's port the same way before the guest boots and after. `vm exec` says
   why after 5 seconds and every 30 after. A hold of the host's, for room or the TPM, ends the wait at once with its
   reason, which only the Mac's room or the TPM's save lifts; the person's pause, which the person ends, and a
   snapshot's hold count as no time, so the wait stands still through them. A throwaway run's wait for the desktop
   counts its time only while the guest writes nothing and its session stays as it was, at most 10 minutes. Other
   requests keep their 60-second wait and say what the guest did when it ends.
10. **One way to run a command.** The guest request that ran a command to its end goes. A command is a program the
    caller starts by id and follows like any other.
11. **A display macOS does not draw is not waited on.** The display is drawn while a frame came within 2 seconds,
    from the stream or from a capture, and no blank one after it. While the stream gives none, as for a window that
    is not on screen, captures stand in, one at a time every 200 ms while someone asks; a screenshot then takes a
    fresh capture. A stream's start waits at most 5 seconds and a capture at most 10; after one fails or runs out of
    time, neither is tried for 5 seconds, or until the displays wake or the session comes back. The first look at a
    display waits up to a start's 5 seconds for a frame. A display found not drawn then answers its state at once with
    its size and the reason while the start and the captures try again behind it, a screenshot fails with the reason,
    no wait for a still screen is satisfied, and a thumbnail serves the last one. The reason names the Mac's displays
    asleep or another user's session from public API, and otherwise says the screen may be locked, which macOS does
    not tell apps, or the Mac too busy to draw, with the load. Input checks say they cannot see the screen, and the
    monitor counts no unresponsiveness from such a display. Machines on the engine draw their own framebuffer and are
    never in this state.
12. **Input and sign-in while not drawn.** Input is sent, as AppKit events reach the machine's view with its window
    hidden (ADR-0011) and closed or minimised (the probe). `vm sign-in` keeps the agent's checks, waits 1 second
    before Control and 3 after it instead of frames, and verifies through the agent; a failure says the password was
    typed unseen. An engine that refuses input while undrawn refuses the sign-in with the reason.
13. **A window is optional.** `vm start --no-window` and `vm_start`'s `open_window: false` start a library machine with
    its window closed; the Dock icon and Show Window open it.
14. **osmatesd bounds what it forwards.** Each display, input and guest call to a worker has a deadline above the
    call's own: 30 seconds for a screenshot or a thumbnail, 10 for the display's state, the agent's status, shares and
    clipboard status, 5 minutes for the worker's log, whose read scans the Mac's whole unified log, the wait for the
    display or the agent plus 10, a guest request its wait
    for the agent (10 seconds for one that can be sent again, an update's 3 minutes for another) plus its reply's
    deadline plus 10, and input its keyboard budget, 45 seconds a paste and a second an action plus 30, and the
    bounds of the input queued ahead of it, plus 10. The deadlines stand still while the machine is paused or a
    snapshot of the running machine holds its guest. A worker that does not answer by then gets 'the worker did not
    answer' with the system log's command for its process, and later input to it is not sent, with how long the
    earlier input has gone unanswered, until it answers.
15. **Not used.** The session dictionary's lock key and the screen-lock notification, which Apple does not document
    (ADR-0002). Frames as guest progress. Longer request deadlines, which would only delay the note. A screenshot from
    inside the guest. A spool that lets programs outlive an agent restart. Following a job across a restart of
    `osmatesd`. ScreenCaptureKit's per-status sample counts in the product: the initial measurement recorded them with a build
    of its own, and `IntegrationTests.DisplayProbe` logs what the product sees.

## Consequences

- A program survives an agent that is silent for minutes, or slow; its job ends with the program's own exit status.
- A start the host sends again never runs a second copy of a program.
- No call about the guest or a display hangs: it answers, or says what the guest or the Mac is doing.
- A follower that gives up leaves a program running in the guest; it ends on its own or by its timeout, and holds
  one of the agent's 64 records meanwhile.
- Programs that were running when the agent restarted are lost to the host, with the reason.
- A guest whose agent never comes but keeps writing, such as a booting Windows, is waited for up to 10 minutes by a
  start's wait for the agent, `osmates run` and ssh, and 90 seconds from its start by `vm exec` and an exec job.
- A machine with its window closed is read by captures, 5 a second while someone watches it, where the stream gave
  none.
- While the Mac's displays sleep or its screen is locked, a Virtualization.framework machine's screenshots and
  screen checks may fail with the reason; its agent and exec work. Input is sent, unchecked.
- A guest command takes a few more round trips through XPC than before.
- Requests about a program on a paused machine answer every 10 seconds with the hold, which their followers wait out,
  instead of waiting in the agent's channel.
- `vm exec`, an exec job, `osmates run` and `vm start --wait agent` on a machine the host holds for room fail at once
  with the reason, which names the room the machine continues at, where they waited as long as the hold; a program
  they started before the hold goes on after it. `workspace diff` of a stopped machine fails the same way, and stops
  the machine it started, which keeps its workspace as before.
- `IntegrationTests.Unattended` needs 10 minutes without input on the Mac, sleeps its displays and may wake them to
  the lock screen, so it runs on request.

## Amendments

- Amends [ADR-0032](0032-agent-protocol-2.md) points 3, 7 and 8: `process/start` takes the host's id and says
  whether it is sent again, `process/input` takes an offset, an ended program is kept 70 minutes, and a
  request the host gave up on loses no program.
- Amends [ADR-0031](0031-long-operations-run-as-jobs.md) point 4: only a cancel kills a job's program.
- Amends [ADR-0011](0011-display-capture-and-input.md) point 3: a capture waits at most 10 seconds, and a
  display counts as seen only while macOS draws its window or a capture of it.
- Amends [ADR-0037](0037-sign-in-waits-for-the-screen.md): a display macOS does not draw is signed in to with
  fixed waits, or not at all where input does not reach the guest.
- Amends [ADR-0035](0035-frames-events-and-input.md) points 1, 2, 3 and 6: captures count frames while the
  stream gives none, a display macOS does not draw satisfies no wait for a still screen, leaves input
  unverified and counts toward no unresponsive guest, and a heartbeat waits up to 5 minutes.
- Amends point 10 of [ADR-0046](0046-hypervisor-disk-io.md): a request about a program waits for a held guest
  through its follower, which asks again, instead of in the agent's channel.
- Adds `agent-silence` and `agent-down` after `agent-update` to point 1 of
  [ADR-0055](0055-windows-suite-on-a-base-install.md).
- The unattended resume check comes with the memory snapshot performance changes in
  [ADR-0064](0064-hypervisor-memory-and-suspend.md).
- Points 7 and 9 were amended on 2026-10-27, where `vm exec` on a machine paused for room waited as long as
  the hold: a hold of the host's, for room or the TPM, ends a wait for the agent and refuses a start that
  would run a new program, with its reason; the person's pause and a snapshot's hold keep the wait standing
  still ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md) point 2).
- The silence monitor is amended by
  [ADR-0110](0110-daemon-decides-app-delivers-notifications.md): a hold ends a
  silence, so a guest still silent with a still screen 30 seconds after a hold is reported unresponsive again.
- Point 14 is amended by
  [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md):
  input's bound adds a key interval, 10 ms, for each wheel report a request can make.
- Amended by
  [ADR-0114](0114-windows-driver-updates-and-display-recovery.md):
  the driver pass's replies count as the agent's, so waits for the agent and the silence watch wait through
  it, within its 15 minutes of guest time.
- Point 15 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-10: a view of a
  Virtualization.framework machine on a paired Mac takes its frames from inside the guest, over the agent's capture
  connection; agents' screenshots, waits and screen reads still come from the host's display.

Tests: `a_repeated_start_answers_without_starting`, `a_first_start_refuses_an_id_in_use`, `a_repeated_start_never_spawns`, `a_repeated_start_waits_for_the_first`, `refuses_an_id_that_is_not_sixteen_hex_digits`, `start_answers_the_pid`, `takes_each_input_byte_once`, `refuses_an_input_offset_past_what_it_took`, `a_repeated_input_waits_for_the_one_in_progress`, `closes_input_only_once_its_end_is_taken`, `keeps_an_ended_program_longer_than_the_host_follows`, `evicts_the_ended_program_asked_about_longest_ago`, `GuestAgentClientTests`, `refusesATakenOutsideTheRequest`, `refusesAStartAnswerForAnotherProcess`, `sendsAgainOnlyWhenAsked`, `GuestAgentChannelTests.stampsALateReplyAsHeard`, `GuestWaitTests`, `GuestRequestTests`, `GuestQuietTests`, `GuestProcessChannelTests`, `VirtualMachineRunnerTests`, `keepsTheConnectionThroughALongSilence`, `aSlowAgentStillAnswers`, `repeatableRequestsWaitForASilentAgent`, `anUndrawnDisplayMakesNoGuestUnresponsive`, `forgetsAProgramNobodyAsksAbout`, `neverStartsAProgramTwice`, `refusesAStartWithAnIdInUse`, `refusesARepeatWithAnotherRequest`, `namesWhyAProgramIsLostWhenTheAgentRestarts`, `namesTheGuestsRestartAndAnUnknownLoss`, `waitsForTheAgentWithProgress`, `refusesTheGuestsClipboardRequestsWhilePaused`, `refusesAWaitForTheAgentWhilePausedForRoom`, `refusesANewProgramWhilePausedForRoom`, `aWaitForTheAgentStandsStillWhileThePersonPauses`, `aWaitForTheAgentStandsStillWhileASnapshotHolds`, `JobQueueTests`, `aJobOutlivesASilentAgent`, `aJobLeavesAStalledProgramRunning`, `aJobSaysWhyItsProgramWasLost`, `anExecJobWaitsForAStartingMachine`, `waitsForAnAgentWhileTheCloneBoots`, `aCloneThatWritesNothingFailsAtItsStartTimeout`, `settlesWhileTheGuestWrites`, `aHoldOfTheHostsEndsTheSettleAtOnce`, `cancellingAJobWhileItsProgramStartsKillsIt`, `anExecJobEndsNinetySecondsAfterTheStartWithoutAnAgent`, `VirtualMachineSupervisorTests`, `answersWhenAWorkerDoesNot`, `waitsForAWorkersLogPastAQuickAnswer`, `aWaitForTheAgentEndsAtItsBound`, `inputDeadlineCountsTheInputAhead`, `deadlinesStandStillWhilePaused`, `deadlinesStandStillWhileASnapshotHolds`, `repeatableRequestsToAStoppedMachineAnswerLost`, `signsInWithFixedWaitsWhileUndrawn`, `refusesSignInWhereInputIsRefused`, `thumbnailsServeTheKeptOneWhileUndrawn`, `thumbnailsServeTheKeptOneWhenTheWorkerDoesNotAnswer`, `assignsAWorkerItsWindowAsAsked`, `readinessWaitsPastItsTimeoutWhileTheGuestWrites`, `readinessEndsAtItsTimeoutWithoutWrites`, `endsAtOnceWhenTheHostHoldsTheMachineDuringTheWait`, `VirtualMachineSupervisorWorkspaceTests.workspaceDiffEndsAtOnceWhenTheHostHoldsTheMachineItStarted`, `DisplayStreamTests`, `aScreenshotEndsAtTheCapturesDeadline`, `aThumbnailEndsAtTheCapturesDeadline`, `samplesSayWhetherMacOSDrawsTheWindow`, `DrawWatchTests`, `HostDisplaysTests`, `VirtualizationDiskWritesTests`, `VirtualMachineToolboxTests`, `saysWhenItCannotSeeTheScreen`, `aScreenshotSaysWhyItCannotBeTaken`, `startsAMachineWithItsWindowClosed`, `IntegrationTests.AgentCore`, `execOutlivesASilentAgent`, `aJobSaysTheAgentRestarted`, `execAnswersWhenNoAgentComes`, `execAnswersAfterAPowerCut`, `answersWhileTheWorkerIsHeld`, `aClickWaitsForTheTextAheadOfIt`, `IntegrationTests.DisplayProbe`, `IntegrationTests.Unattended`.
