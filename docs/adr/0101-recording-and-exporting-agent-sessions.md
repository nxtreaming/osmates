---
status: accepted
date: 2026-10-28
---

# ADR-0101: An agent's session is recorded beside the audit trail on the machines the person chose, and exports as a trajectory

- Builds on [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) for the records, their
  redaction and the session's name, [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for who an agent is
  and its lease, and [ADR-0085](0085-the-agents-pointer-and-taking-control.md) for when the person has the machine.

## Context

The egress log in point 17 depends on [ADR-0086](0086-worker-enforces-network-egress-policy.md). Screens, trees, program output and video are built.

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
  ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)).
- To keep the least data on disk, a machine in open mode keeps its network log in memory only.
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

2. **The setting.** `RecordingSetting` is `off` or `on` (screens, trees and program output, and the egress log), or `video`, which adds a video of the display (point 13). `config.json` keeps it as `recording`; absent is off. A
   machine is off until the person turns it on. The `agent-sandbox` preset turns it on; a clone keeps its source's and
   only a preset sets `CloneRequest.recording`, which `AgentGate` clears in an agent's request, so an agent's clone of a
   recorded machine is recorded. Only the person changes it: the machine's Settings window, `osmates vm set --record`;
   an agent changes no setting (ADR-0077 point 11). `vm_info` and `vm info` say it. The recorder reads each machine's
   setting once, until a `created`, `settingsChanged` or `deleted` event.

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

4. **When OSMates captures.** OSMates takes screens of its own, and video, only while the recording's session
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
   program output, the pointer's points, and the video and the egress log. What else the agent sent
   stays as the trail records it: no typed or pasted text, no argument's text, no program input, no file content, no
   clipboard. Screens can hold the person's data and output can hold secrets, which is why the setting is per machine
   and off, OSMates captures only while an agent holds the machine, recordings last 14 days, stay out of backups, and
   only the person reads them.

9. **Where.** `~/Library/Application Support/OSMates/Recordings/<machine id>/<recording id>/`, with `index.jsonl`,
   `screens/`, `trees/`, `exec/`, `video-<n>.mp4` with `video`, and later `egress.jsonl`. A recording id is `rec-` and
   12 hex digits, as jobs' are. Outside every bundle, so it outlives `vm delete` and a throwaway clone; inside OSMates'
   own folders, which no share, workspace or agent path reaches (ADR-0098); `Recordings` has
   `NSURLIsExcludedFromBackupKey`, set at every start, so 14 days means 14 days. Folders are 0700, files 0600. The index
   and casts are appended with `O_APPEND`, one `write(2)` a line or event; screens and trees are written under a
   temporary name and renamed into place unless their name is there. `osmatesd` writes them; a worker writes the video
   files `osmatesd` names, 0600 once made. Files carry no flags: a recording is evidence beside the trail, and the trail
   holds its anchor.

10. **The index and its anchor.** `index.jsonl` is JSON Lines, each line with `type`, `time` and the `seq` it belongs
    to: `open` (the session's actor as the trail names it, and the machine's identifier, name, system, engine, display
    and setting), `screen` (cause `agent`, `lease`, `resumed` or `after`; for an agent's screenshot that stood for an
    after screen, that step's `seq` as `after`; frame, size, bytes, SHA-256, file), `tree`, `input` (the pointer's
    points), `cast` and `castEnd` (job, bytes seen and kept, control strings left out, SHA-256, how it ended), `video`
    and `videoEnd` (the file as the worker starts it; how it ended, frames, size, duration, bytes and SHA-256), `missed`
    (what and why), `capped` (which budget), `egress` and `close` (reason and totals). The person's control and
    the lease are not repeated: the trail's events have them. At its close the index, through the `close` line, is
    hashed with SHA-256 into the trail's `recordingClosed` record. Reading compares the index with that record and each
    file with its line, and names what differs. A recording cut by a crash gets its open casts' last markers, its
    `close` line (`leftOpen`, without a count of calls) and its record from the next `osmatesd`. An append after a torn
    last line, as a power loss or a short write leaves, ends that line first, so the close stays a line of its own and
    the recording is closed once.

11. **How long and how much.** A recording is removed 14 days after it opened, so the trail, which keeps at least 14
    days after a file's last record, still holds its steps. One recording keeps at most 1 GiB of screens and trees,
    512 MiB of program output (64 MiB a program) and 1 GiB of video; a spent budget stops only its kind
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

13. **Video.** With `video`, the worker of a running machine with a display records it while the recording is
    open, appending frames only while the recording's session holds the lease and the person has not paused it, which
    the worker reads from `ControlState`; between, the file stays on its last frame, and each time frames go in again
    the first look takes what the display shows. HEVC (`hvc1`) in MP4 through AVAssetWriter in a new module,
    `OSMatesVideo`; the hardware encoder is required through `AVVideoEncoderSpecificationKey`, and without it there is
    no video and the index says why. `movieFragmentInterval` is 10 seconds, so a worker that dies leaves a file that
    plays up to its last fragment; real time, no frame reordering, a key frame at least every 10 seconds, an average of
    1 Mbit/s at 1920 x 1080 scaled by pixels; a frame only when the display's frame number changed, at most 5 a second,
    timed as it came. Frames are the guest's sRGB pixels, as the screens' PNGs are, and the file says so: BT.709
    primaries and matrix, the sRGB transfer function. The engine gives frames from its framebuffer;
    Virtualization.framework from the display stream, and while the stream gives none, one capture a second, kept when
    its pixels differ. The file keeps its first size and scales later frames to fit: on the engine, the guest's mode
    while its GPU shows, at most 4088 x 4095, and the machine's display while the firmware's ramfb shows, as Windows
    Boot Manager's does, so a video started before the desktop has the desktop's size; on Virtualization.framework, the
    machine's display. It ends at the recording's close, the machine's stop, `osmatesd`'s loss or its 1 GiB. No sound.
    ScreenCaptureKit's `SCRecordingOutput` follows the stream, which stops while the window is not on screen, and the
    engine has no stream.
    - `osmatesd` starts a video when the recording opens and again each time the machine starts running, into
      `video-<n>.mp4` of the recording's folder, with the session and what is left of the 1 GiB; off the request's way,
      so no agent waits for it. The setting turned to `video` starts one, turned back to `on` ends it.
    - The index's `video` line names the file as the worker starts it; its `videoEnd` line, before the recording's close
      or when the machine stops, gives how it ended, its frames, the frames the encoder was not ready for, its size and
      duration, and the file's bytes and SHA-256, which the export checks. A worker that ended with its machine, or an
      `osmatesd` that left the recording open, leaves the file's bytes and SHA-256 alone. A video that got no frame
      leaves no file and the export names none. The SHA-256 of up to 1 GiB is taken off the recorder's actor, which
      every recorded request waits for. A close, and `osmatesd`'s exit, wait for a stop under way, so the `videoEnd`
      line comes before the `close` line and the trail closes last.
    - The worker keeps one video a session, since two agents' sessions on one machine each have a recording; only the
      one whose session holds the lease takes frames. It ends them before it reports the machine's stop and before it
      rejoins an `osmatesd` that restarted, so their files are whole when `osmatesd` reads them, waiting at most 2
      seconds, so a writer that never finishes holds back neither; a video whose start meets the stop ends at once.
      Every 10 seconds it ends any whose volume has less free room than `HostRoom.toRun`. A stop waits for the session's
      start under way. `osmatesd`'s exit asks every worker at once and waits at most 2 seconds a video, after a start
      under way, which its 10-second answer bounds.
    - A refusal, which the worker sends as `ServiceError.videoRefused` (no display, no hardware encoder, a size the
      writer does not take), is one `missed` line, and that recording does not ask again. Any other failed start, such
      as a worker that did not answer within 10 seconds, is a `missed` line too: `osmatesd` stops what the worker may
      have started, names its file if there is one, and asks again at the machine's next run, a setting change or the
      next recording. The 1 GiB spent is one `capped` line; low room is one `missed` line until a video starts again.
    - The worker hands both engines the writer, as it hands the engine the Mac's sound (ADR-0099): an engine imports no
      other adapter (ADR-0004 rule 2). A Virtualization.framework video keeps the display stream running while it takes
      frames, as a request does, without the 200 ms captures a waiting request gets.
    - The writer uses AVAssetWriter's input receivers (macOS 26 and later), which the SDK names in place of the pixel
      buffer adaptor.

14. **Who reads.** `osmatesd` serves `recordings(machine:)` and `recordingIndex(_:)`, in pages of at most 1,000 lines
    or 4 MiB, to the app and the command line only; an agent's session is refused before anything is read, and the
    trail records the refusal. The client builds a recording's trajectory from those pages and the trail's own pages,
    so no reply carries a whole recording. No MCP tool or resource reads a recording, its own included: an agent has
    its own transcript. Diagnostics never take `Recordings`.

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
    - root `extra.osmates`: the recording, the machine, the trail's range, the casts, the trees, the videos and any
      problem found.

    Images go in `images/`, casts in `casts/`, trees in `trees/`, videos in `video/`, beside `trajectory.json`. No model
    message: `osmatesd` never sees one. The JSON-RPC log of MCP needs the client's request as sent, and OpenTelemetry's
    GenAI spans carry no images, so neither is the export.

16. **Surfaces.**
    - `osmates recordings list [<machine>] [--json]`; `osmates recordings show <id> [--json]`, a step a line with
      problems last, or the ATIF document with the recording's own files as paths; `osmates recordings export <id>
      [--to <folder>]`, into a folder that does not exist or is empty, checking each file's SHA-256 against the index
      while it copies and the index against the trail, exiting 1 and naming what differs or is missing, or a
      recording that is still open, after writing the rest; a call the trail has no result for, as one in flight
      when `osmatesd` exited, is a note. The copy is `RecordingExportWriter` over `HostFileSystem`, which follows no
      link inside the recording's folder. None prints a cast's or a tree's content. `recordings`,
      since a session is `<pid>@<start>` elsewhere (`audit show --session`).
    - `osmates vm set <machine> --record off|on|video`; `vm info` and `vm_info` say the setting.
    - The machine's Settings window gets a Recording pane: Record Agent Sessions (Off, Screens and Output, Screens,
      Output and Video), a note on what is kept, when and for how long, and Show Recordings in Finder, off
      until the machine has a recording. The agent accessory of the machine's window says "Recorded" while a recorded
      session holds the machine, again as soon as the setting changes. No window lists recordings; [ADR-0107](0107-agent-window-and-machine-access-settings.md) adds them to the app.
    - In `osmatesd`, the recorder reads machines through the supervisor and the supervisor tells the recorder of its
      events and leases, so the composition root gives the supervisor its recorder once both exist.

17. **The egress log.** At each step's end and at its close, a recording copies the machine's
    egress lines that came since its last copy, by their `seq`, into `egress.jsonl`; the export names it, and each
    step its range. A machine in open mode keeps no egress log on disk, so its recording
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
  photo; 10 GiB is the most recordings take.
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
- With `video`, each session on the machine adds an HEVC file of at most 1 GiB, written by the worker on the hardware
  encoder while the agent holds the machine; a Virtualization.framework machine's display stream runs for as long. Its cost in the worker's processor time and memory needs measurement.
- OSMatesVideo's tests that write a file need the hardware encoder, which a virtual Mac lacks: CI runs the writer's
  rules only, and the rest run on a Mac.

## Amendments

- points 2 and 6 of [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): `begin`
  returns the call's `seq` in its ticket; the trail records a recording's opening, its close with its index's
  SHA-256 and its removal, each awaited as a session's record is.

- point 2 of [ADR-0031](0031-long-operations-run-as-jobs.md): a recorded program's output also goes to its recording, at most 64 MiB
  a program.

- points 3, 5 and 7 of [ADR-0033](0033-clones-and-runs.md): a clone keeps its source's recording setting; the
  recording of an ephemeral machine or a throwaway run outlives it.

- points 1 and 9 of [ADR-0036](0036-mcp-surface.md): no tool or resource reads a recording, the tool count
  stays 39; `vm_info` says whether the machine records agents' sessions.

- points 10, 11 and 13 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): a lease of a recorded
  machine starts with a screen of it, after the session's snapshot; the recording setting is the person's;
  recordings are read by the app and the command line only.

- points 6, 8 and 11 of [ADR-0079](0079-snapshots-and-machine-settings.md): `MachineSettingChange` gains the
  recording setting, applied at any time; the Settings window gains a Recording pane, with its UI test.

- point 12 of [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the agent sandbox preset records
  agents' sessions.

- points 1 and 12 of [ADR-0085](0085-the-agents-pointer-and-taking-control.md): `ControlState` says the
  session is recorded and the accessory shows it; OSMates' own screens, like agents' screenshots, carry no
  overlay.

- Adds `OSMatesVideo` to the table of [ADR-0004](0004-layered-architecture.md).

- Points 10 and 16 are amended by [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): an
  index line whose file is not one `RecordingFiles` names, `screens/<SHA-256>.png`, `trees/<seq>.json`,
  `exec/<job>.cast` or `video-<n>.mp4`, is left out of the trajectory and the export, with a problem; the next
  `osmatesd` ends a cast only as `exec/<job>.cast` of its own job and a video only under such a name; and the
  store reads, measures and appends only a plain file, without a link at its name and without waiting on a
  pipe.

- Points 14 to 16 are amended by
  [ADR-0107](0107-agent-window-and-machine-access-settings.md):
  a trajectory reads only its recording's span of the trail, unfiltered; the app lists, shows and exports
  recordings in the Agents window; the recording setting moves to a machine's Agents pane, whose Show
  Recordings opens them. `MachineSettingsUITests.testRecordingPane` in the evidence is now `testAgentsPane`.

- Points 5, 10 and 13 are amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): a
  recording's `frame` is the frame id, a screen is taken while the frame id is not the last kept screen's, and
  a video takes a frame when the frame id changes.

- Point 6 is amended by
  [ADR-0142](0142-bounded-accessibility-reads-and-incremental-updates.md): a recording
  keeps the tree of a read in its mode, and none for a read with `since`, whose agent received changes, not a
  tree.

- Point 1 is amended by [ADR-0143](0143-agent-commands-share-mcp-sessions.md):
  a session of `osmates agent` commands, keyed by the client's process, is an agent's session and is recorded
  as one; its recordings close when that process exits.

- Point 1 is amended by
  [ADR-0150](0150-local-mcp-over-authenticated-http.md) on 2026-11-04: a
  recording belongs to an agent session, a process's or one of `osmates-remoted`'s.

- The app's part is amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): recordings are listed, shown and exported in the library's Recordings, not an Agents window, a
  recording pushed on a `NavigationStack` with Screen, Video and Output; its trees and requests are in Export…
  and `osmates recordings export`
  ([ADR-0107](0107-agent-window-and-machine-access-settings.md)
  point 10).
- On 2026-11-10 [ADR-0155](0155-library-window-and-shared-engine.md) point 17's amendment brings the step's Tree and Details back to the app: the
  tree as an outline, read as a capture lets through, and each request with its outcome.

- Points 15 and 16 are amended by [ADR-0164](0164-free-pro-and-team-editions.md): `recordings export`, `recordings show --json` and Export… need OSMates Pro;
  the viewer, `recordings list` and the text of `recordings show` stay in every edition.

- Point 17 is amended on 2026-11-10, as built. The egress log's `seq` starts again with each run and its policy lines
  have none, so a copy goes by file and offset:
  - A recording copies its machine's egress log from where the log ended as the call that opened it began, through its
    close: at the end of each of the session's requests and of each job it started, and at the close, one copy after
    another and off the request's way. A copy follows the file it stopped in by device and inode through the log's
    renames, as log shippers do; a file that rotated away first is a `missed` line.
  - Each line that reads as a record of the machine goes into `egress.jsonl` as the log writes it, with the guest's
    names, methods and targets capped as the filter caps them; other lines are counted and left out. A recording keeps
    64 MiB of them; past that, one `capped` line with budget `egress`. Low room leaves the lines in the log for the next
    copy; a write that fails is a `missed` line and ends the copies.
  - An `egress` index line gives the copy's request (`seq`), its first line's number and how many lines, and the file's
    size and SHA-256 after it, which the export checks. The next `osmatesd` measures a file whose size a crash left other
    than its last copy's.
  - The open line's machine names its network access. The export's root `extra.osmates.egress` gives what the log
    keeps (`traffic` for allowlist and blocked; `partial` for open on the engine, which logs only refusals to the
    Mac's loopback and the credential proxy's requests; `unseen` for open on Virtualization.framework, whose own
    attachment OSMates never sees), the file and its lines. Each agent step's `extra.osmates.egress` gives its
    lines' ranges. A machine whose log keeps none of its traffic says so instead of showing an empty file.
  - `egress.jsonl` is the guest's data, as casts and trees are: the trajectory names the file and its ranges and
    quotes none of it.
  - The lines are the machine's: what the person or another session did on it while the recording was open is in them
    too. A step's lines are those the log had at its end, so a flow the worker logs after it goes to the next copy.

- Points 2, 6, 8 and 13 are amended by [ADR-0203](0203-agent-trajectories-for-training.md) (2026-11-13): the setting
  gains `trajectory`, which the person chooses and a trajectory run's clones have. At it, a recording keeps every
  input the agent sent, keys and typed or pasted text included, as the worker timed it on the video's clock, in
  `inputs-<n>.jsonl` beside `video-<n>.mp4` with an `inputs` index line, and reads a tree after each step's after
  screen, as `trees/<seq>.json`. A `videoEnd` line gives the first frame's time as `began`.

- Point 13 is amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s amendment of 2026-11-14: on the engine, a
  video keeps the guest's mode while its GPU shows up to 8184 a side, `DisplaySpec.engineLargest`'s, where it stopped
  at 4088 x 4095, so a Windows 5K display of [ADR-0206](0206-retina-and-hdr-displays-for-windows.md) records whole;
  past its 16,777,216 pixels the video keeps the shape at that many, in even sides.

Tests: `MachineSettingsUITests.testRecordingPane`, `AsciicastTests`, `AsciicastTests.filtersBothStreamsAsOne`, `AsciicastTests.leavesOutWhatATerminalTakesAsAString`, `AsciicastTests.dropsAnESCBeforeACharacterBeyondASCII`, `AsciicastTests.keepsATitleByItsNumbersValue`, `TrajectoryBuilderTests`, `TrajectoryBuilderTests.matchesTheGoldenATIF16Document`, `TrajectoryBuilderTests.showsTheNewestScreenForALeaseOrResumeWithoutItsOwn`, `RecordingLimitsTests`, `RecordingIndexTests`, `RecordingIDTests`, `AuditTrailTests`, `AuditTrailTests.returnsTheCallsSeqInItsTicket`, `AuditTrailTests.writesRecordingRecordsInOrder`, `AuditTrailTests.anchorsRecordingsClosedAtExit`, `AuditDetailTests.namesTheRecordingSetting`, `MachineSettingChangeTests.recordingAppliesAtAnyTime`, `MachinePresetTests.agentSandboxRecords`, `MachineConfigurationTests.writesRecordingOnlyOnceSet`, `MachineLibraryTests.aCloneKeepsItsSourcesRecording`, `AgentGateTests.anAgentsCloneOfARecordedMachineIsRecorded`, `SessionRecorderTests`, `SessionRecorderTests.opensNothingForASessionThatEnded`, `SessionRecorderTests.opensOneRecordingWhenTwoKeepsMeetARoll`, `SessionRecorderTests.listsNoCastWithoutItsHeader`, `SessionRecorderTests.writesNoMediaBelowTheFreeRoomAndSaysSoOnce`, `SessionRecorderTests.capsScreensAndTreesButNotOutput`, `SessionRecorderTests.boundsTheLeaseScreenToTheCaptureLimit`, `SessionRecorderTests.opensWithoutAScreenOnAMachineThatShowsNone`, `SessionRecorderTests.keepsNoScreenTakenAsThePersonTookTheMachine`, `SessionRecorderTests.endsACastWithHowItsJobEnded`, `SessionRecorderTests.closesATornIndexOnce`, `SessionRecorderTests.prunesEveryIntervalWithoutAClose`, `SessionRecorderTests.prunesAtEachClose`, `RecordingReaderTests`, `RecordingTrajectoryTests`, `RecordingTrajectoryTests.keepsACallWithoutAResultApartFromProblems`, `RecordingExportWriterTests`, `JobQueueTests.handsARecordedJobsOutputAndEndWithItsJobAndTicket`, `VirtualMachineSupervisorRecordingTests`, `DaemonListenerAuditTests`, `DaemonListenerAuditTests.asksTheRecorderBeforeAndAfterAnAgentsMachineRequest`, `DaemonListenerAuditTests.refusesRecordingsToAnAgentAndRecordsTheRefusal`, `DaemonRequestRecordingTests`, `DaemonRequestAuditTests`, `FileRecordingStoreTests`, `FileRecordingStoreTests.endsATornLineBeforeTheNext`, `MachineSettingsModelTests.changesTheRecordingSetting`, `WindowsSuitePlanTests`, `IntegrationTests.Recording.keepsRecordingsAwayFromAgents`, `IntegrationTests.Recording`, `HEVCVideoWriterRulesTests`, `HEVCVideoWriterRulesTests.refusesWithoutTheHardwareEncoder`, `HEVCVideoWriterRulesTests.findsTheHardwareHEVCEncoder`, `HEVCVideoWriterRulesTests.scalesTheBitRateByPixelsFrom1080p`, `HEVCVideoWriterRulesTests.fitsAnotherShapeInTheMiddle`, `HEVCVideoWriterTests`, `HEVCVideoWriterTests.writesAPlayableHEVCFile`, `HEVCVideoWriterTests.makesAFileOnlyItsOwnerReads`, `HEVCVideoWriterTests.takesNoFrameOutOfOrder`, `HEVCVideoWriterTests.evensOddSizes`, `HEVCVideoWriterTests.keysEachFragmentWithoutReorderingInSRGB`, `HEVCVideoWriterTests.scalesALaterSizeIntoTheFirst`, `HEVCVideoWriterTests.keepsWhatWasWrittenBeforeAFragmentWhenNotFinished`, `HEVCVideoWriterTests.lastsUntilTheEndOfTheLastTimeItTookFrames`, `HEVCVideoWriterTests.endsByItselfAtItsBudget`, `HEVCVideoWriterTests.stopsWithinItsBudgetWhileItWrites`, `HEVCVideoWriterTests.leavesNoFileWithoutAFrame`, `DisplayVideoTests`, `DisplayVideoTests.looksAtMostFiveTimesASecond`, `DisplayVideoTests.takesTheScreenAtEachResume`, `DisplayVideoTests.looksOnlyWhileNotHeld`, `DisplayVideoTests.takesAFrameOnlyOnANewFrameNumber`, `DisplayVideoTests.endsByItselfAtItsBudget`, `DisplayVideoTests.finishesOnce`, `DisplayStreamTests`, `DisplayStreamTests.aVideoCapturesAWindowNotOnScreenAtItsOwnPace`, `DisplayStreamTests.aVideoTakesNoCaptureWhileTheStreamDraws`, `DisplayStreamTests.aVideoKeepsTheStream`, `MachineDisplayTests.sizesAVideoByWhatShows`, `VirtualMachineRunnerTests`, `VirtualMachineRunnerTests.appendsOnlyWhileTheSessionsLeaseIsActive`, `VirtualMachineRunnerTests.holdsFromThePersonsTouch`, `VirtualMachineRunnerTests.holdsBetweenLeases`, `VirtualMachineRunnerTests.finishesAtTheMachinesStopBeforeOsmatesdHearsOfIt`, `VirtualMachineRunnerTests.finishesWhenOsmatesdsSessionEnds`, `VirtualMachineRunnerTests.stopsAtItsBudget`, `VirtualMachineRunnerTests.endsOnAVolumeWithoutRoom`, `VirtualMachineRunnerTests.keepsOneVideoASession`, `VirtualMachineRunnerTests.passesOnTheWritersRefusal`, `VirtualMachineRunnerTests.aStopWaitsForTheStartUnderWay`, `VirtualMachineRunnerTests.endsAVideoThatStartedAsTheMachineStopped`, `VirtualMachineRunnerTests.reportsTheStopWithoutWaitingForAWriterThatNeverEnds`, `VirtualMachineRunnerTests.stopsTheVideoOsmatesdAsksFor`, `SessionRecorderTests.startsAndStopsTheVideoWithTheRecording`, `SessionRecorderTests.writesMissedWhenTheWorkerHasNoEncoder`, `SessionRecorderTests.triesAgainAfterAStartThatFailed`, `SessionRecorderTests.namesAVideoTheWorkerStartedAfterTheDeadline`, `SessionRecorderTests.startsTheVideoWhenTheMachineStartsRunning`, `SessionRecorderTests.endsTheVideoWithTheMachineAndStartsTheNextWhenItRunsAgain`, `SessionRecorderTests.keepsTheFilesDigestWhenTheWorkerEndedWithItsMachine`, `SessionRecorderTests.startsWithWhatIsLeftOfTheBudget`, `SessionRecorderTests.writesTheEncodersProblemForAFailedVideo`, `SessionRecorderTests.saysOnceThatVideosEndedForRoom`, `SessionRecorderTests.closesAfterTheStopUnderWay`, `SessionRecorderTests.closesEverythingBeforeTheTrailDoes`, `SessionRecorderTests.startsAndStopsTheVideoWhenTheSettingChanges`, `SessionRecorderTests.endsEveryVideoBeforeTheTrailCloses`, `SessionRecorderTests.closesAnOrphansVideoAtStart`, `SessionRecorderTests.takesNoVideoOnAMachineRecordedWithout`, `VirtualMachineSupervisorRecordingTests.forwardsARecordingsVideoToTheWorker`, `RecordingIndexTests.namesEachVideoThatLeftAFile`, `RecordingTrajectoryTests.exportsTheVideosThatHaveAFile`, `TrajectoryBuilderTests.namesTheVideosThatHaveAFile`, `TrajectoryBuilderTests.mentionsAVideoOnlyWhenThereIsOne`, `MessageEnvelopeTests.roundTripsARecordingsVideo`, `FileRecordingStoreTests.measuresAVideoTheWorkerWrote`, `VirtualMachineToolboxRecordingTests.vmInfoSaysWhatTheMachineRecords`, `IntegrationTests.Recording.recordsVideoWithoutAWindow`, `IntegrationTests.Recording.measuresTheWorkerWithVideoWithoutAWindow`, `recordsTheSessionsVideo`, `EgressLogCopyTests`, `SessionRecorderEgressTests`, `SessionRecorderEgressTests.startsWhereTheLogEndedAsTheOpeningCallBegan`, `SessionRecorderEgressTests.saysWhenTheLogRotatedAwayLinesItHadNotCopied`, `SessionRecorderEgressTests.measuresTheEgressLogOfARecordingACrashLeftOpen`, `FileEgressLogTests.followsItsFileThroughRotations`, `FileEgressLogTests.saysWhenItsFileRotatedAway`, `FileEgressLogTests.leavesALineTheWriterHasYetToEnd`, `RecordingIndexTests.namesTheEgressLogByItsLastCopy`, `RecordingIndexTests.saysWhatAMachinesEgressLogKeeps`, `TrajectoryBuilderTests.namesEachStepsEgressLinesAndTheFile`, `TrajectoryBuilderTests.saysWhatAMachineWithoutEgressLinesLogs`, `RecordingTrajectoryTests.exportsTheEgressLogAndEachStepsLines`, `IntegrationTests.Recording.copiesTheMachinesEgressLog`, `IntegrationTests.Recording.saysAMachineOnTheFrameworksNATKeepsNoEgressLog`, `recordsTheSessionsEgressLog`.
