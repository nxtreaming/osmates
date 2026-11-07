# ADR-0100: Diagnostics are one archive of text that the app and the command line gather alike

- Status: accepted. Roadmap UI-10, and the first half of QA-07 (the host's panic reports in the diagnostics). Amends:
  - point 7 of [ADR-0047](0047-library-window-and-machine-creator.md): no image of any kind goes into diagnostics,
    `thumbnail.png` and snapshots' `screen.png` among them;
  - point 8 of [ADR-0035](0035-frames-events-and-input.md): `osmatesd`'s own entries are read with `daemonLog`, by the
    app and the command line only, a worker's entries print in point 4's line format, and the end of a console is read
    from the end of `serial.log`;
  - point 7 of [ADR-0087](0087-open-source-notices-and-sbom.md) and point 8 of
    [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md): the Help menu has
    Collect Diagnostics… after Known Issues;
  - point 9 of [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): one runner of
    `log show` serves the trail's heads and diagnostics, and diagnostics also read the keys `subsystem`, `category`
    and `messageType`.

  Records a grey area under [ADR-0002](0002-public-apis-only.md): the JSON of macOS's panic and memory-pressure
  reports and the header of its resource reports, which Apple documents for crash reports only (point 5).
  Point 5 is amended on 2026-10-30, after group run 6, whose Linux check left out "a resource report changed
  2026-10-28T16:36:29.450Z: it is larger than 4 MiB": logd's 9,568,637-byte report, read whole before its header could
  say whose it was, so the archive named another program's report as one of OSMates' missing. The collector now reads a
  resource report's first MiB, which holds the header and all the archive keeps of it.
  Point 5 is amended by [ADR-0126](0126-crash-reports-and-usage-statistics-stay-off-until-the-person-turns-them-on.md):
  the reading of an `.ips` file, `IPSReport.parse`, serves diagnostics and crash summaries alike; the archive does
  not change and never reads the reports' outbox.
  Point 9 is amended by
  [ADR-0141](0141-the-license-file-is-withdrawn-and-osmates-says-nothing-about-payment-until-paid-editions-are-decided.md):
  the license file is withdrawn and leaves the list of secrets.
  Point 6 is amended by [ADR-0152](0152-a-disc-goes-in-and-out-while-the-machine-runs.md) (2026-11-04): `machine.json`
  says whether a disc is in the machine's drive (`hasDisc`), never which; its path is the person's, like a share's
  folder (`DiagnosticsMachineTests.namesNoDiscPath`).
  Point 14 is amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 16): the sheet's view, `DiagnosticsView` with `DiagnosticsWords`, lives in
  `OSMatesInterface/Onboarding`, a `.fitted` `Form` of Machine, Logs from, What Goes In, Hide personal details and Never
  in the Archive. It keeps the chosen machine by its ID, not its name; reads the plan again when Logs from changes and
  drops a plan another choice replaced; while saving shows each step with Cancel; and once saved shows the file's name
  and size and what was left out, with Show in Finder (the default) and Done. A file it cannot write names the file with
  the system's reason. The collector counts machine names as known only once it read the library's listing, in the plan
  and the manifest, so a failed listing says names may stay. Evidence: `DiagnosticsModelTests`
  (`keepsTheMachineByItsIdentifier`, `aChosenWindowAsksForItsPlan`, `dropsAPlanAnotherChoiceReplaced`,
  `savedSaysWhatWasLeftOut`, `aFileThatCannotBeWrittenSaysWhichAndWhy`),
  `DiagnosticsCollectorTests.aListingThatFailsLeavesTheNamesUnknown`, `OnboardingWordsTests`
  (`theNoteSaysWhenNamesStay`, `aFileThatCannotBeWrittenIsNamedWithTheSystemsReason`),
  `OnboardingScreenshots.diagnostics`, `DiagnosticsUITests`.
- Date: 2026-10-28
- Evidence: `DiagnosticsArchiveTests`, `ImageMarkersTests`, `RedactionTests`, `DiagnosticReportTests`,
  `DiagnosticsMachineTests`, `DiagnosticsRequestTests`, `SystemLogEntryTests`, `DiagnosticsCollectorTests`,
  `SystemLogTests` (`readsAnEntryItLogged`, `startsNoToolForACancelledTask`), `FileDiagnosticReportsTests`
  (`putsThePanicAndTheMemoryReportIn`), `SystemHostFactsTests`, `DiagnosticsFilesTests`, `ProcessLogTests`,
  `FileMachineStoreTests` (`readsTheEndOfTheConsole`, `readsOnlyTheEndOfALongConsole`), `PeerRoleTests`,
  `DaemonRequestAuditTests`, `DaemonListenerAuditTests.servesItsOwnLogToThePersonOnly`, `SystemLogAuditHeadsTests`
  unchanged over the shared runner, `DiagnosticsModelTests`, `VirtualMachineToolboxTests.listsNoDiagnosticsTool`,
  `WindowsSuitePlanTests.listsTheSuitesSteps`. Measured on the development Mac (macOS 27.0.1, Mac16,11) on 2026-10-28:
  `log show --style ndjson` with this ADR's predicate read 24 hours in 20.4 s (4,563 entries, 344 KB of messages) and
  one hour in 3.8 s; `log collect --last 1s` wrote 463 MB; OSMates' subsystem kept no debug entries;
  `/private/var/db/diagnostics` is `root:admin` 0750; `/Library/Logs/DiagnosticReports` held 131 resource reports of
  `OSMatesWorker`, `osmatesd` and Virtualization's services; the crash report of a Virtualization service names
  `com.osmates.OSMates.Worker` as its coalition; the first `OSLogStore(scope: .currentProcessIdentifier)` read of a
  process logging on 3 threads returned 288 of 4,456 entries twice, each copy beside the first with the same date and
  thread, with or without a start position, and `log show` returned none of the same 1.7 million entries twice. To
  come, in the group run after the merge: `DiagnosticsUITests`, `IntegrationTests.Diagnostics` on a library Debian 13
  machine and the Windows suite's `diagnostics` step on a clone of the base.
  - Point 5's amendment (2026-10-30): `DiagnosticsCollectorTests.readsTheFirstMiBOfALargeResourceReport` (another
    program's 5 MiB report leaves nothing out, OSMates' own is cut to its first MiB),
    `DiagnosticsCollectorTests.leavesOutACrashOrPanicReportOver4MiB` (parsed whole, named as left out, never cut),
    `DiagnosticReportTests.cutsTheHeadOfALongerResourceReport`,
    `FileDiagnosticReportsTests.readsTheHeadOfAFileOfAnySize`. Group run 6's other Diagnostics failure was the test's:
    it wrote to `/dev/console`, which is `tty0` on a library Linux machine
    ([ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md)), so the text never reached `console.log`; it
    writes to `/dev/hvc0` now. Group run 8 (2026-11-01, main `64cf02b`): `IntegrationTests.Diagnostics` passed 5/5
    with four resource reports over 4 MiB in the system folder (`logd` 9.6 MB, `ANECompilerService` 10.9 MB,
    `mediaanalysisd` 8.6 MB, Virtualization 5.3 MB), and the Windows suite's `diagnostics` step passed on a clone of
    `winbase-d692b89`. Still to run: `DiagnosticsUITests`.

## Context

Problems reach the project as GitHub issues, and more of them come from agents with a shell. A useful report needs
OSMates' logs, crash and panic reports and versions; without them every issue starts with questions. ADR-0047 left
thumbnails out of diagnostics before there were any.

What exists:

- OSMates logs with `os.Logger`, subsystem `com.osmates.OSMates`, a category per process or module. Lines carry home
  paths, machine names, guest addresses and guest paths. Only debug lines carry input coordinates, and the system keeps
  no debug lines.
- The kept unified log, `/private/var/db/diagnostics`, is readable by the admin group only. `OSLogStore.local()` needs
  an unpublished entitlement. `OSLogStore(scope: .currentProcessIdentifier)` reads a process's own entries without
  privileges; `vm logs --source worker` uses it while a machine runs. Its read can return a run of recent entries
  twice, each copy beside the first. `log collect` copies the whole store: 463 MB for one second here.
  `log show --style ndjson` filters by subsystem, image path and type, and `osmatesd` already runs it for the trail's
  heads.
- The person's processes' crash reports (`.ips`: a JSON header line, then a JSON body) are in
  `~/Library/Logs/DiagnosticReports`. Panics, memory-pressure reports and resource reports, which macOS writes when a
  process passes a CPU, wakeup or disk-write limit, are in `/Library/Logs/DiagnosticReports`, which the admin group
  reads. A crash report names its process's coalition, so a worker's Virtualization service shows
  `com.osmates.OSMates.Worker`. A panic report lists every process on the Mac.
- `osmatesd` keeps the last 2,000 events in memory, and each machine's console in `serial.log`, raw bytes of the
  guest's. Windows' stop code comes from its screen. Its System log keeps bugcheck codes (Kernel-Power 41) and storage
  resets (stornvme 129), which FX-19 needed.
- The guest agent writes its errors to standard error: the journal on Linux with systemd, `/var/log/osmates-agent.log`
  on macOS, nowhere on Windows or under OpenRC. Programs it runs as root stay in its systemd unit.
- Every part a report needs is already a request the app and the command line make of `osmatesd`, but `osmatesd`'s own
  log on an account that cannot read the unified log.
- GitHub takes zip attachments up to 25 MB.

## Decision

1. **One collector, in the client.** `DiagnosticsCollector` gathers diagnostics in the process that asks: the app or
   `osmates diagnostics`. Both build it with the same adapters and give it the same `DiagnosticsRequest`: the machine,
   if any; the window of logs, 1 hour to 7 days, 24 hours by default; the parts; whether personal details are hidden;
   and the request's date and time zone, which name the archive. Nothing in the archive depends on which client asked,
   so the same request and the same sources give the same bytes. The collector reads the unified log and the report
   folders itself, and asks `osmatesd` only through requests the app and the person already make (`status`,
   `library`, `info`, `log`, `events`, `listJobs`, `waitForGuestAgent`, `guest`, `auditRecords`, `auditMachines`) and
   `daemonLog` (point 17). The client writes the archive into the file the person chose. `osmatesd` runs no
   diagnostics job and writes nothing into the person's folders.
2. **Format.** One zip, every entry under `OSMates-Diagnostics-<yyyy-MM-dd-HHmmss>/` (the request's date in its time
   zone), deflated, with UTF-8 names, in a fixed order, every entry dated at the request's date. The domain writes it:
   Compression's raw DEFLATE, or stored when that is not smaller, the domain's CRC-32, no ZIP64, no extra fields. A name
   is ASCII segments of `[A-Za-z0-9._-]` ending in `.json`, `.jsonl`, `.log`, `.txt` or `.ips`, made from identifiers,
   kinds and dates, never from a file's own name; the writer refuses any other.

   ```
   manifest.json            the request; each entry with its part, size and what it holds; what was left out or
                            replaced and why; whether osmatesd answered; what never goes in
   versions.json
   osmatesd.json            whether osmatesd answered, its process, version and shared networks; jobs and creations
                            by their fields
   events.log               the events osmatesd keeps, every machine's
   logs/osmates.log         OSMates' processes
   logs/virtualization.log  Virtualization.framework's errors and faults
   logs/kernel.log          kernel lines that name OSMates
   logs/sparkle.log         the updater
   logs/osmatesd.log        osmatesd's own entries, when the unified log cannot be read
   reports/crash-<process>-<time>.ips, reports/resource-<process>-<time>.txt
   reports/panic-<time>.json, reports/memory-<time>.json
   machines/<identifier>/machine.json, console.log, worker.log, guest.log
   audit.jsonl
   ```
3. **Parts.** Before anything is read, the person sees each part with what it holds and turns it off:
   - Logs, on: `logs/`.
   - Crash and resource reports, on.
   - Panic and memory reports, on.
   - Machines, on: `events.log`, each library machine's `machine.json` and `console.log`, and a running machine's
     `worker.log` when the unified log cannot be read.
   - Guest logs, on for a chosen machine that runs: its `guest.log`.
   - Agent activity, off: the audit trail's records in the window, the chosen machine's or all.
   - `manifest.json`, `versions.json` and `osmatesd.json` always.
4. **Logs.** The collector runs `/usr/bin/log show --style ndjson` over windows read newest first: the last hour, then
   up to 6 hours, 24 hours and 7 days, cut to the request's window. Each window keeps the entries whose own time falls
   in it: after its start and up to its end, the oldest window its start too, so an instant at a boundary is kept once.
   The whole read has 120 seconds; a window that runs out goes with the older ones, and the manifest says from when the
   log is whole. One predicate: `com.osmates.OSMates` from the image paths of `OSMates`, `osmatesd`, `osmates` and
   `OSMatesWorker`; `org.sparkle-project.Sparkle` from the app, from Sparkle inside the app and from Sparkle's copies in
   OSMates' caches; `com.apple.Virtualization*` errors and faults; the kernel's lines that name `osmates`. Entries of
   another user are dropped, but the kernel's and the updater's. An entry is one line: UTC time to the millisecond,
   process and pid, category, level, message, its further lines indented, control characters escaped. The keys read are
   those ADR-0098 records and `subsystem`, `category` and `messageType`: an entry without the last three shows `-` for
   them, and output whose entries all lack the first five leaves the logs out with that reason. When `log` refuses the
   account, which is not an administrator, the archive has `osmatesd`'s own entries from the window's start, or from its
   own start if later, and with Machines each running worker's, and the manifest says why the rest is missing. A worker
   logs its machine's name, identifier and build when it checks in, and the engine logs Hypervisor.framework's limits at
   each start, so the log maps processes to machines and keeps limits only an entitled process may ask for.
5. **Reports.** Files changed in the window or the last 7 days, whichever is longer: a crash, panic or memory report
   of at most 4 MiB, which is parsed whole, and a resource report's first MiB:
   - Crash reports (`.ips`, bug type 309) from `~/Library/Logs/DiagnosticReports` and its `Retired`, when the process
     name or bundle identifier is OSMates', or the coalition starts with `com.osmates.OSMates`, as a worker's
     Virtualization service's does: the newest 20, parsed and written back.
   - Resource reports (`.diag`) from both folders, when their `Identifier:`, `Codesigning ID:` or `Resource Coalition:`
     names `com.osmates.OSMates`: the newest 10, each cut to its first MiB at a line's end. `osmatesd`'s has no
     `Identifier:`, and at times a coalition by its number only. Other `.diag` files, such as reports with a JSON
     header, are not ours. The header that selects a report comes first, so another program's report of any size is
     passed over and never named as left out.
   - Panics (bug type 210) from `/Library/Logs/DiagnosticReports`, reduced to the header, product, build, kernel,
     panic string, memory status and OSMates' processes from the process list: the newest 5.
   - Memory-pressure reports (bug type 298) from `/Library/Logs/DiagnosticReports`, when the largest process (the row of
     that name with the most pages) or a killed one is OSMates', reduced to the header, memory status and the rows of
     OSMates' processes and of the coalitions `osmatesd` and the workers are in, which launchd starts for them: the
     newest 5. The app's and the command line's coalition can be a shell's, with other programs in it.

   Apple documents the crash report's JSON. The JSON of the panic and memory reports on macOS and the resource report's
   header are a grey area, whose canary is `DiagnosticReportTests` on reports taken from macOS 27.0.1. A report that
   does not parse, or no longer shows what selects it, is left out and named: a change of format loses reports and
   never puts a whole one in.
6. **Machines.** A machine's `machine.json` is a projection of its `MachineInfo`: identifier, name, system, engine,
   CPUs, memory, disk size and usage, display, network kind and MAC address, image name, digest, build and format, the
   number of shares with their read-only flags, clipboard, keyboard shortcuts, processor, snapshot policy, whether
   agents' sessions are recorded, forwards' ports, preset, whether it has a workspace, partition growth, the first
   agent answer, `lastBuild`, ephemeral, origin, creator, state and its detail, the image's host when it came from a
   URL (never a file's name), the agent's version, build, failed update and why it does not answer, the guest's system
   and kernel, the session's kind, the lease's holder, and each snapshot's identifier, date, origin, memory, kept, host
   build and hardware. Nothing else of
   `config.json` goes in; a new field joins by a decision. `console.log` is the end of `serial.log`, 1 MiB for the
   chosen machine and 128 KiB for the others, read from the file's end and escaped line by line.
7. **The guest.** For the chosen machine while it runs, once its agent answers within 5 seconds, the collector runs
   the person's guest programs through the agent, each within 10 seconds and 256 KiB:
   - Linux with systemd: `journalctl --no-pager --quiet --output=short-iso-precise --lines=500
     _SYSTEMD_UNIT=osmates-agent.service SYSLOG_IDENTIFIER=osmates-agent + _PID=1 UNIT=osmates-agent.service +
     COREDUMP_UNIT=osmates-agent.service`: the agent's standard error, systemd's lines about its unit and its core
     dumps, never what the programs it runs logged. A guest where `journalctl` does not start runs OpenRC, which keeps
     no log of the agent.
   - macOS: the last 512 KiB of `/var/log/osmates-agent.log`.
   - Windows: `wevtutil qe System /rd:true /f:text`, in the guest's language, for Kernel-Power 41, BugCheck 1001,
     EventLog 6008 and User32 1074 (newest 30), stornvme and disk errors and warnings (50), and Service Control Manager
     7031 and 7034 (20).

   The guest's text is untrusted: it is escaped line by line as every guest string is, and passes the checks every entry
   passes; an agent's error that leaves the guest out is escaped and cut to 200 characters in the manifest. Under OpenRC
   `guest.log` says the agent keeps no log; on Windows, where it keeps none either, the System log's queries are the
   guest part. The audit trail records these programs as the person's, as it records `osmates vm exec`.
8. **Versions.** `versions.json`: OSMates' version, build, engine revision and release channel, and the app's path;
   `osmatesd`'s version, build, process, start, and the processors and memory each engine allows; the guest agents the
   app carries; the Mac's model, chip, memory and cores, macOS's version and build, the system's language and region,
   `kern.hv_support` and Virtualization.framework's version. Hypervisor.framework's limits are in the engine's start
   line. A machine's agent, guest system and kernel are in its `machine.json`. An engine machine's firmware has no
   recorded version; its console shows EDK2's banner when its end reaches a boot.
9. **Never.** No image of any kind: thumbnails, snapshot screens, screenshots, frames, clipboard images, recordings.
   No disk image, saved memory, TPM state, NVRAM, firmware, cloud-init seed, user-data or answer disc. No clipboard,
   typed or pasted text, workspace or share contents, copied files, or output of guest programs beyond point 7. No job
   summary or progress, which can hold a command line, and no failure text of a job whose request can carry a secret.
   No secret: SSH keys, tokens, passwords, Keychain items, proxy credentials, the license file. No sound. No egress
   records. The collector opens files on the Mac only in the report folders, and a test holds it to that.
10. **No image at all.** By construction: no source the collector reads holds an image, an entry is text by type
    (`DiagnosticsEntry` holds a `String`) and its name has a text extension. Every entry's bytes must be UTF-8 with no
    NUL and no C0 control but tab, line feed and carriage return; a binary image header cannot be such text. Each line
    of a log, text or JSON Lines entry, and each string of a JSON entry before it is encoded, the manifest's among them,
    is checked for `data:image/`, `<svg`, `GIF87a`, `GIF89a`, `%PDF-` and an ISO BMFF `ftyp` with an image brand, and
    every run of 64 or more base64 or base64url characters is decoded at its four alignments and looked through for the
    headers of PNG, JPEG, GIF, WebP, TIFF, BMP, ICNS, HEIF, AVIF, JPEG 2000, JPEG XL, QOI, PSD, OpenEXR and PDF. Wrapped
    base64, two or more lines of nothing but base64, each as long as the first but the last, as `base64` writes 76
    characters a line, is decoded as one run with the base64 that ends the line before it, and every line of it goes
    when it matches. A line, block or string that matches is replaced with what it looked like, and the manifest counts
    it. A JSON entry that still matches when it is added is left out and named. Tests read each archive back and check
    it again; the integration tests check with code of their own and `file --mime-type`.
11. **Personal details.** "Hide personal details" is on by default. It replaces the home folder with `~`, wherever it
    occurs, after `file://` or `/System/Volumes/Data` too; the account's short and full names with `<user>`; the Mac's
    computer and local host names with `<mac>`; machine names, those of the library, of creations and of deleted
    machines the audit trail knows, with each machine's Windows computer name and guest host name, with `machine-<n>`;
    guest account names with `<guest-user>`; share and workspace folders with `<folder-<n>>`; snapshot names with their
    identifiers; components of paths under the home folder but the standard folders, `Library`'s, OSMates' own folders
    and what `~/Applications` holds, with `<path-<n>>`; IPv4 addresses outside the private, shared, loopback, link-local
    and multicast ranges, and IPv6 addresses outside loopback, link-local, unique local and multicast, with `<ip-<n>>`;
    MAC addresses with the universal bit with `<hardware-address-<n>>` (machines' addresses are random and locally
    administered, and stay). A path component runs on past a space up to the next `/` when only a name's characters and
    spaces come before it and no space just before it, so `Acme Corp` in `~/Documents/Acme Corp/plan.iso` is one
    component; a path in quotes ends at the quote. A guest host name counts only when it is a host name under RFC 1123:
    the guest is untrusted. Names match case-insensitively as whole words, every kind in one pass with the longest
    first, so a machine named after one word of the account's full name leaves no other word of it: a letter, a digit,
    `_` or `-` next to a match makes it no match, and `.` ends a word, so `debian.local` loses `debian`. A name shorter
    than 3 characters is replaced only in a path or after a known computer name and a backslash. OSMates' own names
    (`osmates`, `osmatesd`, `OSMatesWorker`, `osmates-agent`) are never replaced, also where a guest account or a
    machine has one. It drops crash reports' `crashReporterKey` and resource reports' `Beta Identifier`. Identifiers of
    machines, snapshots and jobs stay; they are random. Secrets are scrubbed whatever the choice: private key blocks,
    `Authorization` and `Proxy-Authorization` values, bearer tokens, `password`, `secret`, `token` and `api_key`
    assignments, user info in URLs, and well-known token prefixes. One numbering holds across the archive, and the
    manifest counts each kind.
12. **Bounds.** The archive is at most 20 MiB, under GitHub's 25 MB, and 64 MiB unpacked. Caps: `osmates.log` 24 MiB,
    `virtualization.log` 2 MiB, `kernel.log`, `sparkle.log` and `osmatesd.log` 1 MiB each, a crash, panic or memory
    report 2 MiB once reduced, a resource report 1 MiB, `events.log` 1 MiB, a `worker.log` 1 MiB, a `guest.log` 512 KiB,
    `audit.jsonl` 4 MiB. Logs keep their newest lines. If the deflated archive would pass 20 MiB, `osmates.log` loses
    its older half, then reports go oldest first, then the consoles of machines that were not chosen, then the largest
    entries left but `versions.json` and `osmatesd.json`, and the manifest says what was cut. The same order holds the
    64 MiB, and 256 KiB stay for the manifest; an entry that goes names the bound it went for. A collection ends within
    3 minutes: each request to `osmatesd`, the log's read and the guest's programs end by then, a step that would start
    later does not, and the manifest names what was not read. A cancel ends `log` and the guest's program, and writes
    nothing.
13. **Without osmatesd.** When `osmatesd` does not answer `status` within 10 seconds, fails, or is of another build,
    the collector leaves out what only it has: jobs and creations, events, machines, the guest, `osmatesd`'s and the
    workers' own logs, and the audit trail. The sheet says so before anything is read, and the manifest says why. The
    names of machines and guests are then not known, so the logs keep them even with personal details hidden; the
    sheet and the manifest say that too.
14. **The app.** Help > Collect Diagnostics…, after Known Issues, brings the library window forward with a sheet: the
    machine (none, or a library machine, the selection by default), the window, a row per part with what it holds and
    whether it can be read, Hide personal details, and a line on what never goes in. Save… (Return) opens a save panel
    with the archive's name; the sheet then shows each step with Cancel, and ends with the file's name and size, Show
    in Finder and Done. A file the person chose to replace is replaced whole once the archive is written.
15. **The CLI.** `osmates diagnostics [<machine>] [--output <file or folder>] [--last <1h to 7d>] [--leave-out
    logs|reports|panics|machines|guest]... [--audit] [--keep-personal-details] [--list] [--json]`. It writes into the
    current folder by default, refuses an existing file, prints each step on standard error and the path at the end.
    `--list` prints the plan and writes nothing.
16. **Agents.** No MCP tool or resource; the tool count stays. `daemonLog` takes the app and the person only, and an
    agent's session reaches nothing else the collector uses that it could not read before. An agent with a shell runs
    `osmates diagnostics` as the person ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)).
17. **What osmatesd adds.** `daemonLog(since:limit:)`, read-only, for the app and the person: `osmatesd`'s own entries
    through `OSLogStore(scope: .currentProcessIdentifier)`, at most 1 MiB, in the line format of point 4, an entry
    returned twice with the same date and thread kept once. Not a `MachineLogSource`, so `vm_logs`' schema stays as it
    is. The worker source of `vm logs` and `vm_logs` prints the same line format, which the same reader of a process's
    own entries gives. The end of a console is read from the end of `serial.log`, for `vm logs` too.
18. **Layers.** Domain: `DiagnosticsRequest`, `DiagnosticsPart`, `DiagnosticsPlan`, `DiagnosticsEntry`,
    `DiagnosticsManifest`, `DiagnosticsResult`, `DiagnosticsArchive`, `ImageMarkers`, `Redaction`, `DiagnosticReport`,
    `DiagnosticsMachine`, `SystemLogEntry`. Application: `DiagnosticsCollector` and the ports `SystemLogReader`,
    `DiagnosticReports`, `HostFacts` and `DaemonLog`. Platform: `LogShow`, the one runner of `log show`, `SystemLog`,
    `FileDiagnosticReports`, `SystemHostFacts`, `DiagnosticsFiles`. Presentation: `DiagnosticsModel`.

## Consequences

- One file answers most first questions on an issue, and an agent with a shell can make and attach it.
- On a standard account the archive has only `osmatesd`'s and the running workers' own logs, and no panic, memory or
  system resource report.
- Hiding personal details also hides a word that equals a machine's name or its guest's host name, inside DNS names too,
  a version shaped like a public IPv4 address, and the words of a sentence between a path's component and a later `/`. A
  machine name under 3 characters stays outside paths.
- Without `osmatesd`, machine and guest names stay in the logs even with personal details hidden; the sheet says so
  first.
- Virtualization's log entries name no coalition, so another app's virtual machines can show in `virtualization.log`.
- The app or the command line holds up to about 100 MiB while it builds an archive.
- The guest programs of a collection show in the audit trail as the person's.
- `osmatesd` reads its own log for `daemonLog` with `OSLogStore`, which takes about 3 seconds a read; past the
  collector's 10 seconds for a request, `logs/osmatesd.log` is left out with the reason.
- Apple's report formats change between releases; such a report is left out and named.

## Alternatives not taken

- A job in `osmatesd` whose output is the archive: a job kind through every switch over jobs and their audit, 20 MiB
  through the job store and XPC, a rule in the agent gate so that an agent observing the machine cannot read it, and a
  second, smaller collection for when `osmatesd` does not answer. Every part the job would read is already a request.
- `log collect`: it copies the whole store, hundreds of MB with every app's logs.
- `OSLogStore(scope: .system)`: it worked on an administrator account, but Apple documents no requirement for it; `log
  show` in a child process ends at a deadline and keeps its memory apart.
- A folder instead of a zip: an issue takes one file.
- An MCP tool: the archive holds the Mac's logs of every client; the person, or an agent with a shell as the person,
  runs the CLI.
- Guest crash dumps and whole event logs: memory and personal data, far larger than the codes and events that name a
  failure.
- A scan of the text for binary image headers: an entry is UTF-8 without NUL, which no such header is; they are looked
  for in decoded base64.
- A Help menu in each machine's window: the library's selection names the machine, and the roadmap asks for the app's
  item.
