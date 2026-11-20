---
status: proposed
date: 2026-11-02
---

# ADR-0149: A running machine's worker keeps to a memory budget, and OSMates says when it passes it

## Context

- A running machine has one worker, new at each start ([ADR-0005](0005-process-model.md)). On the engine the worker
  holds the guest's memory, from `hv_vm_allocate`, which its `phys_footprint` counts once (ADR-0097). A
  Virtualization.framework machine's memory and devices live in the framework's
  `com.apple.Virtualization.VirtualMachine`, one process per machine, which ends with the worker. Either worker holds
  the window, the display, screenshots, video, the agent's channel, the clipboard and the shares; a Windows worker on
  the engine also holds Vision for its stops. Agents' OCR runs in `osmates mcp`, not in the worker.
- `phys_footprint` is the kernel's ledger that Activity Monitor, `top` and `footprint(1)` show: anonymous memory,
  compressed and swapped pages at their full size, IOKit mappings, nonvolatile purgeable memory and page tables
  (XNU's `osfmk/kern/task.c`), not clean file-backed pages. `footprint(1)`: macOS uses it "as a measure of a process's
  contribution to system memory pressure". The resident size falls when the Mac compresses or swaps, so a leak hides
  under pressure.
- A process reads its own footprint with `task_info(mach_task_self_, TASK_VM_INFO)`: `phys_footprint` from revision 1
  and `ledger_phys_footprint_peak`, the ledger's lifetime maximum, from revision 3 (`mach/task_info.h`). Apple's
  reference lists `task_info` and `task_vm_info_data_t`, declarations only; the SDK's `os/proc.h` points to
  `task_info` for memory detail; Apple's DTS gives this call for the footprint (developer forums, thread 105088). XNU
  fills it from the ledger `proc_pid_rusage`'s `ri_phys_footprint` reads. Swift does not import the
  `TASK_VM_INFO_REV*_COUNT` macros, so the counts come from the struct's layout, as DTS's recipe does.
- Another process's footprint needs `proc_pid_rusage` from `libproc.h`, which calls itself "private interfaces ...
  subject to change in future releases"; DTS said in July 2026 that Apple may change them "without any warning or
  notice" and does not support them (thread 837541). `task_for_pid` is "so tightly restricted that it's only useful
  for development tools" (thread 769021). Virtualization.framework gives no process identifier, audit token or memory
  figure; its `label` only names the machine in some system services. The framework's process runs under launchd, so
  the parent `sysctl`'s `KERN_PROC` gives is 1. The tests find it by its open disk image with `lsof`.
- Measured on this Mac, Debug builds: an engine Linux with 4 GiB counted 0.95 GiB at boot and 4.03 GiB
  once its guest wrote its memory; an engine Windows clone with 8 GiB, its window open, at most 8,972,711,544 bytes in
  600 s of typing while recording video, 365 MiB above its memory, and 292 MiB with screenshots only; a
  Virtualization.framework Debian's worker without a window at most 80,413,800 bytes. These are sampled figures, not
  the ledger's peak, and nothing checked that the Windows guest had touched all its memory, so 365 MiB is a lower bound
  of OSMates' part. Nothing measured a Release build, the framework's process, or a macOS worker with its window.
- Nothing tells anyone that a machine takes more than it should: ADR-0097 shows no figure, and the night soak checks
  the guest, not the worker.

## Decision

1. **What is read.** Each worker reads its own `phys_footprint` and lifetime peak with `task_info` and
   `TASK_VM_INFO` (`SystemProcessMemory`, behind the port `ProcessMemory`): once its machine runs, from a start or a
   restore, then every 30 seconds on a suspending clock until the machine ends, paused included. A read that fails is
   skipped. OSMates reads no other process. If this use of `task_info` counts as a grey area of
   [ADR-0002](0002-public-apis-only.md), `SystemProcessMemoryTests` and `countsGuestMemoryOnce` are its canary and no
   figure is its fallback.
2. **The budget.** The worker takes it from its machine's spec (`MemoryBudget`, Domain):
   - on the engine, the machine's memory and 768 MiB: the guest touches no more than its memory, so a worker above
     the budget holds more than 768 MiB of OSMates' own;
   - on Virtualization.framework, 512 MiB, the worker's alone, whose guest memory is the framework's.

   An allowance is twice the largest footprint above the guest's memory measured on this Mac with the guest's memory
   all touched, rounded up to a whole 256 MiB, and at least 512 MiB: 365 MiB gives 768 MiB, 77 MiB gives 512 MiB.
   The engine and Virtualization.framework measurements apply the rule again, and a later change that measures more raises it the same way. A Debug worker
   takes its machine's allowance, in bytes, from its defaults key `TestMemoryAllowance`, a dictionary by machine
   identifier as `TestVolumeReserve` is, at each read, for testing; a key a crashed suite leaves behind touches
   no other machine. A release build has no such key.
3. **The check** (`MemoryWatch`). Three reads in a row above the budget make the worker record `memoryOverBudget`
   once; three in a row at or below the budget less 128 MiB, which stops at 0, record `memoryWithinBudget`, after
   which it can tell again. A spike shorter than a minute tells nothing. The peak is shown, not judged. A worker that
   rejoins a restarted osmatesd records `memoryOverBudget` again while it is over.
4. **Where it shows.**
   - `MachineInfo.memory`: the footprint, the peak, the budget with its allowance, the guest's memory and the engine,
     and whether the check told it is over. osmatesd asks the worker for it, for a running or paused machine, within
     the quick answer, as it asks for the activity; a worker that does not answer leaves it out.
   - `vm info` and `vm_info` print one line. Over the budget, the command line adds
     `To shut down <name>: osmates vm stop <name>` and MCP "To shut down <name>, call vm_stop ...".
   - The two events, which the audit trail and recordings leave out.
   - The library's detail, a Memory section after Activity for a running or paused machine: "In Use" on the engine,
     "OSMates' Process" on Virtualization.framework, each "<footprint> of <budget>", and over the budget a warning with
     the advice, which the toolbar's Shut Down follows. `vm list` and the menu bar show nothing.
   - A notification for a library machine, an agent's too, as the Mac's memory is the person's as the volume's room
     is: `memory-<id>` in thread `machine-<id>`, without a sound or a button, shown even with the machine's window in
     front, withdrawn when the machine comes back within its budget, leaves running or paused, or is deleted.
     Installations and machines from spec files show the line and the events only. The half hour of point 5 of
     ADR-0110 holds: an over within it waits for its end, as a hang does, and is told then with the read that passed
     the budget, unless the machine came back, left running or paused, or went meanwhile.
5. **Words.** Sizes as `ByteCountFormatStyle` writes them with `.memory`, the units Activity Monitor uses.
   - Engine: "Memory: 6.4 GB on the Mac, within its 6.75 GB budget; at most 6.5 GB since it started." Over:
     "Memory: 7.2 GB on the Mac, over its 6.75 GB budget (the guest's 6 GB and 768 MB for OSMates). Shut it down and
     start it again to give the memory back."
   - Virtualization.framework: "Memory: OSMates' process for it takes 84 MB, within its 512 MB budget;
     Virtualization.framework holds the guest's 4 GB in a process of its own, which Activity Monitor lists by the
     machine's name." Over: "Memory: OSMates' process for it takes 600 MB, over its 512 MB budget. Shut it down and
     start it again to give the memory back."
   - "over" and "within" follow the read: a read above the budget that the check has not told yet says "over",
     without the advice. A read back under the budget that the check still counts over, until point 3's three reads
     128 MiB under it, says "under its <budget> budget, which it passed", with the advice; the library says "It
     passed its budget."
   - Events: "it takes 7.2 GB of the Mac's memory, over its 6.75 GB budget" and "... back within its 6.75 GB
     budget"; on Virtualization.framework "OSMates' process for it takes ...".
   - The notification: "<name> Uses Too Much Memory", with the over line's sentences.

   A restart of the guest keeps its worker, so the words say to shut it down.
6. **No new failure.** A warning is no `ServiceError`: no `EncodedCase`, no sample. `VirtualMachineEvent.Kind` gains
   two cases, the worker's contract a request and a reply, and `make docs-reference` regenerates every schema that
   carries `MachineInfo` or the events: those of `vm info`, `vm set`, `vm events`, `vm_info`, `vm_events` and the
   `info` and `events` resources. No tool's description changes, so `tools/list` keeps its bytes.
7. **The soak.** After every boot's probe, the soak reads the clone's `vm info --json` memory. A cycle fails its
   `memory` check when the worker's lifetime peak is above its budget and was not at that worker's last reading, in
   whichever earlier cycle gave one, so one worker fails once; a read without a figure is noted. Each cycle records
   the worker, its footprint and its peak; each phase its largest peak and, for a restart phase, the growth of its
   first worker from its first boot's footprint to its last, which a recovery's new worker does not extend; the
   report and the record carry the budget. The 7-day soak reads the same way.

## Consequences

- A leak in OSMates' code in a worker shows about a minute after it passes the allowance, a minute and a half at most;
  on the engine, once the guest's touched memory and the leak together pass the budget.
- On the engine a leak can hide under memory the guest never touched; the soak's Windows guest touches nearly all of
  its memory, so the soak sees it.
- A Virtualization.framework machine's guest memory and Apple's device memory are not watched. Activity Monitor
  shows them by the machine's name.
- Spikes under a minute pass, but in the soak, which judges the peak.
- osmatesd asks each worker one more question for `vm info` and each refresh of the selected machine's detail,
  bounded by the quick answer as the activity is.
- More screens , a larger display or a new device in the worker may need a larger allowance, measured
  by the same rule.
- Until both sets of measurements are complete, a heavy session on a Release build or a macOS worker with its window may warn falsely: the
  allowances come from Debug measurements whose Windows guest may not have touched all its memory.

## Alternatives

- The resident size: it falls as the Mac compresses or swaps, which hides a leak under pressure.
- `proc_pid_rusage` or `footprint(1)` on the workers or on the framework's process, from osmatesd or the worker:
  libproc's interfaces are private by their header and unsupported by DTS, `footprint`'s JSON keys are not in its
  manual, and finding the framework's process by its open disk takes `proc_listpidspath` or `lsof`'s text. As a grey
  area its public fallback would be no figure, as now.
- Splitting an engine worker's footprint into the guest's touched pages (`mincore` over its memory) and the rest: it
  would catch a leak before the guest fills its memory, but adds a call into the engine for what the soak already
  sees; a later change may add it.
- The budget in the worker's assignment from osmatesd: the rule is a function of the spec the worker holds, and the test hook is the worker's own default.
- Pausing or stopping a machine over its budget: it ends the person's work over a warning.
- osmatesd polling every worker: the worker reads already and tells only changes.
- A budget setting per machine: one rule per engine, raised by measurement.
- Refusing a start when the budgets add up to more than the Mac has: another decision.

## Measurement method

Measure one guest at a time. A result that changes an allowance under point 2's rule changes its constant and the measurements recorded here.

- The engine: the Release build `make soak` makes; a clone of the Windows base at 8 GiB, signed in with the
  window at 2880 x 1800. The guest first writes every page of its free memory but 256 MiB and frees it. Then 10
  minutes of typing with a screenshot every 2 seconds, a snapshot with memory and its revert, 10 minutes recorded
  with video, a stop that waits on Windows, 20 restarts and 2 cold boots; every 30 seconds the worker's footprint and
  lifetime peak, and `vm info --json`'s memory. The engine's allowance stays 768 MiB if the largest footprint or peak
  above 8 GiB is at most 384 MiB, else it is twice that, rounded up to 256 MiB. A worker that grows more than 64 MiB
  from restart 1 to restart 20 leaks, which is its own fix, not a larger allowance.
- Virtualization.framework: a Debug build; a library Debian 13 machine with 4 GiB and no window,
  then a clone of the macOS base with 8 GiB and its window, 30 minutes each of typing with a screenshot every 2
  seconds and 10 minutes recorded with video; every 30 seconds the worker's footprint and peak, and the framework
  process's, which the probe finds by its open root disk. The worker's allowance stays 512 MiB if its largest
  footprint or peak is at most 256 MiB. It also records what the framework's process takes above the guest's memory,
  from which no budget follows.

## Measurements

Pending engine and Virtualization.framework measurements, `countsGuestMemoryOnce` and the short soak: each allowance's inputs, the largest footprint and
peak above the guest's memory per machine, the growth per restart, and the framework's process per machine.

## Amendments

- The 7-day soak uses [ADR-0118](0118-windows-overnight-soak-before-release.md)'s harness.
- Point 7 is amended on 2026-11-21 by [ADR-0211](0211-week-long-soak-of-one-machine.md): the 7-day soak is its own
  run of one clone, which reads `MachineInfo.memory` every 5 minutes, fails on any `memoryOverBudget`, and bounds the
  growth of its worker's footprint from the first day to the last at 64 MiB.
- This decision changes decision 7 of [ADR-0097](0097-guest-memory-counted-once.md): `vm info`, `vm_info`, the `info`
  resource and the library show the worker's footprint against its budget;
- This decision changes points 4, 6, 9 and 10 of
  [ADR-0110](0110-daemon-decides-app-delivers-notifications.md): a library machine over
  its memory budget, an agent's too, notifies as `memory-<id>` in its machine's thread, and always shows;
- This decision changes points 6 and 16 of [ADR-0118](0118-windows-overnight-soak-before-release.md): after every
  boot the soak reads the clone's memory, a worker whose peak passes its budget fails that cycle, and the report and
  the record carry footprints and the budget.

- The context is amended by
  [ADR-0086](0086-worker-enforces-network-egress-policy.md)
  (2026-11-04): a worker also holds its machine's egress filter, in every engine run and in a Virtualization.framework
  run that starts limited. Its state counts in the same budgets, which stay until measurements cover a filtered worker.
- Points 4 and 5 are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): the notification's title is in sentence case, "<name> uses too much memory", as
  every notification's is (ADR-0110 point 6). The library's Memory section is Overview's Usage: Memory in Use on the
  engine, or OSMates' Process on Virtualization.framework, each "<footprint> of <budget>", beside Guest CPU and Mac CPU,
  and over the budget "It passed its budget. Shut it down and start it again to give the memory back."

Tests: `IntegrationTests.HypervisorEngine.countsGuestMemoryOnce`, `IntegrationTests.Notices.tellsWhatNobodyWatches`, `NoticeTests`, `MachineOverviewScreenshots`, `MachineMemoryTests`, `MemoryWatchTests`, `NoticeTests.wordsAMachineOverItsMemoryBudget`, `VirtualMachineEventTests`, `SystemProcessMemoryTests`, `VirtualMachineRunnerMemoryTests`, `VirtualMachineSupervisorTests`, `NoticesTests`, `NoticeModelTests.postsAMemoryNoticeWithTheMachinesWindowInFront`, `MessageEnvelopeTests.roundTripsMemory`, `CommandLineRecoveryTests.linesForActions`, `VirtualMachineToolboxTests`, `ReleaseSoakPlanTests`, `LibraryUITests`, `MachineMemoryTests.budgetsTheGuestAndTheAllowance`, `MachineMemoryTests.aHugeGuestDoesNotWrapItsBudget`, `MachineMemoryTests.wordsTheMemory`, `MachineMemoryTests.aReadAboveTheBudgetBeforeTheWarningSaysOver`, `MachineMemoryTests.aReadInTheBandStillWarns`, `MachineMemoryTests.encodesWithItsBudget`, `VirtualMachineEventTests.auditsLifecycleLeasesWorkspacesAndNetworkOnly`, `VirtualMachineEventTests.memoryEvents`, `VirtualMachineSupervisorTests.showsTheMemoryOfARunningOrPausedMachine`, `VirtualMachineSupervisorTests.showsNoMemoryOfAStoppedMachine`, `VirtualMachineSupervisorTests.showsTheRestWhenTheWorkerDoesNotTellItsMemory`, `NoticesTests.tellsOfALibraryMachineOverItsMemoryBudget`, `NoticesTests.withdrawsTheMemoryNotice`, `NoticesTests.leavesOutAMachineFromASpecFileAndAnInstallation`, `NoticesTests.leavesOutAMachineThatNoLongerRuns`, `NoticesTests.aFailedMachineWithdrawsItsMemoryNotice`, `NoticesTests.tellsOnceInHalfAnHour`, `NoticesTests.anOverAgainWithinTheHalfHourIsToldWhenItEnds`, `NoticesTests.anOverThatEndsBeforeTheHalfHourEndsTellsNothing`, `VirtualMachineToolboxTests.describesMemory`, `VirtualMachineToolboxTests.infoOfAMachineOverItsBudgetNamesTheStop`, `VirtualMachineToolboxTests.infoWithinBudgetNamesNoStop`, `ReleaseSoakPlanTests.judgesMemory`, `ReleaseSoakPlanTests.summarizesFootprints`, `ReleaseSoakPlanTests.growsOnlyOverThePhasesFirstWorker`, `ReleaseSoakPlanTests.encodesTheRecordStably`, `LibraryUITests.testStartsAMachineAndShowsItsThumbnail`, `LibraryUITests.testShowsTheActivityOfARunningEngineMachine`, `memory`, `info`, `APIOutputs.aMachinesOutputs`.
