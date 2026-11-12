---
status: accepted
date: 2026-10-27
---

# ADR-0093: An update while machines run drains the old osmatesd, registers the new one and brings the machines back

## Context

- Sparkle 2.10.0 installs an update by swapping the whole bundle (`swapItemAtURL`, a `RENAME_SWAP` rename), or by
  moving the old bundle aside and the new one in, and then deletes the old one in `performCleanup`
  (`Autoupdate/SUPlainInstaller.m`). A drag in Finder and Homebrew replace it too. Running processes keep the code
  they started with.
- So after an update `osmatesd`, every worker and every `osmates` process already running are the old build, while
  every path they resolve from their own executable names the new build's files: `OSMatesWorker.app`, the helper
  processes `osmatesd` runs from its own executable ([ADR-0068](0068-restore-image-lookup-process.md),
  [ADR-0090](0090-linux-machines-from-arm-disk-images.md)), the guest agents of `GuestAgents.json`, the Windows
  drivers, the seed's agent, the app it opens.
- Security finds a running process's file by the path the kernel gives for it, which follows a moved folder. After a
  swap, `codesign --verify <pid>` of an old process passes on the moved copy and fails with "No such file or
  directory" once that copy is deleted; only a file renamed over the executable gives `errSecCSStaticCodeChanged`.
  `kSecCodeInfoUnique` names one signed code and no other; the app's covers its `Info.plist` and its resource seal,
  which seals the helpers, the worker and the resources.
- The probe on this Mac found XPC's peer checks (`isFromSameTeam` and a `ProcessCodeRequirement` through
  `XPCPeerRequirement.codeRequirement`) pass for sessions old and new, in both directions, after the earlier bundle was
  deleted, while `SecCodeCopyGuestWithAttributes` by process, `SecCodeCheckValidityWithProcessRequirement` on a code
  made from an audit token and `SecCodeCopySelf` read the deleted file and fail. `main`'s check that an agent's session
  comes from `osmates` read that file, and refused an `osmates mcp` of the earlier build once it was deleted.
- Every message was a binary property list of `Codable` enums under one contract version, which nothing bumped while
  nothing was released. Two builds whose enums differ failed to decode each other's messages, with no word on why.
- `SMAppService.unregister()` terminates a running LaunchAgent; `register()` bootstraps it at once, and launchd can
  still be removing the old job for a moment after a bootout. A session to an unregistered agent fails at lookup.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) suspends machines on both engines through `vm suspend`
  and the worker's quit, with the typed `SuspendRefusal` of [ADR-0091](0091-quitting-a-machine-asks-first.md); a
  suspension whose memory does not load stays suspended. Before 1.0 the engine's saved state is format 1 whatever its
  shape, so a field that changes its meaning between two builds would still decode.
- Since [ADR-0091](0091-quitting-a-machine-asks-first.md), a quit from another process, `NSRunningApplication.terminate()`
  included, asks the person.
- [ADR-0040](0040-guest-agent-updates-itself.md): a worker sends the agents it read at its start, and replaces any
  other build at the guest's first connection, after a restore from memory too.
- A save and restore of a macOS machine with its tools share in use was never tried
  ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md)), and after an update the share's folder is the new
  bundle's.

The update choices (2026-10-12) are: a sheet per machine, Suspend by default for Virtualization
machines that can be saved, Wait for the rest, Shut Down for any, and Wait or Cancel for jobs; asked once after the new
app launches, only when something runs, and finished silently when idle; a fixed bootstrap from the first release;
bootout and register again at every update; memory that cannot be restored is deleted and the machine boots from its
disk with the reason in its status and events; the macOS tools share only at a cold boot whose last run saw no agent.
Suspend became the quit of a machine on either engine and the update's default for an
engine machine whose engine stays the same.

## Decision

1. **A build.** `AppBuild` is the app's version, its signature (the hex of the `kSecCodeInfoUnique` of
   `OSMates.app`) and its engine revision (point 12), read from the signed `Info.plist`. Each process reads it from the
   app at its launch path when it starts: the app from its bundle, `osmatesd` and `osmates` from three folders above
   their executable with links resolved, a worker from three above its bundle. It reads the app, checks that its own
   code (`SecCodeCopySelf`, `SecCodeCopyPath`) is under that path and valid (`SecCodeCheckValidity`), and reads the
   app again; when the check fails or the two reads differ, the process was replaced before it knew its build, and
   behaves as replaced (point 2). A build without a signature is `unsigned`, one build.
2. **Replaced.** A process is replaced when the app at its launch path has another signature than its build, cannot
   be read three times a second apart, or its own code is no longer under that path, as after Sparkle's swap, a drag
   or a removal and copy. A replaced `osmatesd` is outdated (point 5); a replaced app offers Relaunch and never drains
   or registers; a replaced worker that has no machine yet quits; a replaced command says OSMates was updated while it
   started and to run it again, with exit status 75.
3. **One build per conversation.** Every XPC message carries `build`, the sender's signature. A process answers a
   message of another build with the bootstrap's `otherBuild`, which carries its identity, before it reads the body.
   This replaces the contract version of ADR-0007: as for guest agents, two builds share only the bootstrap, and no
   number is bumped.
4. **The bootstrap.** These stay as they are from the first release on; `update-bootstrap.json` holds them and tests
   compare both ends with it. Messages and files may gain keys, which the other side ignores; a choice it does not
   know reads as `wait`, a step as `holds`, a kind as an item without choices, a phase as `outdated`, an action as
   `start`, a way as `suspend`.
   - The LaunchAgent: `Contents/Library/LaunchAgents/com.osmates.OSMates.Daemon.plist`, Label
     `com.osmates.OSMates.Daemon`, BundleProgram `Contents/Helpers/osmatesd`, the Mach services
     `com.osmates.OSMates.Daemon.app`, `.cli` and `.worker`, and the signing identifiers `com.osmates.OSMates`,
     `.CLI`, `.Worker` and `.Daemon` that each end requires of the other's running process.
   - Remote's helper (2026-11-03): the Mach service `com.osmates.OSMates.Daemon.remote`, which
     requires the signing identifier `com.osmates.OSMates.Remote`, and the helper's LaunchAgent
     `Contents/Library/LaunchAgents/com.osmates.OSMates.Remote.plist`, Label `com.osmates.OSMates.Remote`,
     BundleProgram `Contents/Helpers/osmates-remoted`. Until the helper serves something, the service answers every
     request of its build with `remoteUnavailable`, and the trail records one that decodes by `remote` as any request
     its caller may not send ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) point
     2), and the bootstrap answers it as any program. The app registers the helper's LaunchAgent after the login job's and removes
     it with them, as [ADR-0123](0123-machine-start-at-login.md) point 7 has the login job's, so
     the job is real under launchd from the first release; launchd runs the helper at the registration and at each
     login, and it exits 0 as it starts, which `KeepAlive` leaves alone. An `osmatesd` under a job definition without
     the service logs that and serves the other programs, as with the login job's (ADR-0123 point 6);
     `--register-daemon` keeps such a job, so the service appears once the agent is unregistered and registered again.
     `scripts/release/release.sh` checks the bundle's three LaunchAgents and their programs' identifiers against
     `update-bootstrap.json`.
   - The envelope: an XPC dictionary with `build`; one with `bootstrap`, a string, is a bootstrap message, whose other
     values are plain XPC strings, integers, booleans, arrays and dictionaries.
   - `identity`: `version`, `signature`, `engine`, `application` (the path of the `OSMates.app` it runs from), `pid`
     and `phase` (`serving`, `outdated`, `draining`, `ready`, `restarting`).
   - `plan`: `phase`, `room` (bytes the library's volume has for important use) and `items`, each with `id`, `name`,
     `kind` (`machine`, `foreignMachine`, `job`, `creation`), `library`, `engine`, `engineRevision` (of the build whose
     worker runs it), `memory`, `holds`, `state`, `refusal`, `build` (the build of a worker of another build), `step`
     (`holds`, `suspending`, `shuttingDown`, `cancelling`, `suspended`, `stopped`, `ended`, `paused`, `failed`) and
     `reason`.
   - `drain`, with `application` and `choices`, an array of `id` and `choice` (`suspend`, `shutDown`, `wait`,
     `cancel`), answered with the plan.
   - `otherBuild`, the reply to a message of another build, with `identity`; `refused`, with `reason`, the reply to a
     bootstrap request osmatesd does not take.
   - `foreignWorker`, from a worker on the worker service, whose envelope's `build` is the worker's signature:
     `machine`, `name`, `pid`, `version`, `engineRevision`, `state`, `engine`, `memory`, `refusal`, answered with the
     daemon's identity. `end`, from `osmatesd` on the worker's session: `way` (`suspend`, `shutDown`), answered
     `ending` or `refused` with `reason`.
   - `worker.lock` in a machine's bundle: JSON with `pid`, `build`, `machine` and `name`, recorded by the process that
     holds it with `O_EXLOCK`.
   - `after-update.json` in a machine's bundle: JSON with `action` (`resume`, `start`), `version` and `signature` of
     the build that wrote it, `window`, whether the machine's window was open, and `withoutNetwork`, whether its run
     left out the network device its configuration has.
   - `OSMATES_MCP_HANDOFF`, an environment variable naming a JSON file with `lines` (strings), `answered` (JSON-RPC
     ids), `unread` (base64) and `replies` (strings, empty for `osmates mcp`).
5. **An outdated osmatesd.** `osmatesd` is outdated once it is replaced (point 2). It checks before any operation
   that launches a process or takes a file from the bundle: a start or resume, a revert that boots, a throwaway run,
   a creation, its installation and its seed or answer disc, a disk image's unpacking and inspection, the newest
   restore image (helper processes of its executable) and a Linux clone's seed; on each bootstrap request; and on each
   message of another build. Outdated, it refuses those operations with `updatePending`, which names what holds the
   update and says to open OSMates, before any side effect; a creation the check stops records no failure, so the
   next `osmatesd` goes on with a download and Resume with an installation. It keeps serving its machines and their
   jobs to clients of its own build, new jobs that launch nothing included, until a drain begins. When nothing holds,
   it answers the first message of another build with `restarting`, stops taking sessions, and exits once that
   session ends or after 2 seconds, so the next request starts the new `osmatesd`. When something holds and it
   refuses a newer client, it opens the app it runs from without activating it, once while it is outdated, as for an
   approval; the app then posts a notification whose action shows the sheet. An earlier app still open may be the one
   brought forward, and offers Relaunch.
6. **The plan.** An outdated `osmatesd` lists each machine running in its own workers, with its worker's
   `SuspendRefusal`, each machine in a worker of another build (point 14), each running job with the machine it uses,
   and each creation; an `osmatesd` of the installed build lists only machines in workers of another build. The new
   app works out the choices from the plan, in name order:
   - A library machine offers Suspend when its worker reports no `SuspendRefusal`, on the engine only when the build
     that runs it and the new build have the same engine revision, and the volume has room for its memory and 1 GiB;
     Suspend is its default while the room also covers the machines before it that default to Suspend, else Wait is,
     with why. It offers Shut Down, the stop `vm stop` makes, which for a temporary machine deletes it as its end does,
     and Wait. A machine already stopping offers Wait. A machine from a spec file offers Shut Down and Wait, Wait by
     default: the new `osmatesd` has no record to start it from.
   - A machine in a worker of another build offers what its announcement allows, by the same rules.
   - A job offers Wait, the default, and Cancel. So does a creation with an installation worker or that copies an
     installation file. A creation that downloads, verifies or unpacks does not block the update: the drain stops it,
     and the next `osmatesd` goes on with it as after a restart.
7. **The drain.** `osmatesd` takes `drain` only from the app's service, from a caller of the build installed at its own
   path, naming that path, and with no choice an item that holds does not offer by point 6. An outdated one then refuses
   new launches, jobs and automatic snapshots. It cancels the jobs and creations chosen so, stops the creations that do
   not block it, and shuts down the machines chosen so through `vm stop`'s path, all at once; it suspends the machines
   chosen so one at a time in name order, through `vm suspend`'s path or a foreign worker's `end`, each after the jobs
   on it that wait. Before a machine's suspend or shut down it writes `after-update.json` in its bundle, and removes it
   when the step fails and the machine still runs; a mark that cannot be written fails the step before it begins. A step
   that fails leaves its item holding, with the reason, and the drain goes on; a new `drain` changes the choices of the
   items not done. A machine an earlier drain ended that runs again is a new item. The phase is `ready` once no worker
   of any build runs a machine, by record or by lock, no job or holding creation runs, and no job that ended less than
   10 seconds ago waits for its final status to be read. A ready `osmatesd` exits 2 minutes after the app's last
   request.
8. **The new app asks once.** At launch and when it becomes active, the app reads `identity`:
   - itself replaced: it says OSMates was updated and offers Relaunch, and never drains or registers;
   - its bundle on a read-only volume: Finish Update is off, with ADR-0083's message to move OSMates;
   - `osmatesd` of another build from another path: it says which copy and version run the service, and touches
     nothing;
   - `osmatesd` of another build at this path, or of this build with machines in workers of another build: with
     items that block it, the sheet once per launch; without, it finishes at once and says nothing;
   - `osmatesd` of this build at this path, nothing holds and nothing of this build runs, but the LaunchAgent was
     registered by another build or the app recorded none: it registers it again, silently.

   Once `osmatesd` of another build answered, the library asks it nothing more until the update is finished, and a
   finish without a window starts no library: their requests would end a drained `osmatesd` under the finish.
9. **Finishing.** One finish at a time, under a lock in `~/Library/Application Support/OSMates`. The app sends
   `drain` with the person's choices and the defaults for the rest, and follows the plan every second. With an
   outdated `osmatesd`, once it is ready the app unregisters the LaunchAgent, registers it from its bundle, retrying
   `kSMErrorAlreadyRegistered` for 10 seconds while launchd removes the old job as
   [ADR-0040](0040-guest-agent-updates-itself.md) point 7 does, waits up to 30 seconds for `identity` to show this build
   at this app's path, retrying a lookup that fails, and records the build that registered. A registration that needs
   approval, refused or made and waiting in Login Items, says so, with Open Login Items Settings; the machines wait in
   their bundles for the next `osmatesd`. A choice an item does not offer ends the finish before the drain. With
   an `osmatesd` of this build, the drain ends the machines of the other build and nothing is registered. When the
   drained `osmatesd` ended before the app saw it ready, because another client of this build reached it, and launchd
   started this build's under the earlier registration, the app follows that `osmatesd` bringing the machines back,
   and the check of point 8 registers again once nothing runs. A step that fails ends the finish with its reason and
   the sheet's choices again.
10. **Bringing back.** An `osmatesd` that is not outdated, when it starts and after a drain of machines of another
    build, starts the library machines whose bundle holds `after-update.json`, one bring back after the other and one
    machine at a time in name order, with their window and network as their run had them, skipping one that runs, whose
    file stays, and one deleted meanwhile; the file goes once the start is made. A run without its network device
    ([ADR-0078](0078-network-start-and-readiness.md) point 7) comes back from its disk without it, and the configuration
    keeps it. Its answer to the app's question of what it brings back waits until its start read the marks, and the
    machines a drain of machines of another build ends wait to come back from the drain's start. Any start of such a
    machine does what follows: memory the update saved that does not load, or whose record cannot be read, is discarded
    as `vm stop --discard` does and the machine starts from its disk, with the reason in its running detail and the
    event `suspensionDiscarded`, which tells the app it started from its disk. That disk start takes the network
    as the mark records it, as a machine the update shut down
    does: the memory and the mark come from the same run, unlike a revert's memory, whose disk starts with the
    configuration's network (ADR-0079 point 2). A suspension the person made keeps point 16 of ADR-0064. The new workers
    update the guest agents as ADR-0040 says; a Linux machine that was shut down gets the new agent in its seed too.
11. **Checks of the running process.** Each end of a session requires the other's team and signing identifier as a
    process requirement, `XPCPeerRequirement.codeRequirement` of a `ProcessCodeRequirement`, which XPC evaluates for
    every message without the code's file. An agent's session is opened only on the command-line tool's service, so
    that requirement is the check that it comes from OSMates' command-line tool; `osmatesd` reads no file of it,
    which the update deleted, and needs only that the process the session names runs.
12. **The engine's revision.** A build phase writes into the app's `Info.plist` the SHA-256 of the sources of the
    engine's modules, of the domain files whose types its saved state holds, and of the script that builds libtpms
    (`scripts/build/engine-revision.sh`). The engine's saved state records it, and before 1.0 a restore refuses another
    revision as another format, before anything is written into the machine: a field can change its meaning and still
    decode. A Windows machine's memory then crosses only an update that left the engine as it was; its snapshots with
    memory revert to their disk otherwise, as a snapshot whose memory does not load does. At 1.0 the compatibility of
    ADR-0064 replaces this check.
13. **The macOS tools share.** A macOS machine gets the `MacGuestTools` share only at a cold boot whose last run saw
    no answer from its agent, a creation's set-up included. A suspension and a snapshot with memory record whether
    their run had the share, and a resume or a revert to that memory keeps it so; a spec file that says nothing gets
    the share.
14. **Workers of another build.** A worker of a library machine holds `<bundle>/worker.lock` from before it builds
    the machine until its run ends, as an installation's worker holds its staging bundle's for its life. A worker
    whose rejoin is answered `otherBuild`:
    - with its machine running, announces itself with `foreignWorker` every 10 seconds and once it ended, serves `end`
      with its own quit (`QuitWay.suspend` or `.shutDown`) without asking, and says in its window's subtitle that it
      runs an earlier build; it rejoins once an `osmatesd` of its own build answers;
    - with its machine stopped, quits;
    - for an installation, ends as when no daemon takes it back (ADR-0063 point 8).

    Every `osmatesd` lists such a machine as running in a worker of that build. It refuses to start, delete, revert,
    clone, compact, grow, change, discard or snapshot a bundle whose lock another process holds (`machineInUse`, naming
    the process and build), automatic snapshots included, and sends `end` for `vm suspend`, `vm stop` and a drain.
    Guest requests to it say how to end it.
15. **Clients across an update.** A command of the new build that meets the old `osmatesd` fails with exit status 75 and
    the holders, and says to open OSMates; `osmates status` prints both builds and the plan with each item's id. A
    command of the old build that meets the new `osmatesd` says to run it again. A client answered `restarting` tries
    once more, and so does one whose first message on a session was cut after such an answer or that changes nothing: a
    cut reply looks like a message that never came. `osmates mcp` of the old build hands its session over: its reading
    loop stops at a line boundary, lets its calls end, keeps those refused with `otherBuild` unanswered, writes the
    client's own lines that make the session (its `initialize` with the version the old server agreed,
    `notifications/initialized`, `logging/setLevel` and the subscriptions still open), the refused calls, the ids
    already answered and the unread input to a file only its user reads, and `execv`s its own path with the same
    arguments and `OSMATES_MCP_HANDOFF` naming the file. The new process reads and deletes it, replays the lines without
    answering the ids already answered, and goes on with the same pid and standard streams. A process hands over once,
    with its threads' signals unblocked; if `execv` fails or the code at its path is not the daemon's build, the refused
    calls get the reason and the lines that came meanwhile are handled before any newer one, and if the new build does
    not speak the agreed version, the refused calls get the reason too. `osmates mcp` of the new build answers each call
    that meets the old `osmatesd` with the holders.
16. **Headless.** `OSMates --finish-update [--choose <id>=<choice>]...` does point 9 with the defaults or the given
    choices, without a window and without starting the updater, prints the plan with each item's id and every step, and
    exits 0 once the daemon runs this build from this path and every machine it marked is back, 1 with the reason and
    each machine that failed to start or was skipped, or 64 for a choice an item does not offer. The guide gives it for
    Macs nobody sits at, run in the logged-in user's session, over ssh through `open`.
17. **What the person sees.** The sheet "Finish Updating OSMates" says which version is installed and which still
    runs, and has a row per item with its state, a pop-up of its choices and, when Suspend is not offered, why; a
    guest's own words reach it only as PCI addresses. Later (Escape) and Finish Update (the default). While the old
    `osmatesd` runs, the library's detail shows the items with their steps and reasons, and Finish Update… or Change….
    A machine that started from its disk instead of resuming, or did not start, gets a notification with the reason.
    Rows, pop-ups and buttons have accessibility identifiers.
18. **Layers.** Domain: `AppBuild`, `ServiceIdentity`, `UpdatePlan` with its choices, `AfterUpdate`, `WorkerLock`.
    Application: the ports `UpdateService`, `UpdateHost`, `InstalledApp`, `LaunchAgentControl` and `ForeignWorkerLink`,
    which a worker's XPC adapter implements, and `MachineControl.suspendRefusal`; the use cases `HostUpdate` and
    `UpdateGate` in `osmatesd`, `UpdateTransition` in the app. Adapters: the bootstrap in `OSMatesXPC`, `AppSignature`
    in `OSMatesPlatform`, the bundle's files in `OSMatesStorage`, the handoff in `OSMatesMCP`. `UpdateModel` in
    `OSMatesPresentation`; the sheet and the view in the app.

## Consequences

- An update with machines running asks once in the new app; with nothing running it finishes unseen.
- Until the person finishes, clients of the new build, the CLI, new `osmates mcp` sessions and ssh's `ProxyCommand`,
  cannot reach the machines; clients that ran before the update can, the earlier bundle deleted. The app opens to ask.
- A drain can take minutes: a Windows machine's save under memory pressure took 61.5 s (ADR-0064), and a stop waits
  for Windows' servicing, while the other machines suspend.
- Before 1.0 a release that changes the engine boots the Windows machines from their disks after the person shuts them
  down or lets them wait, and their snapshots with memory revert to their disks. The revision counts any byte of the
  engine's sources, comments included. A release that changes a Virtualization machine's configuration boots the
  machines the update suspended from their disks, flushed by their agents first. Release notes say when.
- An app update does not change a machine's firmware: each bundle keeps its own copy.
- A downgrade, an older copy dragged over a newer one, goes the same way; memory a newer build saved may not load.
- Results of jobs that ended more than 10 seconds before the old `osmatesd` exits unread, and agents' leases on
  machines it suspended, end with it; an agent's next change takes the lease again.
- After a crash or a `launchctl kickstart -k` of an outdated `osmatesd`, machines in workers of the earlier build stay
  listed and protected, and end only through `end` or their own quit. A development build rebuilt while machines run
  behaves the same, until the machines are suspended or shut down and started again.
- Every running library machine's bundle has `worker.lock`, which clones and snapshots leave out.
- A macOS machine whose agent answers runs without `/Volumes/My Shared Files`; a person who reinstalls the agent by
  hand finds the share after a run in which the agent never answered.
- Registering again at each update may show macOS' Background Items Added notification; the clean-Mac test records
  whether it does.
- The bootstrap cannot be fixed after the first release, only worked around. It has to be in every release Sparkle
  updates from, so this lands before the first release on the feed.

## Alternatives

- Sparkle's hooks to postpone the install or relaunch: a drag and Homebrew never call them, and one path after a
  replacement covers all three.
- Draining before Sparkle installs: the question comes once the new app opens.
- `errSecCSStaticCodeChanged` as the sign of a replaced process: a swapped or removed bundle never gives it.
- `SecCodeCheckValidityWithProcessRequirement` for the command-line tool's check: on a code made from a process it
  reads the file, which the update deleted.
- A build identifier compiled into each binary: it needs a generated file in four targets and the package, and builds
  made by Xcode alone would share one identifier.
- A contract version with compatible decoding: it needs a bump nobody makes before release, and a miss fails as an
  unreadable message.
- A fingerprint of the saved state's schema: a field whose meaning changes keeps its schema.
- A list of machines to bring back recorded by the app: a finish cut between the drain and the list loses them, and
  memory that does not load would then be discarded only at the starts the app makes.
- Keeping the old bundle until the drain ends: Sparkle deletes it, and nothing outside Sparkle runs between its swap
  and its cleanup.
- Ending a worker of another build with `NSRunningApplication.terminate()`: since ADR-0091 that asks the person.
- Suspending or shutting down every machine by itself when the daemon changes: it loses work nobody chose to lose.
- An `osmates update` command: only the app registers the LaunchAgent, and `--finish-update` does it.
- Polling the bundle every 30 seconds: the checks before launches and at messages of another build find it when it
  matters.
- Keeping, suspended, memory the update saved that does not load: the machine boots from disk.

## Amendments

- [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): its last consequence, that `osmatesd` keeps the old build until it restarts and the new app
  talks to it, is replaced by this ADR; point 10's drag over a running copy and copies elsewhere are checked
  here;
- [ADR-0005](0005-process-model.md) point 2: an `osmatesd` whose bundle was replaced launches no worker and exits once nothing it
  runs holds the update;
- [ADR-0007](0007-ipc-contracts-and-wire-format.md): the envelope carries the sender's build instead of a contract version, and a fixed bootstrap
  is read before any body;
- [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md) point 2: a daemon adopts only a worker of its own build; a worker of another build announces
  itself and serves `end`;
- [ADR-0014](0014-machine-bundles.md) and point 2 of [ADR-0063](0063-creation-workers-end-with-creation.md): the worker of every running library machine holds `worker.lock` in
  its bundle, which names its build and machine, and a bundle may contain `after-update.json`; clones and snapshots
  leave both out;
- Amends point 3 of [ADR-0019](0019-macos-guest-agent.md) and [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): a macOS machine gets the tools share only at a cold boot
  whose last run saw no answer from its agent;
- Amends point 10 of [ADR-0036](0036-mcp-surface.md): a session goes on across an update, through `execv`;
- Amends points 1, 7 and 16 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): the engine's saved state records the engine's revision, and
  before 1.0 a restore refuses another revision as another format; memory that the update saved and the new
  build does not load, or whose record it cannot read, is discarded, and the machine boots from its disk;
- Amends points 1, 2 and 7 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): each end of a session holds the other to a requirement of its
  running process, and an agent's session needs no check of the command-line tool's file; `osmatesd` also
  opens the app when an update holds and a newer client was refused;
- Amends point 4 of [ADR-0091](0091-quitting-a-machine-asks-first.md): a daemon's `end` is not a quit and asks nothing.
- Point 10 is amended by [ADR-0094](0094-snapshots-before-machine-version-changes.md): a machine is saved as a snapshot before its first start on the new
  version, the bring back's among them, and one whose snapshot fails is not started and keeps its mark.
- Points 5 and 7 are amended by [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): the app's drain is recorded in the audit trail, and an
  `osmatesd` closes the trail when it exits, at SIGTERM too, while the next one waits for its lock.
- Points 4 and 10 are amended on 2026-10-28, with point 2 of [ADR-0079](0079-snapshots-and-machine-settings.md): `after-update.json` also says whether the
  run left out its network device, and the machine comes back without it, from its disk and when the memory
  the update saved does not load. It amends point 7 of [ADR-0078](0078-network-start-and-readiness.md).
- Point 15 is amended by [ADR-0104](0104-shared-errors-and-recovery-actions.md): exit status 75 means the same command can work later, an unfinished
  update being one case.
- Points 8 and 17 are amended by [ADR-0111](0111-running-machines-in-menu-bar.md): the update's checks follow the app, not the library window; the
  call to finish is posted unless the library is in front, and its click opens the library with the update's
  sheet through `osmates://update`.
- Point 14 is amended by [ADR-0124](0124-machine-listing-storage-accounting-and-backups.md): `osmatesd` also sends `end(.shutDown)` to a worker of another build that
  runs a machine whose creating process ended while `osmatesd` was away, and deletes such an ephemeral
  machine once that worker lets it go.
- Points 4, 8 and 9 are amended by [ADR-0123](0123-machine-start-at-login.md): the login job's property list and the service `com.osmates.OSMates.Daemon.login`
  join the bootstrap; a finish and the check's register-again unregister and register the login job after
  osmatesd's LaunchAgent, its failure failing nothing; the check registers a login job that is missing while
  osmatesd's LaunchAgent is enabled.
- Point 15 is amended by [ADR-0127](0127-command-line-installation-and-homebrew-cask.md): a command of another copy of OSMates than the one whose `osmatesd`
  runs names both copies and exits 1, or 125 from `vm exec` and `osmates run`; the MCP handoff runs the
  resolved `osmates` of the copy it checked.
- Point 13 is amended by [ADR-0134](0134-optional-rosetta-for-linux-programs.md): a suspension and a memory snapshot also record whether their run had
  Rosetta's share, which their restore has too; a revert to such memory on a Mac without Rosetta starts the
  reverted disk instead.
- Point 13 is amended by [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md): the first-run tools are a macOS machine's share or an imported Windows
  machine's disc, and every launch, a resume and a revert included, begins the run its agent's answer marks.
- Point 13 is amended by [ADR-0147](0147-importing-machines-and-exporting-disks.md) on 2026-11-03: an imported Linux machine carries the OSMATES disc as its
  first-run tools, a read-only virtio disk on Virtualization.framework, and an imported macOS machine the
  guest tools share, each until its agent answered in the run before.
- [ADR-0093](0093-daemon-updates-restore-running-machines.md): Point 4 is amended in place on 2026-11-03: the bootstrap keeps Remote's service, its helper's
  signing identifier and the helper's LaunchAgent from the first release on, before the helper serves
  anything, so that Remote comes later without a change to it. With it, points 8 and 9: each registration of
  `osmatesd`'s LaunchAgent registers the helper's after the login job's, and the check registers it when it
  is missing.
- Points 4 and 15 are amended by [ADR-0150](0150-local-mcp-over-authenticated-http.md) on 2026-11-04: the bootstrap gains `remoteHandoff`, which
  `osmates-remoted` sends whatever `osmatesd`'s build when it drains, with each session, its token, era and
  address, and an older client's `Mcp-Session-Id` and MCP handoff; a restarted `osmatesd` keeps a remote
  holder's lease 2 minutes for the next helper.
- Points 4 and 15 are amended by [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) on 2026-11-04: `remoteHandoff` carries a paired Mac's session by
  its Mac, its client (key, kind, name, organization, signer and reported name) and its profile instead of a
  token, and the next `osmatesd` ends one whose client it can't name rather than open it as another; its MCP
  handoff adds `replies`, the answers the command has not had yet, and its `unread` holds the lines
  that came while the session settled.
- Points 17 and 18 are amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07): the sheet's and the pending view's views,
  `FinishUpdatingView` and `UpdatePendingView` with `UpdateWords`, live in `OSMatesInterface/Onboarding`. The sheet is a `.fitted`
  `Form` whose items are a `Table` of Name, State in the shared status words and What Happens, with
  Later (Escape) and Finish Update, the default only while it can finish. The library's pending view is a
  `ContentUnavailableView` with the situation's title and words, the same rows read only, and its one action: Relaunch,
  Open Login Items Settings, Change… or Finish Update…. An update's link with nothing to finish opens nothing,
  and each check or finish announces its own failed restarts. A failed restart's notification has a category
  of its own, `update-problem`, without Finish Update…; its click brings the library forward. The call to finish
  is titled "Finish updating OSMates".

- Point 16 is amended by [ADR-0164](0164-free-pro-and-team-editions.md): `OSMates --finish-update` sends its drain as unattended, which `osmatesd` refuses
  before anything drains unless the Mac's edition finishes updates without the app; the sheet's finish drains in
  every edition. The bring-back of point 10 takes back the places the update took away, past the edition's limit.
- Point 15 is amended by [ADR-0194](0194-cloud-clients-through-tailscale-funnel.md) on 2026-11-12: a remote session
  in `remoteHandoff` carries `grant` for a cloud client's.

Tests: `AppBuildTests`, `AppSignatureTests`, `EngineRevisionScriptTests`, `UpdatePlanTests`, `AfterUpdateTests`, `WorkerLockTests`, `SavedMemoryRefusalTests`, `MachineStateTests`, `HypervisorRestoreTests`, `UpdateBootstrapTests`, `MessageEnvelopeTests`, `DaemonConnectionTests`, `PeerRequirementsTests`, `PeerRoleTests`, `RestartTests`, `LaunchAgentRegistrationTests`, `HostUpdateTests`, `UpdateTransitionTests`, `VirtualMachineSupervisorBringBackTests`, `VirtualMachineSupervisorForeignTests`, `VirtualMachineRunnerForeignTests`, `VirtualMachineRunnerSuspendTests`, `VirtualMachineConfigurationBuilderTests`, `JobQueueUpdateTests`, `ImageUnpackerTests`, `FileBundleLockTests`, `FileMachineStoreTests`, `MCPServerHandoffTests`, `StdioTransportTests`, `UpdateModelTests`, `LibraryModelTests`, `UpdateSheetUITests`, `IntegrationTests.Update`, `IntegrationTests.ReleaseInstall`, `updatesThroughSparkle`, `anUpdateGoesOnWithADownload`, `updatesByDraggingOverTheOldCopy`, `copiesElsewhereLeaveTheDaemonAlone`, `UpdateBootstrapTests.theFilesMatchTheFixture`, `HostUpdateTests.aMarkKeepsTheRunsWindowAndNetwork`, `aShutDownRunWithoutItsNetworkComesBackWithoutIt`, `memoryTheUpdateSavedThatDoesNotLoadBootsTheDiskWithoutTheRunsNetwork`, `theNamesMatchTheFixture`, `remoteServiceIdentifierAndHelperAgentAreInTheBootstrap`, `remoteRefusesEverythingUntilTheHelperShips`, `onlyTheLoginAndRemoteServicesMayBeUnserved`, `theBootstrapTakesADrainOnlyFromTheAppAndAnAnnouncementOnlyFromAWorker`, `ServiceRegistrationTests.registersRemotesHelperWithOsmatesd`, `UpdateTransitionTests.anUpdateRegistersRemotesHelperAfterTheLoginJob`, `ReleaseBootstrapTests`, `ReleaseReportsTests`, `SystemLogEntryTests.asksForOSMatesSparkleVirtualizationAndTheKernel`, `ExplanationTextTests.everyCaseIsSampled`, `UpdateBootstrapTests.everyMessageMatchesTheFixture`, `PeerRoleTests.remoteTakesOnlyTheHelpersOwnRequests`, `aLinkWithNothingToFinishOpensNothing`, `eachUpdateAnnouncesItsOwnProblems`, `OnboardingWordsTests`, `rowsUseTheSharedStatusWords`, `eachSituationHasATitleAndASymbolTheSystemHas`, `OnboardingScreenshots`, `UpdateSheetUITests.testTheLinkWithNothingToFinishOpensNothing`.
