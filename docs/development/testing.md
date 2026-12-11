# Run tests

Choose the unit, UI or fuzz checks for a change. Run `make check` before opening a pull request.

## Test targets

| Command | What it runs |
|---|---|
| `make check` | Lint and every test goal but `test-timing` and `test-fuzz-corpus`, before a push or pull request. |
| `make test` | Every `test-` goal below, one after another; a goal that fails doesn't stop the next, and `make test` fails at the end. |
| `make test-swift` | The package's unit tests. |
| `make test-repository` | `RepositoryChecks`, the checks of the repository's scripts, docs, release files and module imports. |
| `make test-timing` | The timing tests, alone. |
| `make test-fuzz-corpus` | Each fuzz target's committed corpus and seeded mutations. |
| `make test-agent` | The guest agent's Rust tests and the tests of its capture package and of `scripts/test/metal-probe`. |
| `make test-scripts` | The release, appcast, cask, announcement, interface check and benchmark scripts' checks. |
| `make test-sdk` | The SDKs' and integrations' suites. |
| `make build-tests` | Compile unit and UI test plans without running them. |
| `make uitest` | Run the app's UI tests with Automation Mode enabled. |
| `make fuzz` | Run each fuzz target for `FUZZ_SECONDS` (60), with libFuzzer and AddressSanitizer. |
| `make fuzz-swift` | Run only Swift fuzz targets. |
| `make fuzz-agent` | Run only guest agent fuzz targets. |
| `make hdr-look` | Show the HDR test pattern for `HDR_SECONDS` (20), for you to look at. |
| `make integration` | Build the app, agent variant, `OSMatesStateProbe` and Linux test guest; run the real-machine suites of `Packages/OSMatesIntegration`. |
| `make windows-base` | Install or find the Windows base from `OSMATES_WINDOWS_ISO`. |
| `make macos-base` | Install or find the macOS base from `OSMATES_MACOS_IPSW`, `latest` or a file. |
| `make contract` | Run real MCP clients that call models. |
| `make soak` | Run Windows restarts, cold boots and updates overnight on a base clone, then check display sizes. |
| `make soak-week` | Run one base clone for `SOAK_HOURS` (a week) and judge its worker's memory. |
| `make benchmark` | Measure one guest on clones of `BENCH_MACHINE` and write its samples, commands and summary. |
| `make mcp-conformance` | Check `osmates mcp` with the official MCP TypeScript SDK's client. |

For guest requirements and environment variables, see [Guest tests](guest-tests.md).
For other targets, see [Building](building.md#make-targets) or run `make help`.

## Unit tests

`make test-build` builds the package's tests once with `swift build --build-tests`, and four goals run on that build,
each in `swift test` runs of its own:

1. `make test-swift`: the unit tests, without the fuzz suites, `RepositoryChecks`, `OSMatesApplicationTests` and
   `OSMatesHypervisorTests`, then those two targets at most 24 tests at a time
   (`SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH`). Started all at once on CI's 3 cores, their tests queue behind
   each other past the bounds of their waits ([Time in tests](#time-in-tests)). Both runs go before either fails the
   goal.
2. `make test-repository`: `RepositoryChecks`, which tests no module of its own. It checks the scripts, the docs, the
   release files and what each module imports, such as `ReferenceTests`, `ReleaseNotesTests`, `ThreatModelTests` and
   `SharedModuleImportsTests`, so a change to a script or a doc is checked with this goal alone.
3. `make test-timing`: the timing tests alone, so that no other suite's work counts in their figures (`OSMATES_TIMING`
   and `OSMATES_ACTIVITY_TIMING` turn them on). CI runs them in the Timing job, on a runner of their own
   ([CI checks](#ci-checks)):
   - `ActivityTableTimingTests`. Besides the table's steps, it opens Activity over 1,500 deleted clones, pages to the
     100,000-record cap with a filter that keeps nothing, and answers `auditMachines` over more than 100 files. Each
     test writes its figures to `.build/test-results/activity-timing.txt` or a file beside it, which the Timing job
     prints, and uploads with the runs' events when it fails.
   - `HostFilesFromGuestTests.marksFiveThousandFiles`, which copies 5,000 files from a guest's archive and prints how
     long marking them took, the figure ADR-0129 records. It adds 5,000 rows to your quarantine database. The unit run
     marks a tree of 50 files instead.
4. `make test-fuzz-corpus`: the fuzz targets' committed corpus and seeded mutations ([Swift targets](#swift-targets)).

`make test-agent` needs no build of the package. It runs `cargo test --locked` for the guest agent, then the tests of
`osmates-agent/macos/capture` and of `scripts/test/metal-probe`, one of whose tests runs on the Mac's GPU and skips
without a Metal device.

`make test-scripts` runs these checks, each against fakes of what it calls:

- `scripts/test/test-appcast.sh`
- `scripts/test/test-cask.sh`
- `scripts/test/test-release.sh`
- `scripts/test/test-announce.sh`
- `scripts/test/test-check-interface.sh`
- `scripts/test/test-benchmark.sh`

`make test-sdk` runs the suites of [SDKs and integrations](#sdks-and-integrations):

- `scripts/test/test-sdk-python.sh`, the Python SDK's unittest suite against its fake transport
- `scripts/test/test-sdk-typescript.sh`, the TypeScript SDK's `npm run typecheck`, `npm test` and `npm run lint`,
  after `npm ci` when `package-lock.json` is newer than `node_modules`; skipped without Node 22.18 or later
- `scripts/test/test-vagrant.sh`, the Vagrant plugin's `rake test` against its fake `osmates`; skipped without `ruby`
  and `rake`
- `scripts/test/test-hermes.sh`, the Hermes integration's unittest suite on the first Python 3.11 or later on your
  PATH; skipped without one

A `test-scripts` or `test-sdk` check that fails doesn't stop the others; the goal names the ones that failed.

### Deadlines and hung tests

Each `swift test` runs under `scripts/test/with-deadline.sh` with a deadline: 20 minutes for the unit tests, 8 for
`OSMatesApplicationTests` and `OSMatesHypervisorTests`, 5 for the repository checks, 10 for the timing tests, 20 for the
fuzz corpus, and 15 each for the capture and Metal packages, whose builds count in theirs. The two runs of
`make test-swift` fit CI's 30 minutes for the step together. Past its deadline the script samples every test process of
the run with `/usr/bin/sample`, prints the samples and keeps them in `.build/test-results`, ends the run and exits 124.
For a run whose test process crashes, its events show the tests that were running.

Only the fuzz corpus run sets `SWIFT_BACKTRACE=enable=yes`, so that a child that traps prints its file and line. In the
other runs the backtracer makes the slow-input exit tests of `FuzzRunnerTests` end with success, and makes macOS tools
such as `tar` and `ssh-keygen` print a warning into the output their tests read.

Each run also writes Swift Testing's events to `.build/test-results/<run>.jsonl` (`unit`, `application-hypervisor`,
`repository`, `timing`, `fuzz`, `capture`, `metal`), one JSON line per event as it happens, so the file is whole up to
the moment a run is ended. A goal replaces only its own runs' files. The tests a run started and never ended:

```sh
jq -r 'select(.kind == "event") | .payload | select(.kind == "testStarted" or .kind == "testEnded")
  | "\(.kind) \(.testID)"' .build/test-results/unit.jsonl | sort -k 2 | uniq -u -f 1
```

On CI each test step has its own limit, Show toolchain prints the runner's core count, and a failed job uploads these
files ([CI checks](#ci-checks)).

Work that blocks runs on a thread of its own, never on Swift's cooperative pool. That pool has one thread per core: on
a runner with few cores, a handful of blocked threads stop every test in the process, and a `.timeLimit` trait, which
needs the pool to fire, never ends them. `OSMatesTesting` has `TestThread` for blocking work, `LoopbackPeer` for a
socket whose reads and writes wait on a dispatch source, and `FakeGate` for a fake's hold. `PlayedAgent` in
`OSMatesGuestAgentTests` plays the agent's end of a socket pair on a `Thread`, with a read limit (`SO_RCVTIMEO`). A
time limit's cancel does not end a continuation that ignores it either: Network.framework never ends a read that
nothing answers, so `Loopback.read` in `OSMatesEgressTests` ends at its bound or the test's cancel and cancels its
connection. Every wait has a bound and passes a cancel on
([Code conventions](conventions.md#rules-every-change-follows)).

A system call can block too. With low-latency rate control, VideoToolbox's first compression session makes a reaction
observer that lists the Mac's cameras through CoreMediaIO, and on hosted runners that list sometimes never comes:
views waiting for it once held every thread of the pool until the unit run's deadline, and every later session of the
process waits behind it. `ViewStream` makes each session on a thread of its own and holds its view as
`encoderUnavailable` when none comes within 5 seconds ([ADR-0174](../adr/0174-remote-view-and-control.md)). It and the
view sources take the encoder's factory, and `ViewStreamTests` and `ViewSourcesTests` give them one that answers each
frame at once. `LowLatencyEncoderTests` and `RendererFramesTests` make the hardware encoder's sessions with
VideoToolbox's default rate control, which lists no camera, and `LowLatencyEncoderTests` checks that a view's encoder
asks for low latency.

`LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` narrows the pool, so a test that blocks it hangs on any Mac. Use it to check
that every run ends: tests that measure wall-clock time fail under it.

### Time in tests

A loaded runner stretches every real wait, so a test that sleeps for an answer or checks how long something took by
the Mac's clock fails there and nowhere else. Time a test needs passes on a clock it moves:

- Code that waits on time takes the clock it counts, as a `Clock` parameter or its `Timing`'s or `Limits`' `clock`, and
  the real one by default. `VirtualMachineRunner` and `VirtualMachineSupervisor` count every wait, deadline and age of a
  run on their `Timing.clock`, the suspending clock unless a test gives another (ADR-0109), and the runner hands its
  clock to a macOS set-up and to its displays' changes, whose tries after a sign-in last 5 seconds of it. A job's wait
  for its end or its output, and a throwaway run's waits for its clone's start and desktop, count on the supervisor's
  clock. Guest agent replies, MCP limits, Virtualization.framework's start limit, vmnet calls, a pairing dial, keyboard
  turns and handovers, a network link's cycle, a recording's looks, the notices' hang and memory waits, the summary of
  a guest's refused requests, Activity's tail interval, a forward's UDP idle, retries and notices, and a diagnostics
  collection's bounds wait the same way. Leases, the agent pointer's pace and a sign-in's verification and focus
  rounds stay on the Mac's time, and so do the runner's re-checks of its own state every 50 to 100 ms, whose deadlines
  count on its clock.
- A test hands such code a `ManualClock` from `OSMatesTesting`, waits until `sleepers` says the code waits on it, with
  `untilSleepers(_:)` rather than a timed `eventually`, and moves it with `advance(by:)`. A limit is checked on that clock: moved to just short of it, the
  waiter still sleeps; moved the rest of the way, it answers. "Nothing happens meanwhile" moves the clock past the time
  and looks, rather than sleeping and looking.
- A running machine's heartbeats and guest monitor wait on the runner's clock too, so on a `ManualClock` they go round
  only as it moves. `RunnerWorld` in `OSMatesApplicationTests` runs a machine on the fake engine with the tests' timing
  and the clock a test gives, and `drive(_:by:until:)` moves a clock a step at a time while something sleeps on it,
  until what the test waits for holds.
- The fakes that take a while to answer, such as `FakeGuestAgent`, `FakeMachine`, `FakeMachineControl` and
  `FakeNetworkProvider`, wait on their `clock`. A test holds an answer in flight for as long as it needs, and lets it
  go by moving that clock. `FakeWorkerLauncher` tells a worker's exit as the event the supervisor's waits for a worker
  take, and counts those waits.
- A test that waits for something to happen, not for time to pass, waits for the event: a scripted guest agent holds
  its reply until the test signals it, a download's cancel waits until the partial file has its bytes, a stop that
  waits for a snapshot is seen waiting by the runner's `agentWaiters`, a machine's second setting change by the
  supervisor's `turns`, and a throwaway clone's desktop changes at the run's waits for its agent, through the fake
  machine control's `onAgentWait`. A model's observable state is waited for with `observing(until:)` from
  `OSMatesExpectations`, which looks again at each change of what its condition read: a target's `@MainActor` suites
  share one main thread, and on CI's 3 cores a library model's load waited more than 3 seconds for its turns. A fake's
  count is waited for the same way, through a `CountWatch` it keeps: the clock's sleepers, the Dock tile's pictures,
  the calls a fake machine control holds, and the requests and held listings of the presentation tests'
  `ForwardingService`.
- Each module keeps a test or two on the real clock, with bounds that only tell one outcome from another, so that the
  default clock's wiring still runs.

Remote sessions, the update transition, job queue creations and a guest's revert and restart requests still wait on
the Mac's clock, and with every `OSMatesApplicationTests` test started at once their bounds run out. The USB input tests
of `OSMatesHypervisorTests` wait for a guest's thread to take keyboard reports, and with the target's 1,100 tests
started at once on CI's 3 cores they waited 12 to 13 seconds for a turn, past `eventually`'s 10. Both targets run 24
tests at a time. `DisplayStream` and `VolumeMonitor` still wait on the Mac's clock too.

### Other unit test settings

The tests of the shared modules in `Packages/OSMatesCore` are in `Packages/OSMatesKit/Tests` with the others.
`swift test` links those modules as one library, `libOSMatesCore.dylib`, as the programs load `OSMatesCore.framework`.
`AppSignatureTests`, which copies a helper into an app's `Contents/Helpers`, and `make integration`'s
`OSMatesStateProbe` carry the library beside them, where they find it
([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)).

The integration suites are in `Packages/OSMatesIntegration`, which no unit test build compiles
([Guest tests](guest-tests.md)). Their plans and manifests, which decide without a machine, are in
`OSMatesIntegrationSupport`, and `OSMatesIntegrationSupportTests` runs with the unit tests.

Swift Testing runs a target's suites, and the tests of a suite, at once, unless `.serialized` puts a suite's tests in
turn. The Images suites that download, unpack and convert disks stay in turn: run at once on CI's 3 cores, their waits
for a partial download or a stub diskutil ran past their bounds. A test that changes the process's signal dispositions
does it in an exit test's process of its own.

A unit test that needs a volume of its own attaches a small HFS+ disk image, or an ExFAT one for a volume that allocates
a file's whole size when it is set. None is APFS: macOS keeps each APFS container a disk image brings in the kernel
after its eject, until the Mac restarts, so every run would add more. `AttachedVolume` attaches a writable one, another
volume than the library's, and the `AttachedVolumes` suite shares one through its `SharedVolume` trait, its tests one at
a time, rather than attaching one for each test. The launch agent and app signature tests mount a read-only one, as a
downloaded release is.

`ScanoutHDRLookTests` shows an HDR test pattern in EDR for you to look at, with `make virgl`'s libraries.
`make hdr-look` runs it for `HDR_SECONDS` (20); it runs only with `OSMATES_HDR_LOOK` set to the seconds to show it
([ADR-0206](../adr/0206-retina-and-hdr-displays-for-windows.md)).

Two sets of fixtures in `Packages/OSMatesKit/Tests/OSMatesDomainTests/Fixtures` hold generated files whole, and each
test checks its generator against its file byte for byte:

- `Reports`, the reports osmates.com's tests read, which `OSMATES_WRITE_REPORT_FIXTURES=1` rewrites from the encoders
  ([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)).
- `Answers`, every seed, answer file and set-up script a Linux or FreeBSD guest is given (cloud-init, Subiquity,
  Kickstart, Agama, Omarchy, nuageinit and the desktops' set-ups), which `OSMATES_WRITE_ANSWER_FIXTURES=1` rewrites from
  the generators. A change to a generator shows in review as its files' diff: read every changed line before you commit
  a rewritten file. The tests beside them keep what a rewritten file could lose in a long diff: what a script must never
  hold, the lines an ADR or a stated reason asks for, how a value is quoted, and the scripts run against fake commands.
  `AnswerFileFixtureTests.isValidShell` reads every script with `/bin/sh -n` and `/bin/dash -n`, the `/bin/sh` of Debian
  and Ubuntu guests.

In Xcode, `OSMates` is the only scheme. Product > Test, and the test tools of Xcode's MCP server, run the package's
unit tests through the scheme's test plan, `UnitTests.xctestplan`. Run `make libtpms` before the first test on a
fresh clone, and again after `scripts/build/build-libtpms.sh` or the OpenSSL or libtpms manifest in `ThirdParty` changes.

See [Code conventions](conventions.md#rules-every-change-follows) for test frameworks and coverage requirements.

## UI tests

`make uitest` builds and signs the app, registers its daemon, runs `UITests.xctestplan` and unregisters the daemon. UI
tests drive the app, which needs Automation Mode without authentication: `make uitest` stops first while
`automationmodetool` says it asks for authentication, which hangs the test runner, until you run
`sudo automationmodetool enable-automationmode-without-authentication` once and allow Xcode Helper under Privacy &
Security > Device Control and Data Access. Keep the screen unlocked while they run. Leave no other app's window on the
display OSMates opens on: before each click XCTest asks for the element under points there, and an app that does not
answer costs a minute a point. The test runner runs without App Sandbox
(`OSMatesUITests/OSMatesUITests.entitlements`), and `make uitest` stops if Xcode signs it with the sandbox: it
starts `osmates`, `defaults` and `diskutil` as you would, and a sandboxed runner's children would inherit its sandbox.
macOS asks you once to let the runner use your Downloads folder. Run no other `swift test` or `xcodebuild test`
meanwhile: Xcode reports their crashes, such as the fuzz runner's deliberate ones, as the running UI test's. The UI
tests' bundle carries its own signed `OSMatesCore.framework`: the runner has the hardened runtime, whose library
validation refuses the linker-signed copy in `PackageFrameworks`
([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)).

`MenuBarUITests` need OSMates allowed in System Settings > Menu Bar. `UITEST_FILTER` runs some classes or tests, such
as `make uitest UITEST_FILTER="OSMatesUITests/AcknowledgmentsUITests OSMatesUITests/UpdateSheetUITests"`. They use
your library, with machines of their own that they delete, and close a worker's window through Accessibility, which
the test runner needs.

### Installations and machine windows

`OSMATES_WINDOWS_ISO` and `OSMATES_MACOS_IPSW`, naming files in `~/Downloads`, add `InstallUITests`, which install
through the app once per item and check the privacy log as `IntegrationTests.Library` does.

`OpenedFileUITests` drags files from Finder onto the library, the creator and the Dock, opens them with OSMates and
resets the app's Downloads decisions; run it with no machine running, and with `OSMATES_WINDOWS_ISO` it opens a clone
of Microsoft's ISO in `~/Downloads` up to the Windows form
([ADR-0122](../adr/0122-file-opening-selects-machine-creator.md)).
`VirtualizationWindowUITests` and `EngineWindowUITests` run the Linux test guest, which `make uitest` builds, and the
engine's firmware in a machine's window; they skip while another machine's worker runs, so stop every other running
machine first. A machine that an earlier UI test started from a spec file and left running is turned off before they
decide, and a worker such a test left with its window after a stop is quit; a test that cannot end its own worker
fails. A window the tests start with the CLI opens released and takes no keys until it is clicked while key, so a test
clicks its display twice to type in it
([ADR-0074](../adr/0074-input-lifetime-and-background-windows.md)).

`EngineQuitUITests`, `TestGuestQuitUITests` and `HeadlessQuitUITests` skip the same way; the two that quit as a logout
does send the worker a quit Apple event, and skip, naming the consent, unless the test runner may already send Apple
events to the worker, which they never ask for ([ADR-0091](../adr/0091-quitting-a-machine-asks-first.md)).

### Navigation and agent control

`SnapshotBrowserUITests`, `MachineSettingsUITests` and `AppLinkUITests` make Debian machines of their own, and one
allows the test runner on its machine and runs an agent session through `osmates mcp`
([ADR-0079](../adr/0079-snapshots-and-machine-settings.md)). `KeyboardShortcutsUITests` posts ⌘Tab and ⌘Space as a
keyboard does, which needs the test runner trusted for Accessibility too, and checks what the worker's trust gives: run
it once before allowing OSMates in Privacy & Security > Device Control and Data Access, through Machine > Keyboard
Shortcuts > Allow System Shortcuts…, and once after. `BackgroundWindowUITests` posts clicks, keys and ⌘Tab the same way,
moves the library's window off the machine's display through Accessibility, and needs the same trust.

`VirtualizationAgentControlUITests` and `EngineAgentControlUITests` drive the same two machines through a real
`osmates mcp` session, which allows the test runner on its machine with `osmates agents allow`, bring Finder to the
front and click the display as a person does, and read the worker's debug lines of the agent's pointer and its input
with `log stream --level debug`. They never touch the display before the agent's first call, since a lease that starts
within 30 seconds of the person's input starts paused. `LibraryAgentControlUITests` runs only with
`OSMATES_UITEST_AGENT_MACHINE` naming a running Windows machine, signed in with Notepad in front, which it leaves
running ([ADR-0085](../adr/0085-the-agents-pointer-and-taking-control.md)).

`LibraryUITests.testAThirdMacOSMachineWaitsForOneToStop` runs only with `OSMATES_UITEST_MACOS_MACHINE` naming a stopped
macOS machine, such as the macOS base, which it clones three times. `OSMATES_UITEST_WINDOWS_MACHINE` naming a stopped
Windows machine adds `MachineSettingsUITests.testWindowsNamesItsProcessorAndSoundAppliesAtOnce` and
`AgentRecordingsUITests.testATreeTheAgentReadIsAnOutline`, which clone it and delete the clone. The plan ends a UI test
after 20 minutes and an install after 2 hours. A test scrolls a form control into view with `UITestSupport.reveal(_:in:)` before
clicking it; `UITestSupport.audit` drops only what a plain SwiftUI app shows too on that macOS build, each entry
naming it. It scrolls a text its window does not show whole into view before it judges its contrast, and fails one no
scroll shows; a test whose form scrolls audits again with the form's last section revealed. `AuditReadingTests`
holds the audit logic's own tests, which need no app. `AccessibilityAuditTests` and
`MachineWindowAccessibilityAuditTests` audit every window and sheet. `KeyboardAccessUITests` walks the main flows by
keyboard: it needs Keyboard navigation on in System Settings > Keyboard, which AppKit reads from the global settings
alone (`-AppleKeyboardUIMode 2` in the argument domain leaves it off), and fails at once with that reason otherwise. It
reaches toolbar items with ⌃F5, so "Move focus to the window toolbar" must be on too, and reads focus through the
Accessibility API, so the test runner needs Accessibility access. CI compiles the UI tests with `make build-tests` and does not run them.

### Writing UI tests

Every UI test class is a `UITestCase`, which turns continueAfterFailure off only for a sync test's body: a failure in
async code on the main actor with it off hangs XCTest until the 20-minute allowance kills the runner. Async code fails
a precondition with `UITestSupport.require`, which throws, and an async test turns continueAfterFailure on first.

`XCUIApplication.open(_:)` launches the app again, so a test hands a running app a file or a link with
`UITestSupport.open(_:)`, which fails when macOS does not hand it over.

A test that changes a default other tests or you read, such as `QuitChoice`, `WelcomeFinished` or a Debug `osmatesd`'s
`TestRoomToRun`, calls `restoresDefault(_:_:)` before it changes it, which registers a teardown block that writes the
old value back, or deletes the key, after a failure too; never a `defer`, which a failure that stops the test passes
over. Teardown blocks run last in, first out, before `tearDown`, so a clean-up that writes such a default, as
registering `osmatesd` writes `RegisteredDaemonBuild`, is a block registered after the restore. Every test restores
`SettingsPane`, which choosing a pane in the Settings sidebar saves. A Debug override an earlier test left
(`TestRoomToRun`, the worker's `TestVolumeReserve` and `TestHostSleep`) is removed before the next test starts, which
records whose it was. A native Open or Save panel goes through `UITestSupport.choose(_:in:)` or `save(as:in:)`: Go to
Folder takes the path pasted, since an input method such as Telex turns a typed `/Us` into `/Ú`, and each step waits for
the panel before the next. A menu item is found under the menu the test opened, never across the app, where the Machine
menu, the status item's menu and a window's menus share titles. `UITestSupport.audit(_:window:)` with a window audits
that window, its sheets and what no window holds; a window behind it is audited by its own test in front.
`AgentActivityUITests` measures the Activity table over a Debug fixture trail of 10,000 calls in a folder of its own
(`-TestActivityTrail`), never your trail, and times each change by the app's own journal (`-TestActivityJournal`), from
the click or key to the table laid out and drawn with it, with the main thread answering within 250 ms; `make test` runs
the same steps over the model and the AppKit table in `ActivityTableTimingTests`, alone after the other unit tests,
whose main thread work would count as its own. `LibraryUITests` audits the empty library with `-TestEmptyLibrary`, which
lists none of your machines. A machine window test writes the worker's toolbar configurations back in `tearDown`, once
the worker ended. A drag into the app fails at once when no view of it took the file, which a Debug app logs
(`-TestDropLog`).

Text the person reads is in the text color: a grouped form draws a row's value, a toggle's description and a footer in
the secondary color, which the audit measures below 4.5:1 on macOS 27. Interface's `ReadableRow` draws a value in
it.

A view whose identifier names a container is `.accessibilityElement(children: .contain)`: otherwise SwiftUI gives that
identifier to each child in place of its own. Tests read a static text through `UITestSupport.text(of:)` and match one
through `UITestSupport.texts(_:_:)`: macOS puts its string in value, not label.

### Onboarding and menu bar

UI tests launch the app through `UITestSupport.application()`, which passes `-WelcomeFinished YES` so that no test
meets the Welcome window and none writes your defaults. `OnboardingUITests` launches without it: it deletes your
`WelcomeFinished`, `WelcomeGoal` and `RegisteredDaemonBuild` and puts them back, unregisters `osmatesd` and lets page
2's Continue register it, walks the pages with their skips to the library, checks that a quit leaves the welcome to the
next launch and that its close opens the library, copies the app onto a read-only disk image of its own, where it asks
to be moved and quits ([ADR-0213](../adr/0213-drag-to-install-disk-image.md)), and ejects it, and downloads Debian 13
again (about 300 MB) for the template for agents, which it deletes, so run it with no other machine running
([ADR-0236](../adr/0236-welcome-window-asks-the-goal.md)).

`MenuBarUITests` show the menu bar extra through the argument `-ShowsMenuBarExtra YES`, which writes nothing either;
the test that turns it on in Settings deletes your `ShowsMenuBarExtra` and puts it back, and the one whose start is
refused sets a Debug `osmatesd`'s `TestRoomToRun` and removes it. `OSMATES_UITEST_WINDOWS_MACHINE` naming a stopped
Windows machine, such as the Windows base, adds `testSuspendsAndResumesAWindowsClone`, which clones it, suspends and
resumes the clone from the menu and deletes it
([ADR-0111](../adr/0111-running-machines-in-menu-bar.md)).

### Pointer input

`PointerUITests` post keys, clicks, trackpad scrolls and moves as the hardware does, which needs the test runner
trusted for Accessibility: `VirtualizationPointerUITests` on the Linux test guest, and `EnginePointerUITests` on a clone
of the machine `OSMATES_UITEST_WINDOWS_MACHINE` names, signed in with the Windows suite's input recorder, which they
delete after. If `testCapturePointerSendsRelativeMotion` sees no relative motion, `log stream --level debug --predicate
'subsystem == "com.osmates.OSMates" AND category == "input"'` shows whether the posted moves reached the view as
"held move" lines; posted moves may lose their deltas while the pointer is held, and a hand check with a real mouse
then stands in ([ADR-0113](../adr/0113-precise-scrolling-and-relative-pointer-capture.md)).

### Diagnostics, reports and notifications

`DiagnosticsUITests` save Help > Collect Diagnostics…'s archive through the save panel and run `osmates diagnostics`
beside it: in Debug builds both read their report folders from `OSMATES_TEST_DIAGNOSTIC_REPORTS`, which the tests point
at a copy of the anonymized reports in `Packages/OSMatesKit/Tests/OSMatesDomainTests/Fixtures/Diagnostics`, as
`UpdateSheetUITests` serve an earlier `osmatesd` from a plan file
([ADR-0100](../adr/0100-shared-diagnostics-archive-for-all-clients.md)).

`ReportsUITests` and `OnboardingUITests.testReportSwitchesStartOffAndEachPagePassesTheAudit` give a Debug app the
`TestReportsFolder` default: its reports go into that folder's `posted/` in place of osmates.com, its outbox is that
folder's `Reports/`, and `TestReportsAccepts` names the kinds the folder takes, or `none`. They delete the folder's
defaults suite, `com.osmates.tests.<folder>`, after each test. A Debug build without the default says it doesn't send
reports; only the release sets `OSMatesReportsURL`
([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)).

`NotificationsUITests` replay notices from the file a Debug app's `TestNoticeFixture` default names, in place of
`osmatesd`, each step once the test made the file it waits for, and read what the app posted, skipped and withdrew from
the lines it writes to the file its `TestNoticeLog` default names; both go in as launch arguments, so none writes your
defaults. They make Debian machines of their own, and the hang test brings its machine's window in front through the
worker's application proxy, so stop every other running machine first. Allow OSMates to notify in System Settings >
Notifications and keep any Focus off while they run;
`testTheBannerShowsInNotificationCenter` looks for the banner in Notification Center and skips when none shows within
10 seconds. `AppLinkUITests.testAQuestionGoesToItsMachinesThread` reads the same log. `IntegrationTests.Notices` needs
a Debug build: it writes `TestNoticeLog` to the app's defaults, since `osmatesd` opens the app, `TestLibraryFree` to
`com.osmates.OSMates.Daemon`'s, which a Debug `osmatesd` reads as the library volume's free space at each room check,
and `TestMemoryAllowance`, by its machine's identifier, to `com.osmates.OSMates.Worker`'s, which a Debug worker reads
as its machine's memory allowance at each read, and deletes all three at its end
([ADR-0110](../adr/0110-daemon-decides-app-delivers-notifications.md),
[ADR-0149](../adr/0149-worker-memory-budget-and-notifications.md)).

A Debug `osmatesd` reads `TestSoftwareUpdateListing` from `com.osmates.OSMates.Daemon`'s defaults: the path of a
file whose text it takes as every macOS guest's `softwareupdate --list`, for a guest Software Update offers nothing.
Delete it when the check ends ([ADR-0133](../adr/0133-macos-snapshots-before-os-updates.md)).

A Debug `osmatesd` reads `TestUpdateFeed` from `com.osmates.OSMates.Daemon`'s defaults at its launch: the path of an
appcast file it reads in place of the feed, without Sparkle's key, once its last read is a day old. A release there
newer than the build notifies once, sets the Dock badge, and shows in `osmates status`, the Update item, the badge on
Check for Updates… and the row in Settings > Updates. A Debug app has no Sparkle, so its Update buttons stay disabled.
Without the default, a Debug `osmatesd` checks nothing. Delete `ReleaseCheck` from the same defaults to check at the
next launch, and both when you're done ([ADR-0240](../adr/0240-osmatesd-finds-newer-releases.md)).

A Debug `osmatesd` reads `TestMacOSVersion` from `com.osmates.OSMates.Daemon`'s defaults at its launch, such as
`26.4`, and takes this Mac for that macOS when it is earlier than the Mac's own: the app, the command line, MCP and each
worker then follow the previous macOS's paths, as on a Mac on 26 ([ADR-0221](../adr/0221-current-and-previous-macos.md)).
Unit tests reach the same paths with an injected `HostMacOS`, and CI's macOS 26 job runs the host-side suites on macOS
26 itself ([CI checks](#ci-checks)). With no Mac on 26, these are how a release checks macOS 26, in
[Check on the previous macOS](releasing.md#check-on-the-previous-macos). Delete the default and restart `osmatesd`
after.

`CloudImages.runsAnX86ProgramThroughRosetta` needs a Debug build too: it writes `TestRosettaAvailability` to
`com.osmates.OSMates.Daemon`'s defaults, which a Debug `osmatesd` reads in place of the Mac's answer for Rosetta for
Linux at each start, and deletes it at its end. Its x86_64 program is bytes the test writes; nothing x86_64 is
downloaded, and `runsTheFixtureOnFedoraWithSELinux` installs podman, an arm64 package, in a guest that lacks it
([ADR-0134](../adr/0134-optional-rosetta-for-linux-programs.md)).

## The official build

`make edition` builds the official app with the [private package](building.md#editions). These integration filters
use Pro features or the account, so they must pass on that build too:

| Filter | What it uses |
|---|---|
| `IntegrationTests/AccountCommands` | `osmates account` and its subcommands, from a `TestAccount` |
| `IntegrationTests/Watchdog` | Watchdog restarts |
| `IntegrationTests/Recording` | Recording export |
| `IntegrationTests/Credentials` | Credentials |
| `IntegrationTests/Update` | Updates finished without the app; needs `make update-variant` first |
| `IntegrationTests/Windows/checksWindows` with `OSMATES_WINDOWS_STEPS=recording` | Recording export on Windows |
| `IntegrationTests/ReleaseSoak` | The account's activation file, through `make soak` |
| `IntegrationTests/WeekSoak` | The account's activation file, through `make soak-week`; a Release `osmatesd` needs an imported activation file and the Mac signed out |

```sh
make edition
make update-variant
make integration INTEGRATION_FILTER='IntegrationTests/(AccountCommands|Watchdog|Recording|Credentials|Update)/'
```

The Windows and soak rows run on their own, with the setting or `make` goal their row names.

The Debug suites get Pro from the `TestEdition` the run sets. A Release `osmatesd` doesn't read it, so the release soak
of the official app needs an activation file for the ID `osmates account machine-id` prints. Make it on the TablePro
Account at account.tablepro.app. A file made before the move to it still verifies:

```sh
OSMATES_SOAK_OFFLINE_FILE=~/Downloads/osmates-offline-<12 hex>.jwt OSMATES_WINDOWS_ISO=<the ISO> make soak
```

With `OSMATES_SOAK_OFFLINE_FILE` set, `make soak` builds the app as `make edition` does. Before the clone's first
start, the run calls `osmates account import <file>` with the app's own command line, then checks that
`osmates account show --json` says Pro on a Mac signed out of its account. The file's path and SHA-256 go into
`report.json` and `record.json`. In `record.json` the path starts at `~`, and the machine ID in the file's name reads
`<machine>`. A resumed run doesn't import again, and a run with another file, or none, starts over.

The release soak of an app with an account refuses a Mac signed in to it, with or without the file, since a signed-in
`osmatesd` rotates its refresh token in the login keychain. An import writes nothing to the keychain: the file goes
into `~/Library/Application Support/OSMates/Account` and keeps this Mac on Pro after the soak, until it runs out. A
build without the private package ignores the variable.

## SDKs and integrations

Each package in `sdk/` and `integrations/` has its own tests. They run against a fake of `osmates`, with no machine
and no build of the app ([ADR-0182](../adr/0182-outside-programs-drive-the-command-line.md)), so they need no Mac.
They run on Linux, and on Windows in WSL, since Windows itself can't run the stand-in `osmates` scripts they start. Run
each command in the package's folder.

| Folder | Command | Needs |
|---|---|---|
| `sdk/python` | `python3 -m unittest discover -s tests` | Python 3.9 |
| `sdk/typescript` | `npm ci`, then `npm run typecheck`, `npm test` and `npm run lint` | Node 22.18 |
| `integrations/vagrant` | `rake test`, or `ruby -Ilib -Itest test/<name>_test.rb` for one file | Ruby 2.6, without Vagrant |
| `integrations/hermes` | `python3 -m unittest discover -s tests` | Python 3.11; the provider and environment tests need `HERMES_AGENT_REPO` naming a Hermes Agent v0.23.1 checkout, and skip otherwise |

`make test-sdk` runs all four through the scripts in [Unit tests](#unit-tests), each package's commands from the table.
The TypeScript, Vagrant and Hermes scripts say they skipped when their tool is missing; CI's SDKs job installs Python
3.12 and Node 22.18 beside the image's Ruby, and fails when one skips. The Python SDK's Anthropic, OpenAI and Harbor
tests run when those SDKs are installed at the versions `pyproject.toml` pins, and skip otherwise, on CI too. The
TypeScript suite type-checks against the vendor SDKs that `package-lock.json` pins.

The examples in `sdk/python/examples` and `sdk/typescript/examples` run a task on a real clone. Run them by hand after a
change to a driver, as each README says.

## Interface checks

No test renders the interface into images ([ADR-0047](../adr/0047-library-window-and-machine-creator.md) point 2). A
view of `OSMatesInterface` is checked by behavior tests, which `make test` runs, and on the real running window.

The behavior tests are in `Packages/OSMatesKit/Tests/OSMatesInterfaceTests`, over the fixture models in its `Fixtures`
folder:

- The words suites, `<Area>WordsTests`, check what a view says in each state.
- `SettingsNavigationTests` and `MachineSettingsNavigationTests` check that a chosen result scrolls into view and that
  Back brings it into view again, in each window's content that `SettingsWindowHost` hosts at its shortest size.
- `SettingsIndexTests` lays out every Settings pane in its fixtures' states, and `MachineSettingsIndexTests` every
  Machine Settings pane that each state of `MachineSettingsFixtures` shows, and checks each search's index against what
  the panes show ([ADR-0217](../adr/0217-settings-sidebar-and-search.md),
  [ADR-0219](../adr/0219-machine-settings-sidebar-search-and-history.md)).
- `FinishUpdatingLayoutTests` checks that Finish Updating's tables fit their views, and `MachineWindowChromeTests` that
  in the machine's smallest windows its state pages stay reachable and its title bar accessory cuts no button.

A test that hosts a SwiftUI view puts it in a window that is never ordered on screen, so it needs no screen and no
Screen Recording permission. It waits for the layout with `ViewSettling.settle` from `OSMatesTesting`, which turns the
main run loop until the view's frames, or what the test reads, stay the same, and throws at its limit or on a cancel,
never with a fixed number of sleeps or run loop spins. Every hosted view takes the one main thread, so a test hosts
only the states its check needs.

A change to what a person sees is checked on the build's running window, in light and dark. Only there does the window
server draw what a hosted view lacks: the title bar, the toolbar with Back, Forward, the title and Machine Settings'
subtitle, the search field under the traffic lights, the window buttons, the menus, a sheet's presentation, Liquid
Glass behind other windows and a selected row's emphasis
([ADR-0218](../adr/0218-settings-window-toolbar-and-history.md),
[ADR-0219](../adr/0219-machine-settings-sidebar-search-and-history.md)).

- Open Settings with `open -a <app> osmates://account` and a machine's settings with
  `open -a <app> "osmates://machine/<id>/settings?pane=<raw value>"`, naming the build, since `open` alone hands the
  link to the copy Launch Services picks.
- Machine Settings shows its panes only when osmatesd is the same build as the app; another build's osmatesd answers
  that it is another build, and the window says the background service isn't responding. Register the build's osmatesd
  first, as [Troubleshooting](troubleshooting.md#the-daemon-runs-another-copy) says, and the one it replaced again
  after.
- Find the window's id among the windows `CGWindowListCopyWindowInfo` lists for the app's process, capture it with
  `screencapture -o -l <id>`, and read frames, roles and menu items from the accessibility tree.
- A Debug app launched with `-TestAppearance dark` or `light` draws its windows in that appearance without changing the
  Mac's, which `-AppleInterfaceStyle` no longer does on macOS 27.

## Fuzz testing

Use the [threat model](../threat-model.md#parsers) to find a parser's target and
[coverage gaps](../threat-model.md#not-yet-fuzzed). The design is in
[ADR-0103](../adr/0103-fuzzing-parsers-of-untrusted-data.md).

### Swift targets

`make test-fuzz-corpus` runs each target's committed corpus in `Packages/OSMatesKit/Fuzz` and seeded mutations, in a
`swift test` of its own on the unit tests' build. A module's targets run in that module's test process, each in a child
process of its own, at most `OSMATES_FUZZ_JOBS` (4) at once, with 400 mutations unless the target sets another count.
A target's time limit counts the rounds of its module's targets, a slot at a time.

`make fuzz` runs each target for `FUZZ_SECONDS` (60) with libFuzzer's coverage under AddressSanitizer.
`FUZZ_TARGETS=xhci,nvme-prp` selects targets; `FUZZ_JOBS` sets how many run at once. Use `make fuzz-swift` for
Swift targets only. The first run downloads libfuzzer-sys' crate, checks its SHA-256 and builds libFuzzer with
Xcode's clang into `.build/fuzz/libfuzzer`, with the package in `.build/fuzz/swift`. libFuzzer is a dynamic library
there, `libFuzzer.dylib`, which the test bundle and `libOSMatesCore.dylib` both link: one copy registers the coverage of
the shared modules and of the rest, and libFuzzer's `INFO: Loaded N modules` counts both
([ADR-0220](../adr/0220-shared-framework-and-arm64e-helpers.md)).
Each input has a 10-second limit enforced by the harness's watchdog. An allocation over 512 MiB is a finding.

A finding fails its target's test case with the input and the end of the child's standard error attached.
Inputs of 4 KiB or less also appear as base64 in the test issue. Under `make fuzz`, a copy and its standard error
land in `.build/fuzz/findings/<target>/crash-<12 hex digits of SHA-256>`.

To replay one input in the test process and print the failing line:

```sh
OSMATES_FUZZ_REPLAY=<target>:<file> SWIFT_BACKTRACE=enable=yes swift test --package-path Packages/OSMatesKit --filter FuzzTests/replays
```

Use `make fuzz OSMATES_FUZZ_REPLAY=<target>:<file>` to replay it under AddressSanitizer.
A fixed finding joins the corpus as `Packages/OSMatesKit/Fuzz/<target>/crash-<12 hex digits>`.
Only add to these inputs; never rewrite them. Add a unit test in the device or parser suite when the guest sees the change.
After a target's encoding changes, regenerate its `seed-<label>` files:

```sh
OSMATES_FUZZ_WRITE_SEEDS=1 swift test --package-path Packages/OSMatesKit --filter FuzzTests/writesSeeds
```

### Guest agent targets

The `agent_*` targets live in `osmates-agent/fuzz`, a cargo-fuzz crate with a pinned nightly in its
`rust-toolchain.toml`. Their bodies are in `osmates-agent/src/fuzzing.rs` and their committed corpus in
`osmates-agent/fuzz/corpus/<target>/`.

`make fuzz` installs cargo-fuzz into `.build/cargo-fuzz` and the nightly through rustup, then runs the agent targets
after the Swift targets with AddressSanitizer, `-timeout=10` and `-malloc_limit_mb=512`.
`make fuzz-agent` runs only the agent targets; `make fuzz FUZZ_TARGETS=agent_gitignore` runs one.
New inputs land under `.build/fuzz/agent`, with findings in `.build/fuzz/agent/findings/<target>/`.
`make fuzz OSMATES_FUZZ_REPLAY=agent_<target>:<file>` replays one input through `cargo fuzz run`.

`cargo test` replays every committed input on the pinned stable toolchain, each within 10 seconds,
so `make test` and CI need no nightly. Run `OSMATES_FUZZ_WRITE_SEEDS=1 cargo test writes_seeds`
from `osmates-agent/` to regenerate seeds.

### Add or change a target

New or changed code that reads untrusted bytes updates its [threat model row](../threat-model.md#parsers) and fuzz target.
This includes guest data, disks, network traffic, downloads, handed files and links, and MCP messages.
For Swift, add a `FuzzTarget` to the code's test module, its registry and `FuzzTests` suite, and to
`FuzzCorpus.suites`. Build seeds as the unit tests drive the parser, write them with the command above,
then run `make fuzz FUZZ_TARGETS=<target>`.

## CI checks

CI runs on GitHub-hosted runners for every pull request and every push to `main`, and by hand from the repository's
Actions tab. Its jobs read the repository and nothing else, and use no secrets
([ADR-0229](../adr/0229-public-repository-under-mit.md)). CI on a pull request from outside the team waits for a
maintainer to approve each run.

SDKs, Schemas, Docs links, Sign-off and Changes start at once. Lint, Frameworks, Agent and scripts and Agent on Linux
start after Changes, the four jobs that link the frameworks after Frameworks, and macOS 26 after Unit tests and App, so
a run takes about as long as its longest chain. A pull request whose files are all in `sdk/` and `integrations/` skips
every job after Changes, and SDKs, Schemas, Docs links and Sign-off check it on Ubuntu. The macOS jobs run on the
`xcode-27` runner, and macOS 26 on `macos-26`:

| Job | What it checks |
| --- | --- |
| Changes | Whether a pull request changes a file outside `sdk/` and `integrations/`, from the diff of its merge commit against the base, where a moved file counts at both paths; a push or a run by hand counts as one that does. |
| Frameworks | That GitHub's cache holds libtpms, the GPU renderer and DXMT for their scripts and manifests; one it lacks is built and saved as soon as it is built, the renderer after ANGLE. Unit tests, Timing, Integration build and App start after it. |
| Lint | `make lint`. |
| Unit tests | `make api-baseline`, then on one build `make test-swift` with `APIBaselineTests`, `make test-repository` with `ReferenceTests` and `make test-fuzz-corpus`, each step also after another failed. Before them it packs the bundles macOS 26 runs, with this Xcode's Swift Testing. |
| Timing | `make test-timing` on a build of its own, with the bounds a Mac has, then its figures in the log. Not a required check. |
| macOS 26 | The host-side suites `scripts/test/previous-macos.sh` lists, from the Unit tests build, on macOS 26.7.2: disk images through `diskutil` and `hdiutil`, ISO, UDF and WIM files, the import readers, seed images and the private mount folder. Then App's Debug build opens to its library window ([ADR-0247](../adr/0247-host-tests-on-macos-26-in-ci.md)). |
| Agent and scripts | `make test-agent` and `make test-scripts`, without the package's build. |
| SDKs | `make test-sdk` on Ubuntu, with Python 3.12, Node 22.18 and the image's Ruby; a suite that skips for a missing tool fails the job. |
| Agent on Linux | The agent's `cargo test --locked` on arm64 Ubuntu, where its Linux-only tests run too. |
| Integration build | `swift build --build-tests` of `Packages/OSMatesIntegration`; the suites themselves run locally, as they need a signed build and real VMs. |
| App | An unsigned `make build`, which it packs for macOS 26, `make docs-reference` and that `docs/reference` is committed, and `make build-tests`. |
| Schemas | The published schemas against JSON Schema 2020-12. |
| Docs links | Local Markdown links and anchors, with lychee offline. |
| Sign-off | Pull requests only: every commit that isn't a merge has a `Signed-off-by:` line with its author's name and email. |
| brew style, audit and livecheck | `make cask-check`, when the cask's files change. |

Every job and step has a time limit: 60 minutes for the Unit tests, Timing and Integration build jobs, 30 or less for
macOS 26 and each test step, 120 for App and 240 for Frameworks, which builds ANGLE when the renderer's cache is gone.
The jobs that link the frameworks restore them with `.github/actions/frameworks` and touch them, so make keeps them. A
failed Unit tests job uploads `.build/test-results` as the `test-results` artifact, a failed Timing job as
`timing-test-results`, a failed macOS 26 job as `previous-macos-test-results`, and a failed Agent and scripts job as
`agent-test-results` ([Deadlines and hung tests](#deadlines-and-hung-tests)).

No Xcode on the `macos-26` image has the macOS 27 SDK, so the macOS 26 job builds nothing. The Unit tests job uploads
the bundles of its suites as the artifact `previous-macos-tests` and saves Xcode 27.1's Swift Testing in GitHub's cache,
which only this repository's runs read; Xcode 26.6's lacks symbols the bundles use. The job runs each bundle with the
runner's `swiftpm-testing-helper` in a checkout at the same path, so `#filePath` and resource paths hold. A test of how
a macOS tool or file system behaves belongs in one of its suites. A hosted runner starts no virtual machine, so the
guest suites stay on the Mac.

The timing tests bound how long the main thread is held, and a hosted runner's speed varies from run to run: the same
build's steps read several times what they read on a Mac, more on a busy run than a quiet one. So they run in the Timing
job, apart from the unit tests, and a pull request can merge with it red. The bounds are the same there as in
`make test` on a Mac, where they still gate, and the job's log shows each step's figures
([ADR-0107](../adr/0107-agent-window-and-machine-access-settings.md) point 7).

The Unit tests job restores `Packages/OSMatesKit/.build` from GitHub's cache, keyed by the Swift toolchain and
`Package.resolved`, and saves it after a build when the cache lacks the key; the Timing job restores it too. A checkout
gives every source a new modification time, so the package's own modules build again; the cache keeps the
dependencies' checkouts and builds.

`make lint` checks the schemas with `scripts/check/check-schemas.sh`, which installs the `jsonschema` that
`scripts/check/jsonschema-requirements.txt` pins into `.build/schemas`, and the links with
`scripts/check/check-links.sh`, which runs lychee offline and skips without it. The Schemas and Docs links jobs run the
same checks on Linux. osmates/docs checks the user guide against `docs/reference` ([Write and update docs](docs.md)).

Every action CI uses is pinned to a commit, with its version in a comment beside it.
`.github/dependabot.yml` proposes the next version each week.

See also: [Development docs](index.md), [Guest tests](guest-tests.md), [Guest agent development](guest-agent.md).
