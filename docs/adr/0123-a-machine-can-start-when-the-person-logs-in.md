# ADR-0123: A machine can start when the person logs in

- Status: proposed. Roadmap DV-12. Accepted once `IntegrationTests.StartAtLogin` passes on a library Linux machine and
  a clone of the Windows suite's base, and `IntegrationTests.ReleaseInstall` starts a machine at a real login in its
  macOS guest. Amends:
  - point 2 of [ADR-0005](0005-process-model.md): the app registers a second LaunchAgent, the login job, which runs
    `osmatesd --login` and serves nothing;
  - point 1 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): `osmatesd` listens on a fourth Mach
    service, `com.osmates.OSMates.Daemon.login`, which takes only osmatesd's own signing identifier and one request,
    and the requests open to every program name the four callers they take;
  - points 4, 8 and 9 of [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): the login
    job's property list and the fourth service join the bootstrap, each registration of osmatesd's LaunchAgent again
    registers the login job again after it, and the check registers a login job that is missing;
  - point 2 of [ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md): each
    registration of osmatesd registers the login job after it, and Unregister removes both;
  - point 18 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): a suspended machine whose Start at Login is on
    resumes at the next login;
  - points 6, 8 and 9 of [ADR-0079](0079-snapshots-and-machine-settings.md): `startsAtLogin`, the Power pane and
    `vm set --start-at-login`;
  - point 4 of [ADR-0110](0110-osmatesd-decides-what-the-person-is-told-and-only-the-app-tells-them.md): a machine
    that does not start at login is notified.
  Point 7 is amended on 2026-11-03 with point 4 of
  [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) (roadmap RL-18, its part 0):
  Remote's helper's LaunchAgent follows `osmatesd`'s after the login job's, at the same registrations and removals; it
  records no build, and its failure fails nothing and shows nowhere until Remote serves something
  (`ServiceRegistrationTests.registersRemotesHelperWithOsmatesd`,
  `UpdateTransitionTests.anUpdateRegistersRemotesHelperAfterTheLoginJob`).
  Points 2, 9 and 12 are amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 parts 5, 8 and 17): Machine Settings > Power's switch is "Start at Login", beside "Keep
  This Mac Awake While It Runs", with the same footer and Register; the library's detail no longer has a Start at Login
  row, Overview showing none, so `LibraryUITests.testDetailShowsStartAtLogin` is gone. The notice's title is in sentence
  case, "<name> didn’t start at login" (ADR-0110 point 6). Evidence: `NoticeTests`, `MachineSettingsScreenshots`.
- Date: 2026-10-30
- Evidence: `StartAtLoginRuleTests`, `LoginSessionTests`, `LoginJobTests`, `LoginStartsTests`,
  `SystemLoginSessionsTests`, `MachineConfigurationTests.anAbsentStartsAtLoginIsOff`,
  `MachineSettingChangeTests.startsAtLoginIsRecordedOnly`, `MachineLibraryTests` (`clonesDoNotStartAtLogin`,
  `aTemporaryMachineCannotStartAtLogin`, `aMachineWithAnOwnerCannotStartAtLogin`),
  `AuditDetailTests.recordsStartsAtLogin`, `NoticeTests.aMachineThatDidNotStartAtLogin`,
  `NoticesTests.noticesAMachineThatDidNotStartAtLoginUntilItRuns`, `NoticeModelTests.postsRoomAndDiffsAlways`,
  `VirtualMachineEventTests` (`auditsLifecycleLeasesWorkspacesAndNetworkOnly`, `saysWhyAMachineDidNotStartAtLogin`),
  `PeerRoleTests.theLoginServiceTakesOnlyOsmatesdAndOneRequest`, `DaemonListenerAuditTests.recordsTheLoginAsOsmatesds`,
  `DaemonRequestAuditTests.coversEveryRequest`, `UpdateBootstrapTests` (both property lists against the fixture,
  `theLoginJobRunsAtLoadAndOsmatesdDoesNot`), `LaunchAgentRegistrationTests.onlyOsmatesdsRegistrationRecordsTheBuild`,
  `ServiceRegistrationTests.registersTheLoginJobWithOsmatesd`, `UpdateTransitionTests` (`registersAMissingLoginJob`,
  `anUpdateRegistersBothAgentsAgain`, `waitsForApprovalAndLeavesTheMarkers`),
  `MachineSettingsModelTests.setsStartsAtLoginAndSaysWhenTheLoginItemIsMissing`,
  `VirtualMachineToolboxPowerTests.saysWhenAMachineStartsAtLogin`; `MachineSettingsUITests.testPowerPaneStartsAtLogin`
  and `LibraryUITests.testDetailShowsStartAtLogin` (compiled; run in `make uitest`). Group runs 8 and 9:
  `StartAtLogin.startsALinuxMachineAtLogin` on a library Debian 13 machine; in group run 9 on main `bcc43a5b`,
  `Update.savesAStoppedMachineAndGoesBackToTheEarlierVersion`, where the new build's login job exited 0 after
  2,336 ms, logged that it already ran in this login session, and the stopped machine stayed stopped. To come, one
  guest at a time: `IntegrationTests.StartAtLogin` on a throwaway clone of the Windows suite's base and, when a macOS
  base is set, a clone of it; and `IntegrationTests.ReleaseInstall`'s logout and login at its macOS guest's login
  window.

## Context

- `osmatesd`'s property list has Mach services and neither `RunAtLoad` nor `KeepAlive`
  ([ADR-0106](0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md)): launchd starts it at
  a program's first message, and after a crash at the next message. At its start it empties the trash, takes back
  workers and creations, and brings back what an update marked
  ([ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) point 10).
- `SMAppService.register()` bootstraps a LaunchAgent at once, and launchd bootstraps it again at each later login.
  `SMAppService.agent(plistName:)` takes a property list from the calling app's `Contents/Library/LaunchAgents`, so
  only the app registers one. A login item helper starts at registration and at each login, and is relaunched when it
  crashes or exits with a non-zero status. The main app as a login item opens at later logins.
- launchd.plist(5): `RunAtLoad` launches a job once, when it is loaded, and "should be avoided, as speculative job
  launches have an adverse effect on system-boot and user-login scenarios". No key or variable tells a process why
  launchd started it.
- A job is loaded at more than logins: at the first run, Register, Login Items turned on again, each update, which
  unregisters and registers osmatesd's LaunchAgent (ADR-0093 points 8 and 9), and the integration suites, which
  unregister and register osmatesd around their runs.
- Each successful login creates a separate security session, and different sessions have different identifiers
  (`SessionGetInfo`). utmpx keeps a record of each boot and of each console login (getutxent(3)).
- At a logout or restart each worker suspends its machine when it can and shuts it down otherwise
  ([ADR-0064](0064-hypervisor-memory-and-suspend.md) point 15,
  [ADR-0091](0091-quitting-a-machine-asks-first.md)), and a suspended machine waits until someone starts it (point
  18).
- `startMachine` is the one path of every start: its refusals, the room check, the two macOS places
  ([ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md) points 7 and 8), the snapshot
  before a first start on another version
  ([ADR-0094](0094-a-machines-first-start-on-another-version-saves-it-first.md)) and the resume of a suspension
  (ADR-0064 point 16). `vm start --no-window` starts with the window closed and the Dock icon there
  ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 13). No start checks the Mac's memory; the creator
  warns when a machine would leave the Mac under 4 GiB (`HostCapacity.memoryKeptForTheMac`), a heuristic of OSMates'.
- Notices come from the supervisor's events, and a failed start is none, since whoever started it sees it
  ([ADR-0110](0110-osmatesd-decides-what-the-person-is-told-and-only-the-app-tells-them.md) point 4). With no app
  following, osmatesd opens the app hidden to post one (point 3).
- Apple: manual login is required when FileVault is turned on (support article 102316). `pmset`'s `autorestart`
  restarts a Mac after a power loss.

## Decision

1. **The setting.** `config.json` has `startsAtLogin`, absent and off by default. It changes at any time, through
   `MachineSettingChange.startsAtLogin`, which only records it: a running machine goes on as it is. A temporary
   machine refuses it ("A temporary machine is deleted when it stops, so it can't start at login."), and so does a
   machine with an owner process ("This machine stops when the program that made it exits, so it can't start at
   login.") and a machine from a spec file, as any setting it does not take while it runs. Agents cannot change it,
   as no setting ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 11). Clones, a snapshot's clones
   included, never have it; a revert keeps it. An import or a pull, when one comes (DV-10), builds its own
   configuration and does not take the key from what it reads. A change is a `settingsChanged` event and an audit line
   `startsAtLogin`.
2. **Where it shows.** `osmates vm set --start-at-login` and `--no-start-at-login`. `vm info` and `vm_info` say, when
   it is on, "Starts without a window when the person logs in to the Mac, and resumes if it was suspended."; `vm info
   --json` has the key. Machine Settings > Power has a second section, "Start this machine when you log in", with a
   footer that says what point 12 says; it is off for a temporary machine and one with an owner. When osmatesd's
   LaunchAgent is enabled and the login job is not registered, the section says so and offers Register, and a
   Register that fails says why, as osmatesd's registration does
   ([ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md)). The library's detail has Start
   at Login, On or Off, which opens Machine Settings at Power. No tool, no creation option.
3. **The login job.** `Contents/Library/LaunchAgents/com.osmates.OSMates.Login.plist`: Label
   `com.osmates.OSMates.Login`, BundleProgram `Contents/Helpers/osmatesd`, ProgramArguments `osmatesd --login`,
   `RunAtLoad`, ProcessType Background, AssociatedBundleIdentifiers `com.osmates.OSMates`, and no Mach service or
   `KeepAlive`. launchd runs it once each time it loads it: at each login and at each registration. osmatesd keeps its
   own property list without `RunAtLoad`, so a start on demand and the start after a crash never run the job.
4. **Once per login session.** A login session is the security session's identifier with utmpx's latest boot record
   and the person's latest console login record; two are the same only when all three are. The job keeps the session
   it last ran in, in `~/Library/Application Support/OSMates/login-session.json`. Run again in that session, it exits
   at once and reads nothing else. Otherwise it records the session first, so each session gets one try. A login after
   a logout and a restart bring a new session; a registration, Register after Unregister, Login Items turned on again,
   an update and the test harness within a session do not, so they start nothing. The first load in a session that
   began while OSMates was not registered acts as its login: Register then starts the machines that have the setting,
   as the login would have. A record that cannot be read counts as another session; a session that cannot be read or
   recorded starts nothing, since a registration could not be told from a login.
5. **`osmatesd --login`.** A mode of osmatesd's executable, as `--unpack-image` is, which composes nothing else. At
   each login of an account that registered OSMates it reads its record and, in a new session, the library, through
   `FileMachineStore`, reading each `config.json` and taking no lock, and exits. When no machine has the setting it
   exits 0 and osmatesd does not start. Otherwise it sends `startAtLogin` on the login service, retrying a failed lookup
   every second for 30 seconds, since launchd does not say in which order it loads two agents at login, and exits 0
   once answered, 1 when it never was. An `osmatesd` of another build answers `otherBuild`, and the job exits 0 having
   started nothing. One line of the log's category `login` names the outcome and the executable launchd ran, which
   `launchctl print` does not: it names a BundleProgram job's program inside the app and the app by its bundle
   identifier and version.
6. **The login service.** `PeerRole.login`, on `com.osmates.OSMates.Daemon.login`, requires OSMates' team and
   `com.osmates.OSMates.Daemon`, osmatesd's own signing identifier. Its caller, `login`, may send `startAtLogin` only;
   no other caller may send it, and the requests open to every program name the app, the person, the worker and the
   agent. The request carries nothing, is answered once the round below took it, and is recorded as a call and a
   result of the actor `osmatesd` with the session `login`. osmatesd's child processes hold the same signature; each
   already runs as the person, so the service gives them nothing new. An osmatesd that launchd runs under a job
   definition registered before this service, as a build replaced in place, cannot activate it: it logs that and
   serves the app, the command line and the worker, and a login job's request goes unanswered until osmatesd is
   registered again.
7. **Registration.** The app registers the login job right after osmatesd's LaunchAgent, when that registration
   succeeded or waits for approval, on the first run, at Register and Try Again, and with `--register-daemon`, which
   also does it when osmatesd's was already registered and still exits with osmatesd's status. Unregister and
   `--unregister-daemon` remove both. Only osmatesd's registration records the build that made it. An update
   unregisters and registers both, osmatesd's first, at a finish and at the check's register-again; a failure of the
   login job's does not fail the finish. When osmatesd's LaunchAgent is enabled and the login job is not registered,
   the check registers it, silently.
8. **The round.** `LoginStarts` in osmatesd runs one round at a time, at user-initiated priority; a request during a
   round joins it. It waits for osmatesd's own start: the trash, the workers that rejoin, the creations and the update's
   bring back. An osmatesd whose bundle was replaced starts nothing. It reads the library and takes, in name order as
   the bring back does, each machine with the setting that is not temporary and has no owner. It skips one that runs,
   starts, waits for a macOS place or is held by a worker of another build, and one with `after-update.json`, which the
   bring back owns, and one another start launched while the round waited for it. It starts each through `startMachine`
   without a window, with its network, and without the macOS line, so a suspended machine resumes and a stopped or
   failed one boots, then waits while it starts, at most 180 seconds, before the next.
9. **What is not started.** While osmatesd runs or starts a machine, one whose memory, with theirs, would leave the
   Mac less than `HostCapacity.memoryKeptForTheMac`, by the configured sizes; with nothing running, the first machine
   starts whatever its size. A third macOS machine, which `startMachine` refuses with `macOSMachineLimit`. A start
   refused before its worker launches: room, a snapshot before the first start on another version that fails, saved
   memory that cannot be read, a bundle another process holds. A machine that is not running or paused after its
   wait, as with a network the host could not give right after the login or a resume that went back to suspended, is
   started once more 30 seconds after the round's last start, and is left out if it is not running or paused after
   that. A machine still starting after 180 seconds is left to start and reported.
10. **Telling the person.** Each machine left out gets the event `notStartedAtLogin` with its explanation, which the
    audit trail keeps. Notices makes it the notice `login-<id>`, "<name> Did Not Start at Login", whose body is the
    explanation and whose actions are its nondestructive ones; a machine left out for memory has "Starting <name> at
    login would leave the Mac less than 4 GiB of memory: running machines take <X> of its <Y>.", "Start it once another
    machine is shut down or suspended, or give it less memory." and Start. The notice goes when the machine runs or is
    deleted, is not posted for a machine that runs by the time it comes, and follows ADR-0110's rate. A machine that
    started says nothing.
11. **Other versions and updates.** A machine's first start on another version is saved first, as every start's is
    (ADR-0094 point 3), and one whose snapshot fails is notified and tried again at the next login. A machine an update
    marked comes back through the bring back, with the window its run had; the round comes after it and skips it.
12. **FileVault and power.** The pane's footer, `vm set`'s help and the guide say: the machine starts without a window
    when you log in, and resumes if it was suspended; after the Mac restarts it starts once someone logs in; with
    FileVault on, macOS cannot log in by itself, so after a power loss the Mac waits at its login screen until someone
    does. The guide adds that a Mac without FileVault that logs in automatically, with Start up automatically after a
    power failure, brings its machines back by itself. OSMates reads no FileVault state.
13. **Layers.** Domain: `LoginSession`, `StartAtLogin` (which machines, the memory rule and its explanation, the
    refusals' words), `MachineConfiguration.startsAtLogin`, `MachineSettingChange.startsAtLogin`, the event and the
    notice's subject. Application: the port `LoginSessions`, `LoginJob`, `LoginStarts` and the supervisor's
    `memoryInUse`. Platform: `SystemLoginSessions` (`SessionGetInfo`, `getutxent` and the record file) and the
    instance's build key of `LaunchAgentRegistration`. Contracts and XPC: the role, the request and
    `DaemonConnection.login`. osmatesd's composition root: the mode and the wiring after its start. The app's: the
    second `LaunchAgentRegistration`, given to `ServiceRegistration`, which `MachineSettingsModel` reads, and to
    `UpdateTransition`.

## Not chosen

- `RunAtLoad` on osmatesd's own job: osmatesd would run at every login for everyone, and still could not tell a load
  from a message.
- Starting the machines at osmatesd's first start in a login session: without `RunAtLoad` that start can come hours
  after the login.
- A round at every load of the login job: an update, a Register and the test harness would start machines the person
  had stopped.
- Leaving the login job registered across updates: an update registers the app's LaunchAgents again, and the session
  record already keeps that load from starting anything.
- `kern.boottime` alone for the boot: it moves when the clock is set. `kern.bootsessionuuid`: not documented.
- The app as a login item, told by `keyAELaunchedAsLogInItem`: OSMates would open at every login of everyone who set
  a machine, and `vm set` could not register it.
- A login item helper app: another signed program, which macOS relaunches when it exits.
- The login job running `osmates`: the command line does not read the library, so osmatesd would start at every login
  to answer it.
- Registering the login job only while a machine has the setting: only the app can register, and `vm set` works
  without it.
- A Darwin notification matched by `LaunchEvents`: any process could post it.
- Waiting in the macOS line at login: the machine would start whenever another stops.
- An order, a delay or a `vm create` option.

## Consequences

- At each login of an account that registered OSMates, a short process reads a record and the library and exits.
  osmatesd starts only when a library machine has the setting, and then stays, as after any use.
- Machines start without windows, with their Dock icons, one at a time. On a 24 GiB Mac with three 8 GiB machines set,
  two start and the third is notified.
- Updates, Register and the test harness start no machine within a session that had its login. The integration
  harness and `make uitest` refuse to register osmatesd while a library machine has the setting, as the update suite
  refuses machines it did not start.
- After a power loss with FileVault on, the machines wait for someone to log in.
- Login Items & Extensions lists the login job under OSMates; turning OSMates off there stops both.
- A notice at login opens OSMates hidden, with its Dock icon, as ADR-0110 point 3 does.
- Once WE-16 lands, a machine started at login takes the USB devices it remembers, unattended.
- A machine without the setting keeps WE-03's rule: suspended, it waits until someone starts it.
