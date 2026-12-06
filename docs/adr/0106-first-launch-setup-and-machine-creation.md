---
status: accepted
date: 2026-10-29
---

# ADR-0106: The first run registers osmatesd by itself, says what OSMates sends, and makes a Debian machine in one click

## Context

- On a first launch the library showed "OSMates Is Not Running" and a Register button, and its empty state said
  "Create a machine with Linux, macOS or Windows." with New Machine…. Nothing ran until the person clicked Register.
  Register did not record the build that registered, so `UpdateTransition` unregistered and registered again at the
  next check while nothing ran; `--register-daemon` recorded it.
- `SMAppService.status` is `notFound` for an agent the system knows nothing about yet, as on an account that never
  registered it, and `notRegistered` after an unregister. A property list missing from the bundle reads `notFound`
  too, and its `register()` fails in `SMAppServiceErrorDomain` with "Unable to read plist", not with
  `kSMErrorJobPlistNotFound`. For up to 10 seconds after an unregister, `register()` fails with
  `kSMErrorAlreadyRegistered` while launchd removes the job
  ([ADR-0093](0093-daemon-updates-restore-running-machines.md) point 9). `register()`
  bootstraps a LaunchAgent at once and at later logins. `requiresApproval` means registered and waiting for the person
  in System Settings > General > Login Items & Extensions; `openSystemSettingsLoginItems()` opens that pane. No API
  says when the person changes the setting.
- `osmatesd`'s property list has Mach services and neither `RunAtLoad` nor `KeepAlive`: launchd starts it when a
  program sends it a message. On macOS 26 or later, macOS asks the person when an app's background task stays active
  after the app quits.
- An app on a disk image or translocated runs from a place that goes away, so it does not register
  ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 9). No public API moves an app or finds the path a
  translocated copy came from, and a standard account cannot write to /Applications.
- The Human Interface Guidelines ask for onboarding that is fast and optional, comes after launch, is easy to find
  again, postpones setup the app can default, keeps large downloads out of the way, and keeps licensing details out
  unless they are integrated without disrupting.
- The catalog's Linux images make headless machines on Virtualization.framework with 4 CPUs, 4 GiB and 32 GiB. Debian
  13 downloads about 300 MB and unpacks to 1.2 GB, Ubuntu 26.04 680 MB and 2.7 GB. Debian is already the image the
  CLI and MCP take when none is named. macOS downloads about 18 GB and installs 24 GB; Windows needs the person's ISO.
  A library Linux machine takes ssh with a key of its own, so Open in Terminal needs nothing from the person
  ([ADR-0056](0056-ssh.md)). A creation never starts its machine.
- The creator's model gives a template's defaults, the name, the account named after the person, the person's public
  keys, the rules and the space a creation needs. Its estimate asks the vendor's server for the image's size, and
  `osmatesd` checks the room again when a creation starts.
- The app registers OSMates with an agent only through the CLI, `osmates mcp install <client>`, which writes the CLI's
  own path. [ADR-0107](0107-agent-window-and-machine-access-settings.md) makes Agents a section of the library with a one-click install.
- Sparkle 2.10.0 asks at the second launch whether to check for updates, unless `SUEnableAutomaticChecks` is set or
  its delegate says not to ask. With the key set and no check yet, it checks at once. Only official builds have
  Sparkle.
- The first sheet shows the terms and the privacy policy, and the License pane gets a
  switch for online license refresh. The builds are MIT and the service terms are accepted at checkout; the app and
  the CLI never send anything about a license
  ([ADR-0095](0095-paid-builds-and-license-files.md) point 10). The
  site's privacy page says the app has no telemetry, sends no crash reports, and goes online for updates and for the
  systems the person installs.
- The deployment target is macOS 27.0, so the app's `LSMinimumSystemVersion` is 27.0 and LaunchServices refuses to
  open it on an earlier macOS, with an alert that names the version it needs. Only Apple silicon runs macOS 27.
- `VZVirtualMachine.isSupported` says whether virtualization is available; when it is not, no configuration
  validates, as inside a macOS guest.
- On macOS 27.0.x the network sharing service can stop answering; the start then fails with the cause and Start
  Without Network ([ADR-0078](0078-network-start-and-readiness.md),
  [ADR-0104](0104-shared-errors-and-recovery-actions.md)).

## Decision

1. **The welcome.** One sheet on the library window, one page: the app's icon, "Welcome to OSMates", one line on what
   OSMates does, then the background service, the first machine, agents, and what OSMates sends. No pages, splash,
   tour or marketing.
   - It shows while the app's defaults have no true `WelcomeShown`, and only while no other sheet of the library, the
     update's pending view or a question for the person
     ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)) is up; it comes back after them.
   - The person's close (Not Now, Done, Escape, Create Debian Machine, Choose Another System…) sets `WelcomeShown`,
     except while the app runs from a read-only volume, so the copy in Applications welcomes the person again. New
     Machine… and Collect Diagnostics… close it and open once it has gone, one sheet at a time.
   - Help > Welcome to OSMates opens it again. A profile can force `WelcomeShown` to skip it.
2. **Registration on the first run.** When this account never recorded a build that registered `osmatesd`, the status
   is not registered (`notFound` included) and the app is not on a read-only volume, the app registers `osmatesd` when
   the library opens, without a click: it starts only when a program needs it, and the app does nothing without it.
   Every registration of the app records the build, also one that waits for approval in Login Items. After the first
   run the app never registers by itself, so an Unregister in Settings stays.
3. **The background service's problems.** One wording, `BackgroundServiceProblem` in Application, gives an
   `Explanation`, which the welcome, the library's unavailable view, Settings > General and `--register-daemon` show:
   - a read-only volume, whatever the status: "Move OSMates to the Applications folder and open it from there.",
     without an action;
   - waiting for approval or turned off: "macOS doesn't let OSMates' background service run." and "Turn on OSMates in
     System Settings > General > Login Items & Extensions.", with `RecoveryAction.openLoginItems`, which the app
     performs with `SMAppService.openSystemSettingsLoginItems()`, the command line prints as that path and MCP as
     asking the person;
   - missing from the app, when the bundle lacks the agent's property list, which the app checks before it registers,
     or registering fails with `kSMErrorJobPlistNotFound`: "Download OSMates again.";
   - another failure: macOS's words, with the app's Try Again, which `ServiceRegistration.offersTryAgain` decides
     once for every surface.
   Register and Try Again ask again every 500 ms for 10 seconds while macOS answers `kSMErrorAlreadyRegistered`, as
   the update does; a refusal past that is a failure with Try Again. A registration that enables the agent loads the
   library.
   The welcome's service line says that machines run in the service, also after OSMates quits, and that Settings >
   General turns it off. The app reads the status again each time it becomes the active app and when the library's
   scene becomes active, the way the person comes back from System Settings.
4. **The first machine.** `GuestImage.defaultID`, `debian-13`, which the CLI and MCP now read too: headless, on
   Virtualization.framework, with the template's defaults, the account named after the person and the person's
   public keys, read at the click. Before the click the welcome shows the template's figures and goes online for
   nothing.
5. **One click.** Create Debian Machine, the default button while the library has no machine or creation. It is off,
   with the reason, while the service does not answer, while the service has a problem (which the service's line above
   explains), or when
   `HostCapacity.virtualizationIsSupported`, which `osmatesd` reads from `VZVirtualMachine.isSupported`, is false.
   New Machine… and `vm create` keep creating there.
   - The click chooses Debian in the creator's model, asks its estimate at once and creates through it, so the name,
     rules and room are New Machine…'s. Without room the sheet stays with the reason, and Create tries again.
     Otherwise the sheet closes and the library selects the creation, whose row shows the download with Stop Creating.
   - While the click runs, Not Now, Done, Escape and Choose Another System… wait. A close from New Machine… or
     Collect Diagnostics… while the room is measured ends the click before any job.
   - `LibraryModel.startWhenCreated` starts the machine once it joins the library stopped, and forgets it when the
     creation fails or goes or the person acts first. A start `osmatesd` refuses is the library's start failure; a
     network that does not start fails the machine, whose detail offers Start Without Network. The creation says it
     starts while OSMates is open; quitting leaves it stopped.
   - Choose Another System… closes the welcome and opens the creator at its first step.
6. **Agents.** One line says an agent connects through the `osmates` command and asks on this Mac the first time it
   uses a machine, with a link to the agents guide. The app copies no command and edits no agent's files: [ADR-0107](0107-agent-window-and-machine-access-settings.md) adds that with a diff and backup.
7. **What OSMates sends.** The welcome's last lines, the site's words: OSMates has no telemetry and sends no crash
   reports; it goes online for updates and for the systems you install. Links to the privacy policy and the terms of
   service follow. Nothing asks to accept them.
8. **Update checks.** Sparkle's delegate answers that it should not ask. In an official build, the first time the
   welcome shows and the person has not chosen, it turns Sparkle's automatic checks on; its switch "Check for updates
   automatically" writes the setting as it changes, as Settings > Updates does. Other builds say that they never
   check.
9. **No license switch.** There is no online refresh to turn off, so the License pane's footer says that OSMates
   works the same with or without a license file and never sends anything about it.
10. **macOS 27.** The app adds nothing for an earlier macOS, where no code of OSMates runs and LaunchServices names
    the version. `make release` checks `LSMinimumSystemVersion` 27.0 in the app and the worker. The download page and
    the requirements page say it before the download.
11. **The first start.** The welcome checks neither the firewall nor the macOS version. A network that does not start
    fails the start with ADR-0078's cause and ADR-0104's actions, as for any machine.
12. **Code.** `ServiceRegistration`, `WelcomeModel` and `WelcomePreference` in `OSMatesPresentation`, over the
    `LaunchAgentControl` port and closures the app composes; the view in `OSMates/Welcome`. No new port, request or
    tool.
13. **Tests.** UI tests launch with `-WelcomeShown YES`; `OnboardingUITests` removes the key and the recorded build,
    puts the person's key back, and unregisters and registers the daemon as `LibraryUITests` does.

## Consequences

- A person who opens OSMates from Applications has the service registered at once and a Debian machine after one
  click and the download.
- An approval the person withholds shows in the welcome and the library with a button to Login Items.
- Opened from the disk image, OSMates says to move it, registers nothing, and welcomes again from Applications.
- Sparkle's second-launch alert is gone, and an official build checks for updates once the welcome has said it does.
  A profile that skips the welcome sets `SUEnableAutomaticChecks` for checks.
- The first machine starts only while the app runs.
- When desktop images are available, the welcome's machine can become one. The Agents interface can put its agent install in the
  welcome.

## Alternatives

- Several pages, a feature tour or a TipKit tip on Open in Terminal: the toolbar shows it for a headless machine.
- A Register click on the first run: the app does nothing without the service, which runs only when needed; the
  welcome says what it does and where to turn it off.
- Registering at every launch, or until the welcome is closed: it would undo an Unregister.
- Moving the app to Applications by itself: no public API finds a translocated copy's origin, a standard account
  cannot write there, and replacing a copy is ADR-0093's update.
- Ubuntu first: twice the download and unpacked size; its signed checksums are its gain.
- macOS or Windows first: an 18 GB download, or the person's ISO.
- Sizing Debian when the welcome shows: the person has chosen nothing yet.
- Checking virtualization in the request's rules: `vm create` in a macOS guest still makes a machine whose worker
  reports Virtualization's failure.
- Starting the machine from `osmatesd` with a create option: a contract change for the CLI and MCP that one click
  does not need.
- Copying `osmates mcp install` for a chosen agent: a translocated copy writes a path that goes away, and the Agents interface installs with a diff and backup.
- `SUEnableAutomaticChecks` in the Info.plist: Sparkle would check at the first launch, before the welcome says so.
- A terms checkbox: nothing binds a build.
- A license switch that controls nothing.
- Warning about the firewall on macOS 27.0.x before any failure: noise for most, and the failure names the cause.
- A background or Read Me in the disk image: a background needs a `.DS_Store`, whose format is not documented, or
  Finder scripted while building; the system's alert already names macOS 27.

## Amendments

- Builds point 3 of [ADR-0047](0047-library-window-and-machine-creator.md), where onboarding is a sheet on the
  library.

- Amends point 2 of [ADR-0047](0047-library-window-and-machine-creator.md): the background service's
  registration logic is `ServiceRegistration` in `OSMatesPresentation`, over the `LaunchAgentControl` port,
  and the SMAppService adapter stays composed in the app.

- Amends point 4 of [ADR-0047](0047-library-window-and-machine-creator.md): the first run registers without a
  click; after it, the library still offers Register.

- Amends point 5 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): Sparkle no longer asks at the
  second launch; the welcome turns automatic checks on next to the line that says so.

- Adds to point 3 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md) that `make release` checks
  `LSMinimumSystemVersion` 27.0 in the app and the worker.

- Amends point 9 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): from a read-only volume there
  is no Register, only the background service's explanation that says to move OSMates.

- Amends point 10 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): on the clean Mac the copy in
  Applications shows the welcome and registers without Register.

- Adds to [ADR-0104](0104-shared-errors-and-recovery-actions.md) the action
  `openLoginItems`, and the background service's problems as explanations.

- Adds to point 7 of
  [ADR-0095](0095-paid-builds-and-license-files.md): the welcome
  links the terms of service, the same for everyone and saying nothing about a license, and the License pane
  says that OSMates sends nothing about a license.

- Point 2 is amended by [ADR-0123](0123-machine-start-at-login.md): each registration of
  osmatesd that succeeded or waits for approval registers the login job after it, and Unregister removes both.

- Point 1 is amended by
  [ADR-0122](0122-file-opening-selects-machine-creator.md): the
  welcome yields to a creator opened for a file as to the other sheets, without `WelcomeShown`, and comes back
  after it.

- Point 7 is amended by
  [ADR-0126](0126-optional-crash-reports-and-usage-statistics.md): the welcome
  says OSMates goes online for updates and for the systems you install, and sends crash reports and usage
  statistics only if the person turns them on, with both switches, off, under the update switch, or "This
  build doesn't send reports.".

- Point 9 and the License pane in its addition to
  [ADR-0095](0095-paid-builds-and-license-files.md)'s point 7
  are withdrawn by
  [ADR-0141](0141-license-files-and-payment-messages-removed.md)
  with the pane; the welcome's link to the terms of service stays.

- Amended on 2026-11-03 by point 4 of
  [ADR-0093](0093-daemon-updates-restore-running-machines.md): the registration also
  registers Remote's helper after the login job, and Unregister removes all three.

- Amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-06): the welcome is a `Form` sized by its content, and the library's detail says "OSMates Isn't
  Running" with the same explanation and Register, also once osmatesd stops answering after a load.

- Points 1, 3, 6 and 7 are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): the welcome, `WelcomeView` in `OSMatesInterface/Onboarding`, is a `Form` in a `.fitted` sheet,
  ideally 540 x 760 and at least 480 x 420, in sections: First Machine (the Debian offer's name, system,
  resources and download, Create Debian Machine and Choose Another System…), Agents, Updates (Check for
  updates automatically, and on a beta Beta Updates with its connection) and Privacy (the report switches, the
  beta's request and the links). Background Service shows only while the registration is undone or has a
  problem, with its fix; otherwise the service registers without a line. Point 6's link is a button, Connect
  an Agent…, that opens Settings > Agents, where apps connect. Settings > General's Unregister… asks before it
  unregisters.
- The welcome's Terms of Service link opens osmates.com's `/terms`, which carries the official app's license
  agreement with the terms of sale, by [ADR-0164](0164-free-pro-and-team-editions.md) point 17 on 2026-11-10;
  nothing is accepted in the app.
- [ADR-0213](0213-drag-to-install-disk-image.md) on 2026-12-02 takes up the alternative of a background in the disk
  image, which dmgbuild lays out, and replaces point 1's welcome on a read-only volume: a copy there or translocated
  asks to be moved in an alert before any window, and quits. Point 3's explanation stays for App Intents and
  `--register-daemon`.
- Amended by [ADR-0216](0216-one-public-appcast-for-both-channels.md) on 2026-12-03: the welcome's Updates has no Beta Updates part, and its request that testers
  turn on Send crash reports shows in a beta build that can send reports.
- Point 10 is amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): the deployment target is macOS
  26.4, `make release` checks the plists against `Configs/Shared.xcconfig`, and LaunchServices names 26.4 on an earlier
  macOS.
- Points 1, 2 and 4 to 8 are replaced by [ADR-0236](0236-welcome-window-asks-the-goal.md) (2026-12-05), whose Welcome
  window takes the sheet's place: it asks the person's goal and makes the first machine from it, a desktop, the
  template for agents or both; page 2's Continue registers the background service; agents
  connect on a page of their own through Settings > Agents' sheet; reports keep their switches on a page of their own;
  update checks turn on when that page shows; `WelcomeFinished` replaces `WelcomeShown`. osmatesd starts each desktop
  it made once made, also after OSMates quits ([ADR-0233](0233-creations-start-their-machine-when-ready.md)), and its
  window comes forward at Done or the window's close. `debian-13` stays the command line's and MCP's default image.
- Point 3 is amended on 2026-12-05 by [ADR-0232](0232-shared-service-report-and-creation-words.md): the welcome, the
  library and Settings > General show `BackgroundServiceState` in `BackgroundServiceWords`, each problem with its own
  title, words and next step, a missing service with Open Download Page… and a silent one with Collect Diagnostics…;
  Register reads Turn On and Unregister… Turn Off…. `BackgroundServiceProblem` stays for `--register-daemon` and the
  App Intents. Point 7's report switches take `ReportWords`, Settings > Privacy's.
- [ADR-0236](0236-welcome-window-asks-the-goal.md) point 11 on 2026-12-06 takes up the alternative of
  `SUEnableAutomaticChecks` in the Info.plist: an official build checks from its first launch, and no page of the
  welcome turns checks on.
