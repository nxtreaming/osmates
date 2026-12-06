---
status: accepted
date: 2026-11-12
---

# ADR-0185: A test matrix runs one script in throwaway clones of several machines at once and writes a JUnit report

## Context

- `osmates run` clones one machine, runs one program, copies files out and deletes the clone whatever happens
  ([ADR-0033](0033-clones-and-runs.md)). The clone belongs to the osmatesd that runs the job, and its successor deletes
  it after a restart ([ADR-0124](0124-machine-listing-storage-accounting-and-backups.md) point 9). A suite that must
  pass on Windows, Ubuntu, Fedora and two macOS versions takes five such runs, one after another, and a report a CI
  server can read is left to the person.
- Virtualization.framework runs two macOS machines at once on a Mac, and osmatesd's line makes a start wait for a
  place with `queue` ([ADR-0104](0104-shared-errors-and-recovery-actions.md)). Machines take their configured memory
  when they start. Start at Login keeps 4 GiB for the Mac, `HostCapacity.memoryKeptForTheMac`, and starts the first
  machine whatever its size ([ADR-0123](0123-machine-start-at-login.md) point 9).
- JUnit XML has no formal standard. CI servers read the form Ant's and Surefire's reports have: `testsuites`, a
  `testsuite` with `tests`, `failures`, `errors`, `skipped` and `time`, a `testcase` with `name`, `classname` and
  `time`, holding `failure`, `error` or `skipped` and `system-out` and `system-err`. The schema of Jenkins' xUnit plugin,
  `junit-10.xsd`, accepts this form, output on a testcase included. The Ant schema published by Windy Road has no
  output on a testcase and requires a host name.
- A program's output can hold characters XML 1.0 has no place for, such as a terminal's escape character, and markup.
  Foundation's `XMLDocument` escapes markup in text and attributes, writes control characters as they are, and
  validates a document against the XML Schema its root names.
- The release soak ([ADR-0118](0118-windows-overnight-soak-before-release.md)) writes `report.json` and left a JUnit
  report to separate reporting support.
- Pro includes the test matrix ([ADR-0164](0164-free-pro-and-team-editions.md)).

## Decision

1. **The command.** `osmates matrix <machine>... --script <file>` copies a script into a throwaway clone of each
   machine or template named, each once, and runs it there: a `.ps1`, `.cmd` or `.bat` file on Windows, any other on
   Linux and macOS, one of each at most. `--copy-in local[:guest]`, `--copy-out guest`, `--parallel`, `--to` and the
   program options of `osmates run` apply to every machine. ArgumentParser takes no program after `--` behind a list
   of machines, and a script is what runs the same on every system. `TestMatrix` itself also runs a program as given.
   It is the person's command; MCP has no tool for it, since `vm_run` gives an agent the same runs one at a time.
2. **Where it runs.** `TestMatrix`, a use case in Application, plans the matrix from osmatesd's library and runs each
   machine as an ordinary run job through the `JobService` port, with `queue` on. The command line composes it with
   its XPC service; no new job kind or request crosses to osmatesd.
3. **Scripts and copies.** A script and a copy that names no guest path go to `/tmp/` on Linux and macOS and to
   `C:\Users\Public\` on Windows, folders every account reads, and the script runs there unless `--workdir` says
   otherwise. Linux and macOS run `/bin/sh <script>`. Windows runs a `.ps1` with `powershell.exe -NoLogo -NoProfile
   -NonInteractive -ExecutionPolicy RemoteSigned -File <script>`, which runs a script written on the machine without a
   signature and applies to that process alone, and a `.cmd` or `.bat` with `cmd.exe /d /c <script>`. A machine with
   no script for its system refuses the matrix before anything starts. `--copy-out` copies each guest path into the
   machine's `artifacts` folder under its last name, a relative path from that guest folder; two that end in the same
   name refuse the matrix.
4. **What runs at once.** `MatrixLimits` admits a machine while: fewer than `--parallel` run; for a macOS machine,
   fewer than `MacOSSlots.count` macOS clones of the matrix run; and the configured memory of the matrix's clones that
   run, with this one's, stays within the Mac's memory less 4 GiB and less the configured memory of the machines that
   ran when the matrix was planned. While none of its clones run, the next one starts whatever its size. Machines go in
   the order named, and one that waits for a macOS place or memory holds back none behind it. A macOS place held by
   another machine is osmatesd's line's to wait for.
5. **Steps.** A run job logs its steps in `JobStatus.steps`: `clone`, `start` (the queue's wait, the boot and the
   guest agent), `signIn`, `workspace`, `copyIn`, `program`, `copyOut`, `diff` and `delete`, each with when it began
   and ended. A step the run has nothing for is left out. The delete step carries the problem of a clone it could not
   stop and delete.
6. **Every exit path deletes the clones.** A run deletes its clone when its program ends, when a step fails and when
   it is cancelled (ADR-0033), and after a restart of osmatesd its successor does (ADR-0124). A machine whose run fails
   or never starts stops none of the others. Control-C or SIGTERM cancels every run, waits up to 5 minutes for each to
   end, and starts no machine left in line. A command killed outright leaves its runs to end and delete their clones.
7. **Outcomes.** A machine passed when every step did its work and the program exited 0; failed when the program
   exited otherwise or its clone stayed; error when the run stopped at a step or never started; cancelled when it was
   cancelled or never started. The matrix takes the worst, cancelled first, then error and failed. The command exits 0
   when all passed, 1 otherwise, and 130 after Control-C, with the report written in every case.
8. **The folder.** `--to` names a new or empty folder, `./matrix-<date>-<time>` by default. It gets `junit.xml` and a
   folder per machine with `stdout.txt`, `stderr.txt` and `artifacts/`. Each stream is written as the matrix reads it
   from its job, which keeps it for an hour. `--json` prints `MatrixResult`: the outcome, times, the folder and the
   report, and each machine's job, clone, exit, failure, steps, stream sizes and files, and copies out.
9. **The report.** `JUnitReport` in Domain writes the format with `XMLDocument`, UTF-8 XML 1.0. The matrix's report
   has a `testsuite` per machine, named for it, with `machine`, `system`, `clone`, `job` and `exitCode` properties and
   its start as `timestamp`, and a `testcase` per step whose `classname` is the machine. The program's exit, or a
   clone that stayed, is a `failure`; the step the run stopped in is an `error` with the run's explanation; a step not
   reached is `skipped`. The program's testcase carries the last MiB of each stream as `system-out` and `system-err`,
   after a line that says how many bytes before it are in the machine's file. Times are seconds to the millisecond.
   A character XML 1.0 has no place for becomes U+FFFD, and an attribute holds one line. The unit tests validate each
   report against `junit-10.xsd` of the Jenkins xUnit plugin, kept in the tests' fixtures with its commit and digest.
10. **The soak's report.** The release soak writes `junit.xml` beside `report.json` through the same writer: a
    `testsuite` per phase, a `testcase` per cycle whose findings are its `failure` and its notes its `system-out`, a
    skipped testcase for each cycle not reached, and a last suite, `run`, with the run's own findings, its interruption
    as an `error`, and its version, commit, build, result and whether it was partial.
11. **Edition.** `testMatrix` is a Pro feature. `TestMatrix.plan` asks `EditionSource.require(.testMatrix, .add)`,
    osmatesd's decision, before it reads the library; a beta build runs it.

## Consequences

- One command checks a change on every system the person keeps a machine or template for, and CI servers read its
  result as they read any test report.
- On a 24 GiB Mac with nothing else running, the clones of a matrix take up to 20 GiB at once.
- A clone counts its configured memory, not what its guest uses, so the matrix runs fewer at once than might fit.
- The machines that start while a matrix runs are not counted against its memory.
- Running the matrix in the command line keeps osmatesd's jobs as they are, but the command must stay until the runs
  end to write the report.
- `JobStatus` grows `steps` for run jobs, which `osmates job` and the API reference show.
- Program output in the report is guest text; escaping keeps it text, and nothing in OSMates reads the report.

## Alternatives

- A matrix job in osmatesd: a new job kind and result over XPC, and an output store per machine within one job,
  for what the run job already does.
- A shell loop of `osmates run`: one at a time or no limits, and no report.
- Windy Road's Ant schema: no output on a testcase, and a host name, which the report should not carry.
- XML written as strings: Foundation's `XMLDocument` escapes and validates it.
- `-ExecutionPolicy Bypass` for PowerShell scripts: RemoteSigned runs a script written on the machine as it is.
- A folder of the matrix's own in each guest: a copy into a folder that does not exist fails, and `/tmp/` and
  `C:\Users\Public\` exist on every system.
- Stopping the other machines at the first failure: a matrix exists to see every system's result.

## Amendments

- Point 4 is rewritten in place by [ADR-0238](0238-free-for-every-use.md) on 2026-12-06: the edition sets no limit on
  machines, so only a macOS place held by another machine is the line's to wait for.
