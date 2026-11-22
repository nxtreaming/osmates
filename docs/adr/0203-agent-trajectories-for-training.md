---
status: proposed
date: 2026-11-13
---

# ADR-0203: An agent's task runs on throwaway clones as trajectory entries: ATIF steps, inputs timed on the video, a manifest with checksums

- Builds on [ADR-0101](0101-recording-and-exporting-agent-sessions.md) for recordings and their ATIF export,
  [ADR-0033](0033-clones-and-runs.md) and [ADR-0185](0185-test-matrix-with-junit-reports.md) for throwaway clones and
  how many run at once, [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for what an agent's client may do,
  [ADR-0143](0143-agent-commands-share-mcp-sessions.md) for agent sessions and
  [ADR-0164](0164-free-pro-and-team-editions.md) for the edition.

## Context

- Teams that train or evaluate computer-use agents need the same task attempted many times from one clean machine,
  each attempt with the screen as a video, every input with its time and place on the screen, the accessibility tree
  at each step, the agent's tool calls with their results, the task's text and whether it passed.
- A recording (ADR-0101) keeps one agent session on one machine: the agent's screenshots and trees, a screen after each
  step, program output, video at `video`, and the pointer's points. It keeps no key and no text, and reads no tree of
  its own. Its export is ATIF v1.6.
- Public formats, read for this decision:
  - [ATIF](https://github.com/harbor-framework/harbor/blob/main/rfcs/0001-trajectory-format.md), the Agent
    Trajectory Interchange Format of Harbor: a document of steps with `source` `system`, `user` or `agent`, tool
    calls, observations and images as files since v1.6. A person's instruction is a `user` step. It has no field for a
    task's outcome; Harbor keeps rewards in its own result file.
  - [OSWorld](https://github.com/xlang-ai/OSWorld): a task config with `id`, `instruction`, `snapshot` (the machine it
    starts from) and an `evaluator`; each run's folder has `traj.jsonl` (`step_num`, `action_timestamp`, `action`,
    `screenshot_file`), `recording.mp4` and `result.txt` with the evaluator's score from 0 to 1
    (`lib_run_single.py`). Observations are a screenshot and the accessibility tree.
  - [AgentNet](https://huggingface.co/datasets/xlangai/AgentNet) of OpenCUA, MIT: a task has `task_id`, `instruction`
    and `task_completed`, and `traj` steps with a screenshot and PyAutoGUI code at screen coordinates from 0 to 1. Its
    tool records the screen, mouse and keyboard and accessibility trees, then cuts them into steps.
- Frames of a recording's video are timed by the worker's clock as the worker takes them, from the first frame, at
  most 5 a second (ADR-0101 point 13). An agent's actions go to the machine one at a time in the worker, each after
  the window showed its pointer at the target (ADR-0085), so osmatesd's time of a request is not when its input went.
- A request osmatesd serves for an agent has its trail record's `seq` while it is served (ADR-0098).
- A clone the person makes gives agents nothing on it: a client holds what the person granted it on that machine, or
  what making the machine gave it (ADR-0077 point 4). Throwaway clones of a run are new machines each time.
- Free has two machines at once; Virtualization.framework two macOS machines; the test matrix counts the Mac's memory
  less 4 GiB and the machines that run (ADR-0185 point 4).

## Decision

1. **The trajectory level.** `RecordingSetting` gains `trajectory`: everything `video` keeps, and every input the
   agent sent, with its keys and text, timed on the video, and a tree after each step that changed the screen.
   `osmates vm set --record trajectory` and the Agents pane's Trajectory set it on any machine; a run's clones have it.
   Typed and pasted text is in the recording at this level only, which the person chose; the trail still keeps counts.
2. **Inputs on the video's clock.** osmatesd sends each request to the worker with its trail record's `seq`. With
   `VideoLimits.keepsInputs`, the worker notes each agent action of the video's session as it sends it to the machine,
   from just before to just after, on the clock that times the frames, with the action as the agent sent it
   (`TrajectoryInput`: action, key, modifiers, text, point, button, count, scroll, a drag's path) and that `seq`. At the
   video's end its summary gives each as `TimedInput`: seconds from the first frame to the millisecond, start and end,
   and the Mac's time of its start; and the first frame's time as `began`. At most 100,000 a video; the rest are
   counted. osmatesd writes them as `inputs-<n>.jsonl` beside `video-<n>.mp4`, a line each, within the screens'
   budget, with an `inputs` index line naming the video, the count, the bytes and the SHA-256. The export of a
   recording copies it to `inputs/`.
3. **Trees at each step.** At the trajectory level, the after screen of a step (ADR-0101 point 5) is followed by a read
   of every window front to back, as `screen_elements` reads with scope `screen` and its default limits, full mode,
   kept as `trees/<seq>.json` of that step: the desktop's tree, as OSWorld observes it, not only the focused window's.
   A read that fails is a `missed` line. The next screen-changing request waits for both at most the capture limit.
   Linux reads AT-SPI, Windows UI Automation and macOS AX through the guest agent, as the element tools do.
4. **The entry format, `OSMates-trajectory-v1`.** One folder for one attempt at a task on one machine:
   - `trajectory.json`: the session's ATIF v1.6 document as `recordings export` writes it, with the task's text as a
     `user` step after the opening, where ATIF puts a person's instruction, and each agent step's lines of
     `events.jsonl` under `extra.osmates.events`. ATIF because the recording's export is ATIF already, it has tool
     calls, results and images as files, and agent toolkits read it.
   - `events.jsonl`: an input a line in the Mac's time order: `start` and `end` in seconds on `video`'s timeline,
     `time`, `step` and `seq`, and `input`. Coordinates are the display's pixels, which entry.json gives the size of,
     so AgentNet's 0 to 1 coordinates are a division away and nothing is rounded. The vocabulary is OSMates' input
     actions, which map onto PyAutoGUI's and OSWorld's, paste aside.
   - `entry.json`: `schemaVersion`, `id`, `task` (OSWorld's `id`, `instruction` and, as `machine`, its `snapshot`),
     `outcome` (`passed`, `failed`, `error` or `cancelled`; `score` 1 or 0 as OSWorld's result.txt, none otherwise;
     what judged it and its exit), the recording, session, machine, videos with their `began`, the agent's program and
     exit, times, `problems`, and every other file of the folder with its bytes and SHA-256.
   - The recording's `images/`, `trees/`, `casts/`, `video/` and `egress.jsonl`, and `agent/stdout.txt` and
     `agent/stderr.txt` of the agent's program.
   - The schemas of entry.json, an events line and an export's manifest are in docs/reference as files
     `trajectory-entry`, `trajectory-events` and `trajectory-manifest`. A change of shape is a new version; a reader
     refuses another.
5. **`osmates trajectory run <machine> --task <text> [--task-id] [--count] [--check <script>] [--parallel]
   [--timeout] [--to] [--json] -- <program> [<arguments>]`**, the person's command; MCP has no tool for it.
   `TrajectoryBatch`, a use case in Application, plans and runs it from the command line through
   `TrajectoryMachines`, `AgentPrograms` and `TrajectoryEntryWriting`, so osmatesd gains no job kind:
   - each clone is `<prefix>-<n>`, an ephemeral clone without shares, clipboard, sound or disc, whose owner is the run's
     process, recorded at the trajectory level, started with `queue` until its guest agent answers;
   - the program runs on the Mac in the current folder, its own process group, with `OSMATES_MACHINE`,
     `OSMATES_TASK`, `OSMATES_TASK_ID`, `OSMATES_TRAJECTORY_INDEX` and `OSMATES_TRAJECTORY_FOLDER` beside the Mac's
     environment, its output into the entry, within `--timeout` (30 minutes), then SIGTERM to the group and SIGKILL
     2 seconds later;
   - `--check` runs in the clone after the program, on standard input of `/bin/sh -s` or Windows PowerShell, as the
     guest's administrator, within 10 minutes: its exit 0 passes the task. Without it, the program's exit 0 does;
   - as many clones run at once as the test matrix's `MatrixLimits` admits: `--parallel`, two macOS machines, the
     Mac's memory less 4 GiB and what ran when the run began; at least one;
   - after the check, a failure or a cancel, the clone is deleted, in a task the run's cancel does not reach; once its
     recordings closed, each becomes an entry, the first in the clone's folder with the program's output, another
     session's in `<clone>-<n>`. A run killed outright leaves its clones to osmatesd, which stops and deletes them as
     their owner ended.
   - The folder is new or empty, `./trajectories-<date>-<time>` by default, with `run.json`. The command exits 0 when
     every clone gave an entry and was deleted, whatever the tasks' outcomes, 1 otherwise, 130 after Control-C.
   - `osmates trajectory capture <recording> --task <text> --outcome <outcome> [--task-id] [--to] [--json]` writes
     one recording as an entry, for a session the person recorded at any level; below the trajectory level it has no
     events.
6. **Access on a run's clone.** `CloneRequest.sharesSourceAccess`, the person's only (`AgentGate` clears it), makes the
   clone lend every client what it holds on the source, as it holds it now, the way an agent's clone lends its maker
   its access to the source (ADR-0077 point 4). The person allows the agent's program on the source once; no sheet
   asks for each clone. A clone has no shares and its clipboard off, so it gives no path to the Mac the source gives.
7. **`osmates trajectory export <folder>... [--to] [--outcome] [--json]`** packs entries, or folders of entries such as
   a run's, into a new or empty folder: each file entry.json lists, copied and checked against its bytes and SHA-256,
   `manifest.json` (`OSMates-trajectory-set-v1`: each entry's path, id, task, outcome, steps, events, files, bytes and
   its entry.json's SHA-256), and `SHA256SUMS` of every file, which `shasum -a 256 -c` reads. An entry that does not
   match, or names a path outside its folder, is left out with why, and the command exits 1. `--outcome passed` keeps
   only passed attempts.
8. **Privacy.** Entries hold the guest's screen and the text the agent typed. They are written only where the person
   points the command, stay on the Mac, and nothing in OSMates uploads them; the recordings behind them keep their 14
   days and stay out of backups (ADR-0101 point 9).
9. **Edition.** `EditionFeature.trajectories` is Pro: `TrajectoryBatch.plan`, `TrajectoryCapture.capture` and
   `TrajectoryExport.export` ask `EditionSource.require(.trajectories, .add)` before they write anything; a beta build
   has it.

## Consequences

- One command collects N attempts at a task, each with the steps, screens, video, inputs and trees a training or
  evaluation pipeline reads, and one more packs them with checksums.
- An input's time is when the worker sent it, on the clock of the frames, so an input and the frames around it line up
  to the millisecond; what the input changed shows from the next frame on, up to 200 ms later at 5 frames a second.
- A step at the trajectory level costs a tree read in the guest, seconds on a large Windows window, and the next
  screen-changing request may wait for it up to the capture limit. The read takes room in the guest's element refs
  and the worker's kept reads, so an agent's old refs go sooner.
- A Mac without the hardware HEVC encoder records no video, so no timed inputs: the entry says so.
- A script under the run, as a shell script that calls `osmates agent`, has the run's `osmates` as its client
  (ADR-0143 point 6), which the person allows on the source as any other.
- The agent's program runs as the person, as anything they start does; the run gives it no right it lacks.

## Alternatives

- **AgentNet's format as the entry.** Its steps are cut by annotators with model-written thoughts; the raw stream its
  tool records is not published as a format.
- **OSWorld's `traj.jsonl`.** Its action is the agent's own output, which osmatesd never sees; ATIF carries the tool
  calls OSMates does see.
- **osmatesd's time for inputs.** Off by the pointer's approach and the typing pace, hundreds of milliseconds.
- **A recording that keeps text at every level.** Recordings of ordinary sessions keep no typed text (ADR-0101 point
  8); the person chooses this level.
- **Grants for each clone.** A sheet per clone, or a client the run cannot name before the agent's first call.
- **A run job in osmatesd.** The agent is a program of the person's on the Mac; osmatesd starts none.

## Amendments

- Point 5's deletion is amended on 2026-11-22: the run stops its clone, and osmatesd deletes an ephemeral clone once
  it stopped, so the run's own delete can meet that one and be refused with `machineBeingDeleted`. The delete, which
  a GitLab job's stages share ([ADR-0184](0184-ci-jobs-in-throwaway-clones.md)), then reads the library every half
  second and counts the clone deleted once it is gone there, within its stop's bound of 200 seconds; one still listed
  after that fails the delete with an error that says so. A guest check had reported two such clones as stayed
  although they went.

Tests: `TrajectoryEntryTests`, `TrajectorySchemaTests`, `TrajectoryBatchTests`, `TrajectoryExportTests`,
`TrajectoryCaptureTests`, `HostAgentProgramsTests`, `VirtualMachineRunnerTests.notesEachInputOfTheSessionOnItsVideo`,
`VirtualMachineRunnerTests.notesNothingOnAVideoThatKeepsNoInputs`, `RecordingIndexTests.roundTripsEveryLineType`,
`SessionRecorderTests.asksTheWorkerToTimeInputsOnATrajectorysVideo`,
`SessionRecorderTests.keepsTheInputsTheWorkerTimedBesideTheirVideo`,
`SessionRecorderTests.readsATreeOfTheScreenAfterAStepThatChangedIt`, `AgentAccessTests.aRunsCloneLendsTheSourcesAccess`,
`EditionTests.proAddsTheDecidedFeaturesOnly`, `TestMatrixPlanTests.countsClonesOfOneMachineThatRunAtOnce`,
`VirtualMachineSupervisorTests.aJobsDeleteOfACloneOsmatesdIsDeletingEndsOnceItIsGone`,
`VirtualMachineSupervisorTests.aJobsDeleteSaysWhenACloneOsmatesdIsDeletingStays`.
