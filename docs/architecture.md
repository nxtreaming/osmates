# OSMates architecture

OSMates runs macOS, Linux and Windows virtual machines on Apple silicon Macs and lets AI agents operate
them over MCP. This document describes how the code is organised and the rules that keep it that way.
Decisions and their reasons are recorded as ADRs in [`docs/adr`](adr/).

## Constraints

- Public, documented Apple APIs and open standards only ([ADR-0002](adr/0002-public-apis-only.md)).
- macOS 27 or later on Apple silicon ([ADR-0003](adr/0003-macos-27-minimum.md)).

## Processes

```
 user session (no root, no privileged helper)

 OSMates.app ──────────┐                        osmates (CLI, later the MCP stdio bridge)
 UI, registers the     │ XPC                     │ XPC
 LaunchAgent           ▼                         ▼
                ┌──────────────────────────────────────────────┐
                │ osmatesd: LaunchAgent (SMAppService.agent)   │
                │ VirtualMachineSupervisor: launches workers,  │
                │ records their states, owns shared networks   │
                └──────────────────────────────────────────────┘
                   │ launches (NSWorkspace)  ▲ XPC: check-in, state reports
                   ▼                         │
                OSMatesWorker.app × N, one instance per running VM
                VirtualMachineRunner: owns the VZVirtualMachine, its devices and its window
                       │
                       ▼ com.apple.Virtualization.VirtualMachine (one per VM, ends with the worker)
                guest operating system
```

| Process | Bundle identifier | Lifetime | Owns |
|---|---|---|---|
| `OSMates.app` | `com.osmates.OSMates` | while the user has it open | UI; registering the LaunchAgent |
| `osmatesd` | `com.osmates.OSMates.Daemon` | started on demand by launchd, per user | the list of machines and their states; shared vmnet networks ([ADR-0008](adr/0008-vmnet-network-ownership.md)) |
| `OSMatesWorker.app` | `com.osmates.OSMates.Worker` | one instance per running VM | the `VZVirtualMachine`, its own vmnet network, its Dock tile ([ADR-0009](adr/0009-per-vm-dock-identity.md)) |
| `osmates` | `com.osmates.OSMates.CLI` | one command | nothing; it is a client of `osmatesd` |

A VM lives exactly as long as the process that owns its `VZVirtualMachine`
([ADR-0005](adr/0005-process-model.md)). The UI never owns a VM, so quitting or crashing the UI stops no VM,
and one VM crashing cannot take down another.

Starting a machine:

1. A client sends `start(spec)` to `osmatesd`.
2. The supervisor validates the spec, records it as `starting` and launches a new worker instance with
   `--machine <identifier>`.
3. The worker checks in and receives its assignment: the spec, plus a lease on a shared network if the spec asks
   for one. A shared network travels as an XPC attachment.
4. The worker builds and starts the machine, then reports `running`, `stopped`, `failed` or a lost network.
5. If a worker exits without reporting a final state, the supervisor marks its machine `failed`.

The helpers sit where Apple's bundle guidelines put them. The CLI is in `Helpers`, not `MacOS`, because `osmates`
and `OSMates` are the same name on a case-insensitive volume.

```
OSMates.app/Contents/
  MacOS/OSMates
  Helpers/osmatesd
  Helpers/osmates
  Helpers/OSMatesWorker.app
  Library/LaunchAgents/com.osmates.OSMates.Daemon.plist
```

## Layers

OSMates uses ports and adapters with a technology-free core ([ADR-0004](adr/0004-layered-architecture.md)).
Source dependencies point inward only.

```
   OSMates      OSMatesWorker      OSMatesDaemon      OSMatesCLI         composition roots (Xcode targets)
       │              │                  │                 │
       ▼              ▼                  ▼                 ▼
   OSMatesXPC   OSMatesVirtualization   OSMatesVmnet   OSMatesPlatform    adapters (one technology each)
       │                         │            │              │
       ▼                         ▼            ▼              ▼
   OSMatesContracts ──────────► OSMatesApplication ◄──────── OSMatesTesting (fakes)
                                         │
                                         ▼
                                   OSMatesDomain
```

| Module | Layer | Imports | Contains |
|---|---|---|---|
| `OSMatesDomain` | domain | Foundation | `VirtualMachineID`, `VirtualMachineSpec`, `BootMethod`, `NetworkSpec`, `NetworkAttachment`, `IPv4Address`, `MACAddress`, `VirtualMachineState`, `VirtualMachineStatus`, and their validation |
| `OSMatesApplication` | application | Domain | the use cases, the ports they own, `ServiceError` |
| `OSMatesContracts` | published language | Application, Domain | `DaemonRequest`, `DaemonReply`, `DaemonContract` (version, Mach service name) |
| `OSMatesXPC` | adapter | Application, Contracts, Domain, XPC | `DaemonConnection`, `DaemonListener`, the message envelope, `XPCVirtualMachineService`, `XPCWorkerCoordinator` |
| `OSMatesVmnet` | adapter | Application, Domain, vmnet | `VmnetNetwork`, `VmnetNetworkProvider` |
| `OSMatesVirtualization` | adapter | Application, Domain, Virtualization | `VirtualizationEngine`, `VirtualizationMachine`, the configuration builder |
| `OSMatesPlatform` | adapter | Application, Domain, AppKit, ServiceManagement | `WorkspaceWorkerLauncher`, `LaunchAgentRegistration` |
| `OSMatesTesting` | test support | Application, Domain | one fake per port |

Rules:

1. Domain and Application import nothing but Foundation and each other. They never import Virtualization,
   vmnet, XPC, AppKit, SwiftUI or ServiceManagement.
2. An adapter never imports another adapter. Where two have to meet, the composition root connects them. The
   worker's `NetworkBinder` turns a vmnet network into the device attachment that `VirtualizationEngine` asks
   for through a closure.
3. An adapter's public API may use its own framework's types, for composition roots to connect, but a port never
   does.
4. Executable targets only compose and own the process's lifetime. Logic that a second process could need, or that
   deserves a unit test, belongs in a module.
5. A new subsystem (disk images, guest agent, MCP, policy, a Hypervisor.framework engine) is a new module that
   follows these rules.

## Ports

A port is a protocol in `OSMatesApplication/Ports` that a use case calls or implements. It exists only when at
least two implementations exist, and a fake used by tests counts. A system API used in one place stays a plain
type in its adapter, for example `LaunchAgentRegistration` (SMAppService) and `VmnetNetwork`.

| Port | Used by | Implementations | Fake |
|---|---|---|---|
| `VirtualMachineService` | app, CLI; later MCP | `VirtualMachineSupervisor` (daemon), `XPCVirtualMachineService` (clients) | the supervisor wired with fakes |
| `WorkerCoordinator` | `VirtualMachineRunner` | `VirtualMachineSupervisor` (daemon), `XPCWorkerCoordinator` (worker) | `FakeWorkerCoordinator` |
| `WorkerLauncher` | `VirtualMachineSupervisor` | `WorkspaceWorkerLauncher` | `FakeWorkerLauncher` |
| `NetworkProvider` | `VirtualMachineSupervisor` | `VmnetNetworkProvider` | `FakeNetworkProvider` |
| `VirtualMachineEngine`, `RunningMachine` | `VirtualMachineRunner` | `VirtualizationEngine`; later a Hypervisor.framework engine | `FakeEngine`, `FakeMachine` |

## Use cases

| Use case | Runs in | Does |
|---|---|---|
| `VirtualMachineSupervisor` (actor) | `osmatesd` | validates specs; launches and stops workers; answers check-ins; acquires shared networks; records reported states; marks machines whose worker exited as failed |
| `VirtualMachineRunner` (actor) | each worker | checks in; builds and starts the machine; turns its events into state reports; shuts it down, asking the guest first |

The app and the CLI have no use cases of their own. Each CLI command and each XPC request maps to one
`VirtualMachineService` operation.

## Composition roots

| Target | Wires |
|---|---|
| `OSMatesDaemon/main.swift` | `VmnetNetworkProvider` and `WorkspaceWorkerLauncher` into `VirtualMachineSupervisor`, exposed through `DaemonListener` |
| `OSMatesWorker/WorkerAppDelegate.swift` | `XPCWorkerCoordinator` and `VirtualizationEngine` (with `NetworkBinder`) into `VirtualMachineRunner` |
| `OSMates/OSMatesApp.swift` | `LaunchAgentRegistration` and `XPCVirtualMachineService` into the `@Observable` `ServiceModel` |
| `OSMatesCLI/OSMatesCommand.swift` | `XPCVirtualMachineService` for every command |

Dependencies are passed through initialisers (Pure DI); there is no container.

## Repository layout

```
OSMates.xcodeproj/       committed project; one synchronized folder per target; shared scheme
OSMates/                 app target (SwiftUI)
OSMatesWorker/           worker app target (AppKit); one instance per VM
OSMatesDaemon/           osmatesd target and its LaunchAgent property list
OSMatesCLI/              osmates command-line tool target
Packages/OSMatesKit/     local Swift package: Sources/<Module>, Tests/<Module>Tests
Configs/Shared.xcconfig  settings shared by every target
scripts/                 longer procedures, such as building the Linux test guest
docs/                    architecture, ADRs, spike reports
.github/workflows/       CI: lint, unit tests, unsigned build
Makefile                 build, test, integration, format, lint, check
```

Each target folder is named after its target. Entitlements sit in the target's folder as
`<Target>.entitlements`, and Info.plist content comes from `INFOPLIST_KEY_*` build settings. Executables that a
user types have lowercase Unix names (`osmates`, `osmatesd`). Targets and modules use the `OSMates` prefix, so
that a module never shadows an Apple framework of the same name.

## Conventions

- **Language:** Swift 6 language mode with complete concurrency checking. App, worker and CLI targets default
  to `MainActor` isolation; package modules are nonisolated by default. `@unchecked Sendable` is allowed only
  with a comment that states how the value is kept safe.
- **Naming:** the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/).
  Protocols are named by role, with no `Protocol` suffix.
- **Errors:** each module defines its own error enumerations, which conform to `CustomStringConvertible`. APIs
  across module boundaries use untyped `throws` (SE-0413); errors that cross processes are `ServiceError`.
- **Logging:** `os.Logger` with subsystem `com.osmates.OSMates` and one category per process or module.
- **IPC:** XPC with `XPCPeerRequirement.isFromSameTeam()` on both ends
  ([ADR-0007](adr/0007-ipc-contracts-and-wire-format.md)).
- **Formatting:** `swift format` with `.swift-format` at the root; `.editorconfig` for editors. `make format`
  formats and `make lint` checks.
- **Tests:** Swift Testing. `make test` runs the unit tests in `Packages/OSMatesKit/Tests`.
  `make integration` builds and signs the app, builds the Linux test guest and runs
  `OSMatesIntegrationTests` against real VMs. A platform limitation is kept as a `withKnownIssue` canary, which
  fails once Apple fixes it.
- **Project file:** edit it in Xcode. Source files need no project change, because folders are synchronized
  ([ADR-0006](adr/0006-project-structure-and-tooling.md)).
- **Decisions:** anything that changes these rules or the process model gets an ADR.

## Known platform constraints (macOS 27.0)

Found by spikes S2 and S3 and kept as canaries in `OSMatesIntegrationTests`:

| Constraint | Consequence |
|---|---|
| A vmnet network ends with the process that created it, and VMs on it get no callback | Shared networks need worker reconnection (spike S3b) before they appear in the UI |
| A vmnet network with an explicit subnet carries no traffic | No subnets, DHCP reservations or vmnet port forwarding yet; addresses come from the guest agent |
| `osmatesd` keeps its state in memory | Workers must re-report after a daemon restart (spike S3b) |
| Every worker instance shows the same name in the Dock | VMs are told apart by Dock icon and window title |
| Local Network Privacy can block a process's connections to guest addresses ("Local network prohibited") | Host-to-guest control should use a vsock guest agent rather than TCP to the guest's address |
