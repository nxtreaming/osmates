# ADR-0101: An agent's session is recorded beside the audit trail on the machines the person chose, and exports as a trajectory

- Status: accepted. Roadmap SF-08, in three parts: part 1 (points 1 to 12 and 14 to 16) is built; part 2 (point 13,
  the video) comes after it, and part 3 (point 17, the egress log) once SF-05's ADR-0086 is accepted and merged. Part 1
  amends:
  - points 2 and 6 of [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): `begin`
    returns the call's `seq` in its ticket; the trail records a recording's opening, its close with its index's
    SHA-256 and its removal, each awaited as a session's record is;
  - point 2 of [ADR-0031](0031-jobs.md): a recorded program's output also goes to its recording, at most 64 MiB a
    program;
  - points 3, 5 and 7 of [ADR-0033](0033-clones-and-runs.md): a clone keeps its source's recording setting; the
    recording of an ephemeral machine or a throwaway run outlives it;
  - points 1 and 9 of [ADR-0036](0036-mcp-surface.md): no tool or resource reads a recording, the tool count stays 39;
    `vm_info` says whether the machine records agents' sessions;
  - points 10, 11 and 13 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): a lease of a recorded machine
    starts with a screen of it, after the session's snapshot; the recording setting is the person's; recordings are
    read by the app and the command line only;
  - points 6, 8 and 11 of [ADR-0079](0079-snapshots-and-machine-settings.md): `MachineSettingChange` gains the
    recording setting, applied at any time; the Settings window gains a Recording pane, with its UI test;
  - point 12 of [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the agent sandbox preset records agents'
    sessions;
  - points 1 and 12 of [ADR-0085](0085-the-agents-pointer-and-taking-control.md): `ControlState` says the session is
    recorded and the accessory shows it; OSMates' own screens, like agents' screenshots, carry no overlay.

  Part 2 adds `OSMatesVideo` to the table of [ADR-0004](0004-layered-architecture.md).
- Date: 2026-10-28
- Evidence: `AsciicastTests` (`filtersBothStreamsAsOne`, `leavesOutWhatATerminalTakesAsAString`,
  `dropsAnESCBeforeACharacterBeyondASCII`, `keepsATitleByItsNumbersValue`), `TrajectoryBuilderTests`
  (`matchesTheGoldenATIF16Document`, `showsTheNewestScreenForALeaseOrResumeWithoutItsOwn`), `RecordingLimitsTests`,
  `RecordingIndexTests`, `RecordingIDTests`, `AuditTrailTests` (`returnsTheCallsSeqInItsTicket`,
  `writesRecordingRecordsInOrder`, `anchorsRecordingsClosedAtExit`), `AuditDetailTests.namesTheRecordingSetting`,
  `MachineSettingChangeTests.recordingAppliesAtAnyTime`, `MachinePresetTests.agentSandboxRecords`,
  `MachineConfigurationTests.writesRecordingOnlyOnceSet`, `MachineLibraryTests.aCloneKeepsItsSourcesRecording`,
  `AgentGateTests.anAgentsCloneOfARecordedMachineIsRecorded`, `SessionRecorderTests` (with
  `opensNothingForASessionThatEnded`, `opensOneRecordingWhenTwoKeepsMeetARoll`, `listsNoCastWithoutItsHeader`,
  `writesNoMediaBelowTheFreeRoomAndSaysSoOnce`, `capsScreensAndTreesButNotOutput`,
  `boundsTheLeaseScreenToTheCaptureLimit`, `opensWithoutAScreenOnAMachineThatShowsNone`,
  `keepsNoScreenTakenAsThePersonTookTheMachine`, `endsACastWithHowItsJobEnded`, `closesATornIndexOnce`,
  `prunesEveryIntervalWithoutAClose`, `prunesAtEachClose`), `RecordingReaderTests`,
  `RecordingTrajectoryTests` (`keepsACallWithoutAResultApartFromProblems`), `RecordingExportWriterTests`,
  `JobQueueTests.handsARecordedJobsOutputAndEndWithItsJobAndTicket`, `VirtualMachineSupervisorRecordingTests`,
  `DaemonListenerAuditTests` (`asksTheRecorderBeforeAndAfterAnAgentsMachineRequest`,
  `refusesRecordingsToAnAgentAndRecordsTheRefusal`), `DaemonRequestRecordingTests`, `DaemonRequestAuditTests`,
  `FileRecordingStoreTests` (`endsATornLineBeforeTheNext`), `MachineSettingsModelTests.changesTheRecordingSetting`,
  `WindowsSuitePlanTests`; `docs/reference/mcp.json`, checked by CI's docs-reference step, still lists 39 tools, and
  `IntegrationTests.Recording.keepsRecordingsAwayFromAgents` checks it on a guest.
  `MachineSettingsUITests.testRecordingPane` is compiled and run by the person. To come, in the group run after the
  merge, one guest at a time: `IntegrationTests.Recording` on a library Debian 13 machine with the console cursor's
  blink off, and the Windows suite's `recording` step on a clone of `winbase-dd8add0` with the caret's blink off, each
  checking one step per tool call with its JSON-RPC id and an image, the agent's screenshot against the trail's SHA-256,
  no file holding the typed text and a Shift press that changes nothing showing the newest screen; with each step's
  added latency, a 100 ms hold's length, the lease screen's time, the bytes a screen and a step take, each recording's
  size and the export's time.
- Builds on [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md) for the records, their
  redaction and the session's name, [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for who an agent is
  and its lease, and [ADR-0085](0085-the-agents-pointer-and-taking-control.md) for when the person has the machine.

## Context

- The audit trail records who asked what of a machine, without content: input as counts, a program as its path and
  argument count, a screenshot or a copy as bytes and SHA-256, a program's output as bytes (ADR-0098). It cannot show
  what the screen looked like or what a program printed. It keeps a file 90 days after its last record, at least 14
  past 1 GiB, and Time Machine copies it.
- Every request of an agent passes `DaemonListener`'s router, which writes the call's line before serving it and the
  result's line after. `osmates mcp` puts the MCP tool's name and the JSON-RPC id on each request. MCP forbids a client
  to use an id twice in a session, so a session and an id name one tool call. One tool call can send several
  requests: a held key is a key down and a key up, `screenshot_after` adds a screenshot.
- `AgentGate` decides inside the router's serve: a change takes the machine's lease, any other call renews it, and a
  read takes none. A lease lasts 30 minutes from the last call; the person pauses it by touching the window or with
  Take Control, and gives it back with Resume (ADR-0077, ADR-0085).
- `osmatesd` already holds what an agent saw: the PNG of each `screen_capture`, which `osmates mcp` scales and encodes
  afterwards, and the accessibility tree of each `screen_elements`
  ([ADR-0058](0058-windows-accessibility-tree.md), [ADR-0081](0081-macos-accessibility-tree.md)).
- The engine's screenshot is its framebuffer. A Virtualization.framework worker streams its own window with
  ScreenCaptureKit, and captures stand in every 200 ms while the window is not on screen; a display macOS does not
  draw answers its state at once and no wait for a still screen is satisfied
  ([ADR-0011](0011-display-capture-and-input.md), [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)). Every
  change of what a display shows raises its frame number ([ADR-0035](0035-frames-events-and-input.md)); a console
  cursor blinks every 200 ms.
- A program in a guest runs without a terminal. Its stdout and stderr reach `JobQueue` in the order the worker reads
  them, each chunk with its job.
- asciicast v2 is a header line with `version`, `width` and `height`, then `[seconds since the start, code, data]`
  lines: `o` output, `m` a marker; data is a UTF-8 JSON string; input is not recorded unless asked; readers ignore
  codes they do not know. v3 has times relative to the previous event and an exit event, and players before 3.10
  cannot read it. A cast is played in a terminal, which acts on the control strings in it, such as OSC 52, which sets
  the clipboard (ECMA-48 and xterm's control sequences). Terminals parse them as DEC's VT parser does: an ESC waits
  for what follows while C0 controls act, a second ESC starts again, and C0 controls inside an OSC are skipped. Some
  read an OSC's number as an integer, so `052` is 52, others as text; OSC 5522 and 1337 also write the clipboard in
  some; what an ESC followed by more than ASCII does differs between them.
- The Agent Trajectory Interchange Format (ATIF) RFC is a JSON document of steps. A step has tool calls (id, function
  name, an arguments object) and an observation whose results name a call and hold text and images; since v1.6 the
  images are files beside the document. Several agent toolkits read and write it. It moves fast: v1.7 broke one
  reference shape. OpenTelemetry's GenAI spans are in development and carry no images; MCP's own messages are the
  client's, which `osmatesd` never holds; benchmarks' own files are undocumented.
- `NSURLIsExcludedFromBackupKey` keeps a folder out of backups. Time Machine backs up `~/Library/Application Support`.
  The library measures free room with statfs's `f_bavail`
  ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md)).
- The owner chose, for SF-05's egress log, the least data on disk: a machine in open mode keeps its network log in
  memory only.
- Agents' screenshots have filled a Mac's disk (330 GB in one report).

## Decision

1. **A recording.** One recording for one agent session (an `osmates mcp` session, `<pid>@<start>`) on one machine
   whose setting is on. Not a lease, since an agent reads without one and a session takes and gives back several; not
   a command, since `osmates` in a shell is the person (ADR-0077), whom the trail names. A recording opens at the
   first thing it keeps: the session's lease of the machine starting, a reply to one of its calls on the machine that
   is not a refusal or a question, or a program's first output. A session refused everything leaves none. It closes
   when the session ends, the setting is turned off, the machine is deleted, 24 hours after it opened or once it
   counted 10,000 tool calls (the next keep opens another, and two keeps that meet the roll open one), or when
   `osmatesd` exits; an `osmatesd` that starts closes what one before it left open. Once the session ended, nothing
   opens another for it: the output of a job that outlives it, or a reply that comes after its end, is not kept.

2. **The setting.** `RecordingSetting` is `off` or `on` (screens, trees and program output, and the egress log in
   part 3); part 2 adds `video`. `config.json` keeps it as `recording`; absent is off. A machine is off until the
   person turns it on. The `agent-sandbox` preset turns it on; a clone keeps its source's and only a preset sets
   `CloneRequest.recording`, which `AgentGate` clears in an agent's request, so an agent's clone of a recorded machine
   is recorded. Only the person changes it: the machine's Settings window, `osmates vm set --record`; an agent
   changes no setting (ADR-0077 point 11). `vm_info` and `vm info` say it. The recorder reads each machine's setting
   once, until a `created`, `settingsChanged` or `deleted` event.

3. **Steps come from the trail.** A recording holds media and an index; it keeps no second log of calls. A step is
   one MCP tool call: the session's requests with the same JSON-RPC id. Its requests, their redacted detail and its
   outcome are the trail's. Each line of the index names the `seq` of the call it belongs to. For this, ADR-0098
   changes in two places:
   - `AuditRecorder.begin` returns a ticket that carries the call's `seq`, which it always writes before it returns
     for an agent; the trail keys its tickets by their number;
   - `AuditRecorder.recording(_:)`, awaited as a session's record is, writes a recording's opening, its close (reason,
     calls, files, bytes, the index's SHA-256) and its removal (reason) as `event` records of the machine, by
     `osmatesd`.

   The trail's input detail stays counts. A recording's index keeps, for a served `perform`, up to 64 pointer
   actions: the action, its point in display pixels, its button and its click count or scroll notches, a drag's last
   point and length; never a key or text. A point is screen content, which a recording holds anyway; the trail is
   kept longer and backed up.

4. **When OSMates captures.** OSMates takes screens of its own, and in part 2 video, only while the recording's session
   holds the machine's lease and the person has not paused it. It reads the lease before each capture and again once the
   screen is taken, so a recording that opens while the person has the machine starts held. Outside that, a recording
   keeps only what the agent itself received: its screenshots, its trees and its programs' output, which already left
   the machine. A request that was refused or asked a question gets no capture.

5. **Screens.** A recording keeps:
   - every screenshot `osmatesd` gave the agent, the PNG as the worker made it, whose SHA-256 the trail's result
     already holds;
   - one when the session's lease of the machine starts, after the session's snapshot and before the request that
     took it acts: the supervisor awaits it as it awaits that snapshot, at most 2 seconds. On a machine that shows no
     screen, such as one starting or stopped, the lease only opens the recording;
   - one when the person gives the lease back, taken as an after screen is;
   - after each served request that can change the screen (any that is not read-only, but for the guest requests that
     only read), one screen once the display has been still for 300 ms or 2 seconds have passed. A later request of
     another tool call that can change the screen takes it at once first, waiting at most 2 seconds; a later request
     of the same tool call, such as the key up of a held key, moves it after itself and never waits for one being
     taken; the agent's own screenshot, coming first, stands for it.

   No screen is taken when the frame number is the last kept screen's, which any state change of the machine
   forgets, and none, with a `missed` line, while macOS draws no window of the machine. Files are named by their
   SHA-256, so an unchanged screen is stored once. There is no screen before a step: what the agent acted on is its
   own screenshot or the step before's. Agents' screenshots carry no overlay (ADR-0085), and neither do these.

6. **Accessibility trees.** The trees the agent read, as `osmatesd` returned them, in `trees/<seq>.json`. The recording
   never asks for one: a walk of UI Automation or AX takes seconds and needs the guest's helper.

7. **Programs.** Each program job a recorded call starts, `vm_exec` and `vm_run`, gets `exec/<job>.cast`, asciicast
   v2: width 80 and height 24, since the program has no terminal; `timestamp`; `title` the program's path as the trail
   keeps it.
   - Output from both streams becomes `o` events in the order it arrived, as a terminal shows it. `JobQueue` hands
     each chunk with its job and ticket, so output that comes before the call's reply is kept, and a job's first
     output opens its cast.
   - Each stream is decoded as UTF-8 on its own: an incomplete sequence at a chunk's end waits for that stream's next
     chunk, an invalid byte becomes U+FFFD, and a line feed not after a carriage return is written as both, as a
     terminal's line discipline does.
   - Every OSC but a title (0, 1 and 2, its number read as an integer) and every device control, application
     program command, privacy message and start-of-string sequence (DCS, APC, PM, SOS) is left out and counted, in
     its escape and C1 forms and across chunks: the guest is untrusted and a cast plays in the person's terminal. The
     filter is one parser for both streams, since the terminal reads them as one, and follows DEC's: an ESC is held
     until what follows shows what it starts; a C0 control acts and keeps it, a second ESC replaces it, CAN and SUB
     cancel it, and a character beyond ASCII drops it. An ESC or an OSC still unfinished at the end is not written.
     Colors, cursor moves and titles stay.
   - A cast stops at 64 MiB with an `m` marker `output cut`, and the rest is counted. A job whose cast header meets
     a spent output budget or low room has no cast, and the index names none: its `capped` or `missed` line says
     why. A last `m` marker says
     `exit <code>`, `signal <n>`, `timed out`, `cancelled`, or `recording closed` for a job that outlives its
     recording, with how many control strings were left out. No `i` events.
   - Version 2, not 3: its times are seconds since the start, which line up with the trail's, and every asciicast
     player reads it.

8. **What it keeps, what it leaves to the trail.** A recording keeps what the machine showed: screens, trees,
   program output, the pointer's points, and in parts 2 and 3 the video and the egress log. What else the agent sent
   stays as the trail records it: no typed or pasted text, no argument's text, no program input, no file content, no
   clipboard. Screens can hold the person's data and output can hold secrets, which is why the setting is per machine
   and off, OSMates captures only while an agent holds the machine, recordings last 14 days, stay out of backups, and
   only the person reads them.

9. **Where.** `~/Library/Application Support/OSMates/Recordings/<machine id>/<recording id>/`, with `index.jsonl`,
   `screens/`, `trees/`, `exec/`, and later `video-<n>.mp4` and `egress.jsonl`. A recording id is `rec-` and 12 hex
   digits, as jobs' are. Outside every bundle, so it outlives `vm delete` and a throwaway clone; inside OSMates' own
   folders, which no share, workspace or agent path reaches (ADR-0098); `Recordings` has
   `NSURLIsExcludedFromBackupKey`, set at every start, so 14 days means 14 days. Folders are 0700, files 0600. The
   index and casts are appended with `O_APPEND`, one `write(2)` a line or event; screens and trees are written under
   a temporary name and renamed into place unless their name is there. `osmatesd` writes them; in part 2 a worker
   writes the one video file `osmatesd` names. Files carry no flags: a recording is evidence beside the trail, and the
   trail holds its anchor.

10. **The index and its anchor.** `index.jsonl` is JSON Lines, each line with `type`, `time` and the `seq` it belongs
    to: `open` (the session's actor as the trail names it, and the machine's identifier, name, system, engine,
    display and setting), `screen` (cause `agent`, `lease`, `resumed` or `after`; for an agent's screenshot that stood
    for an after screen, that step's `seq` as `after`; frame, size, bytes, SHA-256, file), `tree`, `input` (the
    pointer's points), `cast` and `castEnd` (job, bytes seen and kept, control strings left out, SHA-256, how it
    ended), `missed` (what and why), `capped` (which budget), `video` (part 2), `egress` (part 3) and `close` (reason
    and totals). The person's control and the lease are not repeated: the trail's events have them. At its close the
    index, through the `close` line, is hashed with SHA-256 into the trail's `recordingClosed` record. Reading
    compares the index with that record and each file with its line, and names what differs. A recording cut by a
    crash gets its open casts' last markers, its `close` line (`leftOpen`, without a count of calls) and its record
    from the next `osmatesd`. An append after a torn last line, as a power loss or a short write leaves, ends that line
    first, so the close stays a line of its own and the recording is closed once.

11. **How long and how much.** A recording is removed 14 days after it opened, so the trail, which keeps at least 14
    days after a file's last record, still holds its steps. One recording keeps at most 1 GiB of screens and trees,
    512 MiB of program output (64 MiB a program) and, in part 2, 1 GiB of video; a spent budget stops only its kind
    and writes `capped` once. All recordings take at most 10 GiB; past that the oldest closed ones go first, younger
    than 14 days or not; an open one never goes. No media is written while the volume has less than `HostRoom.toRun`
    (6 GiB) free, as the library measures it, and one `missed` line says so until a write goes through. `osmatesd`
    checks at its start, at each close and every hour, one pass at a time and off the requests' way, and each removal
    has its trail record.

12. **Never in the agent's way.** A recording never refuses an agent. Only a request that can change the screen, of
    another tool call, waits for a pending capture, at most 2 seconds; the first change of a lease waits for its
    screen as long at most. A store that fails, a spent budget, low room or a capture that fails writes `missed` and
    the agent goes on. The trail is where `osmatesd` refuses an agent it cannot record (ADR-0098 point 7); a
    recording adds the content beside it.

13. **Video (part 2).** With `video`, the worker of a running machine with a display records it while the recording
    is open, appending frames only while the recording's session holds the lease and the person has not paused it,
    which the worker reads from `ControlState`; between, the file stays on its last frame. HEVC (`hvc1`) in MP4
    through AVAssetWriter in a new module, `OSMatesVideo`; the hardware encoder is required through
    `AVVideoEncoderSpecificationKey`, and without it there is no video and the index says why. `movieFragmentInterval`
    is 10 seconds, so a worker that dies leaves a file that plays up to its last fragment; real time, no frame
    reordering, a key frame at least every 10 seconds, an average of 1 Mbit/s at 1920 x 1080 scaled by pixels; a frame
    only when the display's frame number changed, at most 5 a second, timed as it came. The engine gives frames from
    its framebuffer; Virtualization.framework from the display stream, and while the stream gives none, one capture a
    second, kept when its pixels differ. The file keeps its first size and scales later frames to fit. It ends at the
    recording's close, the machine's stop, `osmatesd`'s loss or its 1 GiB. No sound. ScreenCaptureKit's
    `SCRecordingOutput` follows the stream, which stops while the window is not on screen, and the engine has no
    stream.

14. **Who reads.** `osmatesd` serves `recordings(machine:)` and `recordingIndex(_:)`, in pages of at most 1,000 lines
    or 4 MiB, to the app and the command line only; an agent's session is refused before anything is read, and the
    trail records the refusal. The client builds a recording's trajectory from those pages and the trail's own pages,
    so no reply carries a whole recording. No MCP tool or resource reads a recording, its own included: an agent has
    its own transcript. UI-10's diagnostics never take `Recordings`.

15. **Export.** `osmates recordings export` writes ATIF, pinned to `ATIF-v1.6`, with what the schema has no field
    for under `extra`:
    - `session_id` the session; `agent` the client's name from its signature, `version` `unknown`, and in `extra` its
      kind, organization, signer and the name it reported, as the trail keeps them;
    - step 1, `system`: the recording's machine, engine, system, display and client;
    - `system` steps from the trail's events of the machine: a lease starting, with its screen; the person pausing it,
      using the window and giving it back, with the screen then; the lease ending; the machine's state and its
      deletion. A lease's start or a resume whose frame was the last kept screen's has no screen of its own and
      shows the newest one kept before it, marked unchanged;
    - one `agent` step per tool call, in the order of its first request: `message` empty; one tool call with the MCP
      id as `tool_call_id`, the tool as `function_name` and `arguments` `{}`, since what reached the machine is not
      what the client sent; an observation result for that call with the outcome as text (with a program's exit and
      output bytes) and images: its own screens, the agent's screenshot that stood for its after screen, or else the
      newest screen kept, marked unchanged; `extra.osmates` with each request's `op`, `seq`, the trail's detail and
      outcome, the pointer's points, the frames, the trees and the casts;
    - root `extra.osmates`: the recording, the machine, the trail's range, the casts, the trees and any problem found.

    Images go in `images/`, casts in `casts/`, trees in `trees/`, beside `trajectory.json`. No model message:
    `osmatesd` never sees one. The JSON-RPC log of MCP needs the client's request as sent, and OpenTelemetry's GenAI
    spans carry no images, so neither is the export.

16. **Surfaces.**
    - `osmates recordings list [<machine>] [--json]`; `osmates recordings show <id> [--json]`, a step a line with
      problems last, or the ATIF document with the recording's own files as paths; `osmates recordings export <id>
      [--to <folder>]`, into a folder that does not exist or is empty, checking each file's SHA-256 against the index
      while it copies and the index against the trail, exiting 1 and naming what differs or is missing, or a
      recording that is still open, after writing the rest; a call the trail has no result for, as one in flight
      when `osmatesd` exited, is a note. The copy is `RecordingExportWriter` over `HostFileSystem`, which follows no
      link inside the recording's folder. None prints a cast's or a tree's content. `recordings`,
      since a session is `<pid>@<start>` elsewhere (`audit show --session`).
    - `osmates vm set <machine> --record off|on` (part 2 adds `video`); `vm info` and `vm_info` say the setting.
    - The machine's Settings window gets a Recording pane: Record Agent Sessions (Off, Screens and Output; part 2 adds
      Screens, Output and Video), a note on what is kept, when and for how long, and Show Recordings in Finder, off
      until the machine has a recording. The agent accessory of the machine's window says "Recorded" while a recorded
      session holds the machine, again as soon as the setting changes. No window lists recordings; UI-06 brings them
      to the app.
    - In `osmatesd`, the recorder reads machines through the supervisor and the supervisor tells the recorder of its
      events and leases, so the composition root gives the supervisor its recorder once both exist.

17. **The egress log (part 3, after SF-05).** At each step's end and at its close, a recording copies the machine's
    egress lines that came since its last copy, by their `seq`, into `egress.jsonl`; the export names it, and each
    step its range. A machine in open mode keeps no egress log on disk, as the owner chose for SF-05, so its recording
    says so and keeps none.

## Consequences

- What an agent saw and did on a machine the person chose stays readable for 14 days from the recording's start,
  after `vm delete` and after a throwaway clone deletes itself, and leaves as a trajectory other tools read.
- Recordings hold content the trail keeps out. Any process of the person's user can read and change them, an agent's
  client with a shell included; MCP agents and guests cannot. A changed file shows against the index, and the index
  against the trail.
- A session that only reads, or whose machine the person has, gets no screen of OSMates' own: its record is what the
  agent received.
- Each step that changes the screen costs a PNG, from about 100 KB for a text console to a few MB for a desktop with a
  photo (measured in the group run); 10 GiB is the most recordings take.
- A screen-changing call within 2 seconds of the step before waits for one capture, and a lease's first change for
  its screen; reads and the requests within one call do not.
- Each blink of a cursor or caret is a new frame, so a step that changes nothing still gets a screen where one blinks.
  A console's cursor, every 200 ms, is never still for 300 ms: its after screens come at 2 seconds or at the next
  call. Each blink state is stored once.
- Arguments are `{}`; the detail in `extra` is what reached the machine: points in display pixels after
  `coordinate_space`, not the JSON the client sent. Steps hold no model message.
- A machine an agent creates is off, as every new machine is; the trail records its creation.
- A client that uses an id twice in a session, against MCP, gets two calls merged into one step.
- ATIF moves fast; the export stays at v1.6 until a change moves it with its golden test.
- A cast does not tell stdout from stderr, and the control strings it left out are counted, not shown. A program that
  checks for a terminal prints as it does into a pipe. A job that prints nothing has no cast.
- A restart of `osmatesd` closes every recording; the session's next call opens another.
- A Mac clock set ahead removes recordings early; their trail records say when.
