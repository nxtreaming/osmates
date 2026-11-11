---
status: accepted
date: 2026-10-08
---

# ADR-0031: Long operations run as jobs in osmatesd

## Context

An MCP client gives a tool call a fixed time, and the model sees nothing until it ends. Creating a macOS machine
takes minutes, Windows twenty, and a build in a guest as long as it takes. The tools held the call until the work
was done, so clients timed out, and a program stopped being reachable when its call ended.

## Decision

1. **Jobs.** `JobQueue` in `osmatesd` runs a `JobRequest` as a job: create, clone, delete, start (up to a readiness),
   snapshot, revert, execute, run in a throwaway clone, transfer. A job has an id (`job-` and 12 hex digits), a
   summary without secrets, a state (running, succeeded, failed, cancelled), progress (a message and a fraction
   when known), a result and a failure. Ids are made by the daemon and work from any client.
2. **Output.** What a job's program writes goes to `JobOutputStore`, files under `~/Library/Caches/OSMates/Jobs`,
   and is read at any offset while it runs and after. The daemon empties the directory when it starts.
3. **Waits.** Nothing waits longer than 30 seconds. `job(_:waiting:)` and `jobOutput` take a wait of at most that.
   An MCP tool waits `wait_seconds` (default 20, at most 30), then answers with the job's id and how to follow it.
   `job_status`, `job_output` and `job_cancel` do the rest. A tool checks `wait_seconds`, also where it waits for
   nothing (a client that takes tasks, `background`, a snapshot without memory), with its other arguments before it
   starts the job, so a refused call starts nothing.
4. **Cancelling.** Cancelling a job cancels its task. A program is killed, its streams end, and what it wrote is
   kept. A transfer's `tar` is killed. A chunked copy stops at the next chunk.
5. **Input.** Nobody can feed a job later. A program that reads its input gets what the request carried and then
   the end of input.
6. **Progress.** `notifications/progress` goes out only for a request that carries a `progressToken`, and never
   after its response.
7. **Tasks.** A client that takes tasks gets one instead of a job after 2 seconds: the tasks extension in the
   2026-07-28 era, `params.task` in 2025-11-25. `tasks/get`, `tasks/result`, `tasks/cancel` and `tasks/list` read
   the same job; the task's id is the job's.
8. **CLI.** `vm create`, `vm start --wait`, `vm copy` and `osmates run` start jobs and follow them, asking for the
   job each second and printing each new progress line once; `vm exec --detach` starts one and returns.
   `osmates job list`, `status`, `output` and `cancel` work on any job.
9. **Lifetime.** Jobs live in the daemon's memory for an hour after they end. A daemon that restarts forgets
   them; the machines they worked on keep running (ADR-0010).

## Consequences

- No call blocks a client longer than 30 seconds unless it asks to.
- A background program keeps running after its call, and its output stays readable for an hour.
- A daemon restart loses the handle of a running job. Its program runs on in the guest until the agent forgets it
  (ADR-0032).
- Job output takes disk space until the job is forgotten.

## Amendments

- Points 1 and 8 are amended by [ADR-0045](0045-clipboard.md): clipboard transfers run as jobs, and the clipboard commands
  start them.
- Points 1 and 9 are amended by [ADR-0047](0047-library-window-and-machine-creator.md): a resume is a job of its own, and a creation's progress is its
  step; a creation outlives its job, and a restarted daemon resumes downloads as jobs.
- Point 1 is amended by [ADR-0060](0060-stops-wait-for-windows-servicing.md) : a delete is a job, since the deletion of a machine that is stopping
  waits for that stop, up to 2 minutes and 50 seconds and the forced stop after them.
- The first consequence is amended by [ADR-0066](0066-keys-at-a-measured-pace.md): on the engine a typing call can block its client up to
  its keyboard budget, 39.5 s at most, for a guest slow to take keys.
- Point 4 is amended by [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): a job follows its program through a silent agent, and only a cancel
  kills it.
- Point 1 is amended by [ADR-0077](0077-agent-permissions-approvals-and-leases.md): an agent's session reads the jobs of machines it observes and cancels
  only its own.
- [ADR-0031](0031-long-operations-run-as-jobs.md): Point 3 was amended on 2026-10-27: previously, `vm_grow_disk` with `wait_seconds` 60 grew the
  disk, then refused the wait, and its caller never learnt the job's id: a tool checks `wait_seconds` with its
  other arguments before it starts anything.
- Point 1 is amended by [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): a job's end is recorded in the audit trail with the call that started
  it.
- Point 2 is amended by [ADR-0101](0101-recording-and-exporting-agent-sessions.md): a recorded program's output also goes to its session's recording, at
  most 64 MiB a program.
- [ADR-0102](0102-guest-content-is-marked-and-bounded.md) adds to point 2: a finished program's result shows 16 KiB of each stream, `job_output` reads
  at most 32 KiB a call in whole characters, and a job's error and progress keep the guest's words a piece
  apart.
- Amended by [ADR-0104](0104-shared-errors-and-recovery-actions.md): a job's failure is an explanation with its case, words and actions, and a start
  job may wait for a macOS machine to stop, its time to start counting from its launch.
- Point 8 is amended by [ADR-0130](0130-api-versioning-and-published-json-schemas.md): a followed job that is cancelled ends the command with `jobCancelled`,
  130 when the command's own Control-C cancelled it, else 1, or 125 from `osmates run`.
- [ADR-0031](0031-long-operations-run-as-jobs.md): Point 8 is amended on 2026-11-02: previously, `vm start --install-drivers --wait agent` never printed "Installing Windows
  drivers ...": the command line asked for the job with a 30-second wait, which returns only at the job's
  end or the wait's, so a step shorter than that never showed. A command that follows a job now asks each
  second, as MCP's tools and the app do, and prints each new progress line once; `job(_:waiting:)` is unchanged.
- Points 5 and 7 are amended on 2026-11-11: the tasks extension's `tasks/update` of a known task gets the empty
  acknowledgement, and its `inputResponses` are ignored, since no task asks for input and so no key is outstanding;
  an unknown task is still -32602. Before, it was -32602 "The task asks for no input." The 2026-07-28 task methods
  are `tasks/get`, `tasks/update` and `tasks/cancel`, and 2025-11-25's `tasks/get`, `tasks/cancel`, `tasks/result`
  and `tasks/list`; each era answers a task method of the other with -32601.

Tests: `JobQueueTests`, `MCPProtocolTests.acknowledgesATaskUpdateAndIgnoresResponsesToNothingAsked`, `MCPEndpointTests.the2025_11_25TaskListIsNotFoundIn2026_07_28`, `CommandLineJobFollowerTests`, `MCPServerTests`, `VirtualMachineToolboxTests`, `refusesAWaitPastThirtySecondsBeforeTheProgramStarts`, `VirtualMachineToolboxDiskTests`, `refusesAWaitPastThirtySecondsBeforeTheJob`, `VirtualMachineToolboxSnapshotTests`, `refusesAWaitPastThirtySecondsBeforeTheSnapshot`, `refusesASnapshotNameBeforeTheJob`, `VirtualMachineToolboxCreationTests`, `vmCreateRefusesTheRequestBeforeTheJob`, `MCPApprovalTests`, `refusesArgumentsBeforeAskingThePerson`, `refusesGuestArgumentsBeforeAskingThePerson`, `IntegrationTests.AgentCore`, `runsAndCancelsBackgroundJobs`, `anMCPSessionOutlivesRevertsAndDaemonRestarts`.
