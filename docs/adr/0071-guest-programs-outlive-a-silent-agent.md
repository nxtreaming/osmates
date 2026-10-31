# ADR-0071: Guest programs outlive a silent agent, and waits on the guest or the Mac's display end with a reason

- Status: accepted. Roadmap FX-36 and DV-11, but for DV-11's resume step, which comes with WE-03's part 4. Amends
  [ADR-0032](0032-agent-protocol-2.md) points 3, 7 and 8: `process/start` takes the host's id and says whether it is
  sent again, `process/input` takes an offset, an ended program is kept 70 minutes, and a request the host gave up on
  loses no program. Amends [ADR-0031](0031-jobs.md) point 4: only a cancel kills a job's program. Amends
  [ADR-0011](0011-display-capture-and-input.md) point 3: a capture waits at most 10 seconds, and a display counts as
  seen only while macOS draws its window or a capture of it. Amends [ADR-0037](0037-sign-in-waits-for-the-screen.md): a
  display macOS does not draw is signed in to with fixed waits, or not at all where input does not reach the guest.
  Amends [ADR-0035](0035-frames-events-and-input.md) points 1, 2, 3 and 6: captures count frames while the stream
  gives none, a display macOS does not draw satisfies no wait for a still screen, leaves input unverified and counts
  toward no unresponsive guest, and a heartbeat waits up to 5 minutes. Amends point 10 of
  [ADR-0046](0046-hypervisor-disk-io.md): a request about a program waits for a held guest through its follower, which
  asks again, instead of in the agent's channel. Adds `agent-silence` and `agent-down` after `agent-update` to point 1
  of [ADR-0055](0055-windows-suite-on-a-base-install.md).
  Points 7 and 9 were amended on 2026-10-27, after group run 4, where `vm exec` on a machine paused for room waited
  as long as the hold: a hold of the host's, for room or the TPM, ends a wait for the agent and refuses a start that
  would run a new program, with its reason; the person's pause and a snapshot's hold keep the wait standing still
  ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) point 2).
  The silence monitor is amended by
  [ADR-0110](0110-osmatesd-decides-what-the-person-is-told-and-only-the-app-tells-them.md): a hold ends a silence, so a
  guest still silent with a still screen 30 seconds after a hold is reported unresponsive again.
  Point 14 is amended by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): input's bound
  adds a key interval, 10 ms, for each wheel report a request can make.
  Amended by [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md):
  the driver pass's replies count as the agent's, so waits for the agent and the silence watch wait through it, within
  its 15 minutes of guest time.
- Date: 2026-10-22
- Evidence: the agent's tests (`a_repeated_start_answers_without_starting`, `a_first_start_refuses_an_id_in_use`,
  `a_repeated_start_never_spawns`, `a_repeated_start_waits_for_the_first`,
  `refuses_an_id_that_is_not_sixteen_hex_digits`, `start_answers_the_pid`, `takes_each_input_byte_once`,
  `refuses_an_input_offset_past_what_it_took`, `a_repeated_input_waits_for_the_one_in_progress`,
  `closes_input_only_once_its_end_is_taken`, `keeps_an_ended_program_longer_than_the_host_follows`,
  `evicts_the_ended_program_asked_about_longest_ago`); `GuestAgentClientTests` (`refusesATakenOutsideTheRequest`,
  `refusesAStartAnswerForAnotherProcess`, `sendsAgainOnlyWhenAsked`), `GuestAgentChannelTests.stampsALateReplyAsHeard`,
  `GuestWaitTests`, `GuestRequestTests`, `GuestQuietTests`, `GuestProcessChannelTests`, `VirtualMachineRunnerTests`
  (`keepsTheConnectionThroughALongSilence`, `aSlowAgentStillAnswers`, `repeatableRequestsWaitForASilentAgent`,
  `anUndrawnDisplayMakesNoGuestUnresponsive`, `forgetsAProgramNobodyAsksAbout`,
  `neverStartsAProgramTwice`, `refusesAStartWithAnIdInUse`, `refusesARepeatWithAnotherRequest`,
  `namesWhyAProgramIsLostWhenTheAgentRestarts`, `namesTheGuestsRestartAndAnUnknownLoss`,
  `waitsForTheAgentWithProgress`, `refusesTheGuestsClipboardRequestsWhilePaused`,
  `refusesAWaitForTheAgentWhilePausedForRoom`, `refusesANewProgramWhilePausedForRoom`,
  `aWaitForTheAgentStandsStillWhileThePersonPauses`, `aWaitForTheAgentStandsStillWhileASnapshotHolds`),
  `JobQueueTests`
  (`aJobOutlivesASilentAgent`, `aJobLeavesAStalledProgramRunning`, `aJobSaysWhyItsProgramWasLost`,
  `anExecJobWaitsForAStartingMachine`, `waitsForAnAgentWhileTheCloneBoots`,
  `aCloneThatWritesNothingFailsAtItsStartTimeout`, `settlesWhileTheGuestWrites`, `aHoldOfTheHostsEndsTheSettleAtOnce`,
  `cancellingAJobWhileItsProgramStartsKillsIt`, `anExecJobEndsNinetySecondsAfterTheStartWithoutAnAgent`),
  `VirtualMachineSupervisorTests` (`answersWhenAWorkerDoesNot`, `waitsForAWorkersLogPastAQuickAnswer`,
  `aWaitForTheAgentEndsAtItsBound`,
  `inputDeadlineCountsTheInputAhead`, `deadlinesStandStillWhilePaused`, `deadlinesStandStillWhileASnapshotHolds`,
  `repeatableRequestsToAStoppedMachineAnswerLost`, `signsInWithFixedWaitsWhileUndrawn`,
  `refusesSignInWhereInputIsRefused`, `thumbnailsServeTheKeptOneWhileUndrawn`,
  `thumbnailsServeTheKeptOneWhenTheWorkerDoesNotAnswer`, `assignsAWorkerItsWindowAsAsked`,
  `readinessWaitsPastItsTimeoutWhileTheGuestWrites`, `readinessEndsAtItsTimeoutWithoutWrites`,
  `endsAtOnceWhenTheHostHoldsTheMachineDuringTheWait`),
  `VirtualMachineSupervisorWorkspaceTests.workspaceDiffEndsAtOnceWhenTheHostHoldsTheMachineItStarted`,
  `DisplayStreamTests` (`aScreenshotEndsAtTheCapturesDeadline`, `aThumbnailEndsAtTheCapturesDeadline`,
  `samplesSayWhetherMacOSDrawsTheWindow`), `DrawWatchTests`, `HostDisplaysTests`, `VirtualizationDiskWritesTests`,
  `VirtualMachineToolboxTests` (`saysWhenItCannotSeeTheScreen`, `aScreenshotSaysWhyItCannotBeTaken`,
  `startsAMachineWithItsWindowClosed`); `IntegrationTests.AgentCore` (`aJobOutlivesASilentAgent`,
  `execOutlivesASilentAgent`, `aJobSaysTheAgentRestarted`, `execAnswersWhenNoAgentComes`, `execAnswersAfterAPowerCut`,
  `answersWhileTheWorkerIsHeld`, `aClickWaitsForTheTextAheadOfIt`), the Windows suite's `agent-silence`, `agent-down`,
  `clipboard` and `desktop-run` steps, `IntegrationTests.DisplayProbe` and `IntegrationTests.Unattended`.
  - A day-0 probe on a library Ubuntu 26.04.1 machine on Virtualization.framework, with a build that counted
    ScreenCaptureKit's samples by status, found: a shown window gives complete samples 2 to 13 times a second while the
    guest is still, at most 1.02 s apart, and 11 to 18 while it scrolls; `started` never came in 7 starts. A window
    never shown, closed or minimised gives one `suspended` sample when the stream starts, then none, also while the
    guest scrolls; the stream goes suspended within 30 to 50 ms of a close or minimise and complete within 140 to 560 ms
    of a show. A capture of the window works in every one of those states, in 50 to 70 ms, and shows the guest's new
    lines, where the previous code's `vm screenshot` gave the stream's old frame. `vm type`, `vm key` and `vm click`
    reached the guest's evdev devices with the window shown, closed and minimised.
  - On the same machine a guest's `dd bs=1M count=8`, with `conv=fsync` and without, moved `disk.img`'s modification
    time 37 to 58 ms after the exec started, 9 runs of 9; stat saw it 1 to 13 ms later. An idle guest moved it once in
    60 s, and a 20 s pause not at all.
  - On 2026-10-25 `IntegrationTests.Unattended` passed its windowless and displays-asleep phases on a library Ubuntu
    machine and a clone of the Windows base, after 1723 s without input on the Mac: start, sign-in, input and exec
    answered within 14 s; the Ubuntu machine's screenshot failed in 3.0 s naming the sleeping displays, and the
    Windows guest's `GetLastInputInfo` saw `vm key`. A shown Ubuntu window's `vm screenshot` failed in 10.4 s with the
    reason while the displays slept and took 0.1 s once they woke.
  - Not measured: a locked screen with the displays on, since this Mac's display sleep does not lock it, and a macOS
    guest.
  - By hand on 2026-10-22, on a library Debian 13 machine: a job counting to 90 through 45 s of a stopped agent
    ended with its exit 7 and all 90 lines, and the machine's events say the agent stopped answering and connected
    again; `vm exec` of the same exited 7 with 90 lines and said when the agent stopped and started answering; a
    `systemctl restart` of the agent failed a `sleep 300` job 3.2 s later naming the restart, with nothing left
    running; after a `SIGTERM` to its worker the machine started again and `vm exec -- true` answered 5.8 s after the
    start; with the agent's unit stopped, `vm exec` exited 125 after 65.1 s with the reason. A library Ubuntu
    26.04.1 machine started with `--no-window` counted frames by captures, its screenshots showed lines just written
    to its console, `vm wait --until changed` saw a scroll in 0.3 s, and `vm type` reached its console. On a clone of
    the Windows base, `agent-silence` by hand: `ping -n 61` succeeded with 61 replies through a 45 s debugger hold
    of the agent, whose PID stayed the same; `agent-down`: `vm exec` exited 125 after 65.4 s with the reason and
    answered again once the service was back. A clone's first start restarts Windows once, as it did with earlier
    builds; a ping job started before that failed naming the guest's restart.
  - On 2026-10-23 a `SIGTERM` to a library Debian 13 machine's worker within a second of its first boot's agent
    lost the agent in the guest, with main's build too. Started again, the guest reached its login prompt in 11 s
    and then wrote to its disk every 3 to 60 s for 10 minutes, while every connection to the agent's port failed with
    'Connection reset by peer', as it does from the start's first second, before the guest has booted. `vm exec`
    waited 605 s with readiness's 10 minutes, where main's answered after 60 s. A cut 60 s after the first boot's
    agent answered kept the agent, and `vm exec -- true` answered 4.1 s after the start.
  - `OSLogStore(scope: .currentProcessIdentifier)` read a new process's 20 entries in 16 to 35 s on this Mac, whose
    unified log holds 2.5 GB, from a position at the process's start as well. With 10 seconds for the worker's log,
    `vm logs --source worker` failed on every Windows machine the suite asked.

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
not return: `vm screenshot` and `vm click` hung for 600 seconds, and the hung look held every later input. The probe
above adds that the stream gives nothing for a window that is not on screen. Virtualization.framework has no other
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
   ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md) point 2), and it waits through the person's pause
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
    `osmatesd`. ScreenCaptureKit's per-status sample counts in the product: the day-0 probe measured them with a build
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
