# OSMates architecture

OSMates runs macOS, Linux and Windows virtual machines on Apple silicon Macs. People use the app or command line.
AI agents use MCP or `osmates agent`. All clients reach the same machine services through `osmatesd`.

Start with the process map, module map and request flows below. The expandable reference keeps the implementation
contracts and platform limits. The [threat model](threat-model.md) covers untrusted inputs and their controls;
[ADRs](adr/README.md) explain the decisions. Use the [development docs](development/index.md) to build or change the code.

OSMates requires macOS 27 or later and uses public Apple APIs and open standards
([ADR-0002](adr/0002-public-apis-only.md), [ADR-0003](adr/0003-macos-27-minimum.md)).

## Process map

Every host process runs in the person's login session. There is no root daemon or privileged helper.
A worker runs one machine. Closing the library app does not stop machines, and a worker failure affects only its
machine. Workers reconnect when `osmatesd` restarts
([ADR-0005](adr/0005-process-model.md), [ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md)).

```text
OSMates.app       osmates / osmates mcp       osmates-remoted
     |                     |                       |
     +---------------------+-----------------------+
                           | authenticated XPC
                        osmatesd
                           | launches and assigns
                  OSMatesWorker.app (one per machine)
                           | selected engine
             +-------------+----------------+
             |                              |
    Virtualization.framework       Hypervisor.framework
    Apple's VM service             devices in the worker
             |                              |
             +-------------+----------------+
                           | guest transport
                      osmates-agent
```

| Process | Responsibility |
|---|---|
| `OSMates.app` | Library, creation, settings, permissions, notifications, updates and optional reports. It runs no machine. |
| `osmatesd` | Machine library, worker lifecycle, shared networks, jobs, agent access, audit trail and recordings. launchd starts it per user. |
| `OSMatesWorker.app` | One machine's engine, window, display, input, shares, guest connection and port forwards. |
| `osmates` | Command-line client. `osmates mcp` serves MCP over stdio; `osmates agent` uses the same toolbox. |
| `osmates-remoted` | Authenticated HTTP MCP on `127.0.0.1:7330`, paired Macs on port 7331, and outgoing remote connections. |
| `osmates-agent` | Rust service inside the guest, running as root or LocalSystem, with helpers in user sessions. |

`osmatesd` also runs short-lived children for image unpacking, Windows media inspection, machine import and restore
image lookup. `osmatesd --login` requests the machines configured to start at login. These processes share the
daemon executable, but each has a separate lifetime.

Virtualization.framework provides the normal macOS and Linux engines. The Hypervisor.framework engine implements
its own devices and runs Windows and Linux. The guest agent uses vsock on Virtualization.framework and USB serial
on the Hypervisor.framework engine
([ADR-0016](adr/0016-guest-agent.md), [ADR-0018](adr/0018-hypervisor-engine.md),
[ADR-0028](adr/0028-windows-guest-agent.md)).

## Module map

The local package is [`Packages/OSMatesKit`](../Packages/OSMatesKit/Package.swift). Source is under
`Sources/<Module>` and tests under `Tests/<Module>Tests`. Domain values and application ports form the core.
Adapters implement those ports. Executable targets connect the adapters and manage process lifetime
([ADR-0004](adr/0004-layered-architecture.md)).

| Layer or job | Modules |
|---|---|
| Values, validation and errors | `OSMatesDomain` |
| Ports and use cases | `OSMatesApplication` |
| Process contracts and XPC | `OSMatesContracts`, `OSMatesXPC` |
| Engines and device support | `OSMatesVirtualization`, `OSMatesHypervisor`, `OSMatesTPM`, `OSMatesFUSE` |
| Networks and egress rules | `OSMatesVmnet`, `OSMatesEgress` |
| Files, machine bundles and images | `OSMatesStorage`, `OSMatesImages` |
| Host services, guest transport and SSH | `OSMatesPlatform`, `OSMatesGuestAgent`, `OSMatesSSH` |
| Agent tools, client configuration and API schemas | `OSMatesMCP`, `OSMatesClients`, `OSMatesAPI` |
| Models, shared views and text recognition | `OSMatesPresentation`, `OSMatesInterface`, `OSMatesVision` |
| Sound and recordings | `OSMatesAudio`, `OSMatesAudioRealtime`, `OSMatesVideo` |
| Remote transport and optional reports | `OSMatesRemote`, `OSMatesReports` |
| License notices, dependency metadata and test support | `OSMatesSBOM`, `OSMatesThirdParty`, `OSMatesTesting` |

Dependencies point toward the core. Application and Domain do not import Virtualization, vmnet, XPC, AppKit,
SwiftUI or ServiceManagement. Composition roots connect adapters through ports and closures. Small support modules
have explicit dependencies: Hypervisor uses TPM, Audio uses AudioRealtime, and Interface uses Presentation.
`CLibTPMS` is the binary target behind TPM. The package also has three test executables:
`OSMatesStateProbe`, `OSMatesUnpackerProbe` and `OSMatesSignatureProbe`.

Only the remote helper links `OSMatesRemote` and its networking dependencies. Only the app links `OSMatesReports`.
`OSMatesThirdParty` serves the build tool and tests; shipped programs do not link it.

## Request flow

### Starting a machine

1. The app or command line calls `startMachine(named:options:)` through `XPCVirtualMachineService`. A person's
   command may instead call `start(_:)` with a `VirtualMachineSpec`.
2. `VirtualMachineSupervisor` reads the library configuration, validates the spec and checks whether the machine
   can start. It records `starting` and uses `WorkerLauncher` to launch a worker with `--machine <identifier>`.
3. The worker checks in through `XPCWorkerCoordinator`. It receives a `MachineAssignment`, including its spec,
   network attachment and folders that shares must not expose.
4. `VirtualMachineRunner` uses `EngineRouter` to select `VirtualizationEngine` or `HypervisorEngine`. The engine
   opens the machine's devices and disks, then boots it or restores its saved state.
5. The worker reports state and events to the supervisor. Clients receive those through their services. If the
   worker exits without a final state, the supervisor marks that machine failed.

The library stores each machine in its bundle. A running worker keeps its bundle locked. Shared and host-only
networks remain with the daemon while machines use them
([ADR-0014](adr/0014-machine-bundles.md), [ADR-0008](adr/0008-vmnet-network-ownership.md)).

### Serving an agent call

1. `MCPServer` parses a client's message and dispatches the tool to `VirtualMachineToolbox`. The stdio server runs
   in `osmates mcp`; HTTP sessions run in `osmates-remoted`. `osmates agent` calls the same toolbox.
2. The toolbox validates arguments and calls application ports through `XPCVirtualMachineService`. Each agent
   session has its own identity. The daemon checks the caller's signing identity at the XPC boundary.
3. `DaemonListener` routes the request through `AgentGate`. The gate checks the session's profile, the person's
   grants and the machine lease before calling `VirtualMachineSupervisor` or `JobQueue`.
4. The supervisor sends machine work to its worker. Screen and input calls reach the selected engine. Guest
   program and file calls reach `GuestAgentClient` and the Rust guest agent through the worker's transport.
5. Replies return through the same services. Long operations return a job identifier for bounded waits. The
   daemon records agent calls and results in the audit trail; a call it cannot record is refused.
6. Tool results mark and bound guest text with `GuestMarkup` and `GuestData`. Host explanations use `HostText` to
   distinguish the host's words from guest content.

The daemon enforces access independently of the tool listing. See
[ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md) and
[ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md).

## Source map

| Start here | For |
|---|---|
| [`OSMates/OSMatesApp.swift`](../OSMates/OSMatesApp.swift) | App composition and scenes |
| [`OSMatesDaemon/main.swift`](../OSMatesDaemon/main.swift) | Daemon services and request routing |
| [`OSMatesWorker/WorkerAppDelegate.swift`](../OSMatesWorker/WorkerAppDelegate.swift) | Engines, worker services and the machine window |
| [`OSMatesCLI/OSMatesCommand.swift`](../OSMatesCLI/OSMatesCommand.swift) | Command-line entry point |
| [`OSMatesCLI/MCPCommand.swift`](../OSMatesCLI/MCPCommand.swift) | Stdio MCP composition |
| [`OSMatesRemoteHelper/main.swift`](../OSMatesRemoteHelper/main.swift) | Remote listeners and sessions |
| [`OSMatesApplication/Ports`](../Packages/OSMatesKit/Sources/OSMatesApplication/Ports) | Interfaces between use cases and adapters |
| [`OSMatesApplication/UseCases`](../Packages/OSMatesKit/Sources/OSMatesApplication/UseCases) | Supervisor, runner, library, jobs and access checks |
| [`osmates-agent/src`](../osmates-agent/src) | Guest services and session helpers |
| [`OSMatesSBOMTool`](../OSMatesSBOMTool) | Build-time dependency notices |

## Implementation reference

Expand a section for the full contracts, module contents, use cases or platform limits.

## Constraints

<details>
<summary>Read the constraints reference</summary>

- Public, documented Apple APIs and open standards only ([ADR-0002](adr/0002-public-apis-only.md)). Nine grey areas
  are recorded with their canaries and fallbacks: a client hands `osmatesd` an installation file as a descriptor
  ([ADR-0047](adr/0047-library-window-and-machine-creator.md)), also one the person drops or opens with OSMates
  ([ADR-0122](adr/0122-file-opening-selects-machine-creator.md));
  the cost of APFS giving a clone its own data, which the copy of a disk image pays in the copier's call
  ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md));
  Terminal runs the `.command` file the app opens for Open in Terminal, though which apps may open documents in it
  is not documented, with `LibraryUITests.testOpenInTerminalReachesTheMachine` as the canary and the SSH section's
  Copy as the fallback ([ADR-0056](adr/0056-ssh.md)); and an engine machine's power comes from
  `rusage_info_v6.ri_energy_nj`, whose meaning only its name gives, with
  `IntegrationTests.HypervisorEngine.reportsWhatTheGuestAndItsProcessDo` as the canary and no watts as the fallback
  ([ADR-0076](adr/0076-processors-caches-and-activity.md)); and `MINCORE_PAGED_OUT`, which the SDK's `sys/mman.h`
  defines and `mincore(2)` leaves out, which a save of an engine machine's memory reads to find the pages the Mac
  compressed or swapped, with `IntegrationTests.HypervisorEngine.suspendsLinuxOnTheEngineInARow`, which has the Mac push
  the paused guest's memory out before a suspend while nobody uses the Mac, as the canary and a save that reads every
  page as the fallback ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md) point 21); and the keys of
  `log show --style ndjson`, which `man log` does not document and by which `osmates audit verify` reads the audit
  trail's heads back, with `SystemLogAuditHeadsTests.readsAHeadItPublished` as the canary and a verify without the
  log's heads, which says why, as the fallback
  ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md) point 9), which diagnostics also
  read for `subsystem`, `category` and `messageType`, with `SystemLogTests.readsAnEntryItLogged` as their canary and `-`
  for a missing one, or the logs left out with the reason, as the fallback
  ([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md) point 4); and the
  JSON of macOS's panic and memory-pressure reports and the header of its resource reports, which Apple documents for
  crash reports only, with `DiagnosticReportTests` on reports of macOS 27.0.1 as the canary and a report left out and
  named as the fallback
  ([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md) point 5); and the
  keys of `log stream --signpost --style ndjson`, by which `IntegrationTests.InputPath` reads the input path's
  intervals, with that suite as the canary, failing on the first signpost it cannot decode, and Instruments'
  os_signpost instrument as the fallback
  ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md) point 16); and
  AppleLanguages and AppleLocale, which a macOS set-up writes with CFPreferences in the account's session, with the
  macOS base's languages and region read back through `CFLocaleCopyPreferredLanguages` and `CFLocaleCopyCurrent` after
  a restart as the canary and `languagesetup` alone as the fallback
  ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md) point 8).
- macOS 27 or later on Apple silicon ([ADR-0003](adr/0003-macos-27-minimum.md)).

</details>

## Processes

<details>
<summary>Read the processes reference</summary>

```
 user session (no root, no privileged helper)

 OSMates.app ──────────┐   osmates (CLI, MCP over stdio)   osmates-remoted (MCP over HTTP
 library, creator,     │ XPC          │ XPC                  on 127.0.0.1:7330, This Network
                                                             on port 7331, LaunchAgent)
 registers LaunchAgent ▼              ▼                       │ XPC, a session per agent
                                                               ▼
                ┌──────────────────────────────────────────────┐
                │ osmatesd: LaunchAgent (SMAppService.agent)   │
                │ VirtualMachineSupervisor: launches workers,  │
                │ records their states, owns shared and        │
                │ host-only networks while machines use them   │
                │ MachineLibrary: machine bundles and images   │
                │ JobQueue: long operations and their output   │
                └──────────────────────────────────────────────┘
                   │ launches (NSWorkspace)  ▲ XPC: check-in, state reports
                   ▼                         │
                OSMatesWorker.app × N, one instance per running VM
                VirtualMachineRunner: runs the selected engine, its devices and its window
                       │
                       ▼ Virtualization.framework service or Hypervisor.framework in the worker
                guest operating system
                osmates-agent: root, vsock port 1023, answers the worker only (ADR-0016), and
                               queues programs' requests from `osmates-agent host` on a socket or pipe only
                               root or LocalSystem makes, for the worker's host/next (ADR-0131);
                               in a new macOS machine `osmates-agent setup` from the share, as the
                               account on port 1024, through which the worker installs it (ADR-0080);
                               in Linux it runs desktop programs as the user of seat0's active
                               graphical session, with that user's environment, and answers an X11
                               session's display/set with xrandr as that user (ADR-0136); it starts
                               its own executable as `session x11|wayland` as that user over a socket
                               pair, which reads AT-SPI on the accessibility bus with zbus for the
                               accessibility tree, ends 10 minutes after its last request and when
                               the session or user changes (ADR-0146);
                               in macOS also a LaunchAgent in each user's session, the same executable
                               in OSMates Agent.app, which reads AX for the accessibility tree once a
                               person allows it, over a Unix socket in a folder only root writes,
                               where the daemon admits only its own signed code (ADR-0081), and
                               starts `session locale` per call to read and set the account's
                               languages, region and keyboard (ADR-0125);
                               in Windows a LocalSystem service on a USB serial port (ADR-0028),
                               which starts a session helper in the signed-in user's session for
                               desktop programs (ADR-0041), the display (ADR-0044) and files
                               dropped on the window or dragged off it (ADR-0043), and keeps one there while the
                               clipboard is used (ADR-0045) and for the accessibility tree, which it reads through
                               UI Automation on a thread of its own (ADR-0058); for each `login/focus`, and
                               for `keyboard/layout` while nobody is signed in, it starts one as LocalSystem on the
                               Winlogon desktop, which reads whether LogonUI's password box has the keyboard, or
                               LogonUI's layout, and exits (ADR-0145, ADR-0115);
                               the channels, frame, hello and update/* are its bootstrap, the same
                               in every build (ADR-0040); in Windows it finds its port by the port's
                               product string (ADR-0057)
```


### `OSMates.app`

Bundle identifier: `com.osmates.OSMates`

Lifetime: while the user has it open, also with no window while its menu bar extra is on
([ADR-0111](adr/0111-running-machines-in-menu-bar.md))

Owns: the library window, the creator and Settings
([ADR-0047](adr/0047-library-window-and-machine-creator.md)); the library as the one window for machines and
agents: its sidebar's sections Machines, Temporary, Not in Library, Agents (Permissions, Activity, Recordings)
and Remote Macs, each machine's Overview (its status, agent, how to connect, usage, storage and discs) with
the Info inspector, and its Snapshots view, one search field that follows the selected destination, menus and
a toolbar from the machine engine, and Window > Library ⌘0
([ADR-0155](adr/0155-library-window-and-shared-engine.md)); the menu bar extra, off until the person turns it
on, with the machines that run and their quick actions, which follows `osmatesd` with the library's model for
the app's life ([ADR-0111](adr/0111-running-machines-in-menu-bar.md)); each machine's Settings window, the
Storage pane among its panes ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)), and the
`osmates://machine/` links that select a machine, its Snapshots view or its Activity or Recordings in the
library, or open its Settings ([ADR-0079](adr/0079-snapshots-and-machine-settings.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md)); registering the LaunchAgent, never from a read-only
volume, by itself on an account's first run and then only through Register
([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)); the welcome sheet on the library window,
which Help > Welcome to OSMates opens again, with the first machine in one click
([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)); updating itself with Sparkle
([ADR-0083](adr/0083-notarized-releases-and-sparkle-updates.md)); Help > Acknowledgments, from the bundle's
SPDX document ([ADR-0087](adr/0087-open-source-notices-and-sbom.md)); no machine; finishing an update while
machines run: the sheet that asks per machine and job, the drain of the earlier `osmatesd`, the LaunchAgent
registered again and the machines' return, and `OSMates --finish-update` without a window
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); ISO images and IPSW files opened with it
from Finder or the Dock, or dropped on the library, which open the creator of their kind
([ADR-0122](adr/0122-file-opening-selects-machine-creator.md)); Settings > Agents, the clients it connects
through `osmates mcp install`'s registrar, and the library's Agents destinations, what agents may do, the
audit trail and recordings, which it reads with requests `osmatesd` refuses to agents
([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md)); Help > Collect Diagnostics…, a sheet over the
library that gathers the diagnostics archive in the app itself and writes it where the person chose
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); every notification, posted through the
notification center's one delegate from the notices it follows from its start, also when `osmatesd` opened it
hidden ([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); the crash reports and usage
statistics the person turns on in Settings > Privacy or the welcome, made from macOS's reports, MetricKit's
hangs and the trail's counts, waiting in its outbox and sent to osmates.com by a release's build only
([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)); on a beta build, the Mac's connection
to osmates.com, linked through the person's browser, whose token Sparkle's requests to the gated feed carry
([ADR-0154](adr/0154-beta-updates-and-release-announcements.md))


### `osmatesd`

Bundle identifier: `com.osmates.OSMates.Daemon`

Lifetime: started on demand by launchd, per user; with `--latest-restore-image`, by `osmatesd` for one lookup
([ADR-0068](adr/0068-restore-image-lookup-process.md)); with `--unpack-image`, by `osmatesd` for one disk
image, which is its standard input ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)); with
`--read-windows-media`, by `osmatesd` for one Windows ISO, which is its standard input, read before its copy
([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)); with `--import-machine`, by
`osmatesd` for another app's Windows, Linux or macOS machine, whose handed descriptors it holds from 3 on and
whose manifest is its standard input, and which converts an ASIF disk with `diskutil` and hands a macOS
machine's platform files to Virtualization.framework's initializers
([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md),
[ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)); also when the login job asks it to start the
machines set to start at login ([ADR-0123](adr/0123-machine-start-at-login.md) point 5)

Owns: the list of machines and their states; the machine library and the image cache
([ADR-0014](adr/0014-machine-bundles.md), [ADR-0015](adr/0015-linux-machines-from-cloud-images.md)), and the
library's trash ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); shared and host-only vmnet
networks, while a machine uses them ([ADR-0008](adr/0008-vmnet-network-ownership.md),
[ADR-0148](adr/0148-named-host-only-and-shared-networks.md)); jobs and their output
([ADR-0031](adr/0031-long-operations-run-as-jobs.md)); the machines' events
([ADR-0035](adr/0035-frames-events-and-input.md)); once its bundle was replaced, it launches nothing, plans
and drains what holds the update for the new app, and exits once nothing holds; a new one brings back the
machines the update stopped ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); the audit trail
of what agents, the app and the command line did, which it alone writes and which outlives every machine
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); the recordings of agents' sessions on the
machines the person chose, beside the trail, which it alone writes
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md)); its own log entries, `daemonLog`, for the
app and the person only ([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); the person's
notices, which it decides and keeps in memory for the app alone, and opens the app hidden for when none
follows; it posts none itself ([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); the backup
setting of every machine bundle, and what an earlier `osmatesd` or its workers left, taken up at its start; a
throwaway run's clone, which it owns ([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md));
the round that starts the machines set to start at login, one at a time and without a window, after its own
start, when the login job asks ([ADR-0123](adr/0123-machine-start-at-login.md) point 8)


### `osmatesd --login`, the login job

Bundle identifier: `com.osmates.OSMates.Daemon`

Lifetime: run by launchd each time it loads the login job's LaunchAgent, which has `RunAtLoad`: at each login
and each registration; it exits once it decided ([ADR-0123](adr/0123-machine-start-at-login.md) point 5)

Owns: the record of the login session it last ran in, `login-session.json` in `~/Library/Application
Support/OSMates`; in a new session, the library's `config.json` files, read without a lock, and one request to
`osmatesd` when a machine starts at login


### `OSMatesWorker.app`

Bundle identifier: `com.osmates.OSMates.Worker`

Lifetime: one instance per running VM; a stopped machine's window may outlive the machine, until it is closed,
started again or deleted ([ADR-0048](adr/0048-the-machine-window.md),
[ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)); a creation's worker holds its staging bundle's
lock, ends with its creation and keeps no window ([ADR-0063](adr/0063-creation-workers-end-with-creation.md))

Owns: the machine's window, its menus, toolbar and keyboard capture
([ADR-0048](adr/0048-the-machine-window.md)), a window opened without the person's request opening released
and taking no keys until the person comes to it
([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)); the `VZVirtualMachine`, or the
Hypervisor.framework VM ([ADR-0018](adr/0018-hypervisor-engine.md)) with the file server of its shares
([ADR-0043](adr/0043-shared-folders.md)), its own vmnet network, its Dock tile
([ADR-0009](adr/0009-per-vm-dock-identity.md), [ADR-0061](adr/0061-app-icon.md)); the machine's forwards on
the Mac's 127.0.0.1 and ::1, and ssh's streams to the guest, through its agent
([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); `worker.lock` in its machine's bundle while
the machine runs; a worker of an earlier build announces its machine and ends it when `osmatesd` asks
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); an engine machine's sound on the Mac's
default output, and the Mac's microphone for a machine whose microphone the person turned on, which macOS
grants once for every worker ([ADR-0099](adr/0099-engine-uses-usb-audio.md)); a macOS machine's virtio sound
device on Virtualization.framework, whose streams `osmatesd` fixes at the launch and the framework's own
service plays and records under the worker's grant
([ADR-0144](adr/0144-macos-audio-configuration-at-startup.md)); a recording's video, into the file `osmatesd`
names, while the recording's session holds the lease
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13); its own memory footprint, read with
`task_info` from its machine's start every 30 seconds against the budget its spec gives, and the events when
it stays over it and comes back ([ADR-0149](adr/0149-worker-memory-budget-and-notifications.md)); the discs in
its machine's DVD drives, which it opens by the path the person chose without following a link, before the
machine is made and at every insert, and hands Virtualization.framework as a clone in the folder `osmatesd`
names and keeps out of shares, the bundle's `discs` or a spec file's machine's in OSMates' caches
([ADR-0152](adr/0152-optical-disc-changes-while-running.md))


### `osmates`

Bundle identifier: `com.osmates.OSMates.CLI`

Lifetime: one command, an agent's MCP session (`osmates mcp`), or ssh's ProxyCommand (`osmates ssh-proxy`),
which connects to a guest for the person's ssh and hands ssh the socket ([ADR-0056](adr/0056-ssh.md))

Owns: nothing; it is a client of `osmatesd`, the person's but for `osmates mcp` and `osmates agent`, whose
every session is an agent's ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)); an `osmates agent` command joins the session of
the client process above it; a command that meets an `osmatesd` of another build exits 75 and says why, and
`osmates mcp` of an earlier build hands its session to the installed build through `execv`
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); one of another copy than the one `osmatesd`
runs from names both and exits 1, or 125 from `vm exec` and `osmates run`
([ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md)); `osmates diagnostics`, which gathers
the same archive in the command and writes it into a new file
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md))


### `osmates-remoted`, Remote's helper

Bundle identifier: `com.osmates.OSMates.Remote`

Lifetime: run by launchd each time it loads the helper's LaunchAgent, which has `RunAtLoad` and which the app
registers with `osmatesd`'s and the login job's, and on `osmatesd`'s message to its Mach service when Local
turns on; it exits 0 when nothing is on, when `osmatesd` is silent 10 seconds or of another build, and 1 when
it can't listen, which `KeepAlive` restarts ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)
point 4, [ADR-0150](adr/0150-local-mcp-over-authenticated-http.md))

Owns: the Local listener on 127.0.0.1:7330 while Local is on, through SwiftNIO on Network.framework, with its
Host, Origin and token checks; one `MCPServer` with the stdio server's tools per agent session, each on an XPC
session of its own to `osmatesd`; `IOPMDeclareNetworkClientActivity` at most every 10 seconds on clients'
requests; hardened runtime, no App Sandbox; while This Network is on, the Device listener on port 7331 of
every interface with mTLS and the device identity in the login keychain, closing machine networks' peers
before TLS, advertised as `_osmates._tcp`, and pairing, a paired Mac's events and its `osmates mcp --mac`
sessions; the dials `osmatesd` asks for, each handed back as a socket; it also runs while a dial or its
connection does ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md))


`osmatesd` listens on one Mach service for each program, `com.osmates.OSMates.Daemon.app`, `.cli`, `.worker`, `.login`
and `.remote`, each held to OSMates' team and that program's signing identifier, so the service a session came in on is
its role. The login job's takes `osmatesd`'s own identifier and one request, `startAtLogin`, which no other caller may
send ([ADR-0123](adr/0123-machine-start-at-login.md) point 6). Remote's helper's takes
`com.osmates.OSMates.Remote`: the helper's own session sends `remoteHello`, waits for the settings with
`remoteHelperState` and ends sessions, and each agent session it opens is an XPC session of its own whose first message,
`openRemoteAgentSession`, carries the token's digest, the era and the client's address, as `osmates mcp`'s hello does;
anything else from it is refused and recorded by `remote`. For This Network the helper also reports its listener,
carries a pairing for the person to type, keeps a Mac the person confirmed, answers a dial with the socket as its
request's attachment, records a paired Mac's connections, and sends a paired Mac's own requests as `asDevice`, which
`osmatesd` serves as the caller `device` for the library, the questions and their answers alone and records by the Mac
([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)). Its drain is the bootstrap's `remoteHandoff`, which any build
reads ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)). An agent
session is an `AgentSessionID`: a process, `<pid>@<start>`, or a remote session, `remote:<id>`. An `osmatesd` under a
job definition registered before `.login` or `.remote` logs that and serves the others. A command-line session whose
first message opens an agent's session is that agent's, which an `AgentGate` serves: every request is classified into
operations, held to the profile and to what the person allowed the program that runs `osmates mcp` or `osmates agent`,
known by its signature, and made under the session's lease of the machine. The hello's process must be OSMates'
command-line tool. `osmates mcp`'s session is its own process; `osmates agent`'s is the process of the client above
it, past macOS and the login shells `getusershell(3)` lists, which every later command of that client joins, and an
unidentified caller opens none. What a session started, its input caller, its trail records and its recordings are the
session's in `AgentAccess` and the router, not a connection's, and end when its process exits ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)). The app answers the questions osmatesd has for the person,
in a sheet ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)). `osmates mcp` has 41 tools; its
`--profile`, `read-only`, `operator` or `full` (the default), lists 13, 36 or 41 of them, each tool only when the
profile allows every operation it declares in `ToolOperations.swift`, and `osmatesd` holds the session to the narrower
of that profile and the one the person set for the client (`osmates agents profile`), whatever reaches it.
`osmates agent` runs the same toolbox in its own process, one tool a command, held to the client's profile alone.

The security side of each process, the untrusted bytes it reads and what a fault in it costs, is in the
[threat model](threat-model.md#processes).

A VM lives exactly as long as the process that owns its `VZVirtualMachine`
([ADR-0005](adr/0005-process-model.md)). The library app never runs a VM, so quitting or crashing it stops no VM,
and one VM crashing cannot take down another.

Creating a machine ([ADR-0047](adr/0047-library-window-and-machine-creator.md)):

1. A client starts a `createMachine(request)` job with a name, a template from the catalog and the machine's
   resources. An ISO, an IPSW or a Linux disk image travels as a descriptor the client opened, so `osmatesd` has no
   path to the person's file; a disk image may instead be an https URL with its checksum, and a Linux machine's request
   may carry the person's cloud-init user-data ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)), both
   through the command line and MCP. The app's creator offers neither.
2. The library checks the request with the domain's rule and the space on the library's volume, then records the
   creation in its staging bundle, `creation.json`, and the account's password in the Keychain. A Windows ISO is read
   first, in `osmatesd --read-windows-media`, through its descriptor: its UDF volume, `sources/install.wim` or
   `install.esd` and the image list; media that cannot install Windows is refused before anything is recorded or
   copied. The edition, language, region, keyboards and time zone are resolved once from the ISO, the request and the
   person's Mac, recorded in `creation.json`, and the person's product key goes in the Keychain ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)).
   A macOS creation's language, region, time zone and keyboard layouts are resolved once from the request and the
   person's Mac and recorded there too
   ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)).
3. It downloads and verifies the image the first time, into the image cache, as a read-only RAW disk
   ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)), or copies the handed file into the staging bundle
   through its descriptor, and loads an IPSW from that copy. A disk image by URL is checked against its checksum, and
   one handed over is hashed through its descriptor; every image, the catalog's too, unpacks in
   `osmatesd --unpack-image`, which reads qcow2, RAW, xz and ASIF with every field bounded and refuses a disk on which a
   new machine's firmware finds no arm64 loader ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)).
   Another app's machine comes as its folder's entries and the descriptors of what the import reads, with the file the
   person chose: `osmatesd --import-machine` surveys it before anything is recorded and tells Windows, macOS or Linux
   from its boot disk, or from its settings for an ASIF disk. A Windows machine's identifier is the system UUID Windows
   saw, and the same child writes its disk's current state as a sparse RAW `disk.img` into the staging bundle beside
   the firmware, a Windows Boot Manager option, an empty TPM and its OSMATES disc
   ([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)). A Linux machine keeps its MAC
   address and runs on Virtualization.framework with the OSMATES disc and no seed; a macOS machine comes only from
   Apple's `VM.bundle` layout or a config.plist whose Backend is Apple, with its platform files beside its disk; the
   disks after the machine's become `disk-2.img` and on ([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)).
4. A Linux machine gets a root disk cloned from the cached image and grown, at least to the image's size, and a
   cloud-init seed ([ADR-0014](adr/0014-machine-bundles.md)) that joins the person's user-data, kept in the bundle, to
   OSMates' own in a MIME document ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)); a worker
   installs macOS or Windows into the others. A desktop machine's seed also carries its desktop's set-up, and an
   install worker without a window boots it once: a unit after cloud-final installs the packages and writes its
   progress and its end on the console, whose tail `osmatesd` reads at most once a second, and the guest turns itself
   off ([ADR-0136](adr/0136-debian-desktop-creation-with-xfce.md)). A macOS machine of
   macOS 27 or later then boots once more with its account's provisioning options, and its worker installs the guest
   agent through the keyboard, the screen and vsock, has the agent set the recorded language, region, time zone and
   keyboard, and asks macOS to shut down
   ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md),
   [ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)).
5. The staging bundle joins the library once its guest stopped by itself and the install worker has exited; a stop
   someone asked for fails the creation ([ADR-0072](adr/0072-guest-side-faults.md)). A creation that ends otherwise,
   cancelled, deleted or failed, shows Stopping the installation, turns its machine off at once and goes on once its
   worker has exited; one that fails or is cut by a restart stays, interrupted, for Resume or Delete. A restarted
   `osmatesd` resumes downloads by itself, takes back an install worker whose creation is live, refuses any other, and
   force-quits one that holds a creation's files without rejoining by the end of its grace; an install worker that no
   daemon takes back in 60 seconds ends ([ADR-0063](adr/0063-creation-workers-end-with-creation.md)).

Starting a machine:

1. A client sends `startMachine(named:options:)` to `osmatesd`, which turns the machine's bundle into a spec, without
   its network device for that run when the options ask ([ADR-0078](adr/0078-network-start-and-readiness.md)), or
   sends `start(spec)` with a spec of its own.
2. The supervisor validates the spec, records it as `starting` and launches a new worker instance with
   `--machine <identifier>`. A macOS machine past Virtualization.framework's two that osmatesd counts is refused
   before anything is saved or launched, or waits in osmatesd's line and runs its whole start at its turn; a
   creation's installation waits too ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)).
3. The worker checks in and receives its assignment: the spec, plus a lease on a shared network if the spec asks
   for one, and the folders no share may reach. A shared network travels as an XPC attachment.
4. The worker builds the machine, opens the folders it shares, on Virtualization.framework sets them on the share
   device before the start ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)), starts it, then reports
   `running`, `paused` while its host volume is full ([ADR-0046](adr/0046-hypervisor-disk-io.md)) or, on
   Virtualization.framework, nearly full ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)), its
   TPM cannot save its state ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)), the person paused it
   ([ADR-0048](adr/0048-the-machine-window.md)) or the Mac is asleep
   ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)), `stopped`, `failed`,
   `suspended` or a lost network. A start of a
   suspended machine resumes it from its bundle's `suspended/`, which goes once the whole saved state loaded
   ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)). A damaged TPM state fails the
   start with the file and the ways out ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)). A share whose
   folder it cannot open is left out, and its events say why ([ADR-0043](adr/0043-shared-folders.md)). Every vmnet call
   and the framework's start have a limit; a network the host cannot give fails the machine with a
   `HostNetworkProblem` that names the step, the cause, the firewall's state and the Mac's route, and a worker whose
   Virtualization.framework machine is still starting ends with it. Once the guest agent answers, the worker checks the
   guest's network, name service and clock and reports what it found
   ([ADR-0078](adr/0078-network-start-and-readiness.md)). Once the engine runs, the machine's forwards listen on the
   Mac's 127.0.0.1 and ::1, and each connection or UDP peer goes through a tunnel of the guest agent
   ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)).
5. If a worker exits without reporting a final state, the supervisor marks its machine `failed`, also one that exits
   before it checks in, which it knows by the process it launched
   ([ADR-0063](adr/0063-creation-workers-end-with-creation.md)).
6. To see or drive a machine, a client asks `osmatesd` for a screenshot or input actions. The supervisor checks
   the actions' shape and forwards them to the worker over the session the worker opened, which checks their points
   against what the display shows ([ADR-0011](adr/0011-display-capture-and-input.md),
   [ADR-0044](adr/0044-display-follows-the-window.md)) and refuses pointer input whose frame the display left
   ([ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)). A machine's display changes size when the person resizes its
   window and with `vm resize`: a Windows machine's through the GPU and the guest agent, a Virtualization.framework
   machine's through the framework, when the guest takes it ([ADR-0048](adr/0048-the-machine-window.md)). Input
   actions go as named; a machine's keyboard shortcuts apply only to the person's keys in its window
   ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)). On a Windows machine the worker first asks the agent's
   `keyboard/layout`, and on a macOS machine its `locale/get` and the Mac's copy of that layout
   ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)), turns each text into one `.keystrokes` action on that layout, and sends a letter or digit held
   with Control, Alt or the Windows key, or on macOS with Command or Control, and the macOS paste shortcut, to the key
   with that letter there; other keys go as named
   ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)). Typing goes at the keyboard's pace, at most 30
   seconds of it a request ([ADR-0066](adr/0066-keys-at-a-measured-pace.md)). Input names its caller, which
   `osmatesd` gives each client's session; when the session ends, the workers let go of what only that caller holds
   ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)).
7. To run a program or move a file in the guest, a client asks `osmatesd`, which validates the request and
   forwards it to the worker. The worker connects to the guest agent over vsock, or the serial port of the
   Hypervisor.framework engine, and asks it ([ADR-0016](adr/0016-guest-agent.md),
   [ADR-0028](adr/0028-windows-guest-agent.md)). An agent of any build but the app's is replaced with the app's
   first ([ADR-0040](adr/0040-guest-agent-updates-itself.md)).
8. If `osmatesd` exits, every worker's XPC session ends. Each worker that has checked in rejoins the daemon that
   launchd starts next, also while its machine starts, and the daemon adopts the machine. A machine on a shared
   network moves to the network the new daemon creates
   ([ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md)). An installation's worker is taken back only while its
   creation is live ([ADR-0063](adr/0063-creation-workers-end-with-creation.md)).
9. An operation that can take long runs as a job in `osmatesd`: a client starts it, gets an id, and waits for it
   at most 30 seconds at a time ([ADR-0031](adr/0031-long-operations-run-as-jobs.md)). An MCP tool refuses a longer wait before it starts
   the job.
10. While a machine runs, its worker asks the guest agent what the screen shows and reports changes to
    `osmatesd`, which numbers them as events ([ADR-0035](adr/0035-frames-events-and-input.md)).
11. `DaemonListener`'s router records each request it serves for an agent, and each change the app, the command line
    or a window asks for, in the audit trail: a `call` line before the request reaches a service and a `result` after
    it; an agent's request it cannot record is refused first. Jobs' ends, sessions, lifecycle events and `osmatesd`'s
    own snapshots join them ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)).
12. The router also hands an agent's requests that name a machine, with the seq of the call the trail wrote, to
    `SessionRecorder` before and after it serves them, which keeps those of machines whose recording is on;
    `JobQueue` hands it a recorded job's output, and the supervisor its events and a lease's start. The recorder keeps
    the screens, trees and program output of each session and machine beside the trail, which anchors each
    recording's index ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md)).

Failures ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)): every failure a client
shows is an `Explanation`: the service error's case as `code`, a problem as `HostText`, whose guest pieces hold what the
guest said ([ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)), a suggestion, up to two
`RecoveryAction`s and a `kind`. `ServiceError.explanation` words each case once, `ServiceError.text` is its text, and
its words name no command, flag or tool of OSMates. The app renders it as a `RecoverableFailure` alert, OK first and the
default, with a button per action its window performs; the command line with `CommandLineRecovery` as
`osmates: <problem>`, the suggestion and a `To <purpose>: <command>` line per action, exiting 75 when the same command
can work later, 65 for a wrong file or request value and 1 otherwise (`vm exec` and `osmates run` keep 125); MCP with
`MCPRecovery` as sentences and `error {message, code, kind, actions}` in the result's structured content, the guest's
words marked in both. Every failure of a command that ran goes through one `CommandLineFailure`: with `--json`, standard
error's last line is the error object `{"error": {code, kind, message, actions}}`, a refusal found while running is
`wrongInput`, Control-C's cancel exits 130 and a check that failed prints its result and exits 1; `ExitStatus` names
every status. Every `isError` result carries `error`, and no structured content holds `null`. The codes are
`ServiceError`'s case names, which its `EncodedCase` lists and `api.json` publishes
([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)). Workers report a start's
typed `StartFailure`, which osmatesd words with what only it knows: the machine's name, its own macOS machines, the
creation's file and a change of macOS since a machine last had its network.

Updating OSMates while machines run ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)):

1. Sparkle, a drag in Finder or Homebrew replaces `OSMates.app`; the processes already running keep the earlier
   build. Each process knows its build, the version, the signature of `OSMates.app` and the engine's revision, from
   the app at its launch path when it starts, and every XPC message carries the sender's signature. The link
   `~/.local/bin/osmates` and Homebrew's name the app's path, so they reach the new build at once
   ([ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md)).
2. `osmatesd` checks its bundle before each launch and at each message of another build. Once it was replaced it
   refuses launches, creations and new jobs with what holds the update, keeps serving its machines to clients of its
   own build, and opens the app once when a newer client was refused while something runs.
3. The new app reads the bootstrap's `identity` and `plan`. With nothing running it finishes at once; otherwise it
   shows one sheet with a row per machine and job: Suspend, Shut Down or Wait for a machine, Wait or Cancel for a job.
4. `drain` carries the choices. `osmatesd` writes `after-update.json` into each machine's bundle before its suspend
   or shut down, cancels and stops at once, and suspends one machine at a time. Once nothing runs it is `ready`.
5. The app unregisters the LaunchAgent and registers it from its own bundle. The new `osmatesd` starts the marked
   machines in name order, with the window and network choice their run had, and their workers update the guest
   agents. Memory the update saved that does not load is discarded, and the machine boots from its disk. Each library
   machine's first start on the new version, these among them, saves it as the snapshot "Before OSMates <version>"
   first ([ADR-0094](adr/0094-snapshots-before-machine-version-changes.md)).
6. A worker of an earlier build that meets a newer `osmatesd` keeps its machine, holds `worker.lock`, announces itself
   and ends its machine when asked. `osmates mcp` of an earlier build hands its session over through `execv`, to the
   resolved `osmates` of the app it checked, never a link
   ([ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md)).

The helpers sit where Apple's bundle guidelines put them. The CLI is in `Helpers`, not `MacOS`, because `osmates`
and `OSMates` are the same name on a case-insensitive volume.

```
OSMates.app/Contents/
  MacOS/OSMates
  Helpers/osmatesd
  Helpers/osmates
  Helpers/OSMatesWorker.app
  Helpers/osmates-remoted                Remote's helper: MCP over HTTP on 127.0.0.1:7330 while Local is on (ADR-0150),
                                         This Network on port 7331 and the dials to paired Macs (ADR-0151)
  Frameworks/Sparkle.framework           Sparkle 2, which updates a release (ADR-0083)
  Library/LaunchAgents/com.osmates.OSMates.Daemon.plist
  Library/LaunchAgents/com.osmates.OSMates.Login.plist   the login job: osmatesd --login, run at each load (ADR-0123)
  Library/LaunchAgents/com.osmates.OSMates.Remote.plist  Remote's helper, run at each load and on osmatesd's wake (ADR-0150)
  Resources/osmates-agent-linux-arm64    the guest agent, which new Linux machines get on their seed volume
  Resources/osmates-agent-windows-arm64.exe   the agent new Windows machines get on their answer disc, with a version
                                         resource and no signature (ADR-0089)
  Resources/MacGuestTools/               OSMates Agent.pkg, which installs OSMates Agent.app and macOS machines see
                                         in /Volumes/My Shared Files, and the agent signed on its own beside it,
                                         which a new machine's set-up runs (ADR-0080, ADR-0081)
  Resources/WindowsDrivers/              virtio-win's GPU, network and file system drivers and WinFsp's installer,
                                         for Windows machines' answer disc
  Resources/GuestAgents.json             each system's agent with its SHA-256, which workers update agents to
  Resources/Acknowledgments/             OSMates.spdx.json, the build's SPDX 2.3 document, and the notices of what the
                                         app carries, links and downloads, for Help > Acknowledgments (ADR-0087)
```

</details>

## Layers

<details>
<summary>Read the layers reference</summary>

OSMates uses ports and adapters with a technology-free core ([ADR-0004](adr/0004-layered-architecture.md)).
Source dependencies point inward only.

```
   OSMates      OSMatesWorker      OSMatesDaemon      OSMatesCLI         composition roots (Xcode targets)
       │              │                  │                 │
       ▼              ▼                  ▼                 ▼
   OSMatesXPC   OSMatesVirtualization   OSMatesVmnet   OSMatesPlatform   OSMatesMCP   OSMatesClients    adapters
   OSMatesPresentation   OSMatesStorage   OSMatesImages   OSMatesGuestAgent   OSMatesVision   OSMatesSSH
   OSMatesInterface (the app and the worker's views) ──► OSMatesPresentation, OSMatesApplication
                OSMatesHypervisor ──► OSMatesTPM   OSMatesFUSE   OSMatesEgress (the worker only)
                OSMatesReports (the app only)
                OSMatesAudio ──► OSMatesAudioRealtime (Objective-C)
                OSMatesVideo (the worker only)
                OSMatesRemote (osmates-remoted only) ──► SwiftNIO, SwiftNIO Transport Services, swift-certificates
       │                         │            │              │
       ▼                         ▼            ▼              ▼
   OSMatesContracts ──────────► OSMatesApplication ◄──────── OSMatesTesting (fakes)
   OSMatesSBOM ◄── OSMatesPresentation   │
   OSMatesAPI (CLI, MCP, tests) ────────►│
       │                                 ▼
       └─────────────────────────► OSMatesDomain

   OSMatesSBOMTool ──► OSMatesThirdParty ──► OSMatesSBOM          build tool (Xcode target), in no bundle
   OSMatesRemoteHelper                                            composition root of Remote's helper, the only
                                                                  program that links SwiftNIO, swift-certificates
                                                                  and BoringSSL (ADR-0150, ADR-0151)
```


### `OSMatesDomain`

Layer: domain

Imports: Foundation, Compression, CryptoKit

Contains: `VirtualMachineID`, `VirtualMachineSpec`, `BootMethod`, `UEFIBoot`, `DiskSpec`, `NetworkSpec`,
`NetworkAttachment`, `NetworkChoice` and `KnownNetwork`, a library machine's network and the library's
networks by name ([ADR-0148](adr/0148-named-host-only-and-shared-networks.md)), `IPv4Address`, `MACAddress`,
`VirtualMachineState`, `VirtualMachineStatus`, `DisplaySpec`, `Screenshot`, `DisplayEpoch` and `FrameID`, the
frame an input names ([ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)), `InputAction` (with
the keyboard's pace, the bound on a request's typing and the engine's keyboard budget,
[ADR-0066](adr/0066-keys-at-a-measured-pace.md)), `Keystroke`, `KeystrokeRun`, `HeldInput`, `InputCaller`,
`CallersHeldInput` ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)), `USKeyboardLayout`,
`MachineConfiguration`, `MachineBundle`, `MachineRequest`, `GuestImage` (with the catalog and `defaultID`, the
image a request without one takes, [ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)),
`VendorKey`, `FileDigest`, `CloudInitSeed` (with the agent's install script and the person's user-data,
[ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)), `DiskImageFormat`, `DiskImageInfo`,
`DiskImageProblem`, `DiskImageSource`, `EFIBootCheck`, `ImageChecksum`, `ImageURL`, `ImageReference`,
`GuestUserData` ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)), `SnapshotRecord`,
`GuestCommand`, `GuestCommandResult`, `GuestFileChunk`, `GuestFileWrite`, `GuestInfo`, `GuestProcessRequest`,
`GuestArchitecture`, `GuestRequest`, `GuestSessionState`, `JobRequest`, `JobStatus`, `Verification`,
`VirtualMachineEvent`, `MachineInfo`, `CloneRequest`, `DisplayState`, `GuestDisplayState`,
`DisplayResizeResult`, `FrameChange`, `ScreenText`, `RestoreImage`, `GuestProvisioning`, `WindowsAnswerFile`,
`WindowsDriver`, `FirmwareVariableStore`, `SecureBoot` (with Microsoft's certificates and arm64 revocations),
`UEFIBootOption`, `UEFIDevicePathNode` ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)),
`GuestAgentIdentity`, `GuestAgentBuild`, `GuestAgentPackage`, `GuestAgentManifest`, `GuestText`,
`MachineSettingChange` (with processors, memory, the network and the snapshot policy, and when each applies,
[ADR-0079](adr/0079-snapshots-and-machine-settings.md); the policy as a `SnapshotPolicyEdit` of only the
fields it gives and a share's `shareReadOnly` flag alone, which osmatesd sets on what it has, so a field
another client changed meanwhile stays, and an engine machine's processor name,
[ADR-0096](adr/0096-machines-keep-their-processor-model.md)), `ProcessorModel`, an engine machine's processor,
fixed when it is made, with its standard and its rules
([ADR-0096](adr/0096-machines-keep-their-processor-model.md)), `ClipboardSharing`, `ClipboardContent`,
`ClipboardImage`, `ClipboardLimits`, `GuestClipboardState`, `ClipboardSet`, `ClipboardStage`,
`ClipboardStatus` ([ADR-0045](adr/0045-clipboard.md)), `SharedFolder`, `ShareStatus`, `SharePaths`,
`DropEffect`, `GuestDraggedFile`, `DraggedFile`, `WindowsInstaller` ([ADR-0043](adr/0043-shared-folders.md)),
`MachineTemplate`, `MachineResources`, `HostCapacity` (with `virtualizationIsSupported`,
[ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)), `EngineLimits`, `MachineRequestProblem`,
`StorageEstimate`, `InstallationFileInfo`, `MachineCreation`, `CreationStep`, `CreationStatus`,
`LibraryListing`, `ListedMachine`, `DisplayPreset`, `MachineThumbnail`
([ADR-0047](adr/0047-library-window-and-machine-creator.md)), `WorkerLock`
([ADR-0063](adr/0063-creation-workers-end-with-creation.md)), `PauseReason`, `MacKeyCodes`, `SendKeys`
([ADR-0048](adr/0048-the-machine-window.md)), `PauseReason.personCanLift`, the pauses Resume lifts, the
`suspendable` event and `VirtualMachineStatus.canSuspend`, the worker's answer to whether it can suspend the
machine now ([ADR-0111](adr/0111-running-machines-in-menu-bar.md)), `AccessibilityTreeRequest`,
`AccessibilityTree`, `AccessibilityElement`, `AccessibilityRole`, `AccessibilityState`, `ElementBox`,
`ElementAction`, `ElementActionResult` and their limits ([ADR-0058](adr/0058-windows-accessibility-tree.md),
with AX's `heading` and `switch`, [ADR-0081](adr/0081-macos-accessibility-tree.md)),
`AccessibilityReadRequest`, `AccessibilityRead`, `AccessibilityChanges` and `AccessibilityReadLimits`: a read
in mode full, interactive or skeleton or the changes since a read, made from a tree in one pass with stacks
and hash maps ([ADR-0142](adr/0142-bounded-accessibility-reads-and-incremental-updates.md)),
`MacAccessibilityPane`, where a macOS guest of a version lists OSMates Agent
([ADR-0081](adr/0081-macos-accessibility-tree.md)), `ShortcutProfile`, `MacKeyboardKind`, `KeyTransition`
([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), `HostBattery`
([ADR-0050](adr/0050-hypervisor-battery.md)), `DiskUsage` with the rules for a fragmented disk and for a
compaction that may leave one, `DiskLayout`, `DiskCompaction`
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)), which `vm info` and the library show as what a
disk takes ([ADR-0075](adr/0075-disks-give-freed-blocks-back.md)), `SSHPublicKey`, `SSHHostKeys`,
`SSHHostKeyPin`, `SSHRoute`, `SSHHostNames` (the one rule for a machine's ssh names), `SSHNames`,
`SSHEndpoint`, `SSHHostEntry`, `SSHConfiguration` ([ADR-0056](adr/0056-ssh.md)), `ShutdownWait`,
`WindowsStopCode`, `WindowsScreen` (what Windows' stop and update screens say) and `GuestRestarts`
([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)), `RealTimeClockOffset`, the text of a machine's
`clock` and the zone offsets a guest may report ([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)),
`SavedStateFiles`, the room a save of memory asks for, and `MachineGeneration`, the VM Generation ID and the
volume it holds on, `Suspension`, `HeldSuspension` (a place's suspension, or why its record cannot be read),
`SuspensionFiles` (a bundle's `suspended/` and its staged name), `SavedStateSource` (a snapshot's folder or
the spec's suspension) and `RestoredMemory`, the event of a resume from saved memory
([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)), `MacScreenText`, a macOS screen's lines without the
icons Vision reads in front of names, the frontmost app its menu bar names and the account's prompt, and
`MacGuestTools`, the share's paths, the command a macOS creation's set-up types and the installer it runs
([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)), `SnapshotOrigin`, `SnapshotDetails`,
`SnapshotEdit`, `MachineHardware`, `SnapshotPolicy` with its retention rule, `SnapshotSchedule`,
`SavedBeforeRevert` (what a revert saves first), `ResourceLimits`, `MachineRequirements`, `NetworkChoice`,
`MachineSettingsPane` and `RevertResult` ([ADR-0079](adr/0079-snapshots-and-machine-settings.md)),
`MachineActivity` ([ADR-0076](adr/0076-processors-caches-and-activity.md)), `GuestSilence`, `GuestWait` (how
long a follower or a readiness wait rides out a silent agent), `Duration.spoken` (a wait as a person reads
it), `GuestAgentWait`, `GuestProcessStart`, the requests that can be sent again with their answer bounds, and
the display's `undrawn` reason ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)), `AgentScope`,
`AgentProfile`, `AgentClient`, `CodeSignature`, `AgentSessionHello`, `AgentSession`, `PermissionTarget`,
`FolderAllowance`, `GrantDuration`, `PermissionGrant`, `MachineAccess`, `PermissionBook`, `AgentOperation`
(the one classification of an agent's requests), `MachineFacts`, `CopyQuestion`, `ApprovalID`,
`ApprovalSubject`, `ApprovalRequest`, `ApprovalAnswer`, `ApprovalTicket` with `AllowAhead`, the grant that
answers its question ahead where one can, `MachineLease`, `LeaseHolder`, `LeaseBook` (the lease's rules),
`ControlState`, `PersonControl`, `AgentSessionMark`
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)), `HostRoom` and `VolumeWatch`, the room a
Virtualization.framework machine keeps on its volume and what a start, a clone or a snapshot needs, and
`GuestKernelFault`, a guest kernel's panic, oops or disk error in its console's lines, with the watch that
bounds them ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)), and their validation, the display
rule of each engine and system among it ([ADR-0044](adr/0044-display-follows-the-window.md)), and
`HostNetworkProblem`, `HostRoute`, `GuestNetwork`, `GuestClock`, `GuestReadiness`, `NetworkProbe`,
`NameLookup`, `NetworkCheck`, `StartOptions` and `VirtualizationNAT`, which takes a Virtualization.framework
machine on NAT to the framework's NAT or its worker's network
([ADR-0078](adr/0078-network-start-and-readiness.md)), and `PortForward` with its text, key and rules,
`ForwardTarget`, `IPAddress`, `IPv6Address`, `ForwardStatus`, `ForwardQuestion`, `GuestTunnelRequest`,
`GuestTunnelChunk`, `GuestTunnelEnd`, `GuestConnectFailure` and `GuestTunnelFrames`, a UDP tunnel's
length-prefixed datagrams ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); `WorkspaceRequest`,
`WorkspaceRecord`, `WorkspaceEntry`, `WorkspaceChange`, `WorkspaceReport`, `WorkspaceDiffResult`,
`WorkspaceAtStop`, `WorkspaceLimits`, `WorkspacePath`, `WorkspaceStream` (the agent's list of changes with its
bounds), `GitConfigTemplate` (the guest's git configuration), `ReturnPathRules`, `WorkspaceCollisions`,
`LineDiff`, `GitPatch` and `Base85` (a patch in git's format from bytes), `MachinePreset`, `ShareGeneration`,
`ShareMount` and `ShareReplay` ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md));
`DiskGrowth`, the rule a growth meets, `DiskGrowthError`, `DiskGrowthPlan`, `DiskGrowthResult`,
`PartitionGrowth`, a growth the guest has yet to make with its check on absolute values and its retries,
`PartitionGrowthOutcome`, `GuestDiskGrowth`, `GUIDPartitionTable`, UEFI's GPT read with the bounds of a
guest's and written for a new end, `PartitionType`, `CRC32`, `GPTError`, `MacOSDiskLayout`, `MacOSDiskGrowth`,
`RecoveryMove` and `DiskLayoutProblem` ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md));
`GuestUSBController` and `SavedMemoryRefusal`, why a Linux guest's memory is not saved on
Virtualization.framework ([ADR-0079](adr/0079-snapshots-and-machine-settings.md) point 13); `AppBuild`,
`ServiceIdentity`, `UpdatePlan` with its choices and offers, `AfterUpdate` and `WorkerLock`
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); a machine's `lastBuild`, `buildBefore`,
which says whether a start is its first on another version, and the snapshot origin `beforeUpdate`
([ADR-0094](adr/0094-snapshots-before-machine-version-changes.md)); `AuditRecord` with `AuditValue`,
`AuditActor` and `AuditToolCall`, `AuditDetail`, which keeps secrets out of a record, `AuditLine`, a record as
a line ending with its hash, `AuditChain`, which names a changed or deleted line, and `AuditRetention`
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); `RecordingSetting`, `RecordingID`,
`RecordingIndexLine`, `RecordedPointer`, `RecordingFiles` and `RecordingLimits`, a recording's setting, index,
files and budgets, `VideoLimits`, `VideoEnd` and `VideoSummary`, a recording's video budget, how it ended and
its summary, `AsciicastWriter`, a guest program's output as asciicast v2 without OSCs but titles or device
control strings, and `TrajectoryBuilder` with the ATIF v1.6 model
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md)); the diagnostics' `DiagnosticsRequest`,
`DiagnosticsPlan`, `DiagnosticsManifest`, the zip writer `DiagnosticsArchive`, `ImageMarkers`, `Redaction`,
`DiagnosticReport`, `DiagnosticsMachine` and `SystemLogEntry`
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); `SoundSettings`, `SoundStatus`,
`SoundOutput`, `SoundInput`, `SoundLatency`, `SoundReport`, `MicrophoneState`, `MicrophoneAccess`,
`MicrophonePolicy`, the rules for when macOS is asked for the microphone and when the Mac's input reaches a
guest, and `SoundError` ([ADR-0099](adr/0099-engine-uses-usb-audio.md)); `FrameworkSound`, what a run on
Virtualization.framework plays and records and whether its worker built a source, which the spec, a suspension
and a memory snapshot carry, `takesSound`, one rule for `config.json`, the spec and the machine's window, and
the microphone's `connected`, `untilStop` and `nextStart`
([ADR-0144](adr/0144-macos-audio-configuration-at-startup.md)); `HostText`, OSMates' words with the guest's as
pieces apart, with `HostTextConvertible` and `HostError`, `GuestMarkup`, the marks, blocks, pages and budget
of guest text in agents' results, and `GuestFields`, the guest's fields in what osmatesd reports
([ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)); `Explanation`, whose problem is `HostText`,
`ProblemKind`, `RecoveryAction`, `InstallationFileKind`, `OSMatesLink`, `MacOSSlots`, `MacOSWait`,
`StartFailure`, `WindowsMediaProblem`, `RestoreImageProblem`, `HostSystem` and `HostSystemChange`
([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)); `AsciicastText`, a cast's output as the lines a
terminal would leave, without anything a terminal acts on
([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md)); `Notice`, `NoticeID`, `NoticeSubject`,
`NoticeAction` and `NoticePage`, a notice's words, thread, category and nondestructive actions from its
subject, and `HostRoom.warning` and `warningCleared`, 14 and 16 GiB
([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); `LoginSession` and `StartAtLogin`, which
machines start at login, the memory rule and its explanation and the refusals' words
([ADR-0123](adr/0123-machine-start-at-login.md)), `UDFVolume` and `WindowsImageFile`, which read a handed
ISO's UDF volume and its WIM's image list over a read closure with every field bounded, `WindowsMedia` and
`WindowsMediaProblem`, `WindowsEdition`, `WindowsSetup`, which resolves a Windows machine's edition, language,
region, keyboards and time zone, the tables `WindowsLocales` from [MS-LCID], `WindowsKeyboards` from
Microsoft's keyboard identifiers and input profiles with Apple's layouts, and `WindowsTimeZones`, generated
from CLDR, and `GuestKeyboardLayout`, which maps text to a Windows guest's keys
([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)); `HostLocale`, `LocaleChoices`,
which Windows and macOS requests share, `MacOSLocale`, which resolves what a macOS set-up sets, `MacKeyMap`,
which maps text and Command or Control shortcuts to a macOS guest's keys, `TypingLayout`, a guest's layout by
Windows' KLID or Apple's layout ID, and `GuestLocaleState`
([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)); `MacICloud`, Apple's iCloud rules for a
macOS machine by the version its `ImageSource` records, and the note of its clone for the person and for an
agent, and `StartFailure.hardwareModelUnsupported`
([ADR-0132](adr/0132-macos-hardware-compatibility-and-icloud-identity.md)); `GuestHostCall`,
`GuestHostAnswer`, `GuestNotice`, `GuestCallRate` and `GuestSnapshotRoom`, what programs in a guest ask
OSMates for and are told ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md));
`WindowsDriverSet`, the app's Windows drivers and the shares' service in the first logon's order, with
`ShareServiceSettings`, `WindowsGuestTool`, Microsoft's tools by their full path, `WindowsDriverRecord`,
`WindowsDriverResult`, `WindowsDriverPass` and `WindowsDriverReport`, `DisplaySource` and `BasicDisplayCause`
([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)); `RosettaShare`, the tag of Rosetta for
Linux's device, `RosettaAvailability`, the Mac's answer with its start note, `RosettaGuest`, `RosettaStatus`,
what `vm info` says of a Linux machine's Rosetta in each state, and `RosettaError`
([ADR-0134](adr/0134-optional-rosetta-for-linux-programs.md)); `OpenedFileProblem`, why a file opened with
OSMates or dropped on it starts nothing, and `WindowsMediaProblem.holdsWindows`, whether a refused ISO still
opens Windows' form ([ADR-0122](adr/0122-file-opening-selects-machine-creator.md)); `EncodedCases`, an enum's
case names as its Codable writes them, and `Milliseconds`, a span in outputs as an integer;
`GuestText.escapedJSON`, which escapes U+2028 and U+2029 as well, the audit trail's records included
([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)); `ReportEnvelope`, `ReportKind`,
`ReportProcess`, `ReportChannel`, `ReportApp`, `ReportMac`, `ReportLimits`, `ReportText`, `ReportImage`,
`ReportDay`, `RunTime`, `IPSReport`, the reading of an `.ips` that diagnostics share, `CrashSummary`,
`HangReading`, `HangSummary` and `UsageDay`, the allow-listed reports the app sends once the person turns them
on ([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)); `ImportSurvey`, `ImportedDisk`,
`ImportProblem` with its words, `ImportDetail`, `ImportIdentity`, `ImportRecord`, `LeftBehind`, `WindowsBoot`
and `EFIBootCheck.windowsBoot`, which reads long names, `MachineImportName`, `WindowsAccountName`,
`AgentDisc`, the OSMATES disc's scripts, `UUID.mixedEndianBytes`, the hard drive and file path nodes,
`FirmwareVariableStore.bootFirst`, `CreationKind` and the spec's `guestTools` and `guestToolsDisc`
([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)); `ImportedBoot`, `LinuxBoot`, `MacBoot`,
`MacOSBootCheck`, `ImportBootCheck`, the import's order of systems, `PosixAccountName` and
`GuestOperatingSystem.acceptsImportedAccount`, each system's rule for an imported account, the import
templates, `DataDisk`, `DataDiskUsage`, `DiskBus`, `DiskExportFormat`, `DiskExportRequest`, `DiskExportResult`
and `DiskExportProblem` ([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)); `ProcessFootprint`,
`MemoryBudget`, `MachineMemory` and `MemoryWatch`, a running machine's worker against its budget, and the
words of its line, events and notice ([ADR-0149](adr/0149-worker-memory-budget-and-notifications.md));
`EgressPolicy`, `EgressRule`, `EgressEdit`, `EgressPreset` and `DomainPattern`, a machine's network access and
its changes, `EgressPath` and `SavedNetworkPath`, a run's path and the one a suspension and a memory snapshot
carry beside `FrameworkSound`, and `EgressStatus`, `EgressRecord`, `EgressBlock` and `EgressChange`, what a
run's filter did, its log's lines and its events
([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)); `BetaLink`, `BetaCallback`, `BetaToken`,
`BetaMembership` and `BetaAccess`, osmates.com's private beta as a tester's Mac sees it: the link's state and
S256 key, its callback, the Mac's token and what `/beta/api/me` says
([ADR-0154](adr/0154-beta-updates-and-release-announcements.md))


### `OSMatesApplication`

Layer: application

Imports: Domain

Contains: the use cases, the ports they own, `ServiceError` with its `EncodedCase` list, and
`ServiceErrorConvertible` for an adapter's error that stands for one
([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)), `HandedFile` (a descriptor a client
opened and the file's name), `ConsoleFaults`, which both engines hand their console's lines to for the
kernel's faults ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)), `withDeadline`, which answers at
its deadline without waiting for an operation that ignores cancellation
([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)), and stands still while a machine is held
([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)); `SuspendRefusal`, why a machine cannot
suspend now, a `SavedMemoryRefusal` among its reasons ([ADR-0079](adr/0079-snapshots-and-machine-settings.md)
point 13), and `QuitWay`, how a worker's quit ends its machine
([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)); `UpdateGate`, `ForeignWorker` and `BringBack`
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); `AuditTrail` (actor), the trail's one
writer, `AuditReader`, its reads and verify beside it, and `AuditContext`, the task-local tool call and ticket
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); `DiagnosticsCollector` and its ports
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); `ServiceError.explanation`, the one
wording of a service error, whose `text` it is, with `AgentSessionWords`, which renders a question's
`AllowAhead` as `osmates agents allow` commands through `GrantRequest.allowing(_:)`, one a folder mode, and
`ShellWords`, a command quoted for Terminal ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)
point 8), `Explanation(_:)` for any error, `MacOSQueue`, osmatesd's line of macOS starts, and `VolumeFilled`
and `DiskImageFileNeeded`, the errors adapters throw for a full volume and a lost disk image, which the
library words with the creation ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md));
`BackgroundServiceProblem`, the one wording of why osmatesd does not run for the app, and
`register(recording:)`, which records the build of every registration of the app
([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)); `PipeDrain`, a child's pipe read to its end
on a thread of its own, which `ImageChild` and `HostFiles`' bsdtar share
([ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)); `BetaAccount`, a tester's Mac linked to
osmates.com through the browser, unlinked, and its connection, with the ports `BetaService` and
`WebAuthentication` ([ADR-0154](adr/0154-beta-updates-and-release-announcements.md))


### `OSMatesContracts`

Layer: published language

Imports: Application, Domain

Contains: `DaemonRequest` with the callers each takes, `DaemonReply`, `DaemonContract` (osmatesd's
identifier), `UpdateBootstrap`, the names and keys every build keeps
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)), `PeerRole` (each program's Mach service and
signing identifier), `DaemonCaller` ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md));
`AppLink`, the `osmates://machine/` links the machine window opens in the app, parsed strictly
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)); which requests the audit trail records and what of
them and their replies, `auditCall(by:)`, `auditSummary`, `keepsErrorText` and `auditOutcome`
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); what a recording takes of an agent's
request and its reply, `changesScreen`, `recordedPointer`, `recordedProgram` and `recorded`
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md))


### `OSMatesSBOM`

Layer: published language

Imports: Domain

Contains: `SPDXDocument`, the part of SPDX 2.3's JSON OSMates writes and reads, `OSMatesElement`, the
identifiers of OSMates, its agents, the answer disc and the disk image in it, and `Acknowledgments`, the
reader of a bundle's document: its third-party components, their typed usages and sections from standard
relationships only, and their notices ([ADR-0087](adr/0087-open-source-notices-and-sbom.md))


### `OSMatesAPI`

Layer: published language

Imports: Application, Domain

Contains: `APIDocument`, what the hidden `osmates api-reference` prints and `docs/reference/api.json` indexes:
the API's major, each command with `--json` with its form, `value` or `lines`, its output's and its
alternative's schemas, the exit statuses each command adds, every status with its numbers, the error objects,
each tool's output, the resources' schemas, and the failures' codes and kinds; `JSONForm`; `JSONSchema`, the
2020-12 keywords OSMates writes; `TypeSchema`, which reads a Codable type's schema by decoding it once with a
probe decoder, `$defs` named by Swift's type names, enums by `CaseIterable` and `EncodedCases`, in the command
line's or the agents' form; `SchemaDescribed` and the Domain types with hand-written Codable that describe
themselves; linked by the CLI and `OSMatesMCP`, where only `osmates api-reference` and the tests build a
schema ([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md))


### `OSMatesThirdParty`

Layer: build tool

Imports: Domain, SBOM, CryptoKit

Contains: `ComponentManifest` (`ThirdParty/<id>/component.json`), `CargoMetadata` and `Crate`, the agent's
shipped crates and their license files, `PackageResolved`, `LicenseExpression`, `LicensePolicy` and
`SBOMBuilder`, which writes a build's document with its notices and a release's around the disk image; only
`osmates-sbom` and tests link it, never a shipped target
([ADR-0087](adr/0087-open-source-notices-and-sbom.md))


### `OSMatesXPC`

Layer: adapter

Imports: Application, Contracts, Domain, XPC, LightweightCodeRequirements

Contains: `DaemonConnection`, one per program's role, which sends an opening request first on every session,
as `osmates mcp`'s agent session ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)), and on
which a worker answers `osmatesd`'s requests at user-initiated QoS
([ADR-0070](adr/0070-engine-threads-use-user-initiated-qos.md)), `DaemonListener` with a listener per program
and a router that serves each request by its caller, the message envelope, which carries a handed file as a
file descriptor and refuses any other attachment to a request, and a stream to a guest's port as its socket's
descriptor in a reply, refusing a descriptor that is no socket
([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)), `XPCVirtualMachineService`,
`XPCWorkerCoordinator`, `XPCMachineControl`, `HandedFiles`, which opens a file for a client to hand over
([ADR-0047](adr/0047-library-window-and-machine-creator.md)) and with `resolved` follows a Finder alias or a
symlink before the file's type is checked ([ADR-0122](adr/0122-file-opening-selects-machine-creator.md)), and
`openSource`, which walks another app's machine folder to depth 2 without following a link and opens what the
import reads, at most 1,024 descriptors that travel as an array beside a `HandedSourceShape`
([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)); `MessageEnvelope`, which carries the
sender's build and peeks at a bootstrap message before any body, `BootstrapMessages`, `PeerRequirements`, each
end's process requirement, `XPCUpdateService`, and the listener's answer to another build
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); the envelope's `process` and `tool`, the
router's `call` and `result` records, and `XPCVirtualMachineService` as `AuditService`
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); the router's calls to the recorder around
an agent's requests that name a machine, and `XPCVirtualMachineService` as `RecordingService`
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md))


### `OSMatesVmnet`

Layer: adapter

Imports: Application, Domain, vmnet, XPC

Contains: `VmnetCalls`, through which every vmnet call runs with a limit, on a queue of its own
([ADR-0078](adr/0078-network-start-and-readiness.md)), `VmnetNetwork`, `VmnetNetworkProvider`, which lets a
network go once no lease or waiting request holds it, through `NetworkLeaseBook`
([ADR-0148](adr/0148-named-host-only-and-shared-networks.md)), `VmnetInterface` for the frames of a network
device OSMates emulates, with vmnet's checksum offload and TSO ([ADR-0042](adr/0042-virtio-net.md)), or
without offloads for a filtered Virtualization.framework run's frames of at most 1514 bytes, on a queue at
user-initiated QoS ([ADR-0070](adr/0070-engine-threads-use-user-initiated-qos.md)); a network's IPv6 prefix
and the Mac's addresses on it ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md))


### `OSMatesEgress`

Layer: adapter

Imports: Application, Domain, Network, dnssd

Contains: `EgressFilter`: a port between a machine's frames and its vmnet interface that checks every frame
against the machine's policy, with `LinkGuard` (the guest's MAC and addresses, the Mac's MAC from the first
DHCP server reply), `FlowTable`, `TLSHold` for a TLS ClientHello's SNI on 443, `HTTPRequestStream` and
`HTTPRelay` for port 80, `DNSForwarder` to the gateway's proxy, with TCP DNS and refused names answered there
and IPv6 queries through dnssd (`SystemNameResolver`), `DivertListeners` (listeners on the gateway's address for what the
filter answers itself, and the relay's `UpstreamConnector`, which never connects to the Mac or over lo0) and
`ReplyFrames` for its resets and ICMP; in every mode the Mac's loopback, UDP to IPv6 multicast and ICMP errors
from the guest checked between `LinkGuard`'s origin and destination halves, and `host` as the Mac at every
address but loopback through `CompiledHosts` and the flow key's class
([ADR-0153](adr/0153-guest-isolation-from-host-loopback.md)); bounds-checked parsers for frames, DNS, TLS and
HTTP, each with a fuzz target ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md),
[ADR-0103](adr/0103-fuzzing-parsers-of-untrusted-data.md))


### `OSMatesVirtualization`

Layer: adapter

Imports: Application, Domain, Virtualization, AppKit, ScreenCaptureKit, CoreGraphics, CoreMedia, ImageIO,
IOKit, UniformTypeIdentifiers

Contains: `VirtualizationEngine`, `VirtualizationMachine` (with its connection to the guest agent's vsock
port, and its start and restore through `FrameworkDeadline`,
[ADR-0078](adr/0078-network-start-and-readiness.md), and its connection to a macOS creation's set-up agent,
[ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)), the configuration builder (with the macOS guest
tools share), `NetworkLink`, which manages the network device's attachment, which detaches, attaches and joins
a run again on the kind of attachment it started with, holds what keeps the device's attachment working and
lets it go with it and at the run's end, after which nothing it waited on assigns, and tells a
`NetworkAttachmentKeeper` when the device takes its attachment, as the filter's port takes over the filter
only then ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)), `InputSynthesizer`, whose scrolls
are wheel events of the window at their point in the lines of the guest's pointing device
([ADR-0067](adr/0067-scrolls-follow-the-guests-pointing-device.md)), `DisplayCapture`, `DisplayStream`, which
counts the display's frames ([ADR-0035](adr/0035-frames-events-and-input.md)) in the epoch of the size it
shows, under the stream configuration made for it
([ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)), from captures while the stream gives
none, as for a window not on screen, with every start and capture within a deadline, `DrawWatch`, which says
whether macOS draws the window, and `HostDisplays`, which says why it may not
([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)); the guest's writes as changes of its disk
images ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)); thumbnails from the stream's newest
frame or one capture at their size ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); the person's
pause, and displays that change size at the end of a reconfiguration, a Mac display made for its window's
screen, with the stream following the view's frame; `PersonInput`, which hands the view the person's keys and
pointer from the window in order, paced as `InputSynthesizer` paces agents'
([ADR-0048](adr/0048-the-machine-window.md)): a macOS guest's own events, and for a Linux guest events made
from the window's key transitions, which carry the modifiers the person and agents hold, as agents' do
([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)); the time a machine is paused, which its agent's
deadlines leave out, snapshots whose flushes and clones run off the main thread while it is paused, and disks
that share their data with a clone separated before the guest runs
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); the shares' virtio-fs device tagged `osmates` on
every Linux and macOS machine, whose `VZMultipleDirectoryShare` the machine sets before its start, between a
restore and its resume, and at each change, each folder checked as the engine's file server checks it, and a
save of memory that fails while it serves shares naming them
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); Rosetta for Linux's virtio-fs device tagged
`rosetta`, after the shares device, without caching options
([ADR-0134](adr/0134-optional-rosetta-for-linux-programs.md)); `VolumeMonitor`, which reads the free space of
the volumes of a machine's writable files, and `FrameworkHolds`, the room's, the person's and a snapshot's
holds, which pause a machine before its volume fills and lift for its shutdown; the console written into a
pipe that `ConsoleDrain` reads into the console log; every disk attached cached
([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)); `recordVideo` through
`VirtualizationEngine.VideoMaker` from the display stream, which a video keeps running, and while it gives
none a capture a second ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13); a macOS
machine's one `VZVirtioSoundDeviceConfiguration` with an input and an output stream, whose sink and source
follow the run's `FrameworkSound`, and `FrameworkSoundState`, the settings for the next start beside this
run's streams, with macOS's answer read while a run records
([ADR-0144](adr/0144-macos-audio-configuration-at-startup.md))


### `OSMatesPlatform`

Layer: adapter

Imports: Application, Domain, AppKit, ServiceManagement, SystemConfiguration, Security, CryptoKit,
CoreGraphics, ImageIO, UniformTypeIdentifiers, OSLog, IOKit, Carbon, ApplicationServices, CoreServices,
Network, AuthenticationServices

Contains: `FrameSocketPair`, the datagram socket pair of a filtered Virtualization.framework run, its guest
end for `VZFileHandleNetworkDeviceAttachment` and a pump thread each way
([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)), `AppLinkOpener`, which opens an `osmates://`
link in one copy of OSMates.app ([ADR-0111](adr/0111-running-machines-in-menu-bar.md)),
`WorkspaceWorkerLauncher`, which returns the process it launched and quits, force-quits or kills only a
process whose bundle identifier is the worker's ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md),
[ADR-0063](adr/0063-creation-workers-end-with-creation.md)), `LaunchAgentRegistration`, `SystemLoginSessions`
(the caller's security session through `SessionGetInfo`, utmpx's boot and console login records through
`getutxent`, and the login job's record, [ADR-0123](adr/0123-machine-start-at-login.md)), `SystemHostNetwork`,
the Mac's name servers, routes and firewall state ([ADR-0078](adr/0078-network-start-and-readiness.md)),
`KeychainSecretStore`, `SystemProcessMonitor`, `HostFiles` (files, SHA-256 and `bsdtar` on the host),
`ProcessLog`, `GuestAgentPackages` (the app's guest agents, read into memory and checked,
[ADR-0040](adr/0040-guest-agent-updates-itself.md)), `SystemPasteboard` (the Mac's pasteboard, read only
inside a paste, [ADR-0045](adr/0045-clipboard.md)), `HostPowerSource` (the Mac's internal battery from IOKit's
power sources, [ADR-0050](adr/0050-hypervisor-battery.md)), `SystemSleepNotices` (the Mac's sleep and full
wake through `IORegisterForSystemPower`), `ActivityIdleSleepPrevention` (a `ProcessInfo` activity that keeps
the Mac from idle sleep) and `PathMonitorInternetPath` (the Mac's own path through `NWPathMonitor`)
([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)), `MacKeyEvent` (a key event's key by its keyboard's
kind, the modifiers the Mac had down, and what the layout types with Command alone), `MacButtonEvent` (a mouse
event's button, the window's own button events, and a Control-click's right button,
[ADR-0113](adr/0113-precise-scrolling-and-relative-pointer-capture.md)), `LocalEventMonitor` (AppKit's local
event monitor, where the handler's nil ends an event, [ADR-0048](adr/0048-the-machine-window.md)),
`SymbolicHotKeys` (Accessibility trust and Carbon's hot key mode,
[ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), `LocalHostName` (the name a machine's bare ssh name
must not take, [ADR-0056](adr/0056-ssh.md)), `TerminalScript` and `VSCode`, which open a machine in the
default app for `.command` files and in VS Code's Remote-SSH ([ADR-0056](adr/0056-ssh.md)) and
`TerminationSignal` (the worker's SIGTERM, which it answers as a forced stop within a bound,
[ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)), `QuitEvent` (the quit event a worker is asked to
quit by, macOS's by its reason or loginwindow as its sender,
[ADR-0091](adr/0091-quitting-a-machine-asks-first.md)), `SystemProcessMonitor` with start times and parents
from sysctl's `KERN_PROC_PID`, `SystemCodeIdentity` (signatures of running processes and of files through
Security), `WorkspaceAppPresenter`, which opens the app without activating it for a question, and `HostFiles`'
resolution of a path by its deepest existing item and the folders a copy makes without following links
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); `LoopbackListeners`, a forward's BSD sockets
on 127.0.0.1 and ::1, both or neither, with Dispatch read sources, no `SO_REUSEADDR` on a first bind and a
probe of a port in use, `DescriptorStream`, a non-blocking stream socket the worker owns, whose close with a
reset holds when the stream is released at once, and `SocketPairs`
([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); `SystemGit` (the active developer folder's
git, which runs no fsmonitor and reads only, and git's blob names), `FSEventsFolderWatcher` (file events of
shares' folders, without the process's own writes on the engine) and `HostFiles`' work in a bundle's
`workspace/`, the domain's `MachineBundle` paths: the baseline and its `.git` cloned through descriptors that
follow no link, the manifest, and the bodies a diff returns
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); `AppSignature`, a process's build and
whether its bundle was replaced, from the signed `OSMates.app` at its launch path
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); `SystemLogAuditHeads`, the audit trail's
heads logged at notice level and read back with `log show --style ndjson`
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); `LogShow`, the one runner of `log show`,
with `SystemLogAuditHeads` and `SystemLog` over it, `FileDiagnosticReports`, `SystemHostFacts`,
`DiagnosticsFiles` and `AppFacts.installed`
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); `StagedFile`, a file written in a
temporary replacement directory on the volume of the one a save panel chose and moved over it only once whole,
as the creator's Save Preparation Disc… does
([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)); `DefaultsHostSystemHistory`, the macOS
on which a guest network last connected, in osmatesd's defaults, and `SystemHostFacts.system`, the Mac's macOS
as "27.0.1 (26A434)" ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)); `PNGScreen`, a recording's
screen decoded by ImageIO held to PNG at its index's size,; `WorkspaceAppPresenter.openAppHidden`
([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); `DefaultsLibrarySettings`, whether
machine bundles go into backups, in osmatesd's defaults
([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)); `SystemHostLocale`, the person's
zone, preferred languages and locale, the enabled and installed Apple layouts and their key maps through Text
Input Sources and `UCKeyTranslate`, on the main actor, with the last few maps kept
([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md),
[ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)); `GuestFileQuarantine`, com.apple.quarantine
through Foundation's quarantine properties on what a guest hands the Mac, written one at a time in each
process, and `HostFiles`' unpacking of a guest's files apart, checked, planned and marked before they move in
([ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)); `SystemProcessMemory`, the process's own
`phys_footprint` and its lifetime peak through `task_info` and `TASK_VM_INFO`
([ADR-0149](adr/0149-worker-memory-budget-and-notifications.md)); `SystemWebAuthentication`,
`ASWebAuthenticationSession` for the beta's link, and `URLSessionBetaService`, osmates.com's beta API with the
token in `OSMates-Beta-Token`; `KeychainSecretStore` deletes each item it finds by its reference alone
([ADR-0154](adr/0154-beta-updates-and-release-announcements.md)); `HostAddressMonitor`, the Mac's addresses
from `getifaddrs` with their broadcasts, read before a filtered link and followed through `SCDynamicStore` and
a 10 s re-read, each read numbered so that the filter keeps the newest, a failed read an error and never an
empty list ([ADR-0153](adr/0153-guest-isolation-from-host-loopback.md))


### `OSMatesStorage`

Layer: adapter

Imports: Application, Domain, CryptoKit

Contains: `FileEgressLog`: a machine's egress log, `Egress/<id>.jsonl` in whole lines, kept in four files of 8
MiB and for 14 days after its last write ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md));
`FileMachineStore`: machine bundles, root disks cloned with APFS, the cloud-init seed written with `hdiutil`
([ADR-0014](adr/0014-machine-bundles.md)); a Windows machine's installation media, answer file disc
([ADR-0024](adr/0024-windows-machines.md)), which boots Setup with the media's boot files, read from the ISO
mounted read-only with `diskutil`, and its El Torito image, and Secure Boot variables with Microsoft's keys
and revocations and a `BootNext` to that disc ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md));
clones ([ADR-0033](adr/0033-clones-and-runs.md)); reverts that swap the TPM's state folder whole
([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)); a Windows machine's `clock`, which snapshots,
reverts and clones carry and a restaged installation discards
([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)); creations' records, handed files copied with
`fcopyfile`, a Linux machine's `user-data`, which no clone takes
([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)), thumbnails and the library volume's space
([ADR-0047](adr/0047-library-window-and-machine-creator.md)); `FileBundleLock`, a staging bundle's
`worker.lock` taken with `O_EXLOCK` and its holder read with `O_SHLOCK`
([ADR-0063](adr/0063-creation-workers-end-with-creation.md)); a machine's SSH key made with `ssh-keygen` and
its pinned host keys in the bundle's `ssh/`, removed at once by a delete, whose bundle then goes to the trash,
and OSMates' ssh_config ([ADR-0056](adr/0056-ssh.md)); `FileJobOutputStore`
([ADR-0031](adr/0031-long-operations-run-as-jobs.md)); a snapshot's `screen.png`, the machine's last screen
for a stopped one, manifests rewritten whole, and what deleting a snapshot frees, from
`ATTR_CMNEXT_PRIVATESIZE` (`PrivateSize`, [ADR-0079](adr/0079-snapshots-and-machine-settings.md));
`FilePermissionStore`, `Permissions.json` in Application Support
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); `APFSDiskImageCopier`, which clones a file
and gives the copy its own data, or a shared file its own; `LibraryTrash`, the library's `.trash`, which
deletes go through, removed in the background one at a time with throttled I/O; reverts that swap files with
`RENAME_SWAP`; a disk's extents and 1 MiB units with data, its compaction into those units, and what a
machine's disk takes, from one `stat` ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); a delete
takes a bundle's `workspace/` with it, and a clone, which copies its own list of files, never copies it
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); the library volume's free space beside its
space for important use, and `FileConsoleLog`, a console log that a thread of its own writes, which drops what
the disk does not take and says so ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)); a stopped
disk's growth: RAW in place with `ftruncate`, and a macOS disk in a clone, `.disk.img.growing`, whose recovery
container moves to the new end, checked by SHA-256 and both tables, before it takes the disk's place, which
`reclaim()` takes up when left ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md));
`FileSuspensionStore`, a machine's `suspended/`, staged and committed by a rename with `F_FULLFSYNC` and taken
away at its resume by a rename into the library's trash, or a spec file's place's own, made permanent before
the guest runs, and the store's reading, discard and clone of it into a snapshot, which a revert discards
first ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); a bundle's `after-update.json`, written
durably, and `worker.lock` with its holder, which clones and snapshots leave out
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); `FileAuditStore`: the audit trail's folder,
files made with `O_EXCL` and written with `O_APPEND` under `UF_APPEND`, `UF_IMMUTABLE` once closed, `flock(2)`
for one writer and `F_BARRIERFSYNC` at most once a second
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); `FileRecordingStore`: recordings' folders,
0700 and out of backups, an index and casts appended with `O_APPEND`, screens and trees renamed into place
once, and the volume's room as the library reads it
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md)); `BundleSpace`, what a bundle and each
snapshot in it take as `du` counts them, from fts(3) without opening a file; the backup exclusion of bundles
and staging bundles, set on a staging bundle as it is made, and the trash always out of backups; at start, the
leftovers born before it: a cut clone's staging bundle, staged snapshots, a half-saved suspension no worker
holds, and a revert's, a compaction's or a growth's copy
([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)); `WindowsDriverFolder`, the app's
`Resources/WindowsDrivers`, each file handed on only with the SHA-256 the set names
([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)); an imported machine's staging with
Windows Boot Manager first in its variables and its OSMATES disc, `agent.iso`, which a clone does not take,
the disc written into a descriptor a client opened, and whether a handed file lies in the library
([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)); the disks an import brought,
`disk-2.img` and on, in snapshots, reverts and clones, a Linux machine's OSMATES disc with its agent and
`osmates-install`, and an export's clone, opened and unlinked at once, which the start's sweep takes when left
([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md))


### `OSMatesImages`

Layer: adapter

Imports: Application, Domain, CryptoKit, Compression, Security, Virtualization

Contains: `ImageCache`: downloading vendor images, verifying their checksums and the vendors' OpenPGP
signatures, and unpacking tar.xz and qcow2 into sparse RAW disks
([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)), and disk images the person hands over or names by
URL, with small fetches of at most 1 MiB and redirects to HTTPS only, through `ImageUnpacker`, `osmatesd
--unpack-image`, whose qcow2, tar and xz readers bound every field and which converts ASIF with `diskutil`
([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)), with progress, cancellation that keeps the
partial file, resumption by HTTP range, one download for the creations of an image, and partial files of older
digests and builds removed ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); downloading macOS
restore images, which `RestoreImages` looks up ([ADR-0017](adr/0017-macos-machines.md)), the newest in a
process of its own, `osmatesd --latest-restore-image` ([ADR-0068](adr/0068-restore-image-lookup-process.md)),
and whether this Mac runs a bundle's hardware model, from at most 64 KiB of a regular file read without
following a link ([ADR-0132](adr/0132-macos-hardware-compatibility-and-icloud-identity.md)); fetching EDK2
from Debian's signed archive ([ADR-0018](adr/0018-hypervisor-engine.md)); reading a handed Windows ISO in
`osmatesd --read-windows-media` through `WindowsMediaReader`, which shares the unpacker's child runner,
`ImageChild`, and whose line osmatesd decodes with `WindowsMediaReading`'s checking decoder
([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)); another app's Windows machine read
in `osmatesd --import-machine` through `MachineImportReader`, with `VMDKDescriptor`, `VMDKSparseExtent` and
`VMDKDisk`, `ExpandingImage`, `ExpandingDisk` and `DiskDescriptorXML`, `VMXFile`, `MachinePlist` and
`MachineImportSurveyor` over a `VirtualDisk`, every field bounded, and `ImageChild`, which starts the three
image children with posix_spawn and `POSIX_SPAWN_CLOEXEC_DEFAULT` and hands it its descriptors from 3 on
([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)); Linux and macOS machines and their other
disks in the same child, with `MacPlatformFiles` behind Virtualization.framework's initializers and ASIF
through `ASIFImage` from a copy of its descriptor; `DiskExport`, the `DiskExporter` that writes a machine's
disk into a client's descriptor in `osmatesd`, RAW through the sparse writer or qcow2 version 3 through
`QCOW2Writer`, OSMates' own, both of which, and the import's child, take `ENOSPC` and `EDQUOT` as a full
volume wherever they meet them through `OutOfSpace`
([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md))


### `OSMatesHypervisor`

Layer: adapter

Imports: Application, Domain, TPM, Hypervisor, AppKit, QuartzCore, CoreGraphics, ImageIO,
UniformTypeIdentifiers, CryptoKit

Contains: `HypervisorEngine`, `HypervisorMachine`: OSMates' own engine for machines that boot UEFI firmware,
with the vCPUs, GICv3, PSCI, PL011, PL031, CFI flash and device tree of the Arm virt layout, but for the GIC's
redistributor region, which starts at `0x0A00_0000` where the size Hypervisor.framework documents fits
([ADR-0018](adr/0018-hypervisor-engine.md)); a PL031 that keeps the time the guest or the worker set it to in
the bundle's `clock`, written at most once a second and once before the machine reports stopped, and wraps at
32 bits ([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)); fw_cfg, ramfb, PCIe, NVMe, and xHCI with a
USB keyboard, an absolute tablet and a relative mouse ([ADR-0020](adr/0020-hypervisor-devices.md)), whose
wheels take the guest's Resolution Multiplier and which answer reports by type and ID
([ADR-0113](adr/0113-precise-scrolling-and-relative-pointer-capture.md)), that wake their suspended ports
([ADR-0059](adr/0059-usb-remote-wakeup.md)), the keyboard's reports a slot a key interval apart, each after
the guest took the one before, within its request's budget ([ADR-0066](adr/0066-keys-at-a-measured-pace.md));
NVMe queues that work off the vCPU threads, flush with `F_FULLFSYNC` and hold the machine while the host's
volume is full ([ADR-0046](adr/0046-hypervisor-disk-io.md)), and reset within their advertised timeout while a
host call is stuck ([ADR-0052](adr/0052-nvme-resets-without-host-waits.md)); Dataset Management and Write
Zeroes that punch holes in the disk image, offered where its volume punches them
([ADR-0075](adr/0075-disks-give-freed-blocks-back.md)); a virtio GPU over PCI with an EDID, beside the ramfb
([ADR-0030](adr/0030-virtio-gpu.md)), whose size follows display events and the window's requests
([ADR-0044](adr/0044-display-follows-the-window.md)), and `MachineDisplay`, which decides what the display
shows, its size and its epoch in one hold
([ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)), and whose `checkSource` reports which
framebuffer shows, which `HypervisorMachine` runs every 500 ms for Windows with its virtio GPU; a run on the
basic display without the GPU, its slot empty
([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)); a virtio-net device on its vmnet link,
on a virtio transport with indirect descriptors and the event index whose devices may work off the vCPU
threads ([ADR-0042](adr/0042-virtio-net.md)); a virtio-fs device whose requests a `FileServer` from the
composition root answers, and the display's view, which hands the person's pointer to the runner for the
guest's tablet, takes files dropped on a Windows machine and carries a drag of the guest's files off it
([ADR-0043](adr/0043-shared-folders.md)), takes no keys itself: the window's router hands the person's to the
guest's keyboard ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), turns a trackpad's points and
pinches into parts of a notch with `ScrollAccumulator`, and holds the person's pointer for the relative mouse
through `MacPointer` ([ADR-0113](adr/0113-precise-scrolling-and-relative-pointer-capture.md)), and draws from
a display link only when there is something new to show; the person's pause, a hold whose guest time stands
still ([ADR-0048](adr/0048-the-machine-window.md)), as a snapshot's does too, which gives each copy its own
data before it ends, on a queue of its own, and disks that share their data with a clone separated before the
guest runs ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); USB DVD-ROM drives for optical discs
([ADR-0023](adr/0023-optical-discs.md)); a USB serial port for the guest agent
([ADR-0028](adr/0028-windows-guest-agent.md)), named `OSMates Serial Port` for the agent to find it
([ADR-0057](adr/0057-device-ids.md)); the IDs that name a device's maker or model in `DeviceIdentifiers`, with
OSMates' PCI subsystem `1af4:1101` on every function, and a table of every ID the guest sees and its status
([ADR-0057](adr/0057-device-ids.md)); an ACPI power button ([ADR-0027](adr/0027-power-button.md)), a battery
and an AC adapter that follow the Mac's and are absent on a Mac without a battery, both notified through the
generic event device's event selector ([ADR-0050](adr/0050-hypervisor-battery.md)); ACPI tables and their AML
([ADR-0021](adr/0021-hypervisor-acpi.md)); SMBIOS tables whose system UUID is the machine's identifier
([ADR-0039](adr/0039-hypervisor-smbios.md)) and whose processor, which every vCPU's MIDR_EL1 matches where
Hypervisor.framework takes it, is the machine's, with each trapped MRS and MSR logged at debug level
([ADR-0096](adr/0096-machines-keep-their-processor-model.md)); a PPTT of one package of identical cores and a
DBG2 for the PL011, without an IORT, the caches of Hypervisor.framework's vCPU configuration in the PPTT and
in SMBIOS type 7, and 16 vCPUs in each MPIDR Aff1 group
([ADR-0076](adr/0076-processors-caches-and-activity.md)); the TPM's FIFO interface for Windows and CRB
interface for other guests ([ADR-0022](adr/0022-hypervisor-tpm.md),
[ADR-0105](adr/0105-tpm-interfaces-for-windows-and-linux.md)), its physical presence interface as on the Arm
virt machine, and a hold while its state cannot be saved
([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)); snapshots of the disks while the vCPUs are held
out of the guest ([ADR-0029](adr/0029-hypervisor-snapshots.md)), after the TPM's command in flight
([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)), with the clock as the guest set it
([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)); the bytes the guest wrote to its disks, and each
restart with a Windows display's last frame ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); the
saved state of its processors and memory: each vCPU's registers taken and put back on its own thread through a
mailbox, the GIC through Hypervisor.framework's data or its registers, one guest counter that goes on from its
saved value, and the memory in a file of its data in whole mebibytes, which the state probe,
`OSMatesStateProbe`, saves and restores across two processes, every device's state through `StatefulDevice`
and `DeviceState`, which no device builds without, captured while the devices that work off the vCPU threads
hold their notifications, wakes and edges, snapshots with memory once no reset is under way, and their restore
into a machine that writes nothing into its memory first, checked against the machine's shape and firmware,
and the VM generation counter, `GenerationCounter`, through fw_cfg, the table loader and the DSDT, notified
through the event selector ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); the guest's memory, one
region from `hv_vm_allocate` (`GuestRAM`), which the worker's footprint counts once however the host and the
guest share its pages ([ADR-0097](adr/0097-guest-memory-counted-once.md)); the vCPU, reset, disk I/O and
serial port threads and the network device's receive queue at user-initiated QoS
([ADR-0070](adr/0070-engine-threads-use-user-initiated-qos.md)); `ActivityMeter`, which every 5 seconds on the
machine's queue, at user-initiated QoS, has each vCPU read its time at WFI, counts its waits in the engine and
at the gate as idle, and reads the worker's CPU time and energy
([ADR-0076](adr/0076-processors-caches-and-activity.md)); `HypervisorLimits`, the vCPUs and memory the
framework gives a machine, and the guest address size its memory needs
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)), and the one start check of the redistributor region,
which `InterruptController` makes too: from its base it ends at or below the next device
([ADR-0018](adr/0018-hypervisor-engine.md)); no device touches a file on a vCPU thread: the PL011 appends to
the console log, and the USB mass storage reads its disc on a reader thread and answers NAK meanwhile
([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)); the engine's revision in its saved state, a
restore of another revision refused as another format
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); the xHCI's isochronous transfers with
`IsochronousSchedule` and the `xHCI isochronous` thread, `IsochronousScheduler`, the USB audio device
`USBAudioDevice`, `MachineSound`, which runs a machine's sound between it and the Mac without waiting on the
scheduler's thread, `RingLevelLoop`, `FeedbackRate`, `InputPacketSizer` and `OutputGate`, and
`HypervisorEngine.SoundHost`, the Mac's side as another adapter gives it
([ADR-0099](adr/0099-engine-uses-usb-audio.md)); `recordVideo` from the framebuffer through
`HypervisorEngine.VideoMaker`, which another adapter gives
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13)


### `OSMatesFUSE`

Layer: adapter

Imports: Domain, Darwin

Contains: `FUSEServer`: Linux's FUSE 7.31 over a machine's shares under a read-only root, with nodes by
parent, name and identity, no link followed, bounds, and Linux's flags and errors
([ADR-0043](adr/0043-shared-folders.md)); the guest's session saved with a machine's memory and opened again
into a server with the same shares ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); `checkFolder`, the
same check of a share's folder for Virtualization.framework's shares, and a `SETATTR` time equal to the file's
at 100 ns left as it is ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md))


### `OSMatesTPM`

Layer: adapter

Imports: libtpms and libcrypto (`CLibTPMS`, built by `scripts/build/build-libtpms.sh`), CryptoKit

Contains: `TPM`: a TPM 2.0 from libtpms whose state persists in a directory
([ADR-0022](adr/0022-hypervisor-tpm.md)); `TPMStateFile`, the header with the state's length and SHA-256;
files replaced whole and flushed with `F_FULLFSYNC`, checked with libtpms before it starts, and saves that
wait instead of failing while they cannot be made
([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)); the volatile state of a running TPM, and a TPM
that starts with one ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); libtpms' buffer size set before
each start, 4096 for the FIFO and 3968 for a CRB
([ADR-0105](adr/0105-tpm-interfaces-for-windows-and-linux.md))


### `OSMatesAudio`

Layer: adapter

Imports: Domain, AudioRealtime, AVFAudio, CoreAudio, AudioToolbox

Contains: `CoreAudioSound`, `CoreAudioOutput` and `CoreAudioInput`: a machine's sound on the Mac's default
devices through `AVAudioEngine`, which follow the person's choice of device, OSMates' share of the latency
beside the device's, and macOS's microphone permission for the process, read or asked, and whether the Mac has
a default input ([ADR-0144](adr/0144-macos-audio-configuration-at-startup.md)); `InputConverter`, the input's
first channel to 48 kHz 16-bit mono; in Debug builds `FileSound`, the tests' files in place of the Mac's
devices ([ADR-0099](adr/0099-engine-uses-usb-audio.md))


### `OSMatesAudioRealtime`

Layer: adapter (Objective-C)

Imports: CoreAudioTypes, AVFAudio

Contains: `OSMSampleRing`, a ring between one producer and one consumer on C11 atomics, and the source and
sink nodes' blocks, which only copy, made with the SDK's realtime-safe initializers: they are C and
Objective-C only, and the target builds with function-effect warnings as errors
([ADR-0099](adr/0099-engine-uses-usb-audio.md))


### `OSMatesVideo`

Layer: adapter

Imports: Application, Domain, AVFoundation, CoreMedia, CoreVideo, VideoToolbox, CoreGraphics

Contains: `HEVCVideoWriter`: a recording's video, HEVC (`hvc1`) in an MP4 of 10-second fragments through
AVAssetWriter's input receivers, on the Mac's hardware encoder only, in real time without reordering, a key
frame at least every 10 seconds, 1 Mbit/s at 1080p scaled by pixels, its first size kept and later frames
fitted, ending by itself at its budget; `DisplayVideo`, the `VideoRecording` that takes a display's frame only
on a new frame id ([ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)), at most 5 a second,
while not held; the worker hands both engines its maker
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13)


### `OSMatesGuestAgent`

Layer: adapter

Imports: Application, Domain, CryptoKit, ImageIO, CoreGraphics, UniformTypeIdentifiers

Contains: `GuestAgentChannel`: the bootstrap every build keeps, the vsock port and a macOS creation's set-up
port ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)), the frame, `hello` with the agent's
identity and the update methods ([ADR-0040](adr/0040-guest-agent-updates-itself.md)), with reply deadlines on
the guest's clock ([ADR-0046](adr/0046-hypervisor-disk-io.md)); `GuestAgentClient`: the agent's protocol over
a channel, with the guest untrusted ([ADR-0016](adr/0016-guest-agent.md),
[ADR-0032](adr/0032-agent-protocol-2.md)), a start's id and PID and input's `taken` checked, and the time the
channel last heard anything ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)), the clipboard's
images as PNG and as the agent's BGRA ([ADR-0045](adr/0045-clipboard.md)), and accessibility trees checked
against their requests ([ADR-0058](adr/0058-windows-accessibility-tree.md)), a tree without a display of its
own, a Linux Wayland desktop's, taking the size shown and carrying no boxes, and failing on a machine without
a display ([ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)), macOS's `-32011` and
whether its helper is allowed ([ADR-0081](adr/0081-macos-accessibility-tree.md)), and tunnels whose answers
name the id, address, offsets and frames sent ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md));
`share/mount` with the shares' generation and names and `share/replay`, a root that is only the mount point or
a drive ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md))


### `OSMatesVision`

Layer: adapter

Imports: Application, Domain, Vision, CoreGraphics, CoreText, ImageIO

Contains: `VisionTextRecognizer`: the text in an image, with boxes ([ADR-0036](adr/0036-mcp-surface.md)),
within a 3-minute deadline, and a first recognition that readies Vision's model for the binary
([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md))


### `OSMatesMCP`

Layer: adapter

Imports: API, Application, Domain, ImageIO, CoreGraphics, CryptoKit, UniformTypeIdentifiers

Contains: `MCPServer` (both MCP eras, tasks, resources, subscriptions, the client's name and its URL
elicitation: `InputRequiredResult` and `-32042`), `VirtualMachineToolbox` with its tools and the operations
each declares, input vocabulary, coordinate spaces and resources, the questions for the person, with that
command when a client cancels the link, and the lease's tools
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)), `StdioTransport`
([ADR-0012](adr/0012-mcp-server.md), [ADR-0036](adr/0036-mcp-surface.md)); snapshots listed by identifier with
their origin and whether they are kept, without what deleting each frees, which the app and `snapshot list`
show ([ADR-0079](adr/0079-snapshots-and-machine-settings.md) point 9); `AccessibilityOutline`, the text of an
accessibility tree with the guest's strings escaped, which the CLI shares
([ADR-0058](adr/0058-windows-accessibility-tree.md)); `vm_workspace_push`, `vm_workspace_diff`, `vm_clone`'s
preset and `vm_run`'s workspace, with the report first and what the result's budget leaves of the patch
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md),
[ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)); `MCPHandoff` and `LineInput`, a session's lines
and unread input handed to the next build ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md));
`GuestData`, which marks and bounds what the guest made in both forms of every result, resource, error and
progress message ([ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)); `MCPRecovery`, an error
result's sentences and its `error` with the marked message and the calls of each action
([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)), as `MCPRecovery.ErrorObject`; `ToolOutputs`,
each tool's structured content and the `info` and `events` resources as JSON Schema, with the guest's fields
as `{"guest_data": ...}`, which only `osmates api-reference` and the tests build and tools/list never carries
([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)); structured content on every tool, which
`MCPToolResult.json` leaves out of a result with an image; `AgentCommandLine`, each `osmates agent` command's
tool arguments, `AgentToolRun`, one tool call printed as its text or structured content with MCP's error
object on a failure, and `AgentImageFolder`, the images in `~/Library/Caches/com.osmates.OSMates/agent`
([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)); `StreamableHTTPExchange`, MCP's Streamable HTTP
transport without sockets: the era of a request, the mirrored headers against the body, the version of a GET
or a DELETE, the answers of each refusal, the Local listener's Host and Origin rules and the bearer token's
form, and `MCPRoute`, which names the exchange of each message the server sends; `MCPEndpoint`, the
`RemoteEndpoint` of `osmates-remoted`: the screen of a head before its body, the bearer token, a session per
token's 2026-07-28 requests whatever TCP connections carry them and per older client's `Mcp-Session-Id`, each
session's server from `sessionServer`, the stdio server's tools under the token's profile without a file of
the Mac, taken back once after a drain, a token's expiry at the next request, idle ends, `keep` of what
`osmatesd` still has, and the drain; `RemoteMCPSession` with `MCPRouteTable`, the helper's ids for requests
and each message to its exchange, a 2026-07-28 request cancelled when its stream closes and an older client's
left running, and every answer still open ended with its session; `MCPExchange`, a request's messages as the
parts of its answer, JSON or an SSE stream ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md))


### `OSMatesPresentation`

Layer: adapter

Imports: Application, Domain, SBOM, Observation, CoreGraphics

Contains: the app's `@MainActor @Observable` models: `LibraryModel`, which follows `osmatesd`'s events and the
jobs of creations it starts, opens a running machine in a terminal or VS Code after `osmatesd` sets ssh up,
through the closures of `SSHSetup`, and shows the ssh names the listing carries ([ADR-0056](adr/0056-ssh.md)),
and builds `MachineCreatorModel` with its own ports, `LibraryEntry`, with the paused state and an
installation's pause ([ADR-0046](adr/0046-hypervisor-disk-io.md)) and a compaction's progress
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)), and `CreationProgress`; the machine engine every
surface reads: `MachineCondition`, one machine as the library's entry, the window's report or a paired Mac's
row gives it, `MachineStatus`, its phase and overlays, `MachineActions`, each action's one rule with the
reason it is off, and `ActionPlacement`, the order each surface shows them in and whether it hides or disables
one that is off, which `LibraryEntry`, `MachineCommands` and `MenuBarContent` read, with `MachineOrder`,
`SearchQuery`, `Formats` and `MachineFilter`, the machine picker of Permissions, Activity and Recordings
([ADR-0047](adr/0047-library-window-and-machine-creator.md), [ADR-0048](adr/0048-the-machine-window.md)); the
worker's `MachineWindowModel`, which follows the runner's `MachineReport`s, with the window's rules:
`KeyRouter`, `CaptureState` with the subtitle's cue, `FullScreenPresentation`, `FullScreenToolbarPreference`,
View > Always Show Toolbar in Full Screen in the worker's defaults, `MachineCommands`, `MachineTraits`,
`StopPolicy`, `DisplayLayout`, `DisplayWindowSizing`, `SnapshotSheetModel`, Take Snapshot's sheet,
`DockTileModel`, the Dock tile's screen, looked at once a second while the machine runs and nothing holds it,
kept only when it changed ([ADR-0009](adr/0009-per-vm-dock-identity.md)), and `NetworkActivityModel`
([ADR-0048](adr/0048-the-machine-window.md), [ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)),
`SharedControl`, `KeyRouter`'s watching mode and `AgentPointerMotion`, the person's touch while an agent
drives and how the agent's pointer moves ([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)) and
`WindowFrames`, which keeps the display's size as the lease's accessory comes and goes; `ApprovalModel`, this
Mac's questions, and `AgentQuestions`, this Mac's and its paired Macs' as the Agent Question window,
Permissions, the badge and the menu bar extra show them, the one asked for first, each answered through the
Mac that asked, a notification's Don't Allow by its link with why it was not taken, which the window shows,
and whether the window is open ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md) point 11); the library's and the questions'
`follow()`, once for the app's life, `LibraryModel.AppActivation`, whether OSMates is active, how a worker's
window comes forward and the Dock icon's bounce, `MenuBarContent`, the menu bar extra's rows with the engine's
`menuBarExtra` groups, End Agent Session among them, its service line and questions, this Mac's and its paired
Macs', and a failure that selects its machine and clears a search that hid it, and `MenuBarPreference`
([ADR-0111](adr/0111-running-machines-in-menu-bar.md)); `SidebarItem`, a row of the library's sidebar,
`LibrarySections`, its sections, and `LibraryNavigation`, the library window's selection, machine view and
inspector and what other windows ask a destination to show, with `LibraryDetail`, the detail's precedence
([ADR-0155](adr/0155-library-window-and-shared-engine.md)); `AgentAppsModel` over `AgentAppsSetup`, the
closures the composition root makes over the clients' registrar and listing, with whether each app is on this
Mac (yes, no, or unknown while its settings can't be read), each of its files' entry and one `Done` per apply,
which Settings > Agents announces, `PermissionsModel`, read again while Permissions shows, only the latest
read applying, with its Machine picker's choice, a later failed read kept beside the rows it left, the
read-only Access Limit and a creator row's source, a row that allows nothing where no grant is left, and its
`GrantEditor`, which a machine's Agents pane shares and whose Save sends only what changed, each scope keeping
its own time, and replaces the grants on a target, or gives copies again with other folders, only after a read
that shows nothing changed since it opened, `ActivityModel`, whose `ActivityLoader` actor reads, parses and
joins the trail's pages off the main actor, and whose `ActivityListing`, the rows filtered, searched and
sorted off the main actor with how they differ from those shown before, only the newest of which shows, with
the day its Time column reads against, a new day changing every row, its rows carrying the views' words for
Action and From (`ActivityRow.Words`), which search and sort read too, the Machine picker's machines from
`auditMachines()` read once Activity shows and again when a page or the tail reads a file's start or a machine
made or deleted newer than the trail that read held, whatever the range and pages, a failed read keeping the
machines read before and tried again with the next such record, a load or Try Again, and a filter by a machine
the trail knows only by a name shown as that name (`MachineFilter.Choice.named`), and `navigate(to:)`, which
keeps the range and starts the other filters afresh, `RecordingsModel`, whose `path` is the recordings pushed
on its list, and `RecordingModel` ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md)); a
machine's `SnapshotsModel`, with one chosen snapshot, the person's sort, Take Snapshot by the engine's rule
and Quick Look's copies of a screen ([ADR-0155](adr/0155-library-window-and-shared-engine.md) point 10), and
`MachineSettingsModel`, which wait without an alert while `osmatesd` does not answer and stop once their
machine is deleted, `MachineSettingsModel` keeping what `osmatesd` last gave while it is away after a load and
sending every pane's changes, a disk growth's start among them, one at a time in the order the person made
them, showing each until `osmatesd` answers, taking an answer only when no later change waits and reading the
machine again once none waits, each change one field (a snapshot policy's own field, a share's Read Only flag
alone), the restart an allowlist waits for only once `osmatesd` took the policy, selections of rules and
shares that go with their rows, and `DestinationCheck` and `NetworkNameCheck`, which refuse blank text, with
`MachineSettingsMemory`, the last pane in the user's defaults, and `WindowRequests`, what a link or a menu
asks a machine's window for ([ADR-0079](adr/0079-snapshots-and-machine-settings.md)), with `KeyRouter`'s
keyboard shortcuts, `SystemShortcutPolicy` and `SystemShortcuts`
([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), `KeyRouter`'s waiting Control, which makes a
Control-click in Mac Style the secondary click, its ⌃⌘P for the menus, and `CaptureState`'s Capture Pointer
([ADR-0113](adr/0113-precise-scrolling-and-relative-pointer-capture.md)); `AcknowledgmentsModel`, the search
word by word through `SearchQuery`, the selection and the notices of Help > Acknowledgments
([ADR-0087](adr/0087-open-source-notices-and-sbom.md)); `DiskGrowthModel`, a machine's disk growth in its
Storage pane, which follows the job wherever it was started
([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); `QuitPolicy`, what a worker's Quit does,
and `QuitPreference`, the Quit setting in the app's defaults, which workers read by the app's bundle
identifier ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)); `ReleaseStage`, a beta before 1.0.0 or on
Sparkle's beta channel, which a bundle's `releaseStage` reads from its Info.plist
([ADR-0092](adr/0092-publishing-docs-with-each-release.md)); typed values and errors, no text, no SwiftUI or
AppKit ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); `UpdateModel`, the sheet's rows and the
library's pending update, and `LibraryModel`'s pause while `osmatesd` of another build answers
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); the Settings window's recording setting and
the machine's recordings' folder ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md));
`DiagnosticsModel`, Help > Collect Diagnostics…'s sheet
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); `RecoverableFailure`, a failure as an
alert shows it with the actions its window performs, which `LibraryModel` and `MachineWindowModel` perform,
and Waiting to Start ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)); `ServiceRegistration`,
osmatesd's LaunchAgent as the app registers it, on the first run by itself, with its problem;
`WelcomePreference`, `WelcomeShown` in the app's defaults; `WelcomeModel`, the welcome sheet, its first
machine and Sparkle's setting; and `LibraryModel.startWhenCreated`, which starts the welcome's machine once
its creation joins the library ([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md));
`NoticeModel`, which follows osmatesd's notices from the app's start and posts or skips each,
`NotificationPosting`, which asks the notification center once more for a request it refused and reports each
refusal, and `LibraryModel`'s `reveal`, `waitUntilLoaded` and `perform(_:onMachine:)`, a notice's action on
its machine by ID, for a notification's response
([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); `OpenedFile`, a file opened with OSMates
or dropped on it, `WindowRequests`' creation file, which waits for the creator, `MachineCreatorModel`'s
`open`, `takes` and `chooseFile`, which route it, and `LibraryEntry.neededFileKind`, what a creation waiting
for its file takes, and `LibraryModel`'s `resume(_:dropped:)` and `droppedFileRefusal(of:)`, a file dropped on
such a creation and the refusal its detail shows
([ADR-0122](adr/0122-file-opening-selects-machine-creator.md)); `ReportsModel`, Settings > Privacy, the
welcome's report switches and Show Reports, with why the outbox couldn't be read
([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)); `SoftwareUpdater`, Sparkle's settings
and checks over the port `SparkleUpdater`, which sets a beta's header before Sparkle starts and again, with a
reset of the cycle, when it changes, and says why Sparkle did not start
([ADR-0083](adr/0083-notarized-releases-and-sparkle-updates.md)); `BetaModel`, a beta's connection in Settings
> Updates and the welcome, which hands `SoftwareUpdater` the token, and `UpdateChannels`, the channels Sparkle
may offer ([ADR-0154](adr/0154-beta-updates-and-release-announcements.md))


### `OSMatesInterface`

Layer: interface

Imports: Presentation, Application, Domain, SBOM, SwiftUI, AppKit

Contains: the words, symbols and views the app and the worker both show, with its own String Catalog,
`Resources/Localizable.xcstrings`, looked up through `Bundle.module`, which Xcode copies into both apps:
`MachineStatus`' words and symbols (the window's subtitle among them), `MachineAction`'s titles and help tags,
`ConfirmationWords` for Force Stop, Undo Agent Session and the network restart, `RecoveryAction`'s button
titles, `SoundWords`, `ClipboardWords`, audit outcomes, the tools profiles in one order and `AboutPanel`; the
views `MachineStatusLabel`, `TakeSnapshotForm` (its fields: each host adds its own buttons), `ExplanationView`
and `ResourceField`; the creator's steps, `MachineCreatorView` with `CreatorWords`, over
`MachineCreatorModel`, with the files, panels and screen the app gives it as a `CreatorHost`; the machine
window's chrome in `MachineWindow/`: `MachineWindowWords` (the subtitle, which says how to release while the
keyboard is held, the VoiceOver announcements and help tags), `MachineToolbar` on the engine's
`machineWindowToolbar` placement, `ControlAccessory`, `MachineStatePage`, the paused, stopped, failed and
suspended page hosted in place of the display, `AgentPointerOverlay`, the Dock tile (`DockPresence`,
`DockTileView`, the machine's screen with the app's icon over its corner as `NSDockTile`'s content view,
[ADR-0009](adr/0009-per-vm-dock-identity.md)) and `MachineWindowActions`, what they ask the worker's window
controller for; `MachineMenus`, the window's Machine and Dock menus from the engine's `machineWindowMenu` and
`dockMenu` placements with their keys, and one Clipboard and one Sound menu for I/O and the toolbar alike,
each choice sent through `MachineMenuActions`; `SnapshotSheetView`, `TakeSnapshotForm` with the worker's own
buttons over `SnapshotSheetModel`; and `NetworkActivityView`, a `Table` over `NetworkActivityModel` with its
Allow sheet and `NetworkActivityWords` ([ADR-0048](adr/0048-the-machine-window.md),
[ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)); the library window's shell in `Library/`:
`LibraryShell`, `LibrarySidebar`, `MachineSidebarRow`, `RemoteMacDetail`, `MachineFilterPicker`,
`MachineActionItems` (a placement's actions as menu items), `LibraryHandlers`, what its views ask the app to
do, `LibraryWords`, the `libraryFocusArea` and `find` focused values
([ADR-0155](adr/0155-library-window-and-shared-engine.md)); a machine's Settings window,
`MachineSettingsView`, titled "ubuntu Settings", with its loading, unavailable and stale states and its
Hardware, Storage, Display, Sound and Power panes over `MachineSettingsModel`, the screen its window is on
from the app's `MachineSettingsHost`, its Network, Sharing, Snapshots and Agents panes, whose selections are
the rows themselves (rules, and shares by name and folder), whose sheets refuse blank text (Add Destination,
New Network), and whose Show Permissions for This Machine and Show Recordings go through the host's
`showInLibrary` and whose Allow an Agent… through its `allowAgent`, which the app gives it; `ListingTable` in
`Tables/`, a standard `NSTableView` of rows known by identity that a listing reloads without animation,
keeping its selected and top rows, with sort descriptors, autosaved columns that share a narrow width,
type-select, Copy, a context menu, checkbox and progress cells, Return, Delete and Space for its containing
view, and VoiceOver row labels and values, which Activity and Snapshots show
([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md) point 7); a machine's Snapshots view in
`Snapshots/`: `SnapshotsView` on `SnapshotsTable`, `SnapshotInspector`, `RenameSnapshotSheet`,
`TakeSnapshotSheet` on `TakeSnapshotForm`, `SnapshotWords`, and `SnapshotsHost`, the alerts and the Machine
Settings pane it asks the app for ([ADR-0155](adr/0155-library-window-and-shared-engine.md) point 10);
Activity and Recordings in `Agents/`: `ActivityView` over `ActivityTable` (`ListingTable`) with its toolbar's
Range, Machine, From, Problems Only and All Sessions and its `RecordInspector`, `ActivityWords` and
`AuditActionWords`, the catalog of what a tool, a request and an event did, `RecordingsView`, a
`NavigationStack` that pushes `RecordingView` with its `StepPane` (Screen, Video, Output), `RecordingWords`,
and `AgentsHandlers`, what they ask the app for: a recording's model, a screen decoded as PNG, the library's
navigation and Machine Settings ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md)) with the grant editor; the welcome, Finish Updating
with the library's pending view and Collect Diagnostics in `Onboarding/`: `WelcomeView`, with the background
service's buttons, the beta's connection and the site's links the app gives it
([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)), `FinishUpdatingView` and
`UpdatePendingView` over `UpdateModel` with `UpdateWords`, which the menu bar extra shares
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)), and `DiagnosticsView` over
`DiagnosticsModel` with `DiagnosticsWords`
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); the app's Settings in `Settings/`:
`SettingsPane`, its tabs General, Agents, Command Line, Remote, Updates and Privacy with their titles and
symbols, `GeneralSettingsView` (the menu bar extra, a machine's Quit, backups, a line when macOS turned
notifications off, and the background service with Unregister… asked first and its Details, with the app's own
registration buttons), `CommandLineSettingsView` (the link and the PATH over `CommandLineModel`, their lines
to run or paste as form rows with Copy, and ssh by Name over the library's model, which the Overview's Turn
On… opens), `UpdatesSettingsView`, `BetaConnectionView` (rows of the form that shows it, Disconnect… asked
first), `PrivacySettingsView` and `ReportsSheet`, a split view of the reports with the selected one's JSON in
a read-only text view with Find, and "Can't Read Reports" with Try Again when the outbox can't be read
([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md)); the agents' Permissions in `Agents/`:
`PermissionsView` over `PermissionsModel` and the questions that wait, with `PermissionsInspector` and its
read-only Access Limit, `GrantEditorView`, the grant editor sheet with `ScopeToggles`, `AgentQuestionView`,
the Agent Question window's content, `AgentWords`, and `PermissionsHost`, the question window and the folder
panel it asks the app for (point 11); `AgentsSettingsView`, the apps agents connect through under On This Mac,
Settings Can't Be Read and Not Found, and `ConnectSheet`, OSMates' entry of each file as plain Adds and
Removes lines, where Save and Disconnect are never the default button
([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md) point 2), with `AgentAppWords`;
`RemoteSettingsView` (This Mac, This Network, Paired Macs with Pair a Mac… and Connect to a Mac…, Tokens),
`NewTokenSheet`, `PairingSheet`, the Mac that types the code, and `ConnectToMacSheet`, the Mac that shows it,
which ends its attempt however it closes, with `RemoteWords`
([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md),
[ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)); the menu bar extra's menu in `MenuBar/`:
`MenuBarMenu` over `MenuBarContent`, each machine a submenu of its status lines and the engine's actions,
identified by the machine's ID, with `MenuBarHandlers`, what its items ask the app for, and `MenuBarWords`
([ADR-0111](adr/0111-running-machines-in-menu-bar.md)); and Help > Acknowledgments in `Acknowledgments/`:
`AcknowledgmentsView`, a split view of the components by section with Find, the selected one's facts as a
`Form` above its notices in `NoticeTextView`, and `AcknowledgmentsWords`
([ADR-0087](adr/0087-open-source-notices-and-sbom.md)). Every view of the app and the worker lives here; the
app and worker targets keep the App, scenes, delegates and window controllers
([ADR-0047](adr/0047-library-window-and-machine-creator.md) point 2)


### `OSMatesClients`

Layer: adapter

Imports: Application, Domain

Contains: `ClientRegistrar`: adds and removes the `osmates` server in the user configuration of MCP clients,
editing their JSONC, TOML and YAML files in place, or through the client's own command
([ADR-0036](adr/0036-mcp-surface.md), [ADR-0121](adr/0121-agent-registration-uses-block-yaml.md));
`ClientListing`, what `osmates mcp clients` prints as its table and as JSON
([ADR-0092](adr/0092-publishing-docs-with-each-release.md)); `SSHConfigEditor`, which adds and removes the
marked `Include` of OSMates' ssh_config, whose default place it holds, at the top of `~/.ssh/config`, and
counts one the person wrote, and `SSHUserConfiguration`, which reads the person's ssh host patterns through
their includes; `ClientRegistrar` and `SSHConfigEditor` write through `ConfigurationFileWriter`
([ADR-0056](adr/0056-ssh.md)); `CommandLineRecovery`, a failure's lines, the command of each action and the
exit status of its kind ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)), and 125 for a command's
own failure beside the program it runs ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md));
`CommandLineFailure`, every way a command that ran fails, which `CommandLineRecovery.render` writes as those
lines or, with `--json`, as `CommandLineError`, the error object on standard error's last line; `ExitStatus`,
every status `osmates` exits with, and `CommandLineJSON`, the escaped JSON documents and lines it prints
([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)); `CommandLineLinker`, which reads
`~/.local/bin/osmates`, Homebrew's and the guide's links without following them and makes, removes and repairs
only a link of its own; `ShellPathEditor`, the two marked lines that put `~/.local/bin` last on the login
shell's PATH, read, checked for a file that can't be written and written through `ConfigurationFileWriter` as
`SSHConfigEditor`'s are; `DisplayPath`, a path with `~` for the home a component plans for, which
`ClientRegistrar` and Settings show; `CommandLineCopy`, what `osmates` of another copy than the one that runs
the service says and exits with ([ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md));
`CommandLineJobFollower`, which follows a job for a command, asking each second and handing on each new
progress line once ([ADR-0031](adr/0031-long-operations-run-as-jobs.md)); `LogTailFollower`, the new lines of
a log tail read again each second for `vm logs --follow`, found past the run of lines both tails share
([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)); `DiscCommandLine`, what `vm disc insert` and
`eject` send, the image checked and resolved against the command's folder before osmatesd hears of it
([ADR-0152](adr/0152-optical-disc-changes-while-running.md))


### `OSMatesReports`

Layer: adapter

Imports: Application, Domain, MetricKit, MachO, CoreFoundation

Contains: `FileReportOutbox`, the outbox, the sent reports and the round's state in `~/Library/Application
Support/OSMates/Reports`, files of mode 0600 written whole before a rename; `URLSessionReportTransport`,
osmates.com's reports endpoint over an ephemeral session; `MetricKitHangs`, the app's one `MetricManager`
while the crash switch is on, its hangs with the paths the app's process loads their binaries from;
`DefaultsReportSwitches`, the two switches in the app's defaults and a profile's `AllowsReports`;
`FolderReportTransport`, osmates.com as a folder, in Debug builds only; linked by the app only
([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md))


### `OSMatesRemote`

Layer: adapter

Imports: Application, Domain, NIOCore, NIOHTTP1, NIOWebSocket, NIOTransportServices, X509, SwiftASN1, Crypto,
Network, Security, SystemConfiguration, IOKit

Contains: `DeviceListener`, This Network's listener on an `NWListener` with TLS 1.3, a required client
certificate checked in a verify block, Bonjour and the peer filter before TLS, then WebSocket routes;
`DeviceDialer`, the outgoing connection with a pinned key; `DeviceHost` and `DeviceDialing`, both sides of
pairing, events and MCP over a `DeviceChannel`; `KeychainIdentities`, the device identity made with
swift-certificates in the login keychain, and `DeviceKeychain`, which keeps the keychain's dialogs off but for
the read the person asks for with Allow… ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md));
`RemoteHTTPServer`, the Local listener on `NIOTSListenerBootstrap` with NIOHTTP1's server pipeline, which
answers a head the endpoint refuses before reading its body, gives a request's body 30 seconds after its head
and a connection waiting for a request 120 seconds, keeps size limits, and writes a `RemoteEndpoint`'s
answers, a stream with a comment every 15 seconds; `RemoteHelper`, the helper's life and exits, its wait for
`osmatesd` bounded, and a SIGTERM drain that `run` waits for; `NetworkClientActivity`
([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md))


### `OSMatesSSH`

Layer: adapter

Imports: Domain, Darwin, Network

Contains: `SSHDialer`: the Mac's networks, a connect to a guest's addresses within a budget, which ends at
once while Network.framework says macOS denies the local network, and the socket handed over with
`SCM_RIGHTS`; `SSHProxyRoute`, ssh-proxy's choice of the dial or a stream through the guest agent, and what it
says ([ADR-0056](adr/0056-ssh.md), [ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md))


### `OSMatesTesting`

Layer: test support

Imports: API, Application, Domain, CryptoKit, Compression, CoreGraphics, CoreServices, ImageIO, AppKit,
SwiftUI

Contains: `Screenshots`, which draws a SwiftUI view or an `NSView` at a size and in light or dark in a window
never ordered on screen, at twice its points, and writes the PNGs `make screenshots` asks for, with the app's
icon from the build it names in US English or, with `OSMATES_PSEUDOLANGUAGE`, in Foundation's double-length
pseudolanguage or accented from the catalog copy `scripts/test/accented-strings.py` writes
([ADR-0047](adr/0047-library-window-and-machine-creator.md) point 2); one fake per port, `FakeCodeIdentity`,
`FakePermissionStore` and `FakeApprovalPresenter` among them; `HostileGuest`, a guest whose every string is
hostile, and `GuestMarkupScan`, which reads MCP results as a client hands them to its model, for the unit and
integration tests ([ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md)); `PrivacyLog`, which finds
requests of `osmatesd` and workers in tccd's log for the integration and UI tests
([ADR-0047](adr/0047-library-window-and-machine-creator.md)); `WindowsSuitePlan` and `WindowsBaseManifest`,
the Windows suite's steps, which of a run's machines are up beside another, and what decides on its base
([ADR-0055](adr/0055-windows-suite-on-a-base-install.md)); `IntegrationBase`, what the Windows and macOS bases
share: file stamps, the choice of a base and retention, and `MacOSBaseManifest`, what decides on the macOS
suite's base ([ADR-0112](adr/0112-macos-tests-use-base-install-clones.md)); `DiskStepBounds`, the windows of
the disk steps and what they hold the guest's writes to
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); `ReleaseSoakPlan`, the release soak's phases,
bounds, judgements of a boot, checkpoint, report and record, and `Waiting`, a wait whose deadline counts the
clock it is given, which the integration tests give the suspending clock
([ADR-0118](adr/0118-windows-overnight-soak-before-release.md)); `FakeMacScreen`, the first login's screen of
a provisioned macOS machine as it follows the input
([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)); `SeededText`, the printable texts a seed fixes,
which the Windows suite's `typing` step and the macOS suite type
([ADR-0066](adr/0066-keys-at-a-measured-pace.md)); `RecordedInput`, the lines of the Windows suite's
`keyboard-wake` recorder, its window's and its low-level hooks'
([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)), with the hooks' wheel messages and Raw
Input's mouse events, and `WindowsInputRecorder`, the recorder the suite's steps and the UI tests start
([ADR-0113](adr/0113-precise-scrolling-and-relative-pointer-capture.md)); `FakeLoopbackListening`, in-memory
sockets that any peer reaches, and `FakeGuestTunnels`, the guest's services behind a `FakeGuestAgent`'s
tunnels ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); `FinderList`, the row of a Finder
list beside another, which `IntegrationTests.ReleaseInstall` drags
([ADR-0083](adr/0083-notarized-releases-and-sparkle-updates.md)); `MacSwitch`, the switch at the end of a
settings row, on or off, level with its title or below it, in a screenshot's `ScreenPixels`, which
`IntegrationTests.ReleaseInstall` and `IntegrationTests.MacOS` click
([ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md)); `SyntheticGPT`, a GUID partition table
made apart from the domain's encoder, as on a macOS disk on Apple silicon
([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); `SyntheticDisk`, GPT and MBR disks with
FAT12, FAT16 or FAT32 volumes built in memory for the boot check and the unpacker
([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)); `AttachedVolume`, a small APFS or ExFAT disk
image attached for a test, a volume whose room nothing else changes, which the store's and the image writer's
tests fill ([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)); `FakeInstalledApp`,
`FakeLaunchAgentControl`, `FakeUpdateService` and `FakeUpdateHost`
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); `LaunchdJob`, what `launchctl print` says
of a job and whether its run has ended, for the Start at Login and update suites
([ADR-0123](adr/0123-machine-start-at-login.md)); `FakeAuditStore`, `FakeAuditHeads` and `FakeAuditRecorder`
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); `FakeRecordingStore`, `FakeRecordingSource`
and `FakeSessionRecording` ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md));
`FakeNoticeSource`, `FakeNoticeService`, `FakeNoticePresenter` and `FakeMachineEventSink`
([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); the diagnostics' fakes, `TracedService`,
which forwards a client's calls and records them, and `ZipReader`
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); `SplitMix64`; the fuzz harness,
`FuzzTarget`, `FuzzProgram`, `FuzzSeed`, `FuzzInput`, `FuzzMutator`, `FuzzCampaign`, `FuzzSlots`,
`FuzzRunner`, `FuzzFinding` and `FuzzCorpus`, which runs a target's corpus and mutations, or libFuzzer, in an
exit test's child and reports what failed ([ADR-0103](adr/0103-fuzzing-parsers-of-untrusted-data.md));
`ServiceErrorSamples`, each `ServiceError` case's samples by its code; `APIReference`, a reference flattened
to facts, the output schemas api.json names among them, and `APICompatibility`, which classifies each change
since the last release and holds the version rules, for `APIBaselineTests`; `SchemaValidator`, which validates
JSON against a schema strictly, null refused, for the MCP tests' results and the integration suites' `--json`
outputs; `ReferenceVocabulary`'s command of an argv and its schemas
([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)); `FakeBetaService` and
`FakeWebAuthentication` ([ADR-0154](adr/0154-beta-updates-and-release-announcements.md));
`FakeSparkleUpdater`, Sparkle's updater without a feed
([ADR-0083](adr/0083-notarized-releases-and-sparkle-updates.md))


### `OSMatesStateProbe`

Layer: test support

Imports: Hypervisor (testable), Hypervisor.framework, Foundation

Contains: the state probe, which saves a small machine's vCPUs, GIC, counter and memory in one process and
restores them in another ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)), its memory from `GuestRAM`,
and reports the pages it never touched that its save or its restore's read brought into memory
([ADR-0097](adr/0097-guest-memory-counted-once.md)), and resets one with an interrupt active on vCPU 0 to
check what the reset leaves in its GIC CPU interface ([ADR-0018](adr/0018-hypervisor-engine.md)); Debug only,
signed ad hoc with the hypervisor entitlement by `make integration`


### `OSMatesUnpackerProbe`

Layer: test support

Imports: Images, Foundation

Contains: osmatesd's unpacker child, `--unpack-image`, with the `diskutil` a test names, which
`ImageUnpackerTests` run through `ImageUnpacker` as `osmatesd` does
([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)), its `--import-machine`, and
`--list-descriptors`, which prints the descriptors a child holds
([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md))


### `OSMatesSignatureProbe`

Layer: test support

Imports: Platform, Foundation

Contains: a process in an app's `Contents/Helpers`, where `osmatesd` runs, which `AppSignatureTests` run while
they replace that app: it says whether its app was replaced, then answers each line it reads
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md) point 2)


Rules:

1. Domain and Application import nothing but Foundation and each other, and the domain Compression for its gzip
   decoder, which stops at a bound Foundation's does not have, and for the diagnostics archive's deflate
   ([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)), and CryptoKit
   for the audit trail's chain, a recording's digests and a driver set's SHA-256
   ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)). They never import
   Virtualization, vmnet, XPC, AppKit, SwiftUI or ServiceManagement.
2. An adapter never imports another adapter. Where two have to meet, the composition root connects them. The
   worker's `NetworkBinder` turns a vmnet network, made through `VmnetCalls`, into the device attachment that
   `VirtualizationEngine` asks for through a closure, or gives a machine on NAT the framework's NAT as
   `VirtualizationNAT` chooses ([ADR-0078](adr/0078-network-start-and-readiness.md)), and into the link of standard
   library types that `HypervisorEngine` asks for. It puts a port of `EgressFilter` between vmnet and every engine
   machine, and, for a Virtualization.framework run whose policy limits it at its start, between vmnet and a
   `FrameSocketPair` ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)); the worker
   gives `HypervisorEngine` the `FUSEServer` as a `FileServer` of closures, `HostPowerSource` as a `PowerSource`, and
   `CoreAudioSound`'s output and input as a `SoundHost`
   ([ADR-0099](adr/0099-engine-uses-usb-audio.md)), and `VirtualizationEngine`
   `CoreAudioSound`'s default input and microphone answer as a `FrameworkSoundHost`
   ([ADR-0144](adr/0144-macos-audio-configuration-at-startup.md)).
3. An adapter's public API may use its own framework's types, for composition roots to connect, but a port never
   does.
4. Executable targets only compose and own the process's lifetime. Logic that a second process could need, or that
   deserves a unit test, belongs in a module.
5. A new subsystem (disk images, guest agent, MCP, policy, a Hypervisor.framework engine) is a new module that
   follows these rules.
6. A build tool's module, `OSMatesThirdParty`, serves the build tool and tests only; no shipped target links it
   ([ADR-0087](adr/0087-open-source-notices-and-sbom.md)).
7. `OSMatesReports` links into the app only, and `make release` checks that `osmatesd`, the CLI and the worker don't
   carry it ([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)).
8. `OSMatesRemote`, and with it SwiftNIO, swift-certificates and the BoringSSL swift-crypto builds, links into
   `osmates-remoted` only, and `make release` checks that the app, `osmatesd`, the CLI and the worker carry none of
   them, that the helper carries no `OSMatesLicensing`, and that no Release binary carries the Debug helper's
   `OSMATES_REMOTE_TEST_` defaults
   ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md), [ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)).
9. `OSMatesInterface` is the views and words of the app and the worker, between their composition roots and
   `OSMatesPresentation`: it imports Presentation and Domain and no other adapter, and only the app and the worker link
   it. Its strings are in its own String Catalog, and the
   composition roots keep the App, scenes, delegates and window controllers
   ([ADR-0047](adr/0047-library-window-and-machine-creator.md) point 2).

</details>

## Ports

<details>
<summary>Read the ports reference</summary>

A port is a protocol in `OSMatesApplication/Ports` that a use case calls or implements. It exists only when at
least two implementations exist, and a fake used by tests counts. A system API used in one place stays a plain
type in its adapter, for example `VmnetNetwork`.

| Port | Used by | Implementations | Fake |
|---|---|---|---|
| `VirtualMachineService` | app's models, CLI, MCP tools, `FileTransfers` in jobs | `VirtualMachineSupervisor` (daemon), `XPCVirtualMachineService` (clients) | the supervisor wired with fakes |
| `RemoteService`, `RemoteHelperService` | Settings > Remote's `RemoteSettingsModel` and `osmates remote`; `osmates-remoted`'s `RemoteHelper` ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)) | `RemoteSessions` (daemon), `XPCVirtualMachineService` (clients and the helper, whose `handOff` goes through the bootstrap) | `FakeRemoteService`, `FakeRemoteHelperService` |
| `RemoteDeviceService`, `RemoteMacConnector`, `RemoteDeviceHelperService`, `RemoteDeviceRequests` | Settings > Remote, `PairingModel`, `RemoteMacsModel` and `osmates remote`; the CLI's `--mac` and the app's sockets; `osmates-remoted`'s `DeviceHost`, `DeviceDialing` and `RemoteHelper` ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)) | `RemoteSessions` (daemon), `XPCVirtualMachineService` | `FakeRemoteDeviceService`, `FakeRemoteDeviceHelper` |
| `LineChannel`, `DeviceSessionEndpoint` | `PairingModel`, `RemoteMacsModel`, `RemoteMCPRelay` and `DeviceDialing`, on a socket of the helper's; `DeviceHost`'s MCP route, by `DeviceAttachment` | `LineSocket` (Platform), `DeviceMCPSessions` (MCP) | `FakeLineChannel` |
| `NearbyMacs` | `NearbyMacsModel`, Settings > Remote > Connect to a Mac…'s list | `BonjourNearbyMacs` (Platform) | `FakeNearbyMacs` |
| `RemoteStore`, `RemoteHelperLauncher` | `RemoteSessions`: Remote's settings, the digests of the person's tokens and the paired Macs, and the helper's wake | `FileRemoteStore`, `XPCRemoteHelperLauncher` | `FakeRemoteStore`, `FakeRemoteHelperLauncher` |
| `RemoteEndpoint`, `RemoteListener` | `osmates-remoted`'s `RemoteHTTPServer` and `RemoteHelper`, with `HTTPHead`, `HTTPAnswer` and `HTTPReplyStream`, plain data of HTTP, which the composition root connects to the MCP endpoint ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)) | `MCPEndpoint`, `RemoteHTTPServer` | `FakeRemoteEndpoint`, `FakeRemoteListener` |
| `RemoteSessionOpener`, `RemoteSessionLink` | `MCPEndpoint`: an agent session of `osmatesd` per client session, with the services its tools reach | `XPCRemoteSessionOpener` and `XPCRemoteSessionLink` (the helper's composition root) | `FakeRemoteSessionOpener` |
| `JobService` | app's models, CLI, MCP tools | `JobQueue` (daemon), `XPCVirtualMachineService` (clients) | the queue wired with fakes |
| `WorkerCoordinator` | `VirtualMachineRunner`, also for a macOS set-up's steps ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)) and what its guest did not set of its locale, which `osmatesd` writes into the staged machine ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)); `guestAsks`, which relays a program's request in the guest to `GuestHostRequests`, and the assignment's `guestNotice` ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)) | `VirtualMachineSupervisor` (daemon), `XPCWorkerCoordinator` (worker) | `FakeWorkerCoordinator` |
| `ClientSessions` | `DaemonListener`: a client's input with its session's caller, and the session's end once its last input request replied ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)); an agent's session is one caller, `InputCaller.agent`, across its connections, which ends with its process ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)) | `VirtualMachineSupervisor` (the person's sessions, and every session's end), `AgentGate` (an agent's, whose input passes its grants and lease first) | `FakeClientSessions` |
| `MachineControl` | `VirtualMachineSupervisor`: screenshots and thumbnails, the display's state, waits and size, input, snapshots, guest requests, the wait for the agent ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)), the agent's status, the worker's log, setting changes, the clipboard's status and the shares of running machines and their mount again ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)), the activity of a running machine that is not paused ([ADR-0076](adr/0076-processors-caches-and-activity.md)), the worker's memory while the machine runs or is paused ([ADR-0149](adr/0149-worker-memory-budget-and-notifications.md)), the person's pause and resume ([ADR-0048](adr/0048-the-machine-window.md)), an agent's input and lease, which the window shows and the person's input pauses ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)), one lease message at a time per machine, in order, a lease that ends while it starts unused ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md) point 15), a caller's end and the person's request for the window ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)), and the power-off of a forced stop and of a creation's end ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md), [ADR-0063](adr/0063-creation-workers-end-with-creation.md)), osmatesd's stop and a suspend, which never go as a quit ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)), the machine's forwards and a stream to its guest's port, whose socket comes back as an XPC attachment ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); a recording's video started and stopped by session ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13); `answerGuest`, osmatesd's answer to a program's revert or restart, which the worker hands its agent ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)); `applyEgress` and `egressStatus`, a policy for the run's filter or its link and what the run did with it ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)) | `VirtualMachineRunner` (worker), `XPCMachineControl` (daemon) | `FakeMachineControl` |
| `GuestAgent`, `GuestAgentUpdater` | `VirtualMachineRunner`, through the `GuestAgentConnection` a machine connects, and its `DisplayResizing` for `setDisplay`; accessibility trees and actions with the runner's epoch ([ADR-0058](adr/0058-windows-accessibility-tree.md)), a tree read with the display shown for one that has none, and asked with no size on a machine without a display, whose agent still answers ([ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)); `PortForwarding`'s tunnels ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); the shares' mount and the replay of the Mac's changes ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); `disk/grow`, the guest's step of a disk's growth ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); `usb/controllers`, which a save of memory asks first, and `disk/flush` before a memory snapshot too ([ADR-0079](adr/0079-snapshots-and-machine-settings.md) point 13); `keyboard/layout`, which the runner asks before it types or maps a shortcut on a Windows guest ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)); `rosetta/register`, which the runner awaits for at most 10 seconds before it hands the agent out, with `again` after a restore ([ADR-0134](adr/0134-optional-rosetta-for-linux-programs.md)); `host/notice` on each connection, then `host/next` and `host/answer`, through `RunnerGuestCalls` ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)) | `GuestAgentClient` and `GuestAgentChannel`, connected by `VirtualizationMachine` and `HypervisorMachine` | `FakeGuestAgent` |
| `LoopbackListening` | `PortForwarding`: a forward's sockets on the Mac's 127.0.0.1 and ::1, and the streams and datagrams they take ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)) | `LoopbackListeners` | `FakeLoopbackListening` |
| `WorkerLauncher` | `VirtualMachineSupervisor`, which launches, quits and force-quits workers, and kills one still running past its SIGTERM handler's bound ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md), [ADR-0063](adr/0063-creation-workers-end-with-creation.md)) | `WorkspaceWorkerLauncher` | `FakeWorkerLauncher` |
| `BundleLock` | `VirtualMachineRunner`, which holds a staging bundle's lock while it installs and a library bundle's while its machine runs, and `MachineLibrary`, which reads its holder ([ADR-0063](adr/0063-creation-workers-end-with-creation.md), [ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); `UpdateTransition`, for one finish at a time | `FileBundleLock` | `FakeBundleLock` |
| `NetworkProvider` | `VirtualMachineSupervisor` | `VmnetNetworkProvider` | `FakeNetworkProvider` |
| `EgressControl` | `VirtualMachineRunner`: the policy of the run's filter, its counts and its records ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)) | `EgressFilter` (worker) | `FakeEgressControl` |
| `EgressLog` | `VirtualMachineRunner`, which appends a filtered run's records; `VirtualMachineSupervisor`, which reads a log by name or id and purges logs 14 days old | `FileEgressLog` | `FakeEgressLog` |
| `VirtualMachineEngine`, `RunningMachine` | `VirtualMachineRunner`, and its `DisplayResizing` for `resizeDisplay`; `pause` and `resume` for the person, and `canRequestStop`, which a shutdown waits for ([ADR-0048](adr/0048-the-machine-window.md)); `diskWrites` and the `restarted` event, which a Windows stop and the restart loop read ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); `setRealTimeClock`, which keeps a Windows machine's zone on the engine and which Virtualization.framework refuses ([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)); `restore(from:onceRead:)` of a saved state's folder, whose files are each engine's, which says when the memory was saved and how the GIC came back, snapshots with memory, `suspend(into:commit:)`, which ends the events with `suspended`, and `memorySaving`, on both engines ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); `activity`, which only the engine's machines give ([ADR-0076](adr/0076-processors-caches-and-activity.md)); `connectSetUpAgent`, a macOS creation's set-up agent, which the engine refuses ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)); `resumeForShutdown(within:)`, which lifts a hold for room for the guest's shutdown, and the `guestKernelFault` event ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)); `MemorySaving.whileGuestDrivesUSB`, a Linux guest's with USB devices on Virtualization.framework, whose memory the runner saves, by a snapshot or a suspend, only while the guest drives its USB controller ([ADR-0079](adr/0079-snapshots-and-machine-settings.md) point 13); `recordVideo` and its `VideoRecording`, held while no recorded session drives ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13); `countedFrame`, the frame count that costs no capture, which the engine's machines give and Virtualization.framework's only while its stream or captures run for a request, for the Dock tile ([ADR-0009](adr/0009-per-vm-dock-identity.md)) | `VirtualizationEngine`, `HypervisorEngine`, and `EngineRouter`, which picks one by boot method | `FakeEngine`, `FakeMachine`, `FakeVideoRecording` |
| `AgentPointerPresenter` | `VirtualMachineRunner`: the agent's pointer before each pointer action of an agent, within its limits ([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)) | `AgentPointerOverlay` (`OSMatesInterface`, made by the worker) | `FakeAgentPointerPresenter` |
| `SuspensionStore` | `VirtualMachineRunner`: the spec's suspension place, staged, committed and taken away at the resume ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) | `FileSuspensionStore` | `FakeSuspensionStore` |
| `WindowsDriverFiles` | `VirtualMachineRunner`: the app's Windows driver set's files for the pass, each refused by name when it is missing or has another SHA-256 than the set's ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)) | `WindowsDriverFolder`, over the app's `Resources/WindowsDrivers` | `FakeWindowsDriverFiles` |
| `MachineStore` | `MachineLibrary`, which reads the bundle's volume for the VM generation, and a machine's suspension, its discard and a snapshot staged from it ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) and a staged machine for a resumed set-up ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)), one machine's configuration by its identifier, which an agent's requests and a lease's start read in place of a listing ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md) point 14), and the library volume's free space, `LibraryVolume.free`, for the room a start, a clone or a snapshot needs ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)); a stopped disk's growth, planned before anything changes and made as planned ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)) | `FileMachineStore` | `FakeMachineStore`; what a bundle and each snapshot take, and the backup exclusion of every bundle and staging bundle ([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)) |
| `ConsoleLog`, `ConsoleLogs` | `HypervisorMachine` and `VirtualizationMachine`, whose consoles append to their log and never wait for the file, and hand its lines to `ConsoleFaults` ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)) | `FileConsoleLogs`, which the worker hands both engines | `FakeConsoleLogs` |
| `DiskImageCopier` | `HypervisorMachine` and `VirtualizationMachine` in a snapshot's hold, both engines before a guest runs ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)) | `APFSDiskImageCopier`, which the worker hands both engines | `FakeDiskImageCopier` |
| `PersonSSHConfiguration` | `MachineLibrary`: the names the person's ssh configuration uses ([ADR-0056](adr/0056-ssh.md)) | `SSHUserConfiguration` | `FakePersonSSHConfiguration` |
| `ImageProvider` | `MachineLibrary` | `ImageCache` | `FakeImageProvider` |
| `MachineImporter` | `MachineLibrary`, which surveys and converts another app's machine from a `HandedSource`, its other disks and a macOS machine's platform files with it ([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md), [ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)) | `MachineImportReader` | `FakeMachineImporter` |
| `DiskExporter` | `MachineLibrary`, which writes a stopped machine's disk, from a clone's descriptor, into a file a client opened, as RAW or qcow2 ([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)) | `DiskExport` | `FakeDiskExporter` |
| `ImportSources` | `LibraryModel`, which keeps where an import's source was by its creation and hands it again at a resume ([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)) | `BookmarkedImportSources`, in the app | `FakeImportSources` |
| `HostLocaleSource` | `MachineLibrary`: the person's time zone, preferred languages, locale and enabled Apple keyboard layouts, which a Windows or macOS machine's choices start from ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md), [ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)); `MachineCreatorModel`: the same for the macOS form's "This Mac's"; `VirtualMachineRunner`: the Mac's copy of a macOS guest's layout as a `MacKeyMap` for the guest's keyboard type, through `UCKeyTranslate` ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)); every Text Input Sources call on the main actor | `SystemHostLocale` | `FakeHostLocale`, with key maps recorded from a Mac |
| `HostNetwork` | `MachineLibrary`, for the seed's name servers; `VirtualMachineRunner` and `VirtualMachineSupervisor`, for the guest's readiness and a network problem's firewall and route ([ADR-0078](adr/0078-network-start-and-readiness.md)) | `SystemHostNetwork` | `FakeHostNetwork` |
| `HostSleep` | `HostSleepFollower`: the Mac's sleep, answered once the machine is held, and its full wake; a dark wake sends nothing ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)) | `SystemSleepNotices`, and in Debug builds the worker's `TestHostSleep` beside it | `FakeHostSleep` |
| `IdleSleepPrevention` | `VirtualMachineRunner`: the keep-awake assertion while a machine with the setting starts, runs or stops ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)) | `ActivityIdleSleepPrevention` | `FakeIdleSleepPrevention` |
| `HostInternetPath` | `VirtualMachineRunner`: how long the Mac's own path has been usable, which a guest's network after a wake is judged against ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)) | `PathMonitorInternetPath` | `FakeInternetPath` |
| `RestoreImageCatalog` | `MachineLibrary`: the newest restore image, a handed IPSW, and whether this Mac runs a bundle's hardware model before a macOS machine starts or a revert boots it ([ADR-0132](adr/0132-macos-hardware-compatibility-and-icloud-identity.md)) | `RestoreImages` | `FakeRestoreImageCatalog` |
| `SecretStore` | `MachineLibrary`: the password of a macOS or Windows account, for signing in ([ADR-0034](adr/0034-signing-in.md)); `BetaAccount`: the Mac's beta token, in a service of its own ([ADR-0154](adr/0154-beta-updates-and-release-announcements.md)) | `KeychainSecretStore` | `FakeSecretStore` |
| `ProcessMemory` | `VirtualMachineRunner`: the worker's own footprint and lifetime peak ([ADR-0149](adr/0149-worker-memory-budget-and-notifications.md)) | `SystemProcessMemory` | `FakeProcessMemory` |
| `ProcessMonitor` | `VirtualMachineSupervisor`: the host process that owns a machine, and the session that holds a lease; `AgentAccess` and `ClientLocator`: an agent's session, which is its process, `osmates mcp` or the client above `osmates agent`, and the processes above it ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)) | `SystemProcessMonitor` | `FakeProcessMonitor` |
| `CodeIdentityReader` | `AgentAccess` and `ClientLocator`: the signature of an agent's client | `SystemCodeIdentity` | `FakeCodeIdentity` |
| `UpdateService` | the app's `UpdateTransition`, `osmates status` | `XPCUpdateService` (clients) | `FakeUpdateService` |
| `UpdateHost` | `DaemonListener`, for the bootstrap's requests | `HostUpdate` (daemon) | `FakeUpdateHost` |
| `ForeignWorkerLink` | `VirtualMachineRunner`, which keeps its machine while `osmatesd` is of another build: announcements and `end` ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)) | `XPCWorkerCoordinator` (worker) | `FakeWorkerCoordinator` |
| `InstalledApp` | `HostUpdate`, `UpdateGate` through its check, `UpdateTransition` | `AppSignature` | `FakeInstalledApp` |
| `LaunchAgentControl` | `UpdateTransition`, and the app's `ServiceRegistration` ([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)), each for osmatesd's LaunchAgent, the login job ([ADR-0123](adr/0123-machine-start-at-login.md) point 7) and Remote's helper ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md) point 4) | `LaunchAgentRegistration` | `FakeLaunchAgentControl` |
| `LoginSessions` | `LoginJob`: the person's login session, its security session with utmpx's boot and console login records, and the record of the last one the job ran in ([ADR-0123](adr/0123-machine-start-at-login.md) point 4) | `SystemLoginSessions` | `FakeLoginSessions` |
| `PermissionStore` | `AgentAccess`: the clients seen and the grants that outlive a session | `FilePermissionStore` | `FakePermissionStore` |
| `ApprovalPresenter` | `AgentAccess`, which opens the app when no app waits for questions | `WorkspaceAppPresenter` | `FakeApprovalPresenter` |
| `NoticePresenter` | `Notices`, which opens the app hidden and not activated when no app follows notices, unless an app of OSMates' bundle identifier runs ([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)) | `WorkspaceAppPresenter` | `FakeNoticePresenter` |
| `MachineEventSink` | `VirtualMachineSupervisor`, which pushes every event it records, in order, without waiting ([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)) | `Notices` (daemon) | `FakeMachineEventSink` |
| `NoticeSource` | `Notices`: the library machines and installations whose worker runs, with their state, pause reason, creator, display and worker, the recorded creations with their template's system and file, and the library volume's free space without purgeable space | `SupervisorNoticeSource`, over the supervisor and `MachineLibrary` | `FakeNoticeSource` |
| `NoticeService` | the app's `NoticeModel` | `Notices` (daemon), `XPCVirtualMachineService` (clients), and in a Debug app `TestNoticeFixture` | `FakeNoticeService` |
| `AgentAccessService` | the app's `ApprovalModel` and `PermissionsModel` (the library's Permissions and a machine's Agents pane), the CLI's `agents`, MCP's questions and access | `PersonAccess` and `AgentGate` (daemon), `XPCVirtualMachineService` (clients) | `AgentAccess` wired with fakes |
| `JobOutputStore` | `JobQueue` | `FileJobOutputStore` | `FakeJobOutputStore` |
| `AuditStore` | `AuditTrail`, which writes, and `AuditReader`, which reads up to the trail's snapshot ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)) | `FileAuditStore` | `FakeAuditStore` |
| `AuditHeads` | `AuditTrail`, which publishes its heads, and `AuditReader`, which reads them back for `verify` | `SystemLogAuditHeads` | `FakeAuditHeads` |
| `AuditRecorder` | `DaemonListener`'s router, `JobQueue` and `VirtualMachineSupervisor` | `AuditTrail` (daemon) | `FakeAuditRecorder` |
| `AuditService` | the CLI's `audit`, and the app's Activity and recordings ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md)) | `AuditReader` (daemon), `XPCVirtualMachineService` (clients) | `AuditReader` over `FakeAuditStore` |
| `SessionRecording` | `DaemonListener`'s router, `JobQueue` and `VirtualMachineSupervisor` ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md)) | `SessionRecorder` (daemon) | `FakeSessionRecording` |
| `RecordingStore` | `SessionRecorder`, which writes, and `RecordingReader` | `FileRecordingStore` | `FakeRecordingStore` |
| `RecordingSource` | `SessionRecorder`, for machines' settings, leases and screens, and the worker's video of a running machine ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13) | `VirtualMachineSupervisor` | `FakeRecordingSource` |
| `RecordingService` | the CLI's `recordings` through `RecordingTrajectory`, the Settings window, and the app's Recordings ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md)) | `RecordingReader` (daemon), `XPCVirtualMachineService` (clients) | `RecordingReader` over `FakeRecordingStore` |
| `SystemLogReader` | `DiagnosticsCollector`: the unified log in windows, newest first ([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)) | `SystemLog`, over `LogShow` | `FakeSystemLog` |
| `DiagnosticReports` | `DiagnosticsCollector`: the person's and the system's report folders, a report read whole up to a bound or by its first bytes through `head` | `FileDiagnosticReports` | `FakeDiagnosticReports` |
| `HostFacts` | `DiagnosticsCollector`: the Mac for `versions.json`, and the names hiding personal details takes out | `SystemHostFacts` | `FakeHostFacts` |
| `ReportOutbox` | `Reporter`: the reports waiting to go, the sent ones and the round's state ([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)) | `FileReportOutbox` | `FakeReportOutbox` |
| `ReportTransport` | `Reporter`: osmates.com's discovery and one post per report | `URLSessionReportTransport`, `FolderReportTransport` (Debug) | `FakeReportTransport` |
| `ReportSwitches` | `Reporter`, `ReportsModel`: the two switches and when each went on, off under a profile's `AllowsReports` | `DefaultsReportSwitches` | `FakeReportSwitches` |
| `HangReports` | `Reporter`: the app's hangs while the crash switch is on | `MetricKitHangs` | `FakeHangReports` |
| `BetaService` | `BetaAccount`: osmates.com's `POST` and `DELETE /beta/api/token` and `GET /beta/api/me` ([ADR-0154](adr/0154-beta-updates-and-release-announcements.md)) | `URLSessionBetaService`, `TestBeta.Service` (Debug app) | `FakeBetaService`; `FakeBetaSite`, a `URLProtocol`, for `URLSessionBetaService` |
| `WebAuthentication` | `BetaAccount`: a page in the person's browser that ends at the app's scheme, for this session alone | `SystemWebAuthentication`, `TestBeta.Browser` (Debug app) | `FakeWebAuthentication` |
| `SparkleUpdater` | `SoftwareUpdater`: Sparkle's start with a beta's header, its settings, checks and update cycle, and the header after a link or an unlink | `StandardSparkleUpdater` over Sparkle's `SPUUpdater` (app) | `FakeSparkleUpdater` |
| `DaemonLog` | `DiagnosticsCollector`, for an account that cannot read the unified log | `XPCVirtualMachineService` (clients), over `ProcessLog` in `osmatesd` | `FakeDaemonLog` |
| `HostFileSystem` | `FileTransfers`, `DisposableRun`, `ClipboardFiles`, `ClipboardSync`, the runner's drops and drags; `AgentAccess` and `AgentGate`, for the folder a copy is in ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); `WorkspaceSync`, for a workspace's baseline, and `ShareEventReplay`, for what changed ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); `RecordingExportWriter`, for an export of a recording ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md)); `RecordingFileReader`, for what the app reads of a recording, and `RecordingModel`, for Quick Look's copies of its screens ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md)); a guest's files reach the Mac only through `extractFromGuest` and `createFileFromGuest` ([ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)) | `HostFiles` | `FakeHostFileSystem` |
| `HostGit` | `WorkspaceSync`: the person's work tree, its files, its git folder's configuration, the excludes file its git reads, and blob names ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)) | `SystemGit` | `FakeHostGit` |
| `FolderWatcher` | `ShareEventReplay`: the Mac's changes to a machine's writable shares ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)) | `FSEventsFolderWatcher` | `FakeFolderWatcher` |
| `HostPasteboard` | `ClipboardSync`, which writes and clears it and reads its change count, never its content ([ADR-0045](adr/0045-clipboard.md)) | `SystemPasteboard` | `FakeHostPasteboard` |
| `HostSystemHistory` | `VirtualMachineSupervisor`: the Mac's macOS, and the one on which a guest network last connected, which a network failure names when they differ ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)) | `DefaultsHostSystemHistory`, in osmatesd's defaults | `FakeHostSystemHistory` |
| `LibrarySettings` | `MachineLibrary`: whether machine bundles go into Time Machine backups, off until the person turns it on ([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)) | `DefaultsLibrarySettings`, in osmatesd's defaults | `FakeLibrarySettings` |
| `HostSystemShortcuts` | `SystemShortcuts`, which reads the trust when the window's capture starts and turns the Mac's system shortcuts off until it ends ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) | `SymbolicHotKeys` | `FakeHostSystemShortcuts` |
| `TextRecognizer` | the `screen_text` tool, `osmates vm text`, and the runner, for Windows' update and stop screens ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)) and a macOS creation's set-up ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)) | `VisionTextRecognizer` | `FakeTextRecognizer`, `FakeMacScreen` |
| `GuestProcessChannel` | everything that streams a guest process | `AgentProcessChannel` (worker), `ServiceProcessChannel` (daemon and clients), `FollowedProcess`, which asks again through a silent agent and gives up without killing ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)) | `FakeGuestAgent` behind either |
| `GuestClipboard` | `ClipboardFiles`, `ClipboardSync`, the CLI and MCP tools | `AgentGuestClipboard` (worker), `ServiceGuestClipboard` (daemon and clients) | `FakeGuestAgent` behind either |

</details>

## Use cases

<details>
<summary>Read the use cases reference</summary>

### `RemoteSessions`

Runs in: daemon

Does: Remote's settings, each change applied to them as they are when it arrives (`RemoteSettingsChange`), and
the person's tokens, shown once and kept as SHA-256; the agent sessions `osmates-remoted` opens with them, a
token's 2026-07-28 requests in one and an older client's per MCP session, ended at revocation, with Local off
or 2 minutes without a helper, and taken back from a helper's handoff or as a restarted `osmatesd`'s remote
holders, which open once the hand-over or the hello that takes one back says its era and address
([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)); the paired Macs in `devices.json`, the pairing
window with its typed code, the dials it puts in the helper's state and the sockets they hand back, and a
paired Mac's `osmates mcp --mac` sessions, keyed by the Mac and its client, ended by unpairing with their
grants ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md))


### `VirtualMachineSupervisor` (actor)

Runs in: `osmatesd`

Does: runs creations in tasks it keeps, claims one a resume runs, reports their steps, cancels them on delete,
lists the library with install workers folded into their creations, adopts install workers that rejoin and
sorts recorded creations into resumable and interrupted at start, serves thumbnails and writes the newest into
the bundle ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); ends a creation's worker before the
creation ends, done, failed, cancelled or deleted, and before a resume restages: turns its machine off at once
through the forced stop's power-off, without Windows' wait, waits for its exit, force-quits it and any other
holder of the staged files, shows Stopping the installation meanwhile for a creation cancelled, deleted or
failed and Finishing for a done one, and discards a creation a cancel or delete reaches meanwhile; reaps a
worker that exits before it checks in; takes back an installation only while its creation is live, and at the
end of its grace force-quits a worker that holds a creation's files without rejoining
([ADR-0063](adr/0063-creation-workers-end-with-creation.md)); validates specs; launches and stops workers;
answers check-ins; acquires shared networks; records reported states, with a paused machine's reason; marks
machines whose worker exited as failed; adopts machines that rejoin after a restart, with their run's window
choice; checks the shape of input and forwards screenshots, display waits and input to the worker, input with
the caller of the client's session, and tells the workers a caller sent a key or button down to when its
session ends ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)); validates display sizes with the
domain's rule, with the machine's scale when a request has none, forwards them to the worker or stores them
for a stopped machine, keeps the display it accepts and the sizes the guest shows; validates guest requests
and forwards them to the worker, waiting while the machine starts; applies a setting change to a running
machine's worker first and then records it, one at a time for a machine, shares among them, checked against
the machine library and the image cache, which the assignment hands the worker too
([ADR-0043](adr/0043-shared-folders.md)); creates, clones, starts and deletes library machines; installs a
macOS machine through a worker before it joins the library; joins an installed machine to the library only
when its guest stopped without anyone asking, and fails the creation otherwise
([ADR-0072](adr/0072-guest-side-faults.md)); boots a macOS machine of macOS 27 or later once more after its
installation, in phase `setUp`, with its account's provisioning options, joins it to the library only once
that boot stopped after its worker reported its last step, takes a set-up's steps only from its current
worker, bounds a set-up at 30 minutes without the machine's pauses or the Mac's sleep, takes back a set-up's
worker that rejoins and the step its rejoin carries, calls one that does not rejoin interrupted, and resumes a
set-up without installing again ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)); takes snapshots
through the worker of a running machine, and reverts machines, stopping them first, and nothing once the
revert is cancelled ([ADR-0072](adr/0072-guest-side-faults.md)), turning a running one off once the snapshot
before it is saved, without its guest's shutdown or a last thumbnail, force-quitting a worker that has not
checked in, and deleting at the end an ephemeral machine the revert leaves stopped
([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md) point 20); shows a paused machine's screen, display
state and thumbnail, refuses its new guest requests, the guest's clipboard, input, display waits and sizes,
snapshots and clones with the reason it reported, lets requests about a process already running wait for the
guest, applies its setting changes, and gives a creation whose install worker pauses the reason, in its job's
progress too, without counting the pause against the installation's time
([ADR-0046](adr/0046-hypervisor-disk-io.md)); forwards the person's pause and resume to the worker, takes
snapshots of a machine the person paused, and resizes Virtualization.framework displays without a scale
([ADR-0048](adr/0048-the-machine-window.md)); signs in with the password from the Keychain; gives ssh a
running library machine's endpoint, with its key authorized through `SSHAccess` and its guest's host keys
pinned at the first request and checked at every later one, refusing a machine being reverted, compacted or
deleted, and lists each library machine with its ssh names ([ADR-0056](adr/0056-ssh.md)); stops a machine
whose controlling process exits and deletes an ephemeral one that stops; deletes a machine once its worker has
ended, or 10 seconds after its stop, refuses to start, clone, snapshot, revert, compact or delete it again
meanwhile, and keeps it if it runs when the wait ends; keeps the events, and the record of a machine started
from a spec file for an hour after it ends, and finds a machine's events by its name or identifier after that
([ADR-0005](adr/0005-process-model.md), [ADR-0035](adr/0035-frames-events-and-input.md)); counts a library
disk's layout off the request path, after a stop, a clone, a revert or a compaction and once for a stopped
machine asked about, but never a throwaway run's clone, and drops a count the disk changed under; compacts a
stopped machine's disk for a job once the volume has room, lists the job with the machine and refuses to
start, clone, snapshot, revert or delete the machine meanwhile, and shows what a library machine's disk takes,
stopped or running ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); checks the library volume's
room before it starts a library machine, clones it or snapshots it, before it asks the worker, and after a
revert that starts it has swapped the files ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md));
forces a stop through the worker's power-off, and force-quits a worker that does not answer it in 5 seconds;
stops a machine whose disk is thrown away, an ephemeral one, or a reverted one that was already shutting down,
as any stop, and forces it only past ADR-0049's old bound, and waits so for the stop of a machine deleted
while it stops, which takes no other work from the delete's start; keeps what a stop waits for in the
machine's status ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); asks a running machine's worker
for its activity, and no other's ([ADR-0076](adr/0076-processors-caches-and-activity.md)); answers each
display, input and guest call a worker does not answer within its bound, which stands still while the machine
is paused or a snapshot of the running machine holds its guest and counts the input queued ahead, sends no
input behind input a worker has not answered, answers a wait for the agent while a machine starts, tells a
program's follower that a stopped machine lost it, signs in to a display macOS does not draw with fixed waits,
and starts a machine with its window closed ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md));
keeps, for each run, the guest programs a caller on the Mac follows until their exit is read, they are
released or the worker says the agent no longer holds them, which a revert or restart a guest asked for waits
for ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)); keeps agents' leases through
`LeaseBook`, which a session's first lease of a library machine starts with a disk snapshot marked as its own,
after the guest's flush and within the start's 30 seconds, keeping the last 3 and every live session's;
renews, releases, expires and pauses them, keeps a stopped machine's, ends them with their session's process,
End Agent Session, Undo and a deletion, adopts a worker's on rejoin while its session runs, tells the worker
and appends each change as an event; and undoes a session by reverting to its snapshot, only while that is the
one the person confirmed, with no other session starting from that check to the undo's end
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); pauses a lease on the worker's
`controlPausedByPerson` error as on its report, and keeps a run's throwaway clone the person took from the
agent until they resume it, its worker says nobody sees it any more, or it stops, also across a restart, its
workspace kept only while the run's diff is still to take, which the clone's stop then takes
([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)); takes reports only from a machine's current
worker, holds a start up to 5 s for a worker that said it ends, marks a machine failed with the problem when
its check-in's shared network does not start, keeps an adopted machine whose shared network it cannot make
again until the next rejoin, and starts a library machine once without its network
([ADR-0078](adr/0078-network-start-and-readiness.md)); keeps a snapshot's screen and the hardware of the run
it was taken from, renames and keeps snapshots one manifest edit at a time, saves a machine before a revert,
Undo Agent Session's too and before its session ends, unless its policy says not to or the host holds it,
waits for a machine that starts and stops one that shuts down first, restarts a machine it turned off with its
run's window and, from the disk, without the network device the run left out; starts the reverted disk again
when saved memory does not load; changes hardware and the network only while the machine is stopped and not
being reverted, in turn with its starts, and the policy at any time, and says so in `snapshotsChanged` and
`settingsChanged`, the latter also for each display it records
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)); checks a request of forwards whole, removals first,
refuses a Mac port another running machine forwards, applies each through the worker before it records it,
lists a machine's forwards in its info, gives ssh an endpoint without addresses rather than failing and a
stream to the guest through the worker ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); has an
ephemeral machine's stop with a workspace take its diff while it stops, after it ends the person's pause,
ADR-0060's bound after it, and keeps one whose diff was not taken or that the host holds paused, also across a
restart, until `workspace diff` starts it without a window, diffs, stops and deletes it; forgets a workspace
at a revert to before its push ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); grows a
stopped machine's disk for a job, refusing a running, paused, busy or creating machine, holds the machine
meanwhile against starts, clones, snapshots, reverts, compactions, deletes and setting changes, names the job
in `info`, and records the guest's step a worker reports with the machine, which says whether a later start
tries again ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); stops a machine through its
worker's session, never by asking the worker to quit, which suspends; suspends a running library machine after
point 14's room check; lists a library machine whose bundle holds a suspension as `suspended`, also after its
own restart and when its record cannot be read, which then says why and refuses its start, resumes it on a
start without rewriting its seed, refuses its stop unless its memory is discarded, which waits for the
machine's turn, its guest requests, input, screenshots, the person's Take Control and Resume Agent, and
hardware, network and display changes, discards it at a revert, snapshots it from its suspension, and discards
a spec file's machine's suspension through the place its record names
([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); saves a library machine at its first start on another
version of OSMates, after the start's checks and its refusals of input and before it resumes, discards or
boots, its suspension's memory only when the policy saves memory, refuses the start with an event when that
snapshot fails, and says the snapshot first in the running detail
([ADR-0094](adr/0094-snapshots-before-machine-version-changes.md)); counts the places of its macOS machines,
ending workers included, refuses a third start or puts it in line, hands a place to the first in line, ends
the line when an update drains, names the machine in its workers' answers, and words a worker's start failure,
a refused installation file, which the creation discards to wait for another, and memory that does not load
with what only it knows ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)); asks the library for a
macOS machine's hardware model at a start, after the already-running refusal and before the hold of another
build, the update gate, the room check, the snapshot of ADR-0094, a place and the line, and at a revert that
boots it, after the hold refusal and before the update gate, a place and the save
([ADR-0132](adr/0132-macos-hardware-compatibility-and-icloud-identity.md)); counts what a bundle and its
snapshots take only when a listing or a description asks, lists a machine whose space cannot be read without
it, counts no layout while a worker of any build holds the machine, notes a controlling process that ended
while no record of its machine was here and acts on it at the worker's rejoin or a worker of another build's
announcement, owns a throwaway run's clone with this `osmatesd`, keeps one the person held when its run's
`osmatesd` ended while their hold outlives the restart, and forwards the backup setting to the library
([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)); snapshots a stopped Windows machine
before the cold start whose worker installs the app's driver set, once a set or when the start asks, or names
ADR-0094's snapshot to that worker, decides again after a revert that ended meanwhile, goes on without the
drivers when the snapshot fails unless the start asked for them, starts a Windows machine once without its
virtio GPU, refuses both options where they do not apply, records a pass's results in the machine's settings
turn, and tells `info` a basic display and a fall back of the current boot
([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)); runs a desktop's set-up boot in an
install worker without a window, reads the last 16 KiB of its console log at most once a second through
`DesktopSetUpReport`, shows its progress, fails the creation with the guest's words on a failed line or when
the guest stops before `installed`, gives it 60 minutes, takes its worker back after a restart with the same
checks, and says when someone stopped it ([ADR-0136](adr/0136-debian-desktop-creation-with-xfce.md))


### `AgentAccess` (actor)

Runs in: `osmatesd`

Does: opens agents' sessions for OSMates' command-line tool only, and names each by the signature of the
program above it; holds sessions to their profile and to the grants of their client, its own session's and
what making a machine gives it; asks the person, one question per session and machine, and for each copy
outside an allowed folder, host file and deletion of a machine the client did not make, at once and never
waiting in XPC; answers a client's open question once a grant from `osmates agents allow` gives it what the
question asks, for a copy in an allowed folder and on a machine the client made from the grant's target too;
keeps refusals 10 minutes and questions 10 minutes; keeps the clients, their profiles and grants in
`Permissions.json`; drops a deleted machine's grants and makes every client ask again after End Session or
Undo ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); opens `osmates agent`'s session for the
client process `ClientLocator` finds above it, refuses an unidentified one, keeps each session's processes and
jobs, holds a session to the narrower of its own profile and its client's, refuses a session that ended, and
calls its end handler once a session's process exits
([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)); keeps the ids of the element reads each session
got, its last 8 a machine ([ADR-0142](adr/0142-bounded-accessibility-reads-and-incremental-updates.md))


### `AgentGate`

Runs in: `osmatesd`, per connection of an agent's session

Does: serves an agent's session as `VirtualMachineService`, `JobService`, `AgentAccessService` and
`ClientSessions`: classifies each call, authorizes it, takes or renews the machine's lease for a change, sets
the creator of what the session makes, gives an agent's clone no shares and its clipboard off, follows only
its own processes and jobs, which `AgentAccess` keeps for the session whichever connection started them,
compares only with element reads the session got
([ADR-0142](adr/0142-bounded-accessibility-reads-and-incremental-updates.md)), binds a clone's lifetime to the
session's process ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)), shows events and jobs of
observed machines, and refuses what is the person's
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); a forward's listing needs `observe`, a
change scope `network` and the lease, and each request that adds asks the person
([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); refuses what reaches a suspended machine's
guest before it takes the lease ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); refuses an agent's
path on the Mac in OSMates' own folders before any question
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md))


### `PersonAccess`

Runs in: `osmatesd`

Does: the person's grants by machine name, the app's questions and answers
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md))


### `ClientLocator`

Runs in: `osmatesd`, in `AgentAccess`

Does: walks up from `osmates mcp` or `osmates agent` to the nearest process neither part of macOS nor a login
shell `getusershell(3)` lists, read at each walk, at most 8, with start times read before and after
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
[ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md))


### `JobQueue` (actor)

Runs in: `osmatesd`

Does: runs long operations as jobs over the supervisor, keeps their status and output, cancels them, and
forgets them an hour after they end; creations run only as jobs, whose progress is the creation's step and its
machine's pause ([ADR-0046](adr/0046-hypervisor-disk-io.md)), and a restarted daemon resumes downloads as jobs
([ADR-0047](adr/0047-library-window-and-machine-creator.md)); compactions run as jobs with their fraction done
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); `vm_delete` runs as a job, as the deletion of a
machine that is stopping waits for that stop ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); an
exec job waits for a starting machine and its agent, follows its program through a silent agent, says so in
its progress, and kills it only on a cancel ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md));
growths run as jobs, with the fraction of a macOS recovery container moved
([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); keeps the ticket of the call that started a
job and records its end with it ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); a job's
failure is its explanation, never a launch failure for a start that did not run, and a start that waits in
line reports its wait as progress, its time to start counting from its launch
([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md))


### `AuditTrail` (actor)

Runs in: `osmatesd`

Does: the audit trail's one writer: waits for the lock of an `osmatesd` going away, ends what the last one
left, begins a file at each start, UTC day and 64 MiB, numbers and chains records, writes a `gap` before what
follows records it could not write, refuses an agent's call it cannot write after 5 s, removes old files after
a `prune` record, publishes its heads ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md))


### `AuditReader`

Runs in: `osmatesd`

Does: the audit trail's pages, by machine, session, time or seq, forward from a cursor's byte or newest first
before one, ending at a time, and waiting up to 30 seconds after the trail's end for a record, with the files
listed by name without opening them ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md) point
8), its machines, and `verify` off the request at utility priority, against `osmatesd`'s head and the heads in
the unified log ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md))


### `SessionRecorder` (actor)

Runs in: `osmatesd`

Does: one recording per agent session and machine whose recording is on: the screens the agent got, its own
screens only while the session holds the lease unpaused, the trees it read, its programs' casts, with `video`
the worker's video of the display started at the open and each start of the machine and ended at the close and
each stop, and an index naming the trail's seqs; budgets, 14 days and 10 GiB, recordings left open by a crash
closed at start, and each opening, close and removal awaited in the trail
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md))


### `RecordingReader`

Runs in: `osmatesd`

Does: recordings and their index in pages of at most 1,000 lines or 4 MiB, for the app and the command line
([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md))


### `RecordingTrajectory`

Runs in: the command line and the app

Does: pages a recording's index and reads only its span of the trail, unfiltered, keeping its machine's and
its session's records and what refers to them
([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md) point 11), checks the index against the
trail's close record, and builds the ATIF document and the files an export copies, with the anchor's problems
apart from calls without a result ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md))


### `RecordingExportWriter`

Runs in: the command line and the app's Export…

Does: an export into a new or empty folder through `HostFileSystem`, each file's SHA-256 taken while it is
copied and compared with the index's ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md))


### `RecordingFileReader`

Runs in: the app, and `IntegrationTests.Recording`

Does: a recording's screens, trees and casts through `HostFileSystem`: plain files inside its folder, each
within its cap before it is read and held to the SHA-256 its index gives; a cast hashed whole and its first 8
MiB returned ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md) point 12)


### `DiagnosticsCollector`

Runs in: the app and `osmates diagnostics`

Does: the diagnostics archive from the unified log, the report folders and requests the app and the person
already make: one request gives the same archive in either client, text only, without images, with personal
details hidden unless kept and within 20 MiB
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md))


### `GuestHostRequests` (actor)

Runs in: `osmatesd`

Does: answers programs in a guest that ask for their machine's snapshots, reverts and restarts, relayed only
by the machine's current worker: `status` and `list` unrecorded, then the person's grant to the machine's
`guest` client, the trail by `guest`, the lease, the machine's state and the launch gate; a revert and a
restart in tasks of its own that answer through the worker and, once the answer is delivered, wait up to 10
seconds for the guest programs a caller on the Mac follows, before the machine goes; refusals while the switch
is off counted, one event a minute; its words and the worker's in `GuestHostWords`
([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md))


### `RunnerGuestCalls`

Runs in: each worker

Does: on each connection to an agent of the app's build, the machine's notice first, then one `host/next` of
10 seconds at a time; 10 calls a minute per machine, one at a time, relayed to `osmatesd`; nothing relayed for
an `osmatesd` of another build ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md))


### `Reporter` (actor)

Runs in: the app

Does: the reports the person turned on: crash summaries of macOS's reports of OSMates' processes, the app's
hangs and a summary of each complete UTC day, in an outbox, sent to osmates.com in a round a minute after a
launch with windows, then daily and once when a switch goes on, one round at a time, with no request while
nothing waits; nothing read, asked or written while both switches are off
([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md))


### `AutomaticSnapshots` (actor)

Runs in: `osmatesd`

Does: snapshots of running machines on their policy's schedule, counted from the newest scheduled one or the
last attempt that failed, without memory when one with memory fails, and an event when none can be taken
([ADR-0079](adr/0079-snapshots-and-machine-settings.md))


### `Notices` (actor)

Runs in: `osmatesd`

Does: what the person is told, from every event the supervisor pushes and the library volume's free space,
which it reads every 15 seconds while a library machine's or an installation's worker runs: a long creation of
the person's that is ready or stopped, a machine not responding 90 seconds after the worker's report, the
volume under 14 GiB free and machines paused for room, a diff taken at a stop; each kept in memory with a
stable id until the app takes it with `notices` and `handleNotice`, at most once in 30 minutes an id, and the
app opened hidden at most once in 10 minutes when none follows
([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md))


### `UpdateGate`

Runs in: `osmatesd`

Does: whether its bundle was replaced, checked before each launch, job and automatic snapshot, and the refusal
`updatePending` with what holds the update ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md))


### `HostUpdate` (actor)

Runs in: `osmatesd`

Does: its identity and phase, the plan of what holds the update, the drain of the person's choices with
`after-update.json` written before each stop, `restarting` once nothing holds, the app opened once for a
refused newer client, the exit 2 minutes after a ready drain's last request, and the return of marked machines
with their run's window and network in a daemon that is not outdated
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md))


### `UpdateTransition`

Runs in: the app, and `OSMates --finish-update`

Does: what the installed build finds at `osmatesd`, the drain with the person's choices, the LaunchAgent
unregistered and registered again, the wait for the new `osmatesd` and the return of the machines, also when
the drained `osmatesd` ended early and launchd started the new one
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md))


### `LoginJob`

Runs in: `osmatesd --login`

Does: once per login session, recorded before the library is read: whether a machine starts at login, and then
the one request to `osmatesd`, retrying its lookup for 30 seconds
([ADR-0123](adr/0123-machine-start-at-login.md) point 5)


### `LoginStarts` (actor)

Runs in: `osmatesd`

Does: one round at a time, after the start's bring back and at user-initiated priority: each library machine
set to start at login, in name order, through `startMachine` without a window, waiting while it starts; one
that would leave the Mac under 4 GiB while others run, a third macOS machine, a refused start and one not
running after a second try 30 seconds later are told as `notStartedAtLogin`
([ADR-0123](adr/0123-machine-start-at-login.md) point 10)


### `FileTransfers`

Runs in: `osmatesd`, in a job

Does: copies a file with a SHA-256 check of both ends, and a folder as a tar stream through a guest process
(`GuestArchiveStream`); a file copy reports the SHA-256 both ends had
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md))


### `ClipboardSync` (actor)

Runs in: each worker

Does: carries a Windows guest's clipboard to the Mac while its window is key, and the Mac's to the guest on
Edit > Paste, by the machine's setting; leaves out what is over the limits; gives files in a share as their
paths ([ADR-0043](adr/0043-shared-folders.md)); reports the channel's state
([ADR-0045](adr/0045-clipboard.md)); while the machine is paused, says so, pastes nothing, watches nothing and
copies no pending files ([ADR-0046](adr/0046-hypervisor-disk-io.md)); carries nothing to the Mac while an
agent's lease is active and not paused ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md))


### `ClipboardFiles`

Runs in: a worker, or `osmatesd` in a job

Does: the clipboard's files as one tar stream: `bsdtar` on the Mac and the agent's `osmates-agent archive` as
the user at the screen, which takes any name Windows does (`GuestArchiveStream`); names as the agent writes
them, and nothing but files and folders from the guest


### `DisposableRun`

Runs in: `osmatesd`, in a job

Does: one command in a throwaway clone, without shares: clone, start, sign in for a desktop program, push a
workspace, copy in, run, copy out, take the workspace's diff, and the supervisor's discard of the clone, which
keeps one the person took from the agent ([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)),
telling it the diff is taken or, when cancelled, that the workspace goes with the clone
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); waits for a clone that writes to its disks
while it boots, and follows its program as a job does
([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)); for a desktop program from a Linux source
with a display, waits for a session with a user, also through answers that are not graphical yet
([ADR-0136](adr/0136-debian-desktop-creation-with-xfce.md))


### `WorkspaceSync`

Runs in: `osmatesd`, in a job or a stop

Does: a workspace's push: refuses a folder a guest can write through a share and OSMates' own folders, lists a
work tree with the Mac's git, clones a baseline into the bundle, builds the guest's `.git` from an allowlist
with a configuration of its own, and unpacks it in the guest; its diff: `osmates-agent workspace changes`
followed as ADR-0071 has it, bodies by SHA-256, the patch written from bytes and the report
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md))


### `ShareEventReplay` (actor)

Runs in: each worker

Does: the Mac's changes to the served writable shares, in windows of 100 ms, replayed at their paths in the
guest through `share/replay`, without echoes, by folder past 2,048 paths, never for a share's own folder on
Virtualization.framework, off when the guest reads stale times
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md))


### `MachineLibrary` (actor)

Runs in: `osmatesd`

Does: keeps the templates and checks requests with the domain's rule and the host's limits; records creations
with their password before anything is downloaded, receives handed files, estimates and checks the space a
creation needs, and restages an installation ([ADR-0047](adr/0047-library-window-and-machine-creator.md));
stages macOS machines with a restore image and the spec that installs it; creates machines from catalog
images: reserves the name, gets the base image, and writes the bundle with a cloud-init seed; lists, finds and
deletes machines; turns a machine into the spec a worker runs; writes the seed again before a boot, with the
current guest agent; keeps snapshots: stages, commits, lists, deletes and reverts them
([ADR-0013](adr/0013-live-snapshots.md)); checks a compaction's space with the domain's rule and compacts the
disk; a space check that comes up short waits for the trash's deletes first
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); checks the room a start, a clone or a snapshot
needs, the free space a Virtualization.framework machine continues at, and for memory the room to save it
([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)); gives a machine that joins the library its SSH
key, and keeps OSMates' ssh_config current, one write after another, with the names each machine is served by,
which a listing checks again against the person's ssh configuration ([ADR-0056](adr/0056-ssh.md)); names a
staging bundle's `worker.lock` and the worker that holds it
([ADR-0063](adr/0063-creation-workers-end-with-creation.md)); gives a Windows machine its VM generation at its
first start, and a new one at every revert, at a clone and when its bundle is on another volume
([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); requires a password for a macOS machine of macOS 27
or later, gives its set-up boot the staged machine's spec with the provisioning options, and never a library
machine ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)); checks clones, starts and changes
against `ResourceLimits`, the rule a request's problems also come from, records a macOS machine's
requirements, gives clones their snapshot policy, finds snapshots by identifier or a name only one has,
deletes automatic snapshots beyond the policy's keep, never a revert's target, and keeps those the person
keeps, and has a memory snapshot's revert bring back its hardware
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)); a disk's growth: its rule, the store's plan, the
room it needs, `config.json` written before the image and put back when the image did not grow, the guest's
outcome, a clone or a revert of a snapshot with its disk size and pending growth, and every start with the
image's size ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); records in `config.json` the
build of OSMates that made, last started or last reverted each machine, keeps a clone's source's, gives a
clone of a snapshot the build that clones it, and records nothing for an ephemeral machine, a clone included
([ADR-0094](adr/0094-snapshots-before-machine-version-changes.md)); keeps machine bundles out of backups while
`osmatesd`'s setting says so: a staging bundle as it is made, every bundle at each start while backups are
off, and every bundle at each switch, switches and staging taking turns
([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)); records a macOS machine's restore
image's version and the Mac's macOS at its installation, and refuses a macOS machine whose bundle's hardware
model this Mac does not run, with a line in osmatesd's log
([ADR-0132](adr/0132-macos-hardware-compatibility-and-icloud-identity.md)); records a Windows machine's driver
set at its creation and a pass, in its snapshots, and from a snapshot at a revert and a clone of it, and marks
the app's set a revert takes away ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md));
stages a desktop machine with the spec of its set-up boot and records the template as its image, and a seed
written again keeps the desktop of the template the machine's image names
([ADR-0136](adr/0136-debian-desktop-creation-with-xfce.md))


### `SSHAccess`

Runs in: `osmatesd`, for an endpoint

Does: through the guest agent, with commands it starts and follows
([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)): authorizes the machine's key for an account,
as that account in Linux and macOS and as LocalSystem in Windows, and reads sshd's host keys, which only the
host checks ([ADR-0056](adr/0056-ssh.md))


### `DisplayResizing` (actor)

Runs in: each worker

Does: changes a running machine's display one change at a time: on the engine the device's event and
acknowledgement, the agent's `display/set` for Windows once a user's desktop shows, and the size shown; on
Virtualization.framework the reconfiguration, whose end within 5 seconds shows the size
([ADR-0048](adr/0048-the-machine-window.md)), and for a Linux X11 desktop the agent's `display/set`, whose
answer is the mode the guest shows and starts a new epoch
([ADR-0136](adr/0136-debian-desktop-creation-with-xfce.md)); a new request replaces one that waits; what the
driver or Windows cannot take yet waits for the driver, the agent or a sign-in, and a change a pause holds or
cuts, in the device, in the agent or before the size shows, waits as for the agent until the guest runs
([ADR-0046](adr/0046-hypervisor-disk-io.md)); logs each step's time
([ADR-0044](adr/0044-display-follows-the-window.md))


### `PortForwarding` (actor)

Runs in: each worker

Does: a machine's forwards: listens on 127.0.0.1 and ::1 from the engine's start, retries a port in use while
the machine runs, closes a removed forward's sockets before it answers, drops peers off the Mac's loopback,
carries each TCP connection and UDP peer through a tunnel of the guest agent within 24 slots, 4 opens and 4
sends or closes in flight, sends again across a silent agent, resets what the agent no longer holds, records
refusals at most once a forward in 30 seconds, and opens ssh's stream to a guest's port
([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md))


### `VirtualMachineRunner` (actor)

Runs in: each worker

Does: checks in; builds and starts the machine; turns its events into state reports; rejoins a restarted
supervisor from its check-in, reports a state that changed during the rejoin again, and makes or moves the
machine on a new shared network; reports a stop of its own that Virtualization.framework ends as a failure as
that stop ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); serves `MachineControl`; installs macOS
when the spec carries a restore image, reporting progress; keeps the connection to the guest agent, opening it
again when it closes, and sets the guest's clock at the agent's first answer of every run and after a restart
of the guest ([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)), after a restore and after a pause, off
its event loop and again on a heartbeat when the agent does not answer; reports `paused` with the reason while
the machine holds its guest, again to a rejoined supervisor, and meanwhile refuses input, pastes, display
waits and sizes, snapshots, new guest requests, drops and copies of dragged files, also those that waited for
the input turn, gives a drag off the window no files, drops the window's input but its releases, a button's
where the pointer was, holds the window's size and the size shown for the guest's return, and tells
`ClipboardSync` and `DisplayResizing` before osmatesd ([ADR-0046](adr/0046-hypervisor-disk-io.md)); while the
host holds it, for room or the TPM, also refuses waits for the agent and a start sent again that would run a
new program, which wait through the person's pause and a snapshot's hold
([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md) point 2); replaces an agent of another build with
the app's before it serves, sends an update again that a restart of the guest cut short, and refuses one it
could not replace ([ADR-0040](adr/0040-guest-agent-updates-itself.md)); has the guest flush its disks before a
snapshot, with memory too, for 2 seconds at most ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md) point
22), and refuses a save of memory, a snapshot's or a suspend's, before it starts when Virtualization.framework
would not load it, a Linux guest's whose USB controller has no driver
([ADR-0079](adr/0079-snapshots-and-machine-settings.md) point 13); pastes through the guest's clipboard, also
the person's paste, in one input turn; sends the person's pointer on an engine machine's window in input
turns, as any caller's; books the keys and buttons callers' actions leave down by caller, the person's on the
engine as the window's, lets go of what only a caller holds when `osmatesd` says its session ended, and of
every caller's but the window's when the machine pauses, when an agent's lease stops driving it and when its
session with osmatesd ends ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md),
[ADR-0074](adr/0074-input-lifetime-and-background-windows.md)); answers `osmatesd`'s request to show the
window once the window has the person's attention; checks input against what the display shows; owns
`DisplayResizing`, which window requests, `vm resize`, the agent and sign-ins feed, and records the sizes the
guest shows that the machine's rule takes while a user is signed in; keeps the machine's `ClipboardSync` and
serves the guest's clipboard to `osmatesd` in chunks, withholding what came from the Mac or is concealed;
applies setting changes one at a time; opens the machine's shares before it starts and changes them while it
runs, a share it cannot open left out at start and refused later; drops files the person dragged onto the
window, a share's that folders lead to by its path and others copied in, and takes the files of a drag the
person carries off it, a share's as the Mac's own and others copied once dropped, holding the input turn
([ADR-0043](adr/0043-shared-folders.md)); watches the guest and reports what its screen shows; shuts the
machine down once, one still starting, restoring or taking a snapshot once the guest can be asked, through the
guest agent's `power/off` or the power button when the agent cannot, turns it off after 30 seconds or at once
when the host holds it, saying why, and reports nothing but the shutdown once it starts
([ADR-0049](adr/0049-shut-down-through-the-guest-agent.md)); pauses and resumes for the person, refusing to
lift the host's hold, and lifts the person's pause before a shutdown, also one still being applied, within the
shutdown's grace, takes a person-paused machine's snapshot without the guest's flush, one at a time with
pauses and resumes, asks the guest to shut down for the window with the power button and without forcing it,
stops it at once for Force Stop, streams `MachineReport`s to the window, and lets the machine go once it
stopped ([ADR-0048](adr/0048-the-machine-window.md)); reports `stopping` before `stopped` for every stop
someone asked for, a Shut Down from the window that the guest answers and the worker's termination among them,
the termination's after its stop, which never waits for osmatesd, and reports a restart loop's cut as `failed`
alone ([ADR-0072](adr/0072-guest-side-faults.md)); during a snapshot sends no heartbeat, says so after a
second, and has a shutdown wait for it, up to 2 minutes, before the guest's grace, and after a running
machine's snapshot sets the guest's clock ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); keeps
an accessibility epoch, renewed with each connection to the agent, reads a tree again once when it was read at
another display size, keeps the machine's last 8 element reads in `AccessibilityReads`, until 10 minutes pass
without an element request, a new epoch or a display of another size, and makes each read in its mode or as
the changes since one ([ADR-0142](adr/0142-bounded-accessibility-reads-and-incremental-updates.md)), runs an
action after the input already queued but outside the input turn, and logs each request's counts and times,
never a value ([ADR-0058](adr/0058-windows-accessibility-tree.md)); does not turn off at the grace a Windows
on the engine that took `power/off` or shows its update work, but waits while it writes to its disks or its
percent moves, up to 2 hours, cuts it after 10 minutes of neither, never while the host holds it, reports the
wait, gives a late or answering agent `power/off` at most once a minute, and presses again with a new grace
once a pressed Windows' update screen is gone; powers the machine off for a forced stop and for the worker's
termination, saying why; turns a Windows display on with the pointer before each press; reads each restart's
last frame of a Windows machine with Vision, records the restart and the stop code, and turns the machine off
as `failed` after 5 quick restarts in a row ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); for an
installation holds the staging bundle's lock before it builds the machine, keeps the installation of its first
assignment, rejoins from its check-in on, also while a macOS installer runs, and ends the installation when
osmatesd refuses its rejoin or none takes it back within 60 seconds, then reports only to its window, and does
not wait after a restart loop for a late read of the stop code; for the same power-off from osmatesd also ends
a macOS installation, never starts a machine powered off before its start, and stops one powered off while it
starts once it has started ([ADR-0063](adr/0063-creation-workers-end-with-creation.md)); sets a Windows
machine's real-time clock on the engine to the offset from UTC its agent reports, within 14 hours, at the
agent's first answer, on each heartbeat and before each `power/off` of a stop, within the wait for its answer
([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)); refuses a snapshot with memory when the volume's
space for important use is under the machine's memory and 1 GiB, and restores a machine from a saved state's
folder ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)), reporting the machine stopped with the reason
when the state does not load, for osmatesd to start its disk in a new worker
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)); gives its machine's activity, none while it is
paused ([ADR-0076](adr/0076-processors-caches-and-activity.md)); keeps one heartbeat outstanding, hears every
message the agent sends, keeps how quiet the guest is (`GuestQuiet`: the agent's last answer and the guest's
last disk write, without the host's holds), sends requests about a program only to an agent that answers and
otherwise says what the guest does within 10 seconds, starts programs under the host's ids, never twice, says
why the agent no longer holds a program, forgets one nobody asked about for 70 minutes, and answers a wait for
the agent within 30 seconds ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)); the agent's lease
the window shows, refuses an agent's input once the person used the window and stops the rest of its batch,
tells osmatesd once per pause, answers a lease's start with the person's input of the last 30 seconds, and
rejoins with the lease ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); starts that lease
paused; runs an agent's input as a task in its input turn, which a change away from the agent driving cancels
at once, then lets go of everything the machine holds through `releaseHeldInput` while the call keeps the
turn, reports a touch, and only then tells the window, the call failing with the stop's error; waits before
each pointer action of an agent for the window's pointer through `AgentPointerPresenter`, at most a second an
action and 3 seconds in any 30; and follows whether the window of a run's clone kept for the person shows,
tells osmatesd once nobody sees it, and hands a restarted osmatesd that it is kept
([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)); reports a network the host could not give
with the firewall's state and the Mac's route, ends the worker with a machine still starting, and checks the
guest's network, name service and clock once the agent answers, again after a move, a resume, a restore or a
lost attachment and every 30 s while it is not connected
([ADR-0078](adr/0078-network-start-and-readiness.md)); runs `MacOSSetUp` for a macOS creation's set-up boot
once its machine runs, with Vision readied, input as any caller's, the root agent through its own connect step
and the machine's power button, the fallback of the agent's `power/off`, outside its shutdown, reports the
set-up's steps with its pid and keeps the last in its installation for a rejoin, and turns the machine off as
`failed` with the set-up's reason when it fails ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md));
owns the machine's `PortForwarding`, started once the engine runs and stopped with the machine, binds a
forward before its change is recorded, gives its tunnels the agent within 10 seconds of the guest's running
time, and makes ssh's socket pairs ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); sets the
shares before a start or a restore, has the agent mount each new set, keeping a mount in use whose root lists
it, and mount again on `remountShares`, and runs `ShareEventReplay` over them
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); shuts a machine paused before its volume
filled, also during its shutdown, down on the room it kept, for the grace or the window's notice, and cuts it
once that runs out; records the guest kernel's panics, oopses and disk errors, and turns a machine whose
kernel panicked and stays down, or stops by itself after a panic, off as `failed` with the panic
([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)); asks the agent to grow the guest's system volume
once it answers and again after a sign-in while the guest says not yet, one call at a time, off its event
loop, and reports what the check made of the answer
([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); suspends the machine: the room for its
memory, the agent's flush within 5 seconds, the engine's save into the staged folder and the commit, and
reports `suspended`, never `stopped`, or lets a machine whose save failed run on; stops for osmatesd as a quit
stopped before; a stop during a suspend waits for it; refuses to boot over a suspension; resumes from one,
taking it away once the memory is read, and records the resume with when the memory was saved and the GIC's
way back ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); quits the way its worker says: the person's
Suspend, which keeps a machine whose save fails, Shut Down, or macOS's suspend that shuts down a machine that
cannot, each joining what is under way, and says why a machine cannot suspend now as a `SuspendRefusal`
([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)); `RunnerVideo`: one recording's video a session, held
unless `ControlState` names that session's lease unpaused, ended before the machine's stop is reported, before
a rejoin and on a volume without room ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point
13); `RunnerHostSleep`: holds the machine for the Mac's sleep and reports the pause before macOS is answered,
lets it go at the full wake, sets the guest's clock after every wake, and holds the keep-awake assertion;
`RunnerNetworkJoin.swift`: joins the guest's network again once when it did not come back after a wake, and after an
attachment the framework dropped, in one task with the move after a restart of `osmatesd`; a stop waits
through the sleep ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)); `RunnerWindowsDrivers.swift`: installs
the app's Windows driver set at the agent's hand-out, after the clock and before `agentConnected` and the
agent serving, every tool by its full path as LocalSystem from files read back by digest, once a run and once
more after a restart that cut it; `RunnerDisplayFallBack.swift`: records the engine's report of the firmware
framebuffer as a fall back once a heartbeat sent after it is answered, never while it stops the machine or a
pass runs, and the GPU's return, and a login screen on the firmware framebuffer as a driver that did not
start; a run on the basic display has no `DisplayResizing`
([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md))


### `HostSleepFollower` (actor)

Runs in: each worker

Does: answers the Mac's sleep once its machine is held and `osmatesd` has the pause, or after 5 seconds, and
lets the machine go at the full wake, never waiting for the report
([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md))


### `MacOSSetUp`

Runs in: each worker of a macOS creation's set-up boot

Does: at the English first login, opens Terminal through Finder's Go menu, each key once the menu bar shows
its app, types the one fixed command that runs the set-up agent, installs `OSMates Agent.pkg` through it with
`sudo -S` and the password over vsock, waits for the root agent, quits Terminal, ending it through the agent
as the account unless the menu bar is read to leave it after cmd+q, closes Finder's Utilities window and reads
that it is gone, then runs its guest steps, the locale's `locale/set` among them, with the agent the runner
holds then ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)), gives Finder 20 seconds to save
its windows, has the disks flushed and shuts macOS down through the agent's `power/off`, both through the
agent the runner holds at that moment, pressing the power button only when that fails, within 15 minutes that
leave out the machine's holds, which it waits out without input or screen reads, and fails naming what it
waited for and what the screen showed then ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md))


The app, the CLI and the MCP tools have no use cases of their own. `GuestFileTransfer.swift` gives them whole files over
the service's chunk operations, `GuestClipboardTransfer.swift` whole parts of a guest's clipboard through `ChunkPipeline`,
`GuestRequests.swift` typed calls over its one guest request, and `ElementActing.swift`'s `actAndVerify` an element action with
its `ElementActionOutcome`, from the effect the agent reads back or else a change of the screen
([ADR-0058](adr/0058-windows-accessibility-tree.md)). Each CLI command, MCP tool call and XPC request maps to
`VirtualMachineService` and `JobService` operations. An MCP tool checks its arguments before the first operation
that asks the person, starts a job, waits, reads the screen or the guest's controls, or acts
([ADR-0036](adr/0036-mcp-surface.md) point 7).

</details>

## Composition roots

<details>
<summary>Read the composition roots reference</summary>

### `OSMatesDaemon/main.swift`

Wires: the library's leftovers and trash, taken up before the supervisor resumes
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); `FileEgressLog` in `Egress`, whose logs the
supervisor purges each day ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)); the host's
capacity, with Virtualization.framework's allowed ranges; `FileMachineStore` (with the guest agents that
`GuestAgents.json` names in the app's resources, the Windows drivers and WinFsp in `WindowsDrivers`, and
OSMates' ssh_config), `ImageCache`, `RestoreImages` with `osmatesd` itself, which answers
`--latest-restore-image` before anything else ([ADR-0068](adr/0068-restore-image-lookup-process.md)),
`KeychainSecretStore`, `SystemHostNetwork`, the CLI beside `osmatesd` as ssh's ProxyCommand,
`SSHUserConfiguration` and the Mac's name into `MachineLibrary`, which writes the ssh_config at start
([ADR-0056](adr/0056-ssh.md)); `FileBundleLock` into `MachineLibrary`
([ADR-0063](adr/0063-creation-workers-end-with-creation.md)); the library, `VmnetNetworkProvider`,
`WorkspaceWorkerLauncher`, `SystemProcessMonitor` and the same `SystemHostNetwork`, for a network problem's
firewall and route ([ADR-0078](adr/0078-network-start-and-readiness.md)), into `VirtualMachineSupervisor`; the
supervisor, `FileJobOutputStore` and `HostFiles` into `JobQueue`, which resumes recorded downloads at start;
the supervisor and the library into `AutomaticSnapshots`, which runs from start
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)); `FilePermissionStore`, `SystemCodeIdentity`,
`SystemProcessMonitor`, `WorkspaceAppPresenter` and `HostFiles` into `AgentAccess`, which the supervisor
takes; all exposed through `DaemonListener`'s three listeners, the person's through the supervisor, the queue
and `PersonAccess`, and each agent's session through an `AgentGate`
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); `DaemonListener` gives each client's session
its caller and tells the supervisor, as `ClientSessions`, when the session ended
([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)); `SystemGit`, `HostFiles` and OSMates' folder
of diffs in Application Support into the supervisor's `WorkspaceSync`, and the Mac user's ID into the library
for new Linux machines ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md));
`FileSuspensionStore` into the supervisor for the suspensions of machines from spec files
([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); `DefaultsHostSystemHistory` into the supervisor, and
`SystemHostFacts.system` as the library's `hostBuild`; its `daemon` logger into the library, for a refused
hardware model ([ADR-0132](adr/0132-macos-hardware-compatibility-and-icloud-identity.md)); in a Debug build
only, the room a start, a clone and a snapshot keep from osmatesd's defaults key `TestRoomToRun` into the
library for tests ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md));
`VZLinuxRosettaDirectoryShare.availability`, read at each start of a machine with Rosetta, into the
supervisor, which in a Debug build only the defaults key `TestRosettaAvailability` answers instead
([ADR-0134](adr/0134-optional-rosetta-for-linux-programs.md)); `AppSignature` for its build and the app at its
launch path into an `UpdateGate`, which the library, the supervisor, the queue and `AutomaticSnapshots` take
and which names what the supervisor and the queue run, and into `HostUpdate`, with `WorkspaceAppPresenter`,
which `DaemonListener` serves to the bootstrap's requests and which brings back the marked machines after the
supervisor resumes; a daemon whose bundle was replaced before it started resumes nothing
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); its build into `MachineLibrary` too, which
each machine records ([ADR-0094](adr/0094-snapshots-before-machine-version-changes.md)); `FileAuditStore`,
`SystemLogAuditHeads`, `AuditTrail`, which the supervisor, `JobQueue` and the listener record to, and
`AuditReader` for the trail's requests; `TerminationSignal` and the exits of a restart and an update close the
trail first; the library protects `~/Library/Application Support/OSMates` and `~/Library/Caches/OSMates`
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); `SessionRecorder` over `FileRecordingStore`
with the supervisor as its source and the trail as its recorder, given to the supervisor once both exist, to
`JobQueue` and to the listener with `RecordingReader`; it starts once the trail opens, and the exits close
every recording before the trail ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md));
`ProcessLog.text` as `DaemonListener`'s `daemonLog`
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)); `Notices` over a
`SupervisorNoticeSource` (in Debug, with the free space a `TestLibraryFree` default gives) and
`WorkspaceAppPresenter` as its `NoticePresenter`, given to the supervisor as its event sink and to the
listener, which logs each change under the category `notices`; it runs once a daemon whose bundle was not
replaced starts ([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); its start's date, which
the supervisor and the store's leftovers take; `DefaultsLibrarySettings` into `MachineLibrary`, whose backup
setting it applies at start, before the leftovers
([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)); with `--login`, before anything else
is composed, `LoginJob` over `SystemLoginSessions`, `FileMachineStore` and `DaemonConnection.login`, and
otherwise `LoginStarts` over the supervisor, the library, the host's capacity and the gate, after the task of
its start, which `DaemonListener`'s fourth listener serves to the login job
([ADR-0123](adr/0123-machine-start-at-login.md) point 6); `RemoteSessions` over `FileRemoteStore`,
`AgentAccess` and `XPCRemoteHelperLauncher`, which ends a remote session's leases through the supervisor and
learns the remote holders a restarted `osmatesd` found, into the listener's `Remote`
([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md))


### `OSMatesWorker/WorkerAppDelegate.swift`

Wires: `XPCWorkerCoordinator`, and an `EngineRouter` over `VirtualizationEngine` (with `NetworkBinder`, which
holds the machine's `EgressFilter` on `SystemNameResolver`, started blocked until the runner applies the
spec's policy, and a `HostAddressMonitor` whose read each filtered link waits for and whose changes the filter
follows until the run ends ([ADR-0153](adr/0153-guest-isolation-from-host-loopback.md)), and the runner's
`FileEgressLog` ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)), the machine's window to show
the display, and `GuestAgentClient` for the guest agent's port, with the machine's paused time) and
`HypervisorEngine` (whose framebuffer shows in the same window, with `GuestAgentClient` for its serial port,
`NetworkBinder`'s `VmnetInterface` for its network device's link, a `FUSEServer` per machine for its file
system, which keeps shares out of the protected folders the assignment carries, the window's drop of files and
drag of them off it, and `HostPowerSource` for its battery), both with one `APFSDiskImageCopier`
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)), one `FileConsoleLogs` and `DisplayVideo` for a
recording's video ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 13), and in a Debug
build the reserve's base from `TestVolumeReserve` and the probe's `TestAutomaticDiskCaching`
([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)), into `VirtualMachineRunner`, with
`SystemHostNetwork` for the guest's readiness and a network problem
([ADR-0078](adr/0078-network-start-and-readiness.md)), `FileBundleLock` for an installation
([ADR-0063](adr/0063-creation-workers-end-with-creation.md)), the app's agents from `GuestAgentPackages`,
`ProcessLog` for the worker's log, and `SystemPasteboard` and `HostFiles` for the clipboard; the connection's
interruptions into `rejoin()`; the open-file limit, raised to the system's for the file server
([ADR-0043](adr/0043-shared-folders.md)); a user-initiated, latency-critical activity while the machine runs,
which keeps App Nap off a worker whose window is hidden
([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)); the runner and an `XPCVirtualMachineService` on
the worker's own connection into `MachineWindowModel`, which `MachineWindowController` shows with the main
menu (Machine from the engine, filled as it opens, and I/O with the keyboard, pointer, Send Keys, Keyboard
Shortcuts, Clipboard, Sound, Disc and Network Access, so that no menu runs past one screen), the toolbar, the
Dock menu and `InputCapture`, which hands keys to Virtualization.framework's view through `PersonInput` and to
the engine's keyboard through the runner's input turns, with `SystemShortcuts` over `SymbolicHotKeys`
([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), and `StopPolicy` once the machine stops: the window
stays with Start, or the worker ends ([ADR-0048](adr/0048-the-machine-window.md)); the runner's reports, frame
count and `tileScreenshot` (nothing while it holds the guest) into `DockTileModel` through
`DockPresence.source`, which logs each read of the frame count and each look, and the model to `DockPresence`,
which shows it as the Dock tile ([ADR-0009](adr/0009-per-vm-dock-identity.md)); `VisionTextRecognizer` into
the runner; the window's side of `osmatesd`'s request to show it into the runner, and a window opened without
it released ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)); SIGTERM, through
`TerminationSignal`, into the runner's `terminate()` before the worker exits, at most 10 seconds later
([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)); an installation's window takes its origin from the
assignment and never stays ([ADR-0063](adr/0063-creation-workers-end-with-creation.md)); a machine started
without its window has it built and not shown ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md));
the Machine menu's Show Snapshots, Machine Settings… (⌥⌘,), Show Agent Activity, Show Recordings and Show in
Library, which open `AppLink`s with `NSWorkspace` in the OSMates.app the worker sits in
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)); `LoopbackListeners` and `SocketPairs.make` into the
runner for forwards and ssh's streams ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md));
`FUSEServer.checkFolder` into `VirtualizationEngine` for its shares, and `FSEventsFolderWatcher` with
`HostFiles` into the runner's `ShareEventReplay`
([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); the window's `AgentPointerOverlay` into the
runner, and while an agent drives `InputCapture`'s watching through `SharedControl` and the router, with a
`WatchCover` over Virtualization.framework's view and the Mac's pointer over the engine's
([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)); `FileSuspensionStore` and the Mac's build
into the runner, the Machine and Dock menus' Suspend, and `disableRelaunchOnLogin` at launch
([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); the person's Quit, answered at once, into the
question, a sheet on the window or an app-modal alert without one, or the setting's action through the
runner's `quit(_:)`, with `QuitPreference` on the bundle identifier of the OSMates.app the worker sits in,
which keeps the person's choice only once the machine ended its way, and `QuitEvent` for macOS's quit, which
never asks and is refused while a stop waits for Windows
([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md),
[ADR-0091](adr/0091-quitting-a-machine-asks-first.md)); the worker bundle's `releaseStage` into About OSMates,
the library's panel without credits ([ADR-0092](adr/0092-publishing-docs-with-each-release.md));
`AppSignature` for the worker's build, which tags its connection and its runner, `XPCWorkerCoordinator` as the
runner's `ForeignWorkerLink` too, a worker that quits when its bundle was replaced before it has a machine,
the engine's revision from the app's Info.plist into `HypervisorEngine`, and the subtitle of a machine in a
worker of an earlier build ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md));
`ActivityIdleSleepPrevention` and `PathMonitorInternetPath` into the runner, and a `HostSleepFollower` over
`SystemSleepNotices`, with the `TestHostSleep` default in Debug builds, from before the check-in
([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)); `SystemProcessMemory` into the runner, and in Debug
builds the machine's allowance from the `TestMemoryAllowance` default, keyed by machine and read at each read
([ADR-0149](adr/0149-worker-memory-budget-and-notifications.md))


### `OSMates/OSMatesApp.swift`

Wires: the app's `DaemonConnection` and `XPCVirtualMachineService` for its ports into `LibraryModel`,
`ApprovalModel` with `ApprovalNotifier`'s notifications and the URL scheme
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)), and with the paired Macs' `RemoteMacsModel`
into `AgentQuestions` for the Agent Question `Window`, unique, never restored or opened at launch, sized for
nine scopes and three folders, which a question's link, the notification, the menu bar extra and Answer… open,
which prefers question links while it is open, and which opens itself for a question that comes while OSMates
is active ([ADR-0155](adr/0155-library-window-and-shared-engine.md) point 11); `LibraryNavigation` over the
library's model, and the models of the library's Agents destinations, with an `AgentAppsSetup` over
`ClientRegistrar` and `ClientListing` with the CLI in the app's `Helpers` (in Debug, the home `TestClientHome`
names), `RecordingExportWriter` over `HostFiles` for Export…, the `Settings` scene's environment with the
app's `AgentAppsModel` for Settings > Agents and its `PairingModel` and `NearbyMacsModel` for Settings >
Remote's two pairing sheets, and the temporary folders of Quick Look's copies of recordings' and snapshots'
screens emptied at launch ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md) point 10), with the connection's interruptions, which
builds the creator's model with them; an `SSHSetup` over `SSHConfigEditor`, `TerminalScript`, `VSCode` and
`SSHDialer`'s networks, with the CLI in the app's `Helpers` ([ADR-0056](adr/0056-ssh.md));
`LaunchAgentRegistration` for osmatesd's LaunchAgent, which records the build that registered it, and one each
for the login job and Remote's helper, which record none, into `ServiceRegistration`, which the Machine
Settings window's `MachineSettingsModel` reads for Start at Login
([ADR-0123](adr/0123-machine-start-at-login.md) point 13), and which with the library's model,
`WelcomePreference` of the app's defaults, the account name, `~/.ssh`'s public keys and Sparkle's setting
makes the `WelcomeModel` of the library's welcome sheet
([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)); the library `Window`, titled Library with
⌘0, its commands, `SidebarCommands`, `InspectorCommands` and `Settings`
([ADR-0047](adr/0047-library-window-and-machine-creator.md),
[ADR-0155](adr/0155-library-window-and-shared-engine.md)); the `MenuBarExtra` scene, bound to
`MenuBarPreference`'s default and never inserted at a command's launch, whose `MenuBarHost` gives
`MenuBarMenu` the library's model, the questions and the update, and opens the Agent Question window at a
question, `LibraryModel.AppActivation` over `NSApp` and `WorkerActivation`, and `AppLifetime`, which the app
delegate starts once a launch with windows finishes and which follows osmatesd, questions, activations and the
update for the app's life; the delegate keeps the app open after the library closes while the extra is on
([ADR-0111](adr/0111-running-machines-in-menu-bar.md)); the connection's ports into each machine's Settings
`WindowGroup`, which matches no external event and has no New Window, and the library's Snapshots view, and
the library window, which takes every `osmates://` link
([ADR-0079](adr/0079-snapshots-and-machine-settings.md)) and every file opened with the app
([ADR-0122](adr/0122-file-opening-selects-machine-creator.md)); the `SoftwareUpdater` over
`StandardSparkleUpdater`, Sparkle's `SPUUpdater` with its standard user driver as
`SPUStandardUpdaterController` makes them, and its delegate, which the app delegate starts once a launch with
windows finishes, with a beta's token in `OSMates-Beta-Token`, and never in a build without `SUPublicEDKey`
and `SUFeedURL`, into Check for Updates…, the Updates pane
([ADR-0083](adr/0083-notarized-releases-and-sparkle-updates.md)) and the welcome's switch, Sparkle's delegate
never asking ([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)); `AppNotifications`, the
notification center's one delegate, with its fixed categories, the update's problems in one of their own
without Finish Update…, `NotificationAuthorization`, the one request for permission of a launch,
`NotificationRequests`, through which every request goes and whose refusals are logged, `ApprovalNotifier`,
whose Don't Allow that fails opens the question with why, `WorkspaceNotifications`, whose Show in Finder shows
a diff's patch ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)), and `NoticeNotifications`,
which posts, skips and withdraws `NoticeModel`'s notices and performs their responses through the library's
model; `NoticeModel` and `ApprovalModel` run from the app's start, but in a launch that registers, unregisters
or finishes an update, and a Debug app replays `TestNoticeFixture` in place of `osmatesd` and writes
`TestNoticeLog` ([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)); the Help menu's OSMates
Help, Welcome to OSMates ([ADR-0106](adr/0106-first-launch-setup-and-machine-creation.md)), Known Issues and
Acknowledgments, whose single `Window`, which the Window menu lists too, shows `AcknowledgmentsView` over the
bundle's `Resources/Acknowledgments` through `AcknowledgmentsModel`
([ADR-0087](adr/0087-open-source-notices-and-sbom.md)); the bundle's `releaseStage` into About OSMates
([ADR-0092](adr/0092-publishing-docs-with-each-release.md)); `AppSignature`, the three
`LaunchAgentRegistration`s as `LaunchAgentControl`, `FileBundleLock` and `XPCUpdateService` into
`UpdateTransition` and `UpdateModel`, which the library's sheet, its pending view and `UpdateNotifications`
show; `--finish-update`, which runs the transition without a window and without the updater, and `Relaunch`
([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md)); a `DiagnosticsCollector` over the same
service, `SystemLog`, `FileDiagnosticReports` (in Debug, the folder `OSMATES_TEST_DIAGNOSTIC_REPORTS` names),
`SystemHostFacts` and the app's `AppFacts`, for the `DiagnosticsModel` of Help > Collect Diagnostics…, which
writes with `DiagnosticsFiles.replace` ([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md));
`CommandLineModel` over `CommandLineFactory`'s `CommandLineLinker` and `ShellPathEditor` with the person's
home, or `-TestClientHome`'s in a Debug UI test, and `UpdateModel`'s situation, for Settings > Command Line,
and its repair of a link whose app moved after the launch's first update check
([ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md)); the `Reporter` over `FileReportOutbox`,
`URLSessionReportTransport` or, in Debug, TestReports' `FolderReportTransport`, `FileDiagnosticReports`,
`SystemHostFacts`, the service's library and trail, `MetricKitHangs` and `DefaultsReportSwitches`, run only
when the launch is not a command's, and `ReportsModel` into the library and Settings
([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)); on a beta build only, a `BetaAccount`
over `URLSessionBetaService`, `SystemWebAuthentication` and `KeychainSecretStore(service:
"com.osmates.OSMates.beta")`, or in a Debug app the folder `-TestBetaFolder` names (`TestBeta`), into
`BetaModel` with the `SoftwareUpdater`, for Settings > Updates and the welcome; the library's handler drops
`osmates://beta/linked`, the web session's callback
([ADR-0154](adr/0154-beta-updates-and-release-announcements.md))


### `OSMatesCLI/OSMatesCommand.swift`

Wires: `XPCVirtualMachineService` on the command line's connection for every command; `main`, which parses,
then runs the command and maps whatever else it throws to one `CommandLineFailure`, as the error object with
`--json` for a `JSONCommand`, while help and ArgumentParser's own exits keep its page and status; `osmates
api-reference`, hidden, which prints `APIDocument` from the commands' `JSONCommand` and `CommandExitStatuses`
conformances, with each output's schema from `TypeSchema` and the tools' from `ToolOutputs`, without
`osmatesd`; `JSONOutput<Output, Alternative>`, the one `--json` flag and the types a command prints with it,
`OutputOptions<Output>` for one ([ADR-0130](adr/0130-api-versioning-and-published-json-schemas.md)); `osmates
mcp` opens each session as an agent's, with its process, its profile and the name the client gave, and puts
the service, the profile, `VisionTextRecognizer` and `HandedFiles.open` behind `VirtualMachineToolbox` and
`MCPServer` on stdio ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)); `osmates agent`
(`AgentCommand.swift`, `AgentScreenCommands.swift`), a command per computer-use tool, `call`, `tools` and
`guide`, which opens its connection with a command hello and runs one tool through `AgentToolRun` with the
image folder under the user database's home, cancels on SIGINT, SIGTERM and SIGHUP and exits with the status
its outcome gives; `AgentToolCommand`, which `osmates api-reference` gives each command's tool and output;
`osmates agents profile` ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)); `CommandBuild`, the
command's build from the app at its launch path, which tags every connection, exit status 75 when it meets an
`osmatesd` of another build, and `osmates status` with both builds and the plan; `osmates mcp`'s handoff,
which `execv`s the resolved `osmates` of the app whose build it checked, never a link, with
`OSMATES_MCP_HANDOFF` ([ADR-0093](adr/0093-daemon-updates-restore-running-machines.md),
[ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md)); `osmates audit show`, `machines` and
`verify`, which checks a kept copy's chain and its lines against the trail
([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)); `osmates recordings list`, `show` and
`export`, with `RecordingTrajectory` over the connection's `RecordingService` and `AuditService`, and
`RecordingExportWriter` over `HostFiles` ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md)); a
command that meets `osmatesd` of another build running from another copy names both copies and exits 1, or 125
from `vm exec` and `osmates run` ([ADR-0127](adr/0127-command-line-installation-and-homebrew-cask.md))


### `OSMatesCLI/DiagnosticsCommand.swift`

Wires: the app's `DiagnosticsCollector` and adapters on the command line's connection, for `osmates
diagnostics`, which writes with `DiagnosticsFiles.createNew`
([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md))


### `OSMatesCLI/MCPClientCommands.swift`

Wires: `ClientRegistrar` with the user's home and environment, for `osmates mcp install` and `uninstall`, and
in a `ClientListing` for `clients`


### `OSMatesCLI/SSHCommands.swift`

Wires: `osmates ssh`, which runs `/usr/bin/ssh` on OSMates' ssh_config after the endpoint; `osmates
ssh-proxy`, `SSHProxyRoute` behind ssh's ProxyCommand, which falls back to a stream through the guest agent
([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)); `osmates ssh-config` over `SSHConfigEditor`,
with the names the library listing carries ([ADR-0056](adr/0056-ssh.md))


### `OSMatesRemoteHelper/main.swift`

Wires: the helper's build from `AppSignature`, its wake listener on its own Mach service, its
`DaemonConnection` to `.remote` as `RemoteHelperService`, `XPCRemoteSessionOpener`, which opens each agent
session on an XPC session of its own, `MCPEndpoint` with the Local listener's rules and
`MCPEndpoint.sessionServer` with Vision's text recognizer, `NetworkClientActivity`, `RemoteHelper` over
`RemoteHTTPServer`, both given the endpoint as a `RemoteEndpoint`, and `TerminationSignal`, whose SIGTERM
drains ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)); This Network's `DeviceListener` with the
identity from `KeychainIdentities`, `DeviceHost`, `DeviceMCPSessions` and `DeviceDialer`, the dials' ends of
their socket pairs as `LineSocket`s, and a Debug build's second identity for its dials from
`OSMATES_REMOTE_TEST_*` defaults ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md))


### `OSMatesSBOMTool/SBOMCommand.swift`

Wires: `osmates-sbom`, a build tool no bundle or archive carries: `bundle`, which the build phase "Write
Acknowledgments" runs with the manifests, `Package.resolved`, `GuestAgents.json`, the agent's `cargo metadata`
and the toolchains' versions into `SBOMBuilder`, and `release`, which `scripts/build/sbom.sh` runs on a
release's disk image ([ADR-0087](adr/0087-open-source-notices-and-sbom.md))


Dependencies are passed through initialisers (Pure DI); there is no container.

</details>

## Repository layout

See [Repository layout](development/layout.md) for folders, project files and target metadata.
The [source map](#source-map) links the entry points for the processes above.

## Conventions

Follow [Code conventions](development/conventions.md) for implementation rules and
[Writing docs](development/docs.md) for guide and ADR changes.
Use [Testing](development/testing.md) and [Guest tests](development/guest-tests.md) to check a change.

## Known platform constraints (macOS 27.0)

<details>
<summary>Read the known platform constraints (macOS 27.0) reference</summary>

These platform limits shape the implementation. Tests and canaries in `OSMatesIntegrationTests` cover them,
except for vmnet's offloads, which the [vmnet offload diagnostic](../scripts/probes/s8/README.md) checks.

| Constraint | Consequence |
|---|---|
| On macOS 27.0.1, a running Virtualization.framework machine's read-write disk image refused other processes' `flock`, shared or exclusive, and a POSIX read lock, with EAGAIN; the framework documents no such lock, and `diskutil image info` fails while a file is locked | Listings and descriptions read sizes with `stat`, `getattrlist` and fts(3) only, and run no `diskutil`, `hdiutil` or DiskImageKit; they open no disk image but for the layout count `vm info` starts in a task of its own, which opens `disk.img` read-only, without a lock, only while no worker of any build holds the machine ([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md)) |
| On macOS 27.0.1, the setter of `NSURLIsExcludedFromBackupKey`, `CSBackupSetItemExcluded`, writes the attribute before it returns and again from a queue of the process; a folder switched on and off within milliseconds can show the first value again, for up to about 10 seconds | A bundle ends with the last setting while `osmatesd` outlives that second write; if `osmatesd` ends within it, a bundle switched just before can keep the earlier setting, with backups off until the next start, with them on until the next switch; `FileMachineStoreTests` read a folder switched back at each change of its attributes ([ADR-0124](adr/0124-machine-listing-storage-accounting-and-backups.md) point 6) |
| Swift has no call that checks one XPC message against a requirement, and `XPCSession` gives no process identifier of its peer | osmatesd takes each program on a Mach service of its own, and `osmates mcp` says its process, whose signature and start time osmatesd reads while it waits for the answer ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)) |
| A local event monitor sees only the events that go through `sendEvent(_:)`, and agents' input is given to the display's view or the engine's devices directly, past the monitor and hit testing | The window counts the person's clicks, scrolls and keys in the display to take control from an agent, and never an agent's; the cover over Virtualization.framework's view never stops an agent's input ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md), [ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)) |
| A tracking area's event recipient gets mouse moves by geometry, past views on top of it, and a view takes indirect touches only when its `allowedTouchTypes` says so | While an agent drives, the window's monitor drops moves and touches over the display, and on Virtualization.framework a clear cover that takes every hit-tested event, indirect touches included, keeps the rest from the framework's view ([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)) |
| Virtualization.framework does not document how its view shows the Mac's pointer over itself | While an agent drives, the cover's cursor rect shows the Mac's arrow; whether it wins over the view's own handling is checked on a guest ([ADR-0085](adr/0085-the-agents-pointer-and-taking-control.md)) |
| macOS's network sharing service can stop answering vmnet, whose calls then never return; on macOS 27.0 it does while nothing holds pf's reference, as with the firewall's stealth mode off, until the Mac restarts | Every vmnet call has a limit, later calls fail at once while one has not answered, and a machine fails with the host's problem and what to do ([ADR-0078](adr/0078-network-start-and-readiness.md)) |
| A Virtualization.framework machine still starting cannot be stopped, and the async form of its start cannot be cancelled | The start and a restore answer through their completion handlers with 15 s, and 15 s plus 15 s per GiB; a worker whose machine is past them ends with it ([ADR-0078](adr/0078-network-start-and-readiness.md)) |
| Virtualization.framework restores saved memory only into a configuration with the machine identifier it was saved with | A suspend of a machine whose spec has no identifier file keeps the identifier in its saved state, and the start that resumes it takes that one ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md) point 16) |
| Without root, the Mac's NAT for virtual machines does not translate a guest's traffic into a full-tunnel VPN's `utun` | The guest's readiness says `isolated` or `tunnelUnchecked` naming the tunnel; a spec file's shared network can name another external interface ([ADR-0078](adr/0078-network-start-and-readiness.md)) |
| A vmnet network ends with the process that created it, and VMs on it get no callback | When `osmatesd` restarts, machines on a shared network move to a new network: about 4 s offline and a new address |
| Linux's hid-generic puts the collections of one usage on an interface into one input device | The relative mouse is a USB device of its own, not a collection of the tablet, so it has an evdev node of its own ([ADR-0113](adr/0113-precise-scrolling-and-relative-pointer-capture.md)) |
| macOS acts on three- and four-finger swipes and on pinches, and no public API stops that for one window | No Windows Precision Touchpad: a trackpad's scrolls and pinches reach the guest as the wheel ([ADR-0113](adr/0113-precise-scrolling-and-relative-pointer-capture.md)) |
| vmnet takes and reports a subnet by the Mac's address on it, its second; by the network's address no interface starts | `VmnetNetwork` sets a spec's subnet by that address and reads one back masked; library machines take no subnet or reservation yet, and addresses come from the guest agent ([ADR-0148](adr/0148-named-host-only-and-shared-networks.md)) |
| A host-mode network's DHCP gives a guest no route off it, but a guest that routes through the Mac's address has its packets forwarded out the Mac's route without NAT while the Mac forwards IP | Host-only is not a filter: an allowlist or Blocked is the control for packets out ([ADR-0148](adr/0148-named-host-only-and-shared-networks.md)) |
| vmnet's port forwarding rules need the guest's address before its network exists, fail on interfaces started on a network (FB24895264) and go with the network's last interface (FB24895271); Virtualization.framework's NAT has none; Network framework cannot hold 127.0.0.1:P and [::1]:P in one process | Forwards are BSD sockets of the worker on 127.0.0.1 and ::1, whose connections go through tunnels of the guest agent ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)) |
| XNU takes IPv6 addressed to ::1 from any interface, and hands UDP to an IPv6 group the bridge holds to sockets bound to ::1, so a guest's frame can reach a socket on [::1] | The egress filter drops frames to the Mac's loopback and UDP to IPv6 multicast on every filtered run, in every mode ([ADR-0153](adr/0153-guest-isolation-from-host-loopback.md)); a direct run keeps macOS's behaviour, which `vm info` states, and a forward still drops peers off the Mac's loopback before they take a slot ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)) |
| `osmatesd` keeps its state in memory | Workers rejoin a restarted daemon, which adopts their machines |
| Once launchd has ended the installation service Virtualization.framework starts for a process, every later lookup of the newest restore image in that process fails | `osmatesd` looks it up in a process of its own each time ([ADR-0068](adr/0068-restore-image-lookup-process.md)) |
| Every worker instance shows the same name in the Dock | VMs are told apart by Dock icon and window title |
| Every worker instance has one bundle identifier, and an XCUIAutomation proxy acts on any instance of it | The machine window's UI tests run only while no other machine's worker runs ([ADR-0048](adr/0048-the-machine-window.md)) |
| XCTest stops a test at a failure while continueAfterFailure is off by running tearDown on the main thread and waiting for it, which async code on the main actor holds; `XCUIApplication.open(_:)` launches the app again | A UI test's continueAfterFailure is off only for a sync test's body; async code throws on a failed precondition; a file or link goes to the running app through NSWorkspace ([ADR-0047](adr/0047-library-window-and-machine-creator.md) point 16) |
| macOS 27's accessibility audit measures a grouped form's secondary text below the 4.5:1 contrast text needs, and reads a status item by its image's label | A form's values, descriptions and footers are in the text color, and the menu bar extra's image is labelled OSMates ([ADR-0047](adr/0047-library-window-and-machine-creator.md) point 16) |
| Local Network Privacy can block a process's connections to guest addresses ("Local network prohibited") | Host-to-guest control uses the guest agent over vsock rather than TCP to the guest's address ([ADR-0016](adr/0016-guest-agent.md)). Only the person's ssh connects, through `osmates ssh-proxy`, which counts against the app responsible for that ssh; the app and the CLI declare `NSLocalNetworkUsageDescription`, and a denial sends ssh through the guest agent at once ([ADR-0056](adr/0056-ssh.md), [ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)) |
| OpenSSH Server is a Windows feature that Windows Update supplies, and Setup and the first logon run without a network | Windows machines get SSH once the person adds OpenSSH Server; the errors give Microsoft's commands ([ADR-0056](adr/0056-ssh.md)) |
| Adding OpenSSH Server makes its firewall rule for the Private profile only, and Windows counts OSMates' network as Public | The errors' commands end with `Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any`, and a Windows guest that does not answer gets that command ([ADR-0056](adr/0056-ssh.md)) |
| Terminal asks before it opens an `ssh://` URL from another app, unless the host is in `~/.ssh/known_hosts` | Open in Terminal opens a `.command` file that runs `osmates ssh <name>` instead ([ADR-0056](adr/0056-ssh.md)) |
| Virtualization.framework has no public API for a display's pixels or for input | Screenshots come from the worker's own window through ScreenCaptureKit; input is AppKit events sent to the view, a technique kept under a canary: `IntegrationTests.DisplayControl` and the macOS suite's scroll step ([ADR-0011](adr/0011-display-capture-and-input.md), [ADR-0067](adr/0067-scrolls-follow-the-guests-pointing-device.md)) |
| The NAT gateway's DNS proxy does not answer when another process holds an IPv4 address on port 53, such as dnsmasq from Laravel Valet | The cloud-init seed adds the host's name servers to the guest's DNS ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)) |
| APFS keeps only large gaps between writes as holes, and fills smaller ones with zeros on disk | Unpacked images get holes punched wherever no data was written |
| Virtualization.framework does not tell when a display's frame changes | The worker counts frames from a ScreenCaptureKit stream of its own window while someone watches ([ADR-0035](adr/0035-frames-events-and-input.md)) |
| ScreenCaptureKit's stream of a window that is not on screen, never shown, closed or minimised, gives one suspended sample and then none, while a capture of it still works | The worker reads such a window by captures, 5 a second while someone watches ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)) |
| macOS draws no app window while its displays sleep, and may not while its screen is locked; it tells apps only of the sleep and of another session on the console | A Virtualization.framework machine's screenshots and screen checks then fail within 10 seconds with the reason, input goes unchecked, and the agent and exec work ([ADR-0071](adr/0071-guest-programs-outlive-a-silent-agent.md)) |
| Virtualization.framework does not document how its view shows a display of another aspect, what `sizeInPixels` reads after a request the guest ignores, or what the view does with a Command key-down passed to `keyDown(with:)` | The window letterboxes the view at the shown aspect, a size counts as shown only at the end of its reconfiguration, and the UI tests are the canary ([ADR-0048](adr/0048-the-machine-window.md)) |
| A local event monitor does not see the events of menu tracking and window drags | Keys typed while a menu is open go to the menu, not the guest ([ADR-0048](adr/0048-the-machine-window.md)); the guest lets go of the person's other keys and buttons when a menu starts tracking or the window starts to move, even one still held, and of a modifier released meanwhile at the window's next event or within half a second ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) |
| macOS keeps ⌘Space, Mission Control and, outside a full screen that hides the Dock, ⌘Tab unless an app trusted for Accessibility turns its hot keys off while it is frontmost | Windows and Linux machines' windows take them only once the person trusts the worker from I/O > Keyboard Shortcuts, which also lets the process running the engine's devices control the Mac's interface; a macOS guest's window on Virtualization.framework takes them through `capturesSystemKeys` ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) |
| Virtualization.framework's USB keyboard drops the Mac's JIS codes, Help and the context menu key, whatever keyboard type an event carries | Agents are refused those keys on Linux machines there; the engine's keyboard has them ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) |
| The framework's keyboard and pointing device reach the guest on paths of their own, and its pointing device has three buttons | Input pauses 50 ms when it moves between them; back and forward are refused on these machines |
| Windows 11 Notepad's spell checker loses keys and Shift when keys come faster than a person types, though Windows delivers them all, and Linux keeps 63 unread events for each reader of a keyboard | The keyboard changes once per key interval, 10 ms, on both engines, for agents and the person; the Windows suite turns Notepad's spell check off on its clone ([ADR-0066](adr/0066-keys-at-a-measured-pace.md)) |
| Any activation of an app makes its window key, by a click, ⌘Tab, Mission Control or macOS choosing the next app | A machine window opened in the background opens with the display area focused and drops keys until the person comes to it ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)) |
| Windows makes `WM_MOUSEMOVE` when a window retrieves its messages, also without input | The Windows suite's `keyboard-wake` takes the window's move before, between or after its keys, and low-level hooks must see the move once ([ADR-0074](adr/0074-input-lifetime-and-background-windows.md)) |
| macOS has no public way for a daemon to ask whether the screen is locked | A macOS guest's lock state is unknown; signing in at its lock screen needs the caller to say that it is one ([ADR-0034](adr/0034-signing-in.md)), which the sign-in action of a failure the agent answered for a locked screen does ([ADR-0104](adr/0104-shared-errors-and-recovery-actions.md)); only an element read answers `-32008` while loginwindow's window at the shielding level covers the display ([ADR-0081](adr/0081-macos-accessibility-tree.md)) |
| Windows reads its USB serial port 4 KiB at a time | The agent's channel in Windows carries about 90 MB/s each way ([ADR-0032](adr/0032-agent-protocol-2.md)) |
| Windows answers a refused SYN with a reset and still sends the SYN again for about 2 seconds | The agent connects to its own guest with no SYN sent again (`SIO_TCP_INITIAL_RTO`), so a closed port is refused at once: a tunnel's connect, and `network/check`'s to a loopback target, which readiness never names ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md), [ADR-0078](adr/0078-network-start-and-readiness.md)) |
| NTFS writes a file's data when Windows' cache gets to it, and a power cut loses what it has not written | During a disk's growth the agent flushes C: after each `reagentc` step before its journal moves on, since the next step can delete the other copy of WinRE's image ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md) point 6) |
| Windows keeps a job's processes in the job's session, and a handle cannot be inherited across sessions | A desktop program is created by a session helper the agent starts in the user's session ([ADR-0041](adr/0041-programs-on-the-users-desktop.md)) |
| At Windows' login screen there is no user token, the Winlogon desktop admits LocalSystem, and UI at the system integrity level is reachable only from SYSTEM on that desktop | The agent starts a LocalSystem helper in the console session on `winsta0\winlogon` to read LogonUI's focus, and a sign-in types once the password box has it ([ADR-0145](adr/0145-windows-login-waits-for-password-focus.md)) |
| macOS has no public API for the clock speed of a CPU core | An engine machine's SMBIOS speed is a number in its configuration; Windows shows a speed of its own, from Hypervisor.framework's cycle counter ([ADR-0096](adr/0096-machines-keep-their-processor-model.md)) |
| Hypervisor.framework sets MIDR_EL1 and the ID_AA64 registers, not CTR_EL0, CLIDR_EL1, CCSIDR_EL1, DCZID_EL0 or REVIDR_EL1 | A machine keeps its processor's name, maker and ID on any Mac, and sees the features and caches of the Mac it runs on ([ADR-0096](adr/0096-machines-keep-their-processor-model.md)) |
| Microsoft documents the layout of a thread and an account's default input language, not which one Windows' sign-in screen types with, and `ToUnicodeEx` without its flag 4 changes the dead key pending in a layout | The Windows agent's `keyboard/layout` reads the foreground window's layout on the desktop, the user's default on a locked session and, at the sign-in screen, LogonUI's through the login screen's helper on the Winlogon desktop, where its layouts are loaded, never loads a layout and calls `ToUnicodeEx` only with flag 4; text that needs a dead key and a base is pasted, and a machine installed with another keyboard than US types nothing where the guest cannot tell ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)) |
| No documented API or tool sets a macOS account's preferred languages or region; `VZMacGuestProvisioningOptions` sets no language, region, zone or layout; nothing of OSMates runs at the login window to read its layout | A macOS set-up writes AppleLanguages and AppleLocale with CFPreferences in the account's session, a grey area whose canary is the base's languages and region read back through `CFLocaleCopyPreferredLanguages` and `CFLocaleCopyCurrent` after a restart, and whose fallback is `languagesetup` alone; text and shortcuts at the login window of a machine set up with a layout other than U.S. or ABC are refused ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)) |
| macOS's SDK publishes no ICU call for Windows time zones, and Foundation's Windows locale codes call en_DE and en_VN both 0x0009 | A Windows machine's zone maps through CLDR's `windowsZones`, generated from `ThirdParty/cldr`, and its region formats come from [MS-LCID]'s table ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)) |
| Windows reads the real-time clock as local time and, on the engine, never writes it, and Windows PE and Setup's first start run in the zone of Microsoft's image, Pacific time for en-US, which no answer file setting reaches | A Windows machine's clock keeps local time in the zone its agent reports, in its bundle; files Setup writes before specialize's time zone step carry the difference ([ADR-0065](adr/0065-windows-clock-keeps-local-time.md)) |
| `viogpudo` does not change Windows' mode on a display event, and `viogpuap`, which does, reads the size through a driver-private escape | The guest agent sets the mode with `SetDisplayConfig` from the user's session helper ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `viogpudo` sizes its framebuffer memory once, when it starts, from BAR 0 and its largest mode, and refuses larger modes | The GPU's BAR 0 is 64 MiB, which holds any size of the engine's rule ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `viogpudo` takes a configuration change only by MSI-X | Without MSI-X a new size waits for the driver's next start ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| No documented Windows API sets one monitor's scale, and the per-monitor default comes from an unpublished formula | The scale is `Win8DpiScaling` and `LogPixels` in the user's settings, written on the user's desktop, which apply at the next sign-in ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `SetDisplayConfig` refuses a secure desktop such as the elevation prompt, and nobody's desktop shows at the login screen | A new size waits there for the user's desktop ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| macOS documents its battery's charge only in percent, without its capacity in energy or a cycle count | The guest's battery is normalized to 10,000 mWh with no cycle count ([ADR-0050](adr/0050-hypervisor-battery.md)) |
| Virtualization.framework has no API for a guest's battery or power source | Its Linux and macOS machines show no battery ([ADR-0050](adr/0050-hypervisor-battery.md)) |
| Microsoft's loaders do not start from EDK2's volume of a disc's UDF file system: `cdboot_noprompt.efi` and `cdboot.efi` return `Not Found`, Windows Boot Manager `Invalid Parameter`; the El Torito image of Microsoft's media is `cdboot.efi`, which waits for a key | The answer disc carries the media's boot files with `efisys_noprompt.bin` as its El Torito image, and the firmware boots it once through `BootNext`; the ISO stays as it is ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) |
| Attestation trusts an endorsement key certificate only from the TPM makers Microsoft lists, and Debian's EDK2 for Arm runs no physical presence request | The TPM has no such certificate, so Windows logs events 1040 and 1041 at each boot, and it cannot be cleared through PPI ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) |
| Windows takes a press of the power button while its power plan has the display off as a request to turn the display on, and does not shut down | `vm stop` asks the guest agent's `power/off` first; the press is the fallback, and a machine turned off after it says so ([ADR-0049](adr/0049-shut-down-through-the-guest-agent.md)). The window's Shut Down stays a press, since `power/off` closes apps without asking to save ([ADR-0048](adr/0048-the-machine-window.md)); input turns the display on before every press of a Windows machine, and the window says when Windows did not shut down ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)) |
| A macOS guest keeps running past 30 seconds after Virtualization.framework's `requestStop` | `vm stop` and a creation's set-up ask the guest agent's `power/off`, which answers before it runs `shutdown -h now`, since launchd ends the agent with the guest's other processes; the request is the fallback, and the window's Shut Down stays a request ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md), [ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)) |
| Windows applies a staged update in its shutdown, in one NTFS transaction, and at its next start; a power cut then can leave a boot set of two builds that stops at every start | A stop does not cut a Windows whose agent took the shutdown or that shows its update work while it makes progress; a forced stop warns; new machines fail over to Windows RE after a failed start, whose repair mounts the volume; 5 quick restarts in a row turn the machine off with the stop code ([ADR-0060](adr/0060-stops-wait-for-windows-servicing.md)) |
| A display the power plan turned off shows no new mode until it is on again | The session helper turns it on with `SetThreadExecutionState` before it sets a mode ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| A sign-out leaves LogonUI running in its session, with no user, for a moment after the console has moved on | The agent reports a login screen only for a session that still has the console and is not unlocked ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| Windows' StorNVMe sends no Doorbell Buffer Config, also when the controller offers it, and Hypervisor.framework's own work takes 39 to 46 percent of a vCPU's time under disk load | Every submission and completion queue head update of Windows traps, and NVMe's commands run off the vCPU that rang; Windows reads 4 KiB at random at 67,000 to 86,000 IOPS ([ADR-0046](adr/0046-hypervisor-disk-io.md)) |
| APFS gives the first file written after a clone its own data stream, in time that grows with its extents: 20 to 23 s for a Windows disk of 296,000 | The copy is written in the hold with the guest's clock stopped, or before its guest starts; a fragmented image makes holds longer until it is compacted ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)). The NVMe controller still rides out a stall with resets ([ADR-0052](adr/0052-nvme-resets-without-host-waits.md)) |
| Deleting an image whose blocks another shares takes APFS tens of seconds and can slow every file's `F_FULLFSYNC` | Deletes run in the background, one at a time, with throttled I/O ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)) |
| APFS takes 16 KiB for a 4 KiB write into a hole and fills 4 KiB holes again when the blocks beside them are rewritten; writes into a punched range fill the gaps under 16 MiB between them, by the rule of the gap row below ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)) | Scattered 4 KiB TRIMs can come back as allocated space, and what a disk takes climbs back faster than the guest writes into space it freed, until the guest trims that space again ([ADR-0075](adr/0075-disks-give-freed-blocks-back.md)) |
| ExFAT, FAT and HFS+ cannot punch holes: they do not set `VOL_CAP_INT_PUNCHHOLE`, and answer `F_PUNCHHOLE` with ENOTTY | Disks on them offer no TRIM and stay fully allocated; the engine reads the volume's capability with `fgetattrlist` when it opens a disk ([ADR-0075](adr/0075-disks-give-freed-blocks-back.md)) |
| No API puts a thread on a performance or an efficiency core; QoS decides which work runs first, and is likelier to get a performance core | The engine runs the guest's work at user-initiated QoS, ahead of the Mac's default-QoS work and behind its interface, with or without a window ([ADR-0070](adr/0070-engine-threads-use-user-initiated-qos.md)); the guest sees one cluster of identical cores with the caches of Hypervisor.framework's vCPU configuration, the efficiency cores' on an M4 Pro ([ADR-0076](adr/0076-processors-caches-and-activity.md)) |
| Apple documents no live energy figure for a process | An engine machine's power comes from `rusage_info_v6.ri_energy_nj`, a grey area with a canary and no watts as the fallback; it leaves out what WindowServer and the kernel do for the worker ([ADR-0076](adr/0076-processors-caches-and-activity.md)) |
| Virtualization.framework runs a machine in a process of its own, which no public API names | Its machines show no activity ([ADR-0076](adr/0076-processors-caches-and-activity.md)), and their memory budget is the worker's alone: the guest's memory and the framework's devices are not watched, and Activity Monitor lists them by the machine's name ([ADR-0149](adr/0149-worker-memory-budget-and-notifications.md)) |
| Virtualization.framework does not tell the host when a guest write fails, and virtio-blk answers a full host volume only with IOERR | A Virtualization.framework machine pauses at a reserve of room before its volume fills, and a start, a clone or a snapshot needs 6 GiB free first ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)) |
| APFS charges a cached overwrite of blocks a clone or snapshot shares to the volume's free space up to about 300 ms after the write | The reserve keeps a part for those overwrites, which `IntegrationTests.VolumeRoom` measures ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)) |
| Linux's hvc console spins with interrupts off until the host takes each write | The worker drains the virtio console's pipe into memory, and a thread of the log's own writes the file ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)) |
| A Linux guest with 4 KiB pages is reported to lose memory after raw disk reads when a disk is attached `automatic`, the framework's default, and the Mac pushes its memory out | Every disk is attached cached; `IntegrationTests.GuestMemory` probes it with an `automatic` control row ([ADR-0073](adr/0073-guest-disk-space-and-kernel-faults.md)) |
| `setiopolicy_np` refuses a thread's I/O policy on a GCD worker thread (EINVAL), and a thread's own I/O policy takes its QoS class away | The library's trash removes on a thread of its own, which sets `IOPOL_THROTTLE` once and runs at the default CPU priority ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)) |
| Once the data is written back, on a sync or by itself within about 30 s, APFS fills with zeros a gap under 16 MiB between writes, and a file's end under 16 MiB after its last write | A compaction punches each gap back into a hole once the unit after it is written, so the copy takes its data and about one gap at a time ([ADR-0053](adr/0053-disk-image-cloning-and-compaction.md)) |
| A frame written to a vmnet interface carries no segment size, and vmnet does not tell the segment size of the TCP frames it coalesces | The network device cuts the guest's large sends into frames of the MTU itself, and gives coalesced frames the largest segment size the MTU allows ([ADR-0042](adr/0042-virtio-net.md)) |
| vmnet's virtio header mode marks a coalesced frame as not segmented and sets `RSC_INFO`, which VIRTIO 1.3 forbids without `RSC_EXT` | The interface starts with checksum offload and TSO, and the device writes its own headers ([ADR-0042](adr/0042-virtio-net.md)) |
| No document says how privacy checks treat a file descriptor handed to another process | Clients hand `osmatesd` the installation file they opened; `IntegrationTests.Library.handsInstallationFilesWithoutAPrivacyRequest` checks that macOS asks neither `osmatesd` nor a worker, and the fallback is the path again ([ADR-0047](adr/0047-library-window-and-machine-creator.md)) |
| macOS asks the person before an app reads the general pasteboard, except in a paste the person makes, and lists an app in System Settings only after it has asked | A worker reads the Mac's pasteboard only inside Edit > Paste in its machine's window ([ADR-0045](adr/0045-clipboard.md)) |
| Windows keeps a clipboard per window station, and the agent runs in session 0's | The clipboard is served by a session helper in the user's session ([ADR-0045](adr/0045-clipboard.md)) |
| Windows denies the clipboard to the user's desktop while the screen is locked | The agent answers `-32008` naming the lock, and the clipboard waits for the user to unlock the screen ([ADR-0045](adr/0045-clipboard.md)) |
| `virtiofs.exe` lists directories with `READDIRPLUS` only and keeps every node it is given until it deletes the node's file, its service stops or the guest restarts | A listing gives node 0 to an entry the guest has no node of, but for a link; the file server bounds its nodes at 262144, drops those whose name went elsewhere first, and answers `ENFILE` past them ([ADR-0043](adr/0043-shared-folders.md)) |
| `virtiofs.exe` ends when its whole volume is flushed, which Windows does before it hibernates, also for Fast Startup at a shutdown | The first logon turns hibernation off and has Windows restart the service when it ends; `disk/flush` writes only volumes with extents on a disk ([ADR-0043](adr/0043-shared-folders.md)) |
| A drag in Windows is OLE's, which the source's process runs while it holds the pointer | A window of the session helper's own under the pointer reads the drag's files and ends it there ([ADR-0043](adr/0043-shared-folders.md)) |
| OLE brings a drag to another program's window only while a mouse button is down, and `DoDragDrop` begins only once its thread has a mouse message | The session helper presses the left button on a window of its own at the drop's point, leaves the press for `DoDragDrop` to begin with, and lets the button go once the window there takes the files ([ADR-0043](adr/0043-shared-folders.md)) |
| When another app takes a file promise, AppKit asks the promise's delegate for its queue on a queue of File Coordination's, though the SDK marks the method main actor | The display's view answers it, and the file's name, off the main actor ([ADR-0043](adr/0043-shared-folders.md)) |
| Hypervisor.framework has no register for the PMU | A restored guest finds its PMU counters started over ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) |
| A page that a process maps into a VM with `hv_vm_map` counts twice in its `phys_footprint` once both the process and the guest touched it, whether the memory is an anonymous `mmap` or a private mapping of a file ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md), [ADR-0097](adr/0097-guest-memory-counted-once.md)) | The engine's guest memory comes from `hv_vm_allocate`, whose pages count once ([ADR-0097](adr/0097-guest-memory-counted-once.md)) |
| Hypervisor.framework's vCPU configuration reports ID_AA64PFR0_EL1 without the GIC that a vCPU of the machine has | A restore checks the saved ID registers against a new vCPU's, not the configuration's ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) |
| `hv_gic_set_state` may refuse a GIC state that a macOS update made incompatible | A save keeps the GIC's registers too, which restore it then ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) |
| Hypervisor.framework's GIC data keeps the redistributors in the order their vCPUs were created | Each machine creates its vCPUs one at a time in index order, so a restore gives each redistributor back to its own vCPU ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) |
| Hypervisor.framework's GIC has one redistributor region, which holds a redistributor for every vCPU the framework supports (32 MiB on an M4 Pro, more than the 15.375 MiB the Arm virt layout has below its UART), and refuses its own GIC data at another base | The region starts at `0x0A00_0000` and ends at or below the TPM, the device tree and the MADT give all of it, a host whose region does not fit runs no machine, and a saved state with another region is refused ([ADR-0018](adr/0018-hypervisor-engine.md)) |
| EDK2 measures every blob the table loader allocates into PCR 1 | The VM generation's blob holds zeros, the same for every generation, and the engine writes the value where WRITE_POINTER says ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) |
| `NSWorkspace.extendPowerOff(by:)` does nothing, and an app macOS relaunches at login gets none of the arguments it was launched with | A worker answers a logout's quit later, once its machine is saved, and calls `disableRelaunchOnLogin` ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) |
| loginwindow aborts a logout or restart when a foreground app has not quit 45 seconds after it was asked | A suspend at a logout that takes longer cancels that logout once; the save finishes and the worker quits ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) |
| Only `AERegistry.h` documents a quit's reason, `kAEQuitReason`, which it calls a parameter, while a logout's quit is reported to carry it as an attribute; no notification says a logout was cancelled | The worker reads the reason as an attribute and else as a parameter, and takes a quit sent by loginwindow, by its `keySenderPIDAttr`, as macOS's too ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) |
| `UserDefaults(suiteName:)` reads another app's settings only while neither app is sandboxed | Workers read the Quit setting from the app's defaults by its bundle identifier; a sandbox would need an app group ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) |
| A run loop does not drain the main queue while it runs inside a main-queue block | A headless machine's question runs its modal alert from a run loop block, so the main actor keeps serving the machine's reports ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) |
| While a sheet or an app-modal window is open, AppKit refuses every quit without asking the delegate, unless the window's `preventsApplicationTerminationWhenModal` is false | The quit's question and its alerts set it to false, so that a logout's quit reaches the delegate, which closes the question and suspends the machine ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) |
| An inactive app's modal panel bounces its Dock icon until the app is activated and is not brought to the front; informational and warning alerts look the same | A headless worker's question stays behind the active app and bounces its icon; only a stop that cuts power has a different alert, the critical one ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) |
| `validateSaveRestoreSupport` refuses some Virtualization.framework configurations, whose save is then to be expected to fail | The worker reads it once the machine is made; such a machine does not offer Suspend, and a quit can only shut it down; a person's asks first unless Settings say Shut Down ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md), [ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) |
| A vmnet link does not outlive its worker, and a restored machine may be on another network | A restored machine's network device takes the new run's link down and up, so the guest takes an address ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)) |
| `hv_gic_reset` starts the GIC's distributor and redistributors over but leaves each vCPU's CPU interface, so an interrupt active at a reset keeps its priority there; EDK2 sets a binary point of 7, under which any such priority hides every interrupt of the firmware | A vCPU powering on writes back the ICC registers it was created with; without them the firmware stopped at its boot countdown, "Start boot option", with the vCPU spinning on WFI. The state probe's `reset` checks both ([ADR-0018](adr/0018-hypervisor-engine.md)) |
| `viofs` 0.1.302 locks a read's buffer, an address in `virtiofs.exe`, in the handler of a sequential queue, which KMDF can call from its completion DPC in another process | Reads of a share in Windows can fail with `ERROR_SWAPERROR`; the guest agent reads such a read again, three reads in all, and other programs' reads can still fail until virtio-win ships its fix ([ADR-0062](adr/0062-share-reads-that-viofs-fails.md)) |
| `virtiofs.exe` refuses a path longer than 259 bytes in UTF-8 from its drive's root | Deep trees and long names in a share cannot be opened in Windows ([ADR-0043](adr/0043-shared-folders.md)) |
| A firmlink gives a Mac folder two paths, and `F_GETPATH` the one through `/Users` | The worker compares a share's folder with the protected folders and the other shares by `F_GETPATH_NOFIRMLINK` ([ADR-0043](adr/0043-shared-folders.md)) |
| A medium-integrity program cannot reach an elevated program's UI without `uiAccess`, which needs a signed program in a protected folder; no program of the user's can read the secure desktop of a User Account Control prompt | A window elevated under the user's account is listed `denied` without its controls, and a tree while a prompt shows answers `-32008` naming the prompt ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| A client that may reach its own UI makes UI Automation's calls from a thread that owns no window, in the MTA; a provider can block past UI Automation's timeouts | The session helper reads the tree on a thread of its own, sets the timeouts to the time left, and ends itself when a call is stuck 2 seconds past its deadline ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| Windows draws a ghost of a hung window, a window of `dwm.exe` in front of it, and the GetWindow chain lists neither Start nor Search while they show | The hung window is listed `unresponsive`, its ghost as Windows draws it, and, while the foreground window is not in the chain, the roots take UI Automation's root children that the chain lacks ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| Only a person in the guest gives a process Accessibility: PPPC needs user-approved MDM, declarative privacy defaults need supervised enrollment, `tccutil` only resets, and the privacy database is behind SIP | A person allows OSMates Agent once per installed machine at macOS's request; clones, reinstalls and builds with the same signing keep it ([ADR-0081](adr/0081-macos-accessibility-tree.md)) |
| On macOS 27.2 a process keeps its first answer to `AXIsProcessTrusted()`, and macOS 27's System Settings lists the permission under Device Control and Data Access | The session helper learns of a grant from a new process of its code and ends for launchd to start the next; the host names the pane of the guest's version ([ADR-0081](adr/0081-macos-accessibility-tree.md)) |
| On macOS 27.2 System Settings' sidebar rows have no name and no text below them; each pane's name is on the one button below its row | An unnamed row whose children end without a text takes the name of its first named button or link within three levels; text below it still names it first ([ADR-0081](adr/0081-macos-accessibility-tree.md) point 9) |
| `shutdown -h now`, which the agent's `power/off` runs, ends a macOS session without a logout: the next login shows Finder's windows as Finder last saved them and the apps that ran a while | A new machine's set-up ends Terminal, reads that Finder's Utilities window closed and waits 20 seconds before `power/off` ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)) |
| A user's session bus admits only that user's uid, under dbus-daemon and dbus-broker, and gives the only address of the accessibility bus that also holds on Wayland | The Linux agent reads AT-SPI in a helper it starts as the user at seat0's screen, over a socket pair, never as root ([ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)) |
| Wayland gives no client its windows' positions, and GTK 4 gives positions within its own window where screen coordinates are asked for, on every display server | Elements on a Wayland desktop or in a GTK 4 app have no box, and a Wayland tree has no display of its own and takes the size the worker shows; a known issue says so ([ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)) |
| On macOS 27.2 `systemsetup -settimezone` can return before `/etc/localtime` is linked again, and without the link CoreFoundation's system zone is GMT | The agent reads the zone back every 250 ms for up to 10 seconds before a macOS set-up's locale step fails ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)) |
| logind makes a new session seat0's active one while it still opens, before the user's service manager has started | A Linux guest's session state names a user once the session is `active` and local, as a program on its desktop needs ([ADR-0136](adr/0136-debian-desktop-creation-with-xfce.md)) |
| ApplicationServices, where AX lives, is not a daemon-safe framework | The macOS agent's executable links only daemon-safe frameworks and loads AX and CoreGraphics with `dlopen` in its session helper ([ADR-0081](adr/0081-macos-accessibility-tree.md)) |
| `virtiofs.exe` reads FUSE error numbers as Microsoft's C runtime numbers them, not as Linux does | Read-only shares answer `EACCES`, which Windows shows as Access denied; a few uncommon errors show as other ones ([ADR-0043](adr/0043-shared-folders.md)) |
| `virtiofs.exe` deletes a file when its handle closes, where WinFsp drops the error, and opens a volume's root by looking up `.` | A read-only share shows no write permission, which makes WinFsp refuse the delete, and `LOOKUP` alone takes `.` and `..` ([ADR-0043](adr/0043-shared-folders.md)) |
| Gatekeeper translocates a downloaded app that the person did not move with Finder, such as one opened on its disk image, to a random read-only place | The app registers `osmatesd` only from a writable volume, and otherwise says to move it to Applications ([ADR-0083](adr/0083-notarized-releases-and-sparkle-updates.md)) |
| Linux's virtio-fs driver has no notification queue, so a change the Mac makes to a share reaches no watch in the guest | The worker replays the Mac's changes through the guest agent, which sets a time the file already has, so that inotify and FileSystemWatcher hear of them ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)) |
| Virtualization.framework's virtio-fs refuses a time on a share's own folder, the share's root in the guest, as root and as the account | On those machines the worker replays nothing for that folder, so a deletion directly in a share's root reaches no watcher; one a folder down does ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md) point 4) |
| Apple does not document what a mounted guest sees when a running Virtualization.framework machine's share changes, nor a save of memory while shares are in use | The agent mounts the shares again for each new set, and keeps a mount something in the guest uses when its root lists the new set; a save that fails while shares are served names them ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)) |
| FSEvents does not say which process made a change, and Virtualization.framework writes a guest's changes to a share from a process of Apple's | On those machines a guest's own write to a share comes back once more as a change; the engine's worker leaves out its own ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)) |
| macOS asks the person before a process reads Documents, Desktop or Downloads | The daemon checks a share's path without opening it, and the worker that serves it is the process macOS asks ([ADR-0043](adr/0043-shared-folders.md)) |
| Xcode 27.1's toolchain has no libFuzzer runtime, `swiftc` refuses `-sanitize=fuzzer`, and AddressSanitizer takes `DYLD_INSERT_LIBRARIES` out of the environment of the processes it starts | `make fuzz` builds libFuzzer from source with Xcode's clang and links it into an AddressSanitizer build whose Swift has `-sanitize-coverage`, with `strip_env=0` so that an exit test's child keeps the runtime; `make test` mutates without coverage ([ADR-0103](adr/0103-fuzzing-parsers-of-untrusted-data.md)) |
| macOS sends apps nothing for a dark wake and has no API for one; `kIOMessageSystemWillSleep` comes as the Mac goes dark and `kIOMessageSystemHasPoweredOn` at its full wake | A machine stays held from the Mac going dark to its full wake, so Power Nap and other dark wakes do not run guests ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)) |
| `mach_absolute_time` stops while the Mac sleeps, and an engine guest's counter with it; `ContinuousClock` does not | The worker sets the guest's clock through its agent at every full wake, and bounds on the guest and on the Mac's work count `SuspendingClock` ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)) |
| Windows announces no driver change before the package is in its driver store, and `CM_NOTIFY_ACTION`'s query-remove may not come at all | Only the changes OSMates makes, its own driver set, get a snapshot first; Windows Update's and the person's do not ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)) |
| Basic Display inherits the UEFI framebuffer, here the ramfb, whose EDK2 driver offers 1024x768 at most, and changes no mode | A fall back and a start without the GPU run at that size, which the run cannot resize ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)) |
| Windows' stop screen and its Basic Display both draw on the ramfb, the stop screen for up to 2.8 seconds before the reset | The engine reports the ramfb 2 seconds after it shows, and the runner counts it as a fall back only once the agent answers after the report ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)) |
| `viogpudo` is display-only: Direct3D runs on WARP (`1414:008C`), Chromium blocks GPU features for vendor `0x1414` and offers WebGPU no adapter there, and Windows on Arm has no OpenGL driver | Direct3D 9Ex works, 11 and 12 at 12_1; WebGL in software; OpenGL is 1.1 until Microsoft's Compatibility Pack, which serves x64 and Arm64 programs; these remain known issues ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)) |
| Microsoft does not publish what activation's hardware ID covers | OSMates never changes a machine's identifier, SMBIOS serials, MAC address or processor, never activates Windows, and says what each change does ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)) |
| A scheduled wake needs root | Real sleeps run after one `sudo scripts/test/schedule-wakes.sh` that schedules a night's wakes ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)) |
| A lid, the Apple menu and a low battery sleep the Mac whatever an assertion asks, and `PreventUserIdleSystemSleep` lets the display sleep | Every sleep pauses the machine; the keep-awake option only keeps the Mac from sleeping on its own ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)) |
| cargo-fuzz needs a nightly Rust for `-Zsanitizer`, which stable takes only from a release not yet out | `osmates-agent/fuzz` pins a nightly in its own `rust-toolchain.toml`, and only `make fuzz` builds there; `make test`, `make lint` and CI stay on the pinned stable and replay the agent's corpus with `cargo test` ([ADR-0103](adr/0103-fuzzing-parsers-of-untrusted-data.md)) |
| LaunchServices keeps the attribute and loses the event of a quarantine one process writes through `URLResourceValues.quarantineProperties` while another of its threads writes one, so the properties read back without agent, bundle identifier and type; processes writing at once, each one at a time, lose none | `GuestFileQuarantine` writes the properties through one lock of the process, which every copy from a guest goes through (`scripts/probes/quarantine-threads`, [ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)) |
| bsdtar 3.5.3 stops reading its standard input at an archive's end and at a stream it cannot read, and reads on past an entry it refuses, naming each on standard error | `HostFiles` writes a guest's stream to bsdtar through a pipe with `F_SETNOSIGPIPE` and reads bsdtar's standard error while it runs ([ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)) |
| bsdtar 3.5.3 reads a file's holes by default and writes the file in GNU's pax sparse format, which the Windows agent's `archive extract` does not read | `HostFiles` packs for a guest with `--no-read-sparse`, so holes go as zeros, and the agent refuses a sparse entry ([ADR-0032](adr/0032-agent-protocol-2.md) point 9, [ADR-0045](adr/0045-clipboard.md) point 5) |
| `VZNATNetworkDeviceAttachment` gives the worker no frames, a running machine's change of attachment kind is an attempt Apple lists no transition for, and the guest's offloads change only at a device reset | A Virtualization.framework run keeps the kind of attachment it started with: a run that starts limited is filtered through `VZFileHandleNetworkDeviceAttachment`, and an allowlist on a direct run takes its network off until OSMates restarts it ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)) |
| `VZFileHandleNetworkDeviceAttachment` carries bare frames of at most 1514 bytes without checksum or TSO offloads, over one socket a direction | A filtered run keeps about a sixth of VZNAT's throughput between the guest and the Mac, 11.4 and 12.2 Gbit/s for the relay alone on an M4 Pro, and costs about 2.2 s of the Mac's processor per GiB ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)) |
| vmnet's bridge gives non-Apple processes a masked MAC, `02:00:00:00:00:00`, for the Mac on a network | The filter learns the Mac's MAC from the first DHCP server reply it sees on the run's network ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)) |
| Network.framework's TLS server has no optional client certificate (SecProtocolOptions.h), and Security makes no certificate | This Network's listener requires a client certificate, which its verify block takes from a paired Mac or, while the pairing window is open, any that signs itself; the device certificate is made with swift-certificates ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)) |
| An `NWConnection` an `NWListener` accepts knows its remote endpoint, its local endpoint and the interface it came on before it starts, which runs TLS | The Device listener closes a machine network's peer in its child channel's initializer, so no ServerHello reaches it ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)) |
| Keychain groups, the data protection keychain and Secure Enclave keys need a provisioning profile in an app-like bundle (TN3137) | The device key and certificate are in the person's login keychain, with the helper on their access lists; they are not bound to the hardware, and a build whose signature differs is refused the key until the person allows it ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)) |
| Browsing Bonjour and connecting out to the local network need Local Network access, accepting doesn't, and a LaunchAgent's are asked of the app AssociatedBundleIdentifiers names (TN3179) | The app's Info.plist names `_osmates._tcp` in NSBonjourServices and carries the Local Network text the helper's dials are asked with ([ADR-0151](adr/0151-mac-pairing-and-remote-machine-control.md)) |
| On macOS 27.0.1, a bare executable in App Sandbox listens on 127.0.0.1 and looks up a Mach service its mach-lookup exception names, but `SecStaticCodeCreateWithPath` on the app it runs from answers -67028 when that app is outside the places every sandboxed process may read, such as a development build or a copy outside `/Applications` | `osmates-remoted`, which reads its app's build for every message to `osmatesd`, runs with the hardened runtime and without App Sandbox ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)) |

</details>
