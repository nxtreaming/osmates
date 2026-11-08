# ADR-0047: The app is a library of machines over osmatesd, and a new machine is a creation the daemon keeps

- Status: accepted. Amends [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md) for install workers,
  [ADR-0014](0014-machine-bundles.md) point 2, [ADR-0017](0017-macos-machines.md) points 1 and 2,
  [ADR-0024](0024-windows-machines.md) points 1, 4 and 5 and its consequence on Downloads,
  [ADR-0031](0031-jobs.md) points 1 (a resume job, and a creation's step as its progress) and 9,
  [ADR-0035](0035-frames-events-and-input.md) point 7 and [ADR-0038](0038-xcode-test-plan.md) points 2, 4 (testing
  with the UI plan builds the app), 5 and 7 (CI builds both plans). Records a grey area under
  [ADR-0002](0002-public-apis-only.md). [ADR-0046](0046-hypervisor-disk-io.md) point 10 adds the paused state to
  the rows, thumbnails and creations of points 6, 7 and 15. Points 4 and 6 are amended by
  [ADR-0056](0056-ssh.md): Return or a double-click on a running headless machine opens a terminal, a headless
  library machine's toolbar shows Open in Terminal in place of Show Window, its row is marked Headless, and a library
  machine's detail has an SSH section. Points 14 and 15 are amended by
  [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md): a cancel or delete turns the installation off at once
  and returns once its worker has exited, a creation shows Stopping the installation while its worker ends, and a
  restarted daemon takes back only a live installation. Point 9's check of processors and memory is amended by
  [ADR-0079](0079-snapshots-and-machine-settings.md): it is `ResourceLimits`' rule, which clones, starts and changes
  check too, so memory is whole MiB and at most the Mac's, and the creator's steppers take their ranges from it. Point
  10 is amended by [ADR-0080](0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md): the creator asks
  for the macOS password unless an IPSW is chosen. Point 8 is amended by
  [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md): Show Window and a
  Start from the library ask osmatesd to show the window before they yield activation, and only while OSMates is the
  active app. [ADR-0091](0091-quitting-a-machine-asks-first.md) adds to point 3: Settings > General has what a
  machine's Quit does; point 1 stays, the library's Quit stops nothing and asks nothing.
  [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md) adds Linux from a Disk Image to point 10's choices, a
  User Data row to every Linux choice, and a handed disk image to point 11, read where it is and never copied into the
  bundle; an ASIF image is copied once into the image cache for `diskutil`.
  [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md) adds to point 4: in a
  beta, the sidebar ends with "OSMates <version> beta" and a Known Issues link.
  Point 7 is amended by [ADR-0100](0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md):
  no image of any kind goes into diagnostics, `thumbnail.png` and snapshots' `screen.png` among them.
  Amended by [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): the library's alerts
  render explanations with their actions, a creation's failure is an explanation, and a creation whose installation
  file is refused discards its copy and waits for another.
  [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md) builds point 3's
  onboarding sheet and amends points 2 and 4: the registration's logic is `ServiceRegistration` in
  `OSMatesPresentation`, over the `LaunchAgentControl` port, and the first run registers without a click; after it,
  the library still offers Register.
  [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md) adds a third kind of window, Agents, which the Window menu lists, and to
  the Machine menu Show Agent Activity, Show Recordings and Agent Permissions….
  Points 3 and 5 are amended by [ADR-0111](0111-the-menu-bar-extra-lists-running-machines-while-osmates-runs.md):
  closing the library quits the app only while the menu bar extra is off, and the library's model follows osmatesd for
  the app's life, not the window's.
  Point 11 is amended by
  [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md): a
  Windows ISO is read through its descriptor before anything is recorded or copied, and the creator links Microsoft's
  page and takes a file dropped on its row.
  Roadmap FX-46 amends point 9 and the last consequence in place (2026-10-31): macOS's estimated sizes are the
  largest measured, the install counted at the most it holds at once, and the CLI's help, `vm_create` and the
  plugin's skill give no fixed size for macOS's download.
  Point 9 is amended on 2026-11-01, after a probe beside group run 8's macOS base measured an install's peak: the
  installer unpacks its files into the user's temporary folder, on the library's volume, and macOS's installed size
  is that peak rounded up, 33 GiB.
  Amended by [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md):
  Start with Basic Display is the Machine menu's Start with Option, for a stopped Windows machine.
  Points 3, 10, 11 and 12 are amended by
  [ADR-0122](0122-a-file-opened-with-osmates-or-dropped-on-its-library-opens-the-creator-of-its-kind.md):
  the library's scene takes every file opened with OSMates; a file opened or dropped on the library opens the creator
  at the form of its system, and the first step takes a drop; such a file is handed as a chosen one and keeps its
  descriptor open while it waits for the creator; the grey area covers a file the person drops or opens with OSMates.
  Point 11 is amended by [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md): a client hands
  another app's machine folder as its entries and descriptors with the file the person chose; the creator has Windows
  from Another App… and File has Import Machine….
  Roadmap QA-09 amends point 16 in place (2026-11-01): the UI test runner runs without App Sandbox and `make uitest`
  checks it, and nothing else runs tests on the Mac while `make uitest` runs.
  Roadmap QA-09 amends point 16 in place again (2026-11-03, after the filtered run U1): an audit drops only what a plain
  SwiftUI app shows too on the same macOS build, a test scrolls a form control into view before clicking it, and no
  other app's window shares OSMates' display during `make uitest`.
  The last consequence is amended by
  [ADR-0143](0143-agents-drive-machines-with-osmates-agent-in-the-session-mcp-opens.md): the plugin's skill no longer
  describes `vm_create`, so only the CLI's help and `vm_create` speak of macOS's download.
  Point 10 is amended by [ADR-0136](0136-a-desktop-machine-is-debian-with-xfce-set-up-in-its-creation.md): the creator
  offers Debian 13 Desktop, whose display has no None and whose detail names the packages its creation downloads.
  Point 11 is amended by
  [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
  on 2026-11-03: the creator's choice is From Another App…, whose form follows the system the survey found, and the
  Machine menu and the library's context menu have Export Disk…, a save panel with the format and the disk.
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  part 5 (2026-11-07) cut Export Disk… from the app again; `osmates vm export` keeps it, as ADR-0147's note says.
  Point 6 is amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md) on
  2026-11-03: Restart for a running library machine, in the Machine menu and the context menu, and the detail's Network
  line says Network Off Until Restart or Network Blocked while its network access keeps the network off.
  Roadmap FX-133 amends point 16 in place (2026-11-05, after the full run on main `f8bb158a`): continueAfterFailure
  is off only for a sync test's body, a machine window test first ends a spec file's machine and worker an earlier
  test left, and an audit scrolls a text the window does not show whole into view before it measures its contrast.
  The app draws a form's values, descriptions and footers in the text color. After the re-run of the failed and
  skipped classes (2026-11-05 18:12), a test restores a default it changes from a teardown block registered first,
  the next test removes a Debug override one left, a file panel takes a pasted path, a menu item is found under the
  menu opened, an audit given a window leaves the windows behind it, a machine window test writes the worker's toolbar
  configurations back once the worker ended, and a drag into the app fails when no view of it took the file.
  Point 2 is amended by roadmap FX-135 in
  [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md)
  (2026-11-06): an AppKit control that imports no model, as `ListingTable`, lives in `OSMatesPlatform`, where package
  tests run it; the app's views hand it their rows.
  Point 2 is amended by roadmap UI-17 part 3 (2026-11-06): the words, symbols and views the app and the worker share
  live in `OSMatesInterface`, a package target over `OSMatesPresentation` that only the two link, with its own String
  Catalog that `Bundle.module` reads in both processes (probe P1): a machine's status words and symbols, action titles,
  confirmations, failures' button titles, sound and clipboard phrases, audit outcomes, the tools profiles in one order,
  the About version, and `MachineStatusLabel`, `TakeSnapshotForm` (its fields, each host adding its own buttons),
  `ExplanationView` and `ResourceField`. Every view of the app and the worker moves there as UI-17's parts rewrite it;
  the app and worker targets keep the App, scenes, delegates and window controllers. A command-line build writes no
  extracted key into any catalog, so `make build` syncs each catalog with what the build extracted, and `make lint`
  fails on a key the code uses that its catalog lacks and on the interface conventions of CONTRIBUTING.md, today's
  offenders allowed per part. `make screenshots` draws the package's views off screen for a pull request's images.
  Menus, window chrome and sheet presentation do not draw off screen; before images of the shared views do not exist,
  since the base package had none. Two changes in `OSMatesPresentation` differ from the design: the machine state
  converts once there for both processes, and a size field formats a whole number of MiB as it was typed.
  Points 3 and 4 are amended by [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md) (2026-11-06, roadmap UI-17 part 4): the library window, titled Library with
  ⌘0, holds the Agents destinations and each machine's Snapshots view, and Machine Settings stays a window; the sidebar
  has the sections Machines, Temporary, Not in Library, Agents and Remote Macs, rows without a thumbnail or capsules,
  one search field in the toolbar that follows the selected destination, the engine's actions in the toolbar, the
  context menu and the Machine menu, File > Open…, and ⌘⌫ only while the sidebar or Overview has focus.
  Point 2 is amended again by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 parts 4 to 17): every view of the app and the worker now lives in `OSMatesInterface`, with
  its words in that target's catalog; the app and the worker keep their scenes, windows, delegates and the hosts that
  hand the views their models. `ListingTable` moves there too, to `OSMatesInterface/Tables` (part 6), so the target
  depends on `OSMatesApplication`, `OSMatesDomain`, `OSMatesPresentation` and `OSMatesSBOM` and on no adapter, and
  FX-135's note above no longer holds for it. Evidence: the screenshot suites of `OSMatesInterfaceTests/Screenshots`,
  `ListingTableTests`.
  Point 10 and ADR-0090's line above are amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 7): the creator's first step lists its systems under Linux, macOS, Windows and From
  Another App, and Linux from a Disk Image takes a file chosen or dropped only: the URL with its checksum and the User
  Data row are cut from the app, and `osmates vm create --image <URL> --checksum`, `--user-data` and `vm_create` keep
  both. The form's account has Password and Verify, and Linux a Public Keys section with Add Key…, where a key added
  twice is one row. Its problems show as labels under their fields; the name is checked against the library as it
  changes; Create needs a storage estimate of the form as it is, and while it waits for the background service the
  fields, Previous, Cancel and closing wait too. The sheet is `.presentationSizing(.fitted)` with an ideal 580 x 640 and
  at least 520 x 460, its buttons in a row at the bottom. Evidence: `MachineCreatorModelTests`
  (`noChoiceSendsAURLOrUserData`, `aKeyIsOneRowHoweverOftenItIsAdded`, `aNameTakenElsewhereIsRefusedAtOnce`,
  `createWaitsForAnEstimateOfTheFormAsItIs`, `theFormStaysWhileCreateWaits`), `CreatorScreenshots`, `CreatorUITests`
  (`testListsEverySystemUnderItsSection`, `testShowsProblemsAsLabelsUnderTheirFields`, `testAKeyAddedTwiceIsOneRow`,
  `testAWaitingCreateKeepsTheFormUntilItFails`).
- Date: 2026-10-12
- Evidence: roadmap FX-133: the full run of 2026-11-05 on main `f8bb158a` (macOS 27.0.1, 26A434; 77 failed, 80
  skipped, 69 of them behind one hung test's worker) and the runner's sample in its interrupt's tearDown wait; the
  re-run of the failed and skipped classes on the branch (122 passed, 98 failed, 8 skipped, one leaked
  `TestRoomToRun` behind 20 of the failures); the next re-run is FX-133's check, with `AccessibilityAuditTests`. `MachineTemplateTests`,
  `MachineRequestValidationTests`, `StorageEstimateTests`, `MachineCreationTests`,
  `DisplayPresetTests`, `MachineLibraryTests`, `VirtualMachineSupervisorTests`, `JobQueueCreationTests`,
  `VirtualMachineRunnerTests`, `LibraryModelTests`, `MachineCreatorModelTests`, `CreationProgressTests`,
  `FileMachineStoreTests` (a handed file copied on the library's volume and from an attached APFS disk image),
  `ImageDownloadTests`, `MessageEnvelopeTests`, `MachineDisplayTests`, `VirtualMachineToolboxCreationTests`,
  `PrivacyLogTests`; `IntegrationTests.Library` (`handsInstallationFilesWithoutAPrivacyRequest`,
  `resumesADownloadAfterTheDaemonRestarts`, `cancellingACreationKeepsTheDownloadedPart`,
  `keepsTheThumbnailOfAStoppedMachine`, `tellsClientsOfCreationsAndMachines`) and `OSMatesUITests` (`LibraryUITests`,
  `CreatorUITests`, and `InstallUITests` with Microsoft's ISO and an IPSW in Downloads), which run in
  `make integration` and `make uitest`. Roadmap FX-46:
  `MachineTemplateTests.macOSEstimatesCoverTheMeasuredImagesAndInstalls`, `MachineLibraryTests`
  (`estimatesAMacOSDownloadAtTheTemplatesSizeWhenTheServerGivesNone`,
  `estimatesAMacOSDownloadAtTheTemplatesSizeWhenTheNewestImageIsUnknown`),
  `GuideTests.vmCreateHelpGivesNoMacOSDownloadSize` and `ToolSchemaTests.vmCreateGivesNoMacOSDownloadSize`.
  Point 9's amendment of 2026-11-01: the probe `macos-install-host-room` beside `make macos-base` of 27.2 (26B123) in
  group run 8 on main `64cf02b`, which read the Mac's free space, the staging bundle and the installer's open files
  every 2 seconds and scanned the temporary folders for new files back to back, every 26 to 82 seconds; the base,
  `macbase-57775c1`, was made in 12 minutes 59 seconds with no refusal for space;
  `MachineTemplateTests.macOSEstimatesCoverTheMeasuredImagesAndInstalls`. Roadmap QA-09: the entitlements of the
  `OSMatesUITests-Runner.app` that `make build-tests` signs, which hold no App Sandbox, and `make uitest`'s check of
  them, which stops on a runner signed without `OSMatesUITests.entitlements`. Roadmap QA-09's amendment of 2026-11-03:
  the filtered run U1 on main `6ae2a8a8` (macOS 27.0.1, 26A434), whose two hangs were XCTest asking a window that did
  not answer for the element at points around a control below the Settings form's fold, 60 seconds a point; the control
  runs U2, U2b and U2c, a plain SwiftUI app audited on the same build (U2c: four audits of 3 to 5 seconds, so U1's
  slow audits were that morning's environment). `BackupsUITests`, `QuitSettingsUITests`,
  `CommandLineUITests`, `MenuBarUITests`, `ReportsUITests`, `MachineSettingsUITests`, `LibraryUITests` and
  `CreatorUITests` click form controls after `UITestSupport.reveal(_:in:)`, and every audit test goes through
  `UITestSupport.audit`; the next filtered run on main checks them. Roadmap UI-17 part 3: the overhaul's probe P1 on
  Xcode 27.1 (a scratch package's catalog resolved in an app and its embedded AppKit helper, plurals included, and an
  `xcodebuild` build left every catalog as it was while `xcstringstool sync` wrote the extracted keys);
  `MachineStatusWordsTests`, `SharedWordsTests`, `SharedViewsTests` (the `%lld CPUs` plural from the package's
  catalog, a size field that commits only what was typed and reads its text with its unit), `SharedViewsScreenshots`
  and `ScreenshotsTests` (no window shown, only the content view drawn, PNGs at twice the points, written only where
  `OSMATES_SCREENSHOTS` points); `scripts/check-interface.sh` in `make lint`, and `scripts/test-check-interface.sh` (a
  missing plain, interpolated or plural key fails).

## Context

The app showed the daemon's registration and the names of machines in a form that polled every 2 seconds. Everything
else needed the CLI. M3 asks that a person who does not use the CLI creates, runs, uses and snapshots machines. UI-01
and UI-02 come first, and UI-03 to UI-16 build on what they set.

What the app ran into:

- `vm create` for macOS and Windows is a job that waits in the supervisor until the installation ends. Its progress
  was the status detail as text, polled once a second. Downloads reported nothing. Cancelling the job stopped neither
  a download, whose continuation had no cancellation handler, nor an installation, whose wait ignored cancellation,
  before its 2-hour timeout.
- Jobs live in the daemon's memory ([ADR-0031](0031-jobs.md)). A daemon that restarted left the staged bundle
  behind, and adopted an install worker that rejoined it as an ordinary machine, whose bundle was never committed.
  A Linux creation wrote nothing until its image was there, and a macOS creation's password reached the Keychain only
  after the 17 GB download.
- The daemon read the ISO and the IPSW by path, and the macOS install worker read the IPSW itself. macOS asks
  before either reads Downloads, the Desktop or Documents ([ADR-0024](0024-windows-machines.md)), where a person's
  downloads are, and the worker's question can stay behind other windows.
- The CLI and MCP each carried a new machine's defaults, and the CLI the macOS and Windows lines of `vm images`.
- No event said that a machine was created or deleted, and a stopped machine had no picture. On
  Virtualization.framework, both the screenshot and the display's frame count start a 30 frames a second stream of
  the window that runs for a minute after the last request.
- A worker hid its window when it was closed and had no way to show it again.

Apple documents what this uses:

- SwiftUI: `Window`, whose closing quits an app that has it as its primary scene; `NavigationSplitView`,
  `searchable(placement: .sidebar)`, `focusedSceneValue`, `contextMenu(forSelectionType:menu:primaryAction:)`,
  `fileImporter` and `Settings`.
- AppKit: cooperative activation (`yieldActivation(to:)`, then `activate(from:options:)`),
  `applicationShouldHandleReopen(_:hasVisibleWindows:)`, and `NSAlert` with `hasDestructiveAction`.
- Privacy: a person who picks a file in an app's Open panel implicitly grants that app access to it. XPC's
  `xpc_fd_create` does the equivalent of dup(2), and `xpc_fd_dup` gives the receiver an equivalent descriptor. No
  document says how privacy checks treat a descriptor handed to another process. On macOS 27.0 (26A428),
  `fclonefileat` of a handed descriptor of a file in Downloads has the system check the folder against the app that
  `osmatesd` belongs to, which asks the person, and the clone waits for the answer; `fcopyfile` from the same
  descriptor is not checked.
- Foundation: `volumeAvailableCapacityForImportantUsageKey`, for data a person asked to store.
- copyfile(3): `fcopyfile`, which does not reset the seek position.
- Virtualization: the configuration's allowed CPU and memory ranges; `VZMacOSRestoreImage` loads only a local file
  URL, and needs the virtualization entitlement.
- ImageIO: `CGImageSourceCreateThumbnailAtIndex`.
- XCTest and XCUIAutomation for UI tests. An application proxy acts on any running instance of its bundle identifier.

The Human Interface Guidelines ask for:

- a Cancel button beside a destructive action, no primary role for a destructive button, and no default button when
  people should read an alert;
- a sheet for a scoped task;
- a determinate progress indicator that can be cancelled, with a confirmation when cancelling loses work;
- the standard shortcuts: ⌘N, ⌘, (Settings), ⌘. to cancel an operation.

## Decision

1. **Processes.** The app is a client of `osmatesd` and owns no machine ([ADR-0005](0005-process-model.md)).
   Quitting it stops nothing. A machine's window stays its worker's.
2. **Presentation.** `OSMatesPresentation`, an adapter module that imports Foundation, Observation, Application and
   Domain, holds the app's `@MainActor @Observable` models. They call `VirtualMachineService` and `JobService` only,
   return typed values rather than text, and are tested with the supervisor and the job queue wired with fakes. An
   error stays the error osmatesd or the connection gave; the app shows it in the service's own words, as the CLI and
   MCP do, except where those name a command of the CLI: a creation that holds the name, a cut copy, an unknown
   image, a missing password and a guest's screen, which the app words itself. A search matches a state or a
   creation's step as the app words it. The library's model builds the creator's with its own ports.
   Views, their text, the AppKit glue and the LaunchAgent registration stay in the app target, since one adapter
   does not import another.
3. **Scenes.**
   - A unique `Window` for the library. It is the primary scene, so closing it quits the app.
   - `Settings` with panes, General first, which has the background service: what the old window showed. Later items
     add their panes beside it.
   - Later items join these. Snapshots are a section of a machine (UI-04). A machine's settings are the library's
     inspector, toggled by `InspectorCommands` (UI-05). Agents are a sidebar section (UI-06). Onboarding is a sheet
     on the library (UI-07). A menu bar extra reads the same model, once UI-08 revisits the primary scene.
4. **Navigation.** A two-column `NavigationSplitView`.
   - The sidebar lists machines by name, with creations among them. Its search field matches the name, the system,
     and the state or step the row shows; Find (⌘F) goes to it. The detail shows the selection.
   - Commands act on the selection through `focusedSceneValue`: New Machine… (⌘N), Start (⌘R), Shut Down (⇧⌘R),
     Show Window, Delete… (⌘⌫). Return and a double-click show a running machine and start a stopped one. Show Window
     needs a display.
   - When the background service is not registered, the library offers to register it.
5. **Data flow.** One library model per app.
   - It loads the daemon's `library()` listing, in which the daemon folds an install worker into its creation, so
     the app, `vm list` and `vm_list` agree. A machine from a spec file is listed with its record, as
     `virtualMachines()` lists it until FX-02; the library shows one while it runs.
   - It then follows the daemon's events with the wait [ADR-0035](0035-frames-events-and-input.md) allows, and
     loads the listing again for each batch. `created`, `deleted`, `creationStarted` and `creationInterrupted` join
     the events.
   - It polls the listing once a second while a creation runs, and thumbnails every 5 seconds while the library is
     active.
   - It asks for the selected machine's `info(of:)` when the selection or its state changes and when an event names
     it, such as its agent connecting after boot, and while it runs every 5 seconds with the thumbnails, since no
     event says that the guest got an address.
   - When the XPC session ends or the daemon's start time changes, it loads everything again.
6. **Library.**
   - A row has a thumbnail, the name, the system and the state. A temporary clone has a badge. A machine from a
     spec file shows while it runs. The paused state of WE-04 joins the rows when it lands.
   - The detail has the system, resources, display, account, addresses, origin and creation date. Until the guest's
     agent answers, it says the agent is not connected rather than why a connection failed.
   - Start, Shut Down (the guest is asked, then the machine is forced off after 30 seconds) and Show Window.
   - Delete… is for a stopped or failed machine and an interrupted creation. Its alert names what goes. Delete is
     destructive and not the default, so Return deletes nothing; Cancel answers Esc and Command-Period. The delete
     is permanent, as in the CLI. The alert is an `NSAlert` with Delete's key equivalent cleared, since SwiftUI does
     not document which button of its alert answers Return. It is a sheet on the library window, also while another
     app is active, as after a context menu in the inactive window.
   - Show in Finder and a package type for bundles wait for ST-02, which moves libraries and machines.
7. **Thumbnails.**
   - The screenshot a worker serves takes an optional maximum size, which `MachineThumbnail` turns into a picture's
     size. With one, the Virtualization engine scales the display stream's newest frame with Core Graphics when the
     stream already runs, and otherwise takes one capture at that size, without starting the stream. The engine
     scales its framebuffer.
   - The daemon serves a thumbnail it took less than 2 seconds ago, and writes the newest into the bundle as
     `thumbnail.png` at most every 30 seconds and just before it stops a machine, waiting at most 2 seconds for a
     worker's answer. A stopped machine shows that file.
   - Diagnostics leave it out (ADR-0100).
8. **A machine's window.** Show Window yields activation to the worker and asks it to activate. A worker that
   becomes active, or is reopened from the Dock, shows its hidden window. A Start from the library shows the window
   once the machine runs, if OSMates is still the active app.
9. **Catalog and rules.**
   - `MachineTemplate` lists what a machine can be made from: the cloud images, macOS from Apple or an IPSW, and
     Windows 11 from an ISO, each with its engine, defaults, minimums and estimated sizes. The CLI, MCP and the app
     take defaults from it.
   - A creation's estimate takes a download's size from the server. The template's download size stands in when the
     server gives none or, for macOS, when Apple's newest image cannot be looked up. Its installed size always
     counts, and an image's unpacked size while the image is not cached; the installed size is the most an install
     holds at once:
     - the cloud images' downloads and unpacked sizes are measured. Their installed size, 1 GiB, and Windows' 24 GiB,
       above the 16.8 GiB a Windows base took (roadmap QA-08), are round figures;
     - macOS's are the largest measured, rounded up to a whole GiB (roadmap FX-46). The download is 25 GiB: Apple's
       server gave 26,637,307,067 bytes for 27.0.1 (26A434) and 25,595,669,503 for 27.2 (26B123) on 2026-10-31. The
       install is 33 GiB, the most a measured install held at once, rounded up. Beside the install of a 27.2 base
       (2026-11-01), the staging bundle and the installer's files peaked as the install ended, at 35,074,187,071 bytes:
       27,314,786,304 in the bundle and 7,759,400,767 in files the installer had written into
       `com.apple.Virtualization.Installation.*` in the user's temporary folder, on the library's volume. The largest
       was 141-12278-173.dmg, 6,484,393,984 bytes, one of the restore image's deflated entries, which unpack to
       9,619,890,716 bytes for 27.2 and 10,860,874,764 for 27.0.1. All but 0.6 GB of the installer's files went as the
       install ended, and the Mac's free space rose 7.35 GB in the next 2 seconds. In seven installs of 27.0.1, it fell
       8.6 to 10.8 GiB as each began and came back, 7.8 to 8.8 GiB, as it ended. The set-up boot that follows took 1.6
       minutes and wrote 2,280,558,592 bytes more, and the base joined the library with 29,595,344,896. A base's set-up
       boot writes its growth once all but 0.6 GB of the installer's files are gone, as the 3.3 GB of `macbase-603f742`,
       a 27.2 base ([ADR-0112](0112-the-macos-suite-runs-on-a-clone-of-a-base-install.md)), did, so its disk does not
       stack with them. That base's disk held 31,808,606,208 bytes as it joined the library (2026-10-31), the largest a
       creation has kept.
   - The CLI's help and `vm_create` call macOS's download tens of gigabytes, not a number.
     Apple's image changes with each release, and the estimate carries the number (point 13).
   - `MachineRequest.problems(template:host:)` checks a request against its template and the limits of its engine:
     Virtualization.framework's allowed ranges, read in `osmatesd`, or the Mac's processors and memory for the
     engine, and a disk of at most 2 TiB. It returns every problem with its field, as an error or a warning. A
     password a US keyboard layout cannot type is an error; memory that leaves the Mac less than 4 GiB is a warning.
   - The library refuses a request with the first error; the creator shows them all.
10. **Creator.** New Machine… opens a sheet on the library window in two steps.
    - First, choose a system.
    - Then a form: the name, the installation file, CPUs, memory, disk, display, the account, and where the
      machine is saved with the space it needs, or why it could not be measured, with Try Again. The account is a
      password typed twice for Windows and, optionally, macOS, or SSH keys for Linux.
    - Create starts the job and closes the sheet, and the new machine's row shows its progress.
11. **Installation files.**
    - The client opens the ISO or IPSW it names and hands `osmatesd` the descriptor with the request, as an XPC
      attachment. The request carries only the file's name, so the daemon has no path to open, and the listener
      refuses any other attachment.
    - The daemon copies the file into the staging bundle with `fcopyfile`, from offset 0, and checks the size. It
      never clones it: a clone of a file in Downloads asks the person for `osmatesd`'s app, and waits.
    - An IPSW's version and requirements are checked once the creation has copied it, before anything installs:
      `VZMacOSRestoreImage` loads a path, and `osmatesd` has none to the person's file before then. The form shows the
      file's size and uses macOS's minimums; the library shows the version once it is known.
    - A macOS machine installs from its copy, `restore.ipsw`, which goes when the machine joins the library, as
      Windows' `install.iso` does.
    - The app, the CLI and MCP hand files the same way. `osmatesd` closes its descriptor once the file is staged, and
      the CLI its own once the job starts, so that the file's volume can be ejected.
12. **A grey area.** Handing a descriptor delegates a file the person chose, with public API, but Apple does not
    document how privacy checks treat it. Under [ADR-0002](0002-public-apis-only.md):
    - the canary `IntegrationTests.Library.handsInstallationFilesWithoutAPrivacyRequest` resets the app's and the
      workers' Downloads decisions (`osmatesd` is a tool, which holds none), hands files from Downloads and from
      another volume, and fails when a copy waits, or when the privacy log has a request for a folder or a volume,
      or the Full Disk Access check that comes before one, from `osmatesd` or a worker, joined from tccd's lines by
      their message;
    - the reset also forgets the workers' answer for a share in Downloads ([ADR-0043](0043-shared-folders.md)), so
      the canary and `InstallUITests` refuse to start while a machine with shares runs, whose worker would ask
      again;
    - the fallback is the path again: `osmatesd` reads the file, and macOS asks it once.
13. **Space.**
    - Before it downloads or copies, the daemon compares what the creation writes with the library volume's space
      for important use, and refuses with the shortfall. What it writes is the download unless cached, the copy of a
      handed file, the unpacked image and the installed system.
    - The creator gets the same numbers, from the template, the disk's size and the file, and Create waits for them.
    - A download counts only what an earlier attempt did not keep. A resume counts what its record still needs: no
      download for a file it was handed, and the restore image it began for a download from Apple.
    - A disk larger than what remains gets a warning, not a refusal: disks are sparse.
14. **Progress and cancel.**
    - A creation runs only as a job. Job progress gains a step: downloading or copying (bytes), verifying, unpacking,
      installing macOS (a fraction from the installer), installing Windows (no fraction, with the machine's live
      thumbnail), finishing. The creation's record is the one source.
    - Cancelling stops a download, which keeps what it fetched for next time, or stops the install worker and
      discards the staged machine. The app asks first when an installation would be lost.
    - Creations of one image share its download, which stops when no creation waits for it. A partial download of a
      digest or a build no longer published goes when the image is fetched again.
15. **Creations are recorded.**
    - Before anything else, a creation writes `creation.json` into its staging bundle, its request without the
      password, and puts the password in the Keychain. Linux creations too.
    - The library lists creations, in progress with their step, or interrupted with why. Their names stay reserved.
    - A setting change, from `vm set` or the install worker's Clipboard menu, is refused for a creation: the machine
      joins the library from its staged configuration, which the change would miss
      ([ADR-0043](0043-shared-folders.md), [ADR-0045](0045-clipboard.md)).
    - A creation that fails stays, interrupted with its reason, so that Resume goes on from what it made.
    - Deleting a creation by name, from any client, cancels it and removes it and its password. One that joined the
      library before the delete reached it goes as a machine.
    - When `osmatesd` starts, an install worker that rejoins goes on installing, and its machine is committed when
      the guest stops. A download, verification or unpacking resumes by itself, as a job. An installation whose
      worker is gone, after a Mac restart, and a copy of a handed file that was cut, are interrupted.
    - Resume runs a creation again from its record: a download continues with an HTTP range request, and a partial
      file the server says is whole is used as it is; an installation starts over on fresh disks from the staged
      files, and a cut copy needs the file handed again. A resume claims its creation first, so that a second one is
      refused. The record goes only once the machine is in the library.
    - A refusal before the creation runs, for its name or its space, leaves no record; the app follows the job until
      the creation runs, and shows such a refusal.
    - `vm list`, `vm create --resume`, `vm delete`, `vm_create` with `resume` and `vm_delete` do the same.
16. **UI tests.**
    - `OSMatesUITests`, written with XCTest as Apple advises for UI tests, runs in a second plan,
      `UITests.xctestplan`. QA-06 extends it.
    - `make uitest` runs it against the signed build and the daemon it registers.
    - The test runner runs without App Sandbox. Xcode signs a macOS runner with XCTRunner's
      `RunnerEntitlements.plist`, sandbox on, and every process the runner starts (`osmates`, `defaults`, `diskutil`,
      the app's `--register-daemon`) inherits that sandbox and the runner's container as its home and temporary
      folder. `OSMatesUITests.entitlements` turns it off, and `make uitest` stops before registering osmatesd if it
      cannot read the signed runner's entitlements or they still hold the sandbox.
    - Nothing else runs tests while `make uitest` runs: Xcode reports a crash of any `xctest` process, such as a Swift
      Testing exit test that traps on purpose, as a failure of the UI test running then.
    - An audit lists every issue in one failure, with the accessibility hierarchy attached, but those a plain SwiftUI
      app shows too on the same macOS build in the same window state. `UITestSupport.audit` names each such signature
      with the build and the control run that showed it; a new macOS build keeps an entry only after its own control
      run.
    - Audits cover every window and sheet (`AccessibilityAuditTests`, `MachineWindowAccessibilityAuditTests`). Since
      2026-11-08 the explanation's suggestion uses the primary text colour, which passes the contrast audit in grouped
      forms; the secondary colour does not.
    - A test scrolls a control inside a scroll view into its visible area, by the frames, before clicking it. For a
      control outside it XCTest asks for the element at points around the control, hundreds of them, and each point on
      a window whose app does not answer Accessibility costs 60 seconds.
    - No other app's window is on the display OSMates' windows use while `make uitest` runs: before each click XCTest
      asks for the element under the middle of that display.
    - Tests reach a machine's worker by its process identifier, never through an application proxy, since every
      worker shares one bundle identifier with machines the tests must not touch.
    - continueAfterFailure is off only while a sync test's body runs, between the async setUp and tearDown: every
      class is a `UITestCase`. XCTest stops a test at a failure by running tearDown on the main thread and waiting for
      it, and async code on the main actor holds that thread, so the run waited until the 20-minute allowance killed
      the runner, with the test's machine still running. Async code fails a precondition with
      `UITestSupport.require`, which throws; an async test turns continueAfterFailure on first.
    - A machine window test first ends a machine that an earlier UI test started from a spec file, named as
      `UITestSupport.uniqueName` names them: one still running is turned off, and a worker that kept its window
      after a stop from it ([ADR-0048](0048-the-machine-window.md) point 16) is quit, then force quit. It skips only
      for a worker that still runs. At its end it does the same for its own machine and every worker that ran it,
      and fails while one still runs. It turns the machine off: the firmware and the test guest ignore the power
      button for 30 seconds.
    - An audit measures a text's contrast from what the screen shows at its frame. A text its window does not show
      whole, scrolled out of its scroll view or its window or under the toolbar, is scrolled into view and measured
      again, in up to 8 passes; one that no scroll shows whole fails. A toolbar's own items are measured where they
      are. A text in a window or a sheet under a sheet of its own is left out: the system dims it. A test whose form
      scrolls audits it again with its last section revealed. A form's values, descriptions and footers are text the
      person reads, in the text color: macOS 27 measures the secondary color of a grouped form below 4.5:1.
    - `XCUIApplication.open(_:)` launches the app again; `UITestSupport.open(_:)` hands a file or a link to the
      running copy, as Open With does, and fails when macOS does not hand it over within 30 seconds. macOS 27 reads
      a window's title and subtitle as one, "name – No Network", and puts a Settings sidebar's pane name in its
      cell's text.
    - A test that changes a default other tests or the person read, such as `QuitChoice` or a Debug `osmatesd`'s
      `TestRoomToRun`, registers a teardown block that writes the old value back, or deletes the key, before it
      changes it. A failure that stops a sync test passes over a `defer`. Teardown blocks run last in, first out and
      before `tearDown`, so a clean-up that writes such a default is a block registered after the restore. Every test
      restores the Settings pane a click saves. A Debug override an earlier test left goes before the next test
      starts, which records an issue naming it, so one leak fails one test, not the 20 after it.
    - A native Open or Save panel takes its path through Go to Folder, pasted: an input method such as Telex turns a
      typed "/Us" into "/Ú". Each step waits for the panel, and the panel's default button ends it. A menu item is
      found under the menu the test opened, since the Machine menu, the status item's menu and a window's menus
      share titles.
    - An audit given a window leaves the windows behind it, which their own tests audit in front, and keeps its
      sheets and what no window holds, as menus. A window's title or subtitle read on its own is its title. A
      contrast failure attaches what the screen showed at its frame.
    - A machine window test saves the worker's toolbar configurations before its machine starts and writes them back
      in `tearDown`, once the worker ended: a teardown block runs before `tearDown`, while the worker could still
      save over them. A drag from Finder into the app fails at the drag when no view of the app took the file within
      5 seconds, which a Debug app logs (`TestDropLog`).
    - Debug fixtures stand in for what a test must not change of the person's: `TestEmptyLibrary` lists no machine in
      the library window, and `TestActivityTrail` reads a trail of its own, whose journal times each Activity change
      by the app's clock, from the click or key to the main thread free after showing it.
    - The plan turns test timeouts on, 20 minutes a test and 2 hours an install, and a command a test runs ends after
      10 minutes.
    - The unit plan stays the scheme's default. CI compiles the UI tests with `make build-tests` and does not run
      them.

Not chosen:

- Models in the app target: `make test` would not run their tests.
- The machine's display inside the app: the window belongs to the process that owns the machine.
- Polling statuses on a timer: events say what changed.
- Reading the person's file by path in the daemon and the worker: macOS asks each of them, and a worker's question
  can stay unseen.
- Copying the file in the app first: quitting the app would stop a copy of 17 GB.
- Loading the IPSW in the app: it would give the app the virtualization entitlement and make it a second reader of
  the file.
- Cloning a handed file on the library's volume, and loading an IPSW from a clone to show its version in the form:
  macOS 27 checks a clone's source folder against `osmatesd`'s app and asks, and the clone waits on a person who may
  not be at the Mac. A copy costs the file's size until the machine joins the library, and some seconds for an
  IPSW.
- A direct create request beside the job: two paths with their own progress.
- A thumbnail request of its own in the worker, or the display's frame count as the cache key: a second capture
  path, and a stream kept running for every machine.
- Discarding a creation that fails: a network error 15 GB into a download, or Setup failing, would start it all over.
- Moving a deleted machine to the Trash: its space stays used until the Trash is emptied, and its Keychain password
  and the library would disagree.
- A separate window for the creator: a sheet keeps a scoped task with the library it adds to.
- Choosing another volume in the creator, and Show in Finder: that is ST-02, with bookmarks, offline volumes, a
  document type and a rule for copied bundles.

## Consequences

- A person creates, starts, shuts down and deletes machines of the three systems without the CLI, and a machine or a
  creation that the CLI or an agent starts shows in the app within a second.
- Quitting the app stops nothing. A restart of `osmatesd` lets an installation go on and resumes downloads by itself.
  A copy cut by that restart, and an installation cut by a Mac restart, wait for Resume or Delete.
- A failed `vm create` leaves its creation in `vm list`, which `vm create --resume` or `vm delete` ends; a new
  `vm create` of that name says so.
- Neither `osmatesd` nor a worker opens a person's installation file by path, so neither is asked about Downloads,
  the Desktop or Documents. The CLI, or the app that hosts an MCP client, opens the file itself and may be asked
  once.
- A handed file takes its size again on the library's volume until the machine joins the library, and an IPSW's
  version shows only once it is copied: one this Mac cannot run stops the creation after the copy.
- If a macOS update changes how privacy checks treat a handed descriptor, the canary fails, clients send paths
  again, and `osmatesd` is asked once.
- A thumbnail costs one capture or one scale every 5 seconds for each running machine while the library is active,
  and a PNG in each bundle.
- A stopped machine shows the newest thumbnail, which can be 30 seconds old, or show Windows shutting down when the
  guest stopped itself.
- A creation's record and staged files, the answer disc and the Keychain password included, stay until the machine
  joins the library or the creation is deleted.
- `vm images` lists the templates with their defaults; the macOS line has a version only when Apple answers.
- `make uitest` needs Automation Mode on the Mac, and Accessibility for its test runner, which closes a worker's
  window as a person would. The runner, without App Sandbox, uses the person's defaults and Downloads, which macOS
  asks about once.
- An engine machine is bounded by the Mac's processors and memory; the engine's own limits still show when the
  worker starts it.
- The estimates drift with OS releases. A server that gives no size leaves a download uncounted when nothing
  stands in, as for a Linux image by URL. A macOS image larger than the template's download, created while Apple's
  server gives no size, is undercounted. A full disk during a creation still ends as a storage error.
