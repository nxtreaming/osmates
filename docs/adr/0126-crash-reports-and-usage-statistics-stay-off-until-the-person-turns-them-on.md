# ADR-0126: Crash reports and usage statistics stay off until the person turns them on, and name nothing of theirs

- Status: proposed. Roadmap RL-09. Accepted once the plan UnitTests pass (the `crash-summary` fuzz target among
  them), `ReportsUITests` and `OnboardingUITests` pass under `make uitest`, `IntegrationTests.Reports` passes on a
  library Debian 13 machine and `ReleaseInstallTests` on a fresh install in a group run on main, the osmates.com
  repository's `npm test` takes this repository's report fixtures, the probe `metrickit-hangs` is recorded under
  Evidence, and the owner takes point 6 in place of the roadmap's CrashReportExtension. Amends:
  - point 7 of [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md): the
    welcome no longer says OSMates has no telemetry; it says OSMates sends crash reports and usage statistics only
    when the person turns them on, with two switches, both off;
  - point 5 of [ADR-0100](0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md): the
    reading of an `.ips` file serves diagnostics and crash summaries alike; the archive itself does not change;
  - points 3 and 8 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): `make release` sets
    `OSMatesReportsURL` as it sets Sparkle's keys, checks it in the built app, and checks that only the app carries
    `OSMatesReports`;
  - point 10 of [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): the app also reads the
    trail to count a day's starts and failed starts, which leave the Mac only as counts.
  - Point 12 is amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 part 12): Show Reports… sits beside Last sent in Settings > Privacy and opens a `.fitted`
    sheet, `ReportsSheet` in `OSMatesInterface/Settings`: a split view of the reports, Waiting and Sent, and the
    selected one's JSON in a read-only, selectable text view with Find (⌘F), closed with Done or Escape.
    `Reporter.listing()` throws, so a folder or a report it cannot read says Can't Read Reports with Try Again rather
    than No Reports. Evidence: `ReportsModelTests.aListingThatFailsSaysSoInsteadOfNone`, `FileReportOutboxTests`
    (`aReportThatCannotBeReadFailsItsListing`, `theReporterListsAgainOnceTheReportCanBeRead`),
    `ReportFinderTests.findOpensTheReportsFindBar`, `AppSettingsScreenshots.reports`, `ReportsUITests`
    (`testAnUnreadableFolderSaysSo`, `testFindSearchesTheReport`).
- Date: 2026-11-01
- Evidence: `CrashSummaryTests`, `HangSummaryTests`, `UsageDayTests`, `ReportEnvelopeTests`, the `crash-summary` fuzz
  target, `ReporterTests`, `FileReportOutboxTests`, `URLSessionReportTransportTests`, `DefaultsReportSwitchesTests`,
  `FolderReportTransportTests`, `ReleaseReportsTests` (`check_reports_reach` of `scripts/release.sh`) and
  `ReportsModelTests`; `MetricKitHangsTests.findsTheImagesThisProcessLoads`, while `mapsRecordedReports` waits for the
  probe's files. `ReportsUITests`, `OnboardingUITests.testReportSwitchesStartOff`, `IntegrationTests.Reports` and
  `ReleaseInstallTests`' `sendsNothingUntilTurnedOn` are compiled. `ReleaseInstallTests.registersFromApplications`
  sees the welcome's two switch labels; that they start off rests on `sendsNothingUntilTurnedOn` finding none of the
  four keys. The `crash-summary` fuzz target refuses path-like strings and the Mac's name, not every string of
  `planted.ips`: a symbol of Apple's binaries can hold any letters. On 2026-11-01 the whole UnitTests plan passed
  under xcodebuild, 6,233 tests, and `make lint`. Read on the development Mac (macOS 27.0.1, 26A434,
  Mac16,11) on 2026-10-31: the crash report of a Virtualization service in a worker's coalition holds
  `crashReporterKey`, `userID`, `bootSessionUUID`, `sleepWakeUUID`, `procPath`, `parentProc`, `sharedCache`,
  `instructionByteStream` and every thread's registers besides what a summary keeps, and names the coalition only in
  its body; other reports on that Mac hold an `EXC_BREAKPOINT` whose second code is the same shared-cache address in
  two reports of one process, an `EXC_BAD_ACCESS` subtype `KERN_INVALID_ADDRESS at 0x00001075fecee9f0`, and paths
  macOS rewrote as `/Volumes/VOLUME/*/...`. Xcode 27.1 ships the Crash Reporter Extension template for iOS only. To
  come: the probe `metrickit-hangs` on a clone of the macOS base, then `IntegrationTests.Reports`, `ReleaseInstallTests`
  and `make uitest` in the group run after the merge. The probe's run also compares each hang's `timeRange` with the time
  the probe blocked its main thread: point 5 takes the range's start as when the hang began.

## Context

- OSMates sent nothing. The welcome, the install guide, the FAQ and the site's privacy page said so. Problems reach the
  project only as issues, with a diagnostics archive when the person makes one (ADR-0100).
- Apple shares crash data with developers only for apps from the App Store and TestFlight. A Developer ID app gets
  none; Apple's advice for macOS is the person's Console and a mail.
- macOS writes a crash report for every process of the person that crashes, as `.ips` in
  `~/Library/Logs/DiagnosticReports`: OSMates, `osmatesd` in each of its modes, every worker, `osmates` and the
  Virtualization service a worker runs, whose body names the worker's coalition. Apple documents its JSON: a metadata
  line with a unique `incident_id`, then the report, whose `usedImages` carry each binary's UUID and path, whose frames
  carry an image index and offset, and which also holds per-device and per-boot identifiers, the process's path and
  parent, application-specific strings, memory region text, registers and exception codes that can be addresses.
- MetricKit on macOS 27 has `MetricManager`, whose `diagnosticReports` sequence yields crashes, hangs, CPU exceptions
  and disk-write exceptions, each with a call stack tree of binary UUIDs and names, offsets and sample counts, a time
  range and an environment with the app's versions and bundle identifier. `MXMetricManager` is deprecated for it.
  Apple's pages speak of "your app" and say nothing of helper apps, apps outside the App Store or "Share with app
  developers".
- CrashReportExtension is in the macOS 27 SDK: an app extension whose `processCrashReport(process:)` gets the crash
  reason, a corpse port, symbolication and the binary images of "your app". Apple DTS wrote on 2026-06-30 that the
  documentation's macOS 27 availability is not true (r. 180425854); an Apple engineer wrote that the crash reporter
  matches extensions by developer ID and bundle identifier; DTS later gave its time limit as about 5 seconds. Xcode
  27.1 has its template for iOS only. DTS advises strongly against writing one's own crash reporter.
- OSMates runs with the hardened runtime and no target disables library validation, so only Apple's code and the
  team's load into its processes.
- `make release` keeps each release's dSYMs (`OSMates-<version>-dSYMs.zip`); `atos` and Xcode's `crashlog`
  symbolicate with them.
- osmates.com is one Cloudflare Worker with D1, two Rate Limiting bindings and a ten-minute cron for license work. It
  stores no IP address, Workers Logs stay off, and the owner deploys it by hand. Its privacy page already has a section
  on the app, which says the app has no telemetry. The owner chose no analytics on the site and plain policy pages.
- The app already reads the audit trail (`auditRecords`, `auditMachines`), the library listing and the Mac's facts
  (`HostFacts`) for the Agents window and diagnostics.

## Decision

1. **Off until the person turns it on.** Two switches, both off: "Send crash reports" (crashes and hangs) and "Send
   usage statistics". They are in Settings > Privacy, a new tab after Updates, and in the welcome's What OSMates
   Sends, under the update switch. Turning one on records when (`CrashReportsSince`, `UsageStatisticsSince` in the
   app's defaults, beside `SendsCrashReports` and `SendsUsageStatistics`); only what happened after that is ever made
   into a report. Turning one off deletes its keys and what of its kinds waits to be sent. With both off the app reads
   no report folder for reports, asks `osmatesd` nothing for them, makes no request to osmates.com and creates no
   `Reports` folder. A configuration profile that forces `AllowsReports` to false (read with
   `CFPreferencesAppValueIsForced`) turns both off and disables them, with "Your organization turned reports off for
   this Mac." It turns them off for good: the app deletes their keys, so once the profile goes they stay off until the
   person turns one on again, and nothing of the profile's time is reported. A profile's value for a switch's own keys
   counts as off. Nothing turns them on but the person.
2. **Only the app sends, only an official build.** `osmatesd`, workers and the command line send nothing and know
   nothing of the switches. The outbox, the transport, the MetricKit reader and the switches are the module
   `OSMatesReports`, which only the app links; `make release` fails when `osmatesd`, `osmates` or `OSMatesWorker`
   carries it. A build sends only when its Info.plist has `OSMatesReportsURL`, which `make release` sets to
   `https://osmates.com/api/reports/v1` and checks, as it does Sparkle's keys. Other builds disable both switches and
   say "This build doesn't send reports." No MCP tool or CLI command reads or changes them.
3. **Crash reports come from macOS's own.** The app reads `.ips` files of bug type 309 in
   `~/Library/Logs/DiagnosticReports` and its `Retired`, through ADR-0100's reader, changed since the switch went on
   and since its last scan, at most 4 MiB each, and keeps those whose timestamp is after the switch. A report is
   OSMates' when its process is `OSMates` (app), `osmatesd` (daemon), `osmates` (cli) or `OSMatesWorker` (worker), by
   name or bundle identifier, and the crashed build's version is the app's; or when it is a
   `com.apple.Virtualization.*` service in a coalition named `com.osmates.OSMates.Worker` (virtualization), whatever
   its own version, which its `CFBundleVersion` gives. Anything else is not read further. Each incident is made into a
   summary once.
4. **A crash summary is an allow-list.** It holds: the report's `incident_id`; the UTC day of the crash; the process
   kind; the process's version; how long it had run, as under 10 s, 1 min, 10 min, 1 h, 1 day or longer; macOS's version
   and build and the Mac's model code, from the report, the build with a security response's six digits and letter;
   the exception's type and signal, its first code only when it fits in 32 bits, and its subtype cut before " at 0x";
   the termination's namespace and code; the crashed thread's frames and the last exception backtrace's, each at most
   64, as image index, offset and symbol; and the images those frames name, as UUID and name. A frame of the report's
   absolute pseudo-image (source `A`, base 0, the zero UUID) is dropped, as its offset is an address. A name and its
   symbols are kept only for an image named `OSMates`, `osmatesd`, `osmates`, `OSMatesWorker` or `Sparkle`, or whose
   path is under `/System/Library/`, `/System/iOSSupport/`, `/System/Cryptexes/`,
   `/System/Volumes/Preboot/Cryptexes/` or `/usr/lib/`, never `/System/Volumes/Data`, where the person's files are;
   any other image keeps its UUID only. The exception's type and signal and the termination's namespace are kept only in their fixed forms
   (`EXC_…`, `SIG…`, capitals). A kept text is at most 160 characters of letters, digits, spaces and
   `:,._()=+-[]<>#$&*`, `[]<>#$&*` for Objective-C's and Swift's symbols, with no hex literal of more than 4 digits;
   otherwise it is null. Nothing else goes: not `asi`, not paths, not the other codes, the termination's indicator,
   which is free text another process can write, `parentProc`, `byProc`, `userID`, `crashReporterKey`,
   `bootSessionUUID`, `sleepWakeUUID`, `sharedCache`, thread or queue names, registers, `instructionByteStream`,
   `vmregioninfo`, `vmSummary`, load addresses, other threads. Every kept field is a number, an enumeration, a version,
   a UUID, or a name Apple or OSMates gave, so a machine's name, a path, a user name, the Mac's name or anything a guest
   wrote cannot reach a summary. Tests plant all of them in every left-out field of a report and find none in the
   summary, and the `crash-summary` fuzz target holds the reading.
5. **MetricKit for hangs.** The first time the crash switch goes on the app makes one `MetricManager` and holds it for
   its life, as Apple says to share one: two managers reading the sequence each get only some reports. It reads
   `diagnosticReports` and keeps what comes only while the switch is on. Only hangs are kept: their milliseconds, at
   most a day, and the call stack tree as binary index, offset into
   the text segment and sample count, at most 512 frames, 32 threads and depth 128, cut breadth-first, with the
   binaries as UUID and a name under point 4's rule. MetricKit names a binary without its path, so a binary takes the
   path where the app's own process loads that UUID, read through dyld's documented calls (`_dyld_image_count`,
   `_dyld_get_image_header`, `_dyld_get_image_name`); one the app does not load keeps its UUID only. A hang is the
   app's when its bundle identifier is `com.osmates.OSMates`, and a worker's when it is `com.osmates.OSMates.Worker`
   and macOS hands it to the app; its version must be the app's and its time range must start after the switch went
   on. MetricKit's crashes, CPU exceptions, disk-write exceptions and launches are dropped: point 3 has every process's
   crashes, and no question of point 7 needs the others, while a worker's CPU and disk writes are the engine's load.
   Absolute addresses, the region format, the pid, signposts and states are left out. No other process holds a
   `MetricManager`.
6. **No CrashReportExtension.** The SDK has it, but Apple says it does not run on macOS 27 and Xcode has its template
   for iOS only; it would see only the app family, it gives a corpse port for about 5 seconds and leaves writing the
   report to the extension, which Apple advises against, while point 3 already has Apple's documented report of every
   OSMates process. When Apple's release notes say it runs on macOS, this point is read again. The roadmap names
   CrashReportExtension; RL-09 stays open until the owner takes this point in its place.
7. **Usage statistics answer four questions.** (1) Which macOS releases, Mac models and memory sizes run OSMates, to
   choose the macOS releases group runs cover and the defaults that depend on memory. (2) Which systems people keep and
   start, to spend test time where machines are. (3) Whether a build crashes more than the one before, and in which
   process, to hold a beta back. (4) How often starts fail, per system and macOS release. For each complete UTC day
   after the day the switch went on, at most the 7 latest not yet made, one summary holds: the day; the Mac's model,
   macOS version and build, and memory in GiB; for each system (linux, macOS, windows, or unknown) and, for Linux, the
   catalog image (`debian-13`, `ubuntu-26.04`, `fedora-44` or other): the library machines it has now, and that day's
   starts (starting then running) and failed starts (starting then failed); and crashes of each process kind that day,
   counted from the parsed `.ips` of point 3. The app reads them with `library`, `auditRecords` (forward pages of that
   day, at most 100,000 records, else the summary says it was cut) and `auditMachines`, whose origin gives a deleted
   throwaway clone its source's system. Without `osmatesd`'s answer the day waits for the next round.
8. **No identifier.** Every report gets a random UUID when it is made, which only makes a resend idempotent. There is
   no install identifier, and reports carry no load addresses and no codes that are addresses. Reports of one Mac look
   alike, with the same model, memory, build and machine counts, and can be grouped; nothing in them names the Mac or
   the person, and the site does not try to tie them to anyone. The `incident_id` is the one in the person's own crash
   report, so an issue's diagnostics archive and a sent summary meet only when the person published the archive.
9. **Envelope.** `{"schema": 1, "id", "kind": "crash" | "hang" | "usage", "app": {"version", "channel": "release" |
   "beta"}, "mac": {"model", "macOS", "macOSBuild"}, "<kind>": {...}}`, keys sorted, every key of a payload present
   with `null` for what is not kept, at most 64 KiB. For a crash the `mac` block is the report's; for a hang and usage
   it is `HostFacts`'. The domain checks the bounds and patterns the site checks before a report enters the outbox, and
   again on each file before it is sent, where a file must also be exactly what the encoder writes of it; a file that
   fails is deleted. The fixtures `crash.json`, `hang.json` and `usage.json` are the contract, which the site's tests
   also read.
10. **Outbox and rounds.** Reports wait in `~/Library/Application Support/OSMates/Reports/outbox`, mode 0600, written
    atomically, at most 20 crash, 20 hang and 7 usage reports, the oldest dropped first. A round runs 60 seconds after
    a launch that does not run a command, every 24 hours while the app runs and once when a switch goes on; one at a
    time. It makes new
    summaries. With nothing waiting it ends without a request. Otherwise it `GET`s the endpoint, and only a 200 that
    names the kind lets it `POST` reports of that kind, oldest first, at most 20 a round, one a second. Just before each
    `POST` the report's switch and file are checked again, so a switch turned off during a round stops its kinds
    there. The round's state is saved once its summaries are made, before the first request, and again at its end, so
    a quit while posting makes no day twice. 201 or 200 moves
    a report to `sent` (the newest 50, for 30 days). 400, 413 or 415 drops that report and logs why. 429 or 503 ends the
    round until its `Retry-After`, at most 24 hours. A 404, another status or no connection keeps everything for the
    next round; a 404 on the `GET` reads as "doesn't take reports yet", on a `POST` as "can't be reached". The pane says when reports last went, or why they wait: "Not sent yet: osmates.com doesn't take reports
    yet. OSMates keeps the newest and tries again tomorrow." or "Not sent yet: osmates.com can't be reached. OSMates
    tries again tomorrow." The session is ephemeral, with no cookies or cache, follows no redirect (a 3xx is another
    status), sends the user agent `OSMates/<version>`, gives a request 30 seconds in all and reads the discovery's
    answer to 4 KiB at most.
11. **The endpoint.** On the osmates.com Worker, which the owner deploys by hand:
    - `GET /api/reports/v1` answers `{"schema": 1, "accepts": [...], "maxBytes": 65536}` with the kinds in the
      `REPORTS_ACCEPTS` variable, or 503 when it is empty, which is how the owner stops intake without a release.
    - `POST /api/reports/v1` takes `application/json` up to 64 KiB. It validates the envelope against point 9,
      refusing unknown keys, out-of-range numbers, and strings outside their patterns or holding `/Users/`,
      `/Volumes/`, `/private/` or `~/`, with 400. It stores the body in D1 `reports` (`id` primary key, `incident`
      unique, `kind`, received UTC day, `version`, `channel`, `macos`, `body`, `expires_at`) and answers 201, or 200 for
      a known `id` or `incident`. 413 past 64 KiB, 415 for another type, 429 past 30 posts a minute from one address
      through a Rate Limiting binding, 503 while intake is off or a write fails. No CORS headers, so a browser page
      cannot post.
    - The ten-minute cron, after its license work and whether or not that fails, deletes crash and hang reports after
      180 days and usage reports after 400. The Worker stores no address and keeps Workers Logs off.
    - The repository's README lists the queries that answer point 7's questions, and how to find a frame's place with
      `dwarfdump --uuid` and `atos` against the release's dSYMs.
12. **Show Reports.** Settings > Privacy > Show Reports… opens a sheet listing what waits and what was sent, each
    report's JSON exactly as it goes, selectable, read-only.
13. **Diagnostics stay the person's.** The diagnostics archive (ADR-0100) is made by hand, written where the person
    chose and never sent. A crash summary is a strict subset of the crash report the archive holds, with the same
    `incident_id`. The archive does not read the outbox.
14. **Words.** The welcome: "OSMates goes online for updates and for the systems you install.", then the update switch
    or "This build never checks for updates.", then "It sends crash reports and usage statistics only if you turn them
    on, here or in Settings > Privacy." with the two switches. A build that cannot send says "This build doesn't send
    reports." on a line of its own. Under a profile that sets `AllowsReports` the welcome hides both switches and says
    "Your organization turned reports off for this Mac." The guide's Report a problem page, the FAQ, the install page and the site's privacy
    page say what each switch sends and what never goes.
15. **Threat model.** Reports leaving for osmates.com cross no trust boundary. The Parsers table gains the reading of
    crash reports into summaries, with the fuzz target `crash-summary`, the files waiting in the outbox and the
    endpoint's discovery answer; "Other local users and processes" names the report folder and the outbox as inputs.
16. **Layers.** Domain: `ReportEnvelope`, `ReportKind`, `ReportProcess`, `ReportLimits`, `ReportText`, `ReportImage`,
    `ReportDay`, `IPSReport`, `CrashSummary`, `HangReading`, `HangSummary`, `UsageDay`. Application: the ports
    `ReportOutbox`, `ReportTransport`, `ReportSwitches`, `HangReports`, and the actor `Reporter`, over them, the existing
    `DiagnosticReports`, `HostFacts` and `AuditService`, and the library's listing, which the app asks its
    `osmatesd` service for. `OSMatesReports`, for the app only: `FileReportOutbox`, `URLSessionReportTransport`,
    `MetricKitHangs`, `DefaultsReportSwitches`, and in Debug `FolderReportTransport`. Presentation: `ReportsModel`.
    The app's composition root builds them, and runs the Reporter only when the launch is not a command's.

## Consequences

- People who turn the switches on tell the project which Macs, macOS releases and systems to test, and which crashes
  and hangs to fix first, without an issue.
- A crash of the build an update replaced is not sent: its version is not the app's. A crash of a person who never
  opens the app again is not sent.
- Crash reports of the app, `osmatesd`, workers and the CLI arrive at the app's next round, not at the crash.
- OSMates' own frames need the release's dSYMs; the owner keeps them with each release.
- Anyone can post a fake report to a public endpoint; the schema, the rate limit and the owner's reading of
  aggregates are the answer, since a secret in the app would not be one.
- Days when `osmatesd` did not answer, or the trail was pruned, have no usage summary. A machine that ran all day
  without a state change counts no start.
- Cloudflare sees the address a report comes from, as for any page; the site does not keep it.
- An agent with a shell can write the app's defaults as the person can.
- A Mac that was under a profile turning reports off has both switches off once the profile goes; the person turns
  them on again if they want.
- If macOS gives an app outside the App Store no hangs, the crash switch sends crashes only, and the first notarized
  beta shows it.
- A hang in a binary the app does not load, a worker's own framework for one, keeps that binary's UUID only.

## Alternatives not taken

- CrashReportExtension: point 6.
- A third-party crash or analytics SDK: it ships code the project does not control into every process, and people
  distrust it.
- Sending whole `.ips` files through ADR-0100's redaction: redaction finds the names it knows; an allow-list cannot
  carry what it does not list.
- Keeping `asi`, crash messages, the termination's indicator and every exception code: they can carry paths, names, a
  guest's text and addresses that tie reports of one boot together; the frames and the dSYM give the place.
- MetricKit for crashes: it sees the app only; macOS's reports cover every process.
- MetricKit's CPU and disk-write exceptions, and its daily `MetricReport`: none of point 7's questions needs them.
- A `MetricManager` in the worker: the worker knows nothing of the switches, and its CPU and disk writes are the
  guest's.
- `osmatesd` as the sender: it runs without the person and without the switches' UI; the app is where they decide.
- An install identifier: it would link every report of a Mac; counts per day answer the questions without it.
- Guest faults, failures while running and agent sessions in usage statistics: no question above needs them.
- Asking at each crash: the person decided once, and Show Reports shows what went.
- Sparkle's system profiling: it stays off, as Sparkle's default; the usage summary is the one place telemetry lives.
