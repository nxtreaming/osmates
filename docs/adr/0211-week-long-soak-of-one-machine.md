---
status: proposed
date: 2026-11-21
---

# ADR-0211: A week's soak runs one Windows clone on the engine for 7 days and judges its worker's memory by its budget and its growth

## Context

- The release soak ([ADR-0118](0118-windows-overnight-soak-before-release.md)) is a fixed plan of 4 to 6 hours: 120
  boots and two updates. A cold boot starts a new worker, and each restart phase keeps its first worker for 50 restarts
  at most, so no worker lives longer than a few hours.
- Each worker reads its own `phys_footprint` every 30 seconds and records `memoryOverBudget` after three reads over
  its budget ([ADR-0149](0149-worker-memory-budget-and-notifications.md)); `vm info --json` carries it as
  `MachineInfo.memory`. A worker that leaks a little per hour passes its 768 MiB allowance only after days, so nothing
  short sees it.
- On the engine the worker holds the guest's memory, which `phys_footprint` counts once
  ([ADR-0097](0097-guest-memory-counted-once.md)) and which the engine does not give back while the guest runs. A
  Windows guest touches its memory over hours, so a worker's footprint rises on a guest that has not touched it all.
- One `osmatesd` runs per user: one launchd job and the same Mach services for Debug and Release, which every
  integration run registers from its own build ([ADR-0055](0055-windows-suite-on-a-base-install.md)). The test Mac is
  an M4 Pro Mac mini with 24 GiB that runs one guest at a time and is in use by day.
- Dispatch's memory pressure source tells changes only ([ADR-0170](0170-host-memory-heat-and-displays.md)); no public
  call reads the current level.

## Decision

1. **What soaks.** One throwaway clone `it-week-<run>` of the Windows base, as the release soak's: 6 GiB, the base's
   processors, a 64 GiB disk, clipboard and automatic updates off, keep-awake on, no window. Windows on the engine has
   the worker that holds the most: the guest's memory, the display, the agent's serial port, the shares through
   virtio-fs, and Vision for its stops. A Linux run on the engine ([ADR-0187](0187-linux-on-the-engine.md)) is worth
   adding for its vsock agent and display path, as a second run of the same harness after a Windows week passes; a
   Linux machine on Virtualization.framework would watch only a 512 MiB worker.
2. **Build and length.** `make soak-week` takes the tree's Release build, or `SOAK_APP`, an installed release of the
   tree's version, as `make soak` does. `SOAK_HOURS` sets the length, 168 by default, 1 to 336. The length is wall time
   from the week's start, which follows the set-up, so the machine's time runs on through a cut of the test process. A
   run under 168 hours is partial. The week gates nothing: it writes no record, and `make release` does not read it.
3. **Set-up.** The release soak's set-up of the clone, a share `week` of a folder in the run's folder, a signed-in
   desktop, then the guest writes every 4 KiB page of its free memory but 256 MiB once and frees it, the method of
   ADR-0149's measurements. The worker then holds the guest's whole memory from the first read, and what grows after is
   OSMates' own.
4. **Ticks.** Every 5 minutes, 288 reads a day and ten times the worker's own interval, a tick reads `vm info --json`
   within 30 seconds (the worker, `MachineInfo.memory`, the state), `osmatesd`'s process, the clone's disk's private
   size, the clone's events since the last tick, and the Mac's free space, swap, load, thermal state and memory
   pressure, into the series. Every third tick runs `cmd /c ver` through `vm exec` within 60 seconds. A tick that a cut
   missed is skipped and counted, not made up.
5. **The hourly round.** Light, about a minute's work an hour, so the guest is idle most of the time as a machine left
   running is, while each path a worker keeps runs 168 times a week:
   - 16 MiB into the guest and back with `vm copy`, its SHA-256 read on both sides;
   - 16 MiB through the share: written on the Mac, hashed in the guest, copied beside itself there, hashed on the Mac;
   - 16 MiB fetched from a server the run opens on the gateway's address, as the release soak does;
   - `vm resize` to the other of 1920x1200 and 1600x1000, and a screenshot of that size within 10 seconds, after
     signing in again if Windows shows its login screen;
   - `vm pause`, 30 seconds, `vm resume`, the agent answering within 60 seconds and the guest's clock within 2 seconds
     of the Mac's within 30 seconds.

   Once a day, at its twelfth hour, `osmatesd` is killed and launchd starts it again: the worker rejoins it
   ([ADR-0010](0010-workers-rejoin-a-restarted-daemon.md)) and stays the same, and the agent answers within 60 seconds,
   so a week puts one worker through 7 rejoins.
6. **Budget.** Any `memoryOverBudget` event of the clone fails the run. A read whose peak passes the budget fails once
   per worker, as ADR-0149 point 7 judges the release soak.
7. **Growth.** The median footprint of the longest-lived worker over the run's last seventh, a day in a week, may be at
   most 64 MiB above its median over the first seventh. 64 MiB is ADR-0149's bound on a worker that leaks over 20
   restarts. The two medians are 6 days apart, so the fastest leak that passes is about 10.7 MiB a day, and at that
   rate a worker at the measured 365 MiB above its guest stays within its 768 MiB allowance for more than five weeks,
   longer than a machine runs between the Mac's restarts for macOS updates. A median of 289 reads leaves out the
   hourly round's peaks, and the set-up's memory fill leaves out the guest's own pages. A worker that lived less than two
   windows is not judged, and the JUnit case says so.
8. **Staying up.** Each of these fails and is counted: a new worker or none, `osmatesd`'s process changed other than by
   the run, a `restarted` event, the watchdog's included ([ADR-0158](0158-watchdog-restarts-unresponsive-machines.md)),
   a stop code or a guest kernel fault, and `agentLost` or `guestUnresponsive` outside the run's own pauses. So does a
   stall: `vm info` slower than 30 seconds or `cmd /c ver` slower than 60. An agent silent for 15 minutes, a machine
   that stopped, or one paused by a person or for a TPM state it could not save, ends the run. A check of the round that
   fails fails its hour. A finding fails the run even when the host stops it later; times do not gate.
9. **The Mac's room.** Before it starts or goes on, the run needs what the release soak's preflight checks, with its own
   bounds: Apple silicon, 16 GiB of memory, 30 GB free on the library's volume beside the base (the 10 GB floor and 20
   GB for the clone's week of logs and page file and the run's folder), and no machine running but its own. While it
   runs, under 10 GB free, memory pressure critical for 10 minutes, or the clone held paused for the volume's room
   ([ADR-0046](0046-hypervisor-disk-io.md)) stops it as the host's, not as a failure; what it read stays in the report.
   A tick that finds the clone paused for the Mac's sleep ([ADR-0109](0109-machine-sleep-and-wake-behavior.md)) notes it
   and reads again at the next. The first week's lowest free space and the clone's growth, both in the series, set these
   figures.
10. **One run on the Mac.** `make soak-week` holds the integration lock for its whole length, as `make soak` does, and
    nothing else integration runs on that Mac between a cut and the next `make soak-week`. The Mac runs one guest at a
    time, and another run would register its own build's `osmatesd` under the same launchd job and Mach services:
    the week's worker would rejoin another build, and the week would no longer measure one.
11. **Resuming.** The checkpoint in `.build/soak-week/<run>` is written after every tick and before every step. The next
    `make soak-week` of the same commit, build, app and length goes on with the clone, after resuming it if the cut came
    in a pause. In the same boot of the Mac the machine and its worker ran on, so the week keeps its worker. After a
    restart of the Mac, which a week is likely to see, the clone starts again on a new worker that begins its own part
    of the series, after the guest writes its free memory again as at the set-up: the run records the resume and its
    cause, a panic report since its last checkpoint as a finding, and claims no week (partial). Another request, or a
    clone or base that went, abandons the run as ADR-0118 point 14 does.
12. **Output.** In the run's folder: `report.json` with every read, each hour's step times, findings and notes, the
    counts, `osmatesd`'s restarts, the resumes, each worker's part of the series, the growth, `partial` and the result;
    `junit.xml` through the test matrix's writer ([ADR-0185](0185-test-matrix-with-junit-reports.md)), a testsuite per
    day and a testcase per hour, a suite of the budget, growth, restarts and stalls, and the run's own; `memory.csv`, the
    series; and the clone's `osmates diagnostics`. The clone is deleted, or kept stopped after a failure with
    `OSMATES_KEEP_FAILED_MACHINES=1`.
13. **Code.** `WeekSoakPlan` (schedule, judgements, report, checkpoint and resumption) and `WeekSoak` (the loop over
    the port `WeekSoakMachine` and a clock) live in `OSMatesTesting`, with `FakeWeekSoakMachine` for the unit tests.
    `WeekSoakRun` in the integration tests is the machine. It shares with the release soak's run its preflight, the
    clone's set-up, the clone check, the checkpoint lookup, the abandon, the Mac's reads and the tree's check, and with
    its plan the findings, the host, the resume and the JUnit result.

## Consequences

- The test Mac is taken for a week, so the week runs when no other integration run needs it.
- A worker that leaks about 10 MiB a day or more fails; a slower leak passes, and the budget still catches it later.
- A restart of the Mac costs the week's claim, not the run: the budget, the restarts and the round go on being judged.
- Only the engine's Windows worker is soaked for a week. Virtualization.framework workers and Linux on the engine are
  not, until a run of them is added.
- The report is evidence for the budget, and gates no release.

## Alternatives

- A long phase in the release soak: its cycles are boots, each cold boot a new worker, it abandons a run the Mac
  restarted under, and a week would hold every release for a week.
- Restarts or cold boots in the week: a cold boot ends the worker's series, and the release soak covers boots.
- A heavier load, such as video or typing: a week of it measures the load more than a leak.
- The mean or the last read instead of the median: the mean counts the round's peaks, and the last read is one sample.
- A slope over the whole series: harder to state a bound for than two medians, and as easily moved by the guest's
  first hours.
- Abandoning a run after the Mac restarts, as the release soak does: the rest of the week still judges the budget,
  the restarts and the round.
- The resident size: ADR-0149's reasons.

## Measurements

Pending the first week on the test Mac: the growth and each window's median, the largest footprint above the guest's
memory, the stalls, the lowest free space and the clone's growth, from which `WeekSoakPlan.minimumFreeBytes` is set.

Tests: `WeekSoakPlanTests`, `WeekSoakPlanTests.readsTheLength`, `WeekSoakPlanTests.schedulesAWeek`, `WeekSoakPlanTests.takesTheTickDueNow`, `WeekSoakPlanTests.judgesStalls`, `WeekSoakPlanTests.judgesRestartsOfTheWorkerAndOsmatesd`, `WeekSoakPlanTests.judgesTheBudgetOnceAWorker`, `WeekSoakPlanTests.judgesTheEvents`, `WeekSoakPlanTests.boundsTheGrowth`, `WeekSoakPlanTests.judgesTheGrowthOfTheLongestWorker`, `WeekSoakPlanTests.goesOnWithTheSameRequest`, `WeekSoakPlanTests.resumesAfterTheMacRestarted`, `WeekSoakPlanTests.concludesTheReport`, `WeekSoakPlanTests.writesTheSeriesAndTheReport`, `WeekSoakPlanTests.writesJUnit`, `WeekSoakTests`, `WeekSoakTests.runsAWeekOnOneWorker`, `WeekSoakTests.failsAWorkerThatGrows`, `WeekSoakTests.failsOnMemoryOverBudget`, `WeekSoakTests.countsWhatDidNotStayUp`, `WeekSoakTests.endsWhenTheAgentStaysSilent`, `WeekSoakTests.stopsCleanlyBelowTheFloor`, `WeekSoakTests.stopsUnderLastingMemoryPressure`, `WeekSoakTests.stopsForAPauseForTheVolumesRoom`, `WeekSoakTests.endsOnAnyOtherPause`, `WeekSoakTests.readsAgainAfterTheMacSlept`, `WeekSoakTests.goesOnAfterACut`, `WeekSoakTests.goesOnAfterTheMacRestarts`, `WeekSoakTests.aFinishedRunDoesNothingMore`, `WeekSoakTests.keepsTheStartsFindingsApart`, `ReleaseSoakPlanTests`, `IntegrationTests.WeekSoak.soaksAWeek`.
