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
                │ MachineLibrary: machine bundles and images   │
                └──────────────────────────────────────────────┘
                   │ launches (NSWorkspace)  ▲ XPC: check-in, state reports
                   ▼                         │
                OSMatesWorker.app × N, one instance per running VM
                VirtualMachineRunner: owns the VZVirtualMachine, its devices and its window
                       │
                       ▼ com.apple.Virtualization.VirtualMachine (one per VM, ends with the worker)
                guest operating system
                osmates-agent: root, vsock port 1023, answers the worker only (ADR-0016);
                               in Windows a LocalSystem service on a USB serial port (ADR-0028)
```

| Process | Bundle identifier | Lifetime | Owns |
|---|---|---|---|
| `OSMates.app` | `com.osmates.OSMates` | while the user has it open | UI; registering the LaunchAgent |
| `osmatesd` | `com.osmates.OSMates.Daemon` | started on demand by launchd, per user | the list of machines and their states; the machine library and the image cache ([ADR-0014](adr/0014-machine-bundles.md), [ADR-0015](adr/0015-linux-machines-from-cloud-images.md)); shared vmnet networks ([ADR-0008](adr/0008-vmnet-network-ownership.md)) |
| `OSMatesWorker.app` | `com.osmates.OSMates.Worker` | one instance per running VM | the `VZVirtualMachine`, or the Hypervisor.framework VM ([ADR-0018](adr/0018-hypervisor-engine.md)), its own vmnet network, its Dock tile ([ADR-0009](adr/0009-per-vm-dock-identity.md)) |
| `osmates` | `com.osmates.OSMates.CLI` | one command, or an agent's MCP session (`osmates mcp`) | nothing; it is a client of `osmatesd` |

A VM lives exactly as long as the process that owns its `VZVirtualMachine`
([ADR-0005](adr/0005-process-model.md)). The UI never owns a VM, so quitting or crashing the UI stops no VM,
and one VM crashing cannot take down another.

Creating a machine:

1. A client sends `createMachine(request)` with a name, an image from the catalog and the machine's resources.
2. The library downloads and verifies the image the first time, into the image cache, as a read-only RAW disk
   ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)).
3. It writes the machine's bundle: its configuration, a root disk cloned from the cached image and grown, and a
   cloud-init seed ([ADR-0014](adr/0014-machine-bundles.md)).

Starting a machine:

1. A client sends `startMachine(named:)` to `osmatesd`, which turns the machine's bundle into a spec, or sends
   `start(spec)` with a spec of its own.
2. The supervisor validates the spec, records it as `starting` and launches a new worker instance with
   `--machine <identifier>`.
3. The worker checks in and receives its assignment: the spec, plus a lease on a shared network if the spec asks
   for one. A shared network travels as an XPC attachment.
4. The worker builds and starts the machine, then reports `running`, `stopped`, `failed` or a lost network.
5. If a worker exits without reporting a final state, the supervisor marks its machine `failed`.
6. To see or drive a machine, a client asks `osmatesd` for a screenshot or input actions. The supervisor checks
   the actions against the machine's display and forwards them to the worker over the session the worker opened
   ([ADR-0011](adr/0011-display-capture-and-input.md)).
7. To run a program or move a file in the guest, a client asks `osmatesd`, which validates the request and
   forwards it to the worker. The worker connects to the guest agent over vsock, or the serial port of the
   Hypervisor.framework engine, and asks it ([ADR-0016](adr/0016-guest-agent.md),
   [ADR-0028](adr/0028-windows-guest-agent.md)).
8. If `osmatesd` exits, every worker's XPC session ends. Each worker rejoins the daemon that launchd starts
   next, which adopts the machine. A machine on a shared network moves to the network the new daemon creates
   ([ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md)).

The helpers sit where Apple's bundle guidelines put them. The CLI is in `Helpers`, not `MacOS`, because `osmates`
and `OSMates` are the same name on a case-insensitive volume.

```
OSMates.app/Contents/
  MacOS/OSMates
  Helpers/osmatesd
  Helpers/osmates
  Helpers/OSMatesWorker.app
  Library/LaunchAgents/com.osmates.OSMates.Daemon.plist
  Resources/osmates-agent-linux-arm64    the guest agent, which new Linux machines get on their seed volume
  Resources/osmates-agent-windows-arm64.exe   the agent new Windows machines get on their answer disc
  Resources/MacGuestTools/               OSMates Agent.pkg, which macOS machines see in /Volumes/My Shared Files
```

## Layers

OSMates uses ports and adapters with a technology-free core ([ADR-0004](adr/0004-layered-architecture.md)).
Source dependencies point inward only.

```
   OSMates      OSMatesWorker      OSMatesDaemon      OSMatesCLI         composition roots (Xcode targets)
       │              │                  │                 │
       ▼              ▼                  ▼                 ▼
   OSMatesXPC   OSMatesVirtualization   OSMatesVmnet   OSMatesPlatform   OSMatesMCP    adapters
                OSMatesStorage   OSMatesImages   OSMatesGuestAgent   OSMatesHypervisor ──► OSMatesTPM
       │                         │            │              │
       ▼                         ▼            ▼              ▼
   OSMatesContracts ──────────► OSMatesApplication ◄──────── OSMatesTesting (fakes)
                                         │
                                         ▼
                                   OSMatesDomain
```

| Module | Layer | Imports | Contains |
|---|---|---|---|
| `OSMatesDomain` | domain | Foundation | `VirtualMachineID`, `VirtualMachineSpec`, `BootMethod`, `UEFIBoot`, `DiskSpec`, `NetworkSpec`, `NetworkAttachment`, `IPv4Address`, `MACAddress`, `VirtualMachineState`, `VirtualMachineStatus`, `DisplaySpec`, `Screenshot`, `InputAction`, `Keystroke`, `USKeyboardLayout`, `MachineConfiguration`, `MachineBundle`, `MachineRequest`, `GuestImage` (with the catalog), `VendorKey`, `FileDigest`, `CloudInitSeed`, `SnapshotRecord`, `GuestCommand`, `GuestCommandResult`, `GuestFileChunk`, `GuestFileWrite`, `GuestInfo`, `RestoreImage`, `GuestProvisioning`, `WindowsAnswerFile`, `FirmwareVariableStore`, `SecureBoot` (with Microsoft's certificates), and their validation |
| `OSMatesApplication` | application | Domain | the use cases, the ports they own, `ServiceError` |
| `OSMatesContracts` | published language | Application, Domain | `DaemonRequest`, `DaemonReply`, `DaemonContract` (version, Mach service name) |
| `OSMatesXPC` | adapter | Application, Contracts, Domain, XPC | `DaemonConnection`, `DaemonListener`, the message envelope, `XPCVirtualMachineService`, `XPCWorkerCoordinator`, `XPCMachineControl` |
| `OSMatesVmnet` | adapter | Application, Domain, vmnet | `VmnetNetwork`, `VmnetNetworkProvider`, `VmnetInterface` for the frames of a network adapter OSMates emulates ([ADR-0026](adr/0026-hypervisor-network.md)) |
| `OSMatesVirtualization` | adapter | Application, Domain, Virtualization, AppKit, ScreenCaptureKit | `VirtualizationEngine`, `VirtualizationMachine` (with its connection to the guest agent's vsock port), the configuration builder (with the macOS guest tools share), `InputSynthesizer`, `DisplayCapture` |
| `OSMatesPlatform` | adapter | Application, Domain, AppKit, ServiceManagement, SystemConfiguration, Security | `WorkspaceWorkerLauncher`, `LaunchAgentRegistration`, `SystemResolvers`, `KeychainSecretStore` |
| `OSMatesStorage` | adapter | Application, Domain, Security | `FileMachineStore`: machine bundles, root disks cloned with APFS, the cloud-init seed written with `hdiutil` ([ADR-0014](adr/0014-machine-bundles.md)); a Windows machine's installation media, answer file disc ([ADR-0024](adr/0024-windows-machines.md)) and Secure Boot variables with its `PlatformKey` ([ADR-0025](adr/0025-secure-boot-keys.md)) |
| `OSMatesImages` | adapter | Application, Domain, CryptoKit, Compression, Security, Virtualization | `ImageCache`: downloading vendor images, verifying their checksums and the vendors' OpenPGP signatures, and unpacking tar.xz and qcow2 into sparse RAW disks ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)); downloading macOS restore images, which `RestoreImages` looks up ([ADR-0017](adr/0017-macos-machines.md)); fetching EDK2 from Debian's signed archive ([ADR-0018](adr/0018-hypervisor-engine.md)) |
| `OSMatesHypervisor` | adapter | Application, Domain, TPM, Hypervisor | `HypervisorEngine`, `HypervisorMachine`: OSMates' own engine for machines that boot UEFI firmware, with the vCPUs, GICv3, PSCI, PL011, PL031, CFI flash and device tree of QEMU's virt layout ([ADR-0018](adr/0018-hypervisor-engine.md)); fw_cfg, ramfb, PCIe, NVMe, and xHCI with a USB keyboard and tablet ([ADR-0020](adr/0020-hypervisor-devices.md)); a virtio GPU over PCI with an EDID, beside the ramfb ([ADR-0030](adr/0030-virtio-gpu.md)); USB DVD-ROM drives for optical discs ([ADR-0023](adr/0023-optical-discs.md)); a USB NCM network adapter ([ADR-0026](adr/0026-hypervisor-network.md)); a USB serial port for the guest agent ([ADR-0028](adr/0028-windows-guest-agent.md)); an ACPI power button ([ADR-0027](adr/0027-power-button.md)); ACPI tables and their AML ([ADR-0021](adr/0021-hypervisor-acpi.md)); the TPM's FIFO interface ([ADR-0022](adr/0022-hypervisor-tpm.md)); snapshots of the disks while the vCPUs are held out of the guest ([ADR-0029](adr/0029-hypervisor-snapshots.md)) |
| `OSMatesTPM` | adapter | libtpms and libcrypto (`CLibTPMS`, built by `scripts/build-libtpms.sh`) | `TPM`: a TPM 2.0 from libtpms whose state persists in a directory ([ADR-0022](adr/0022-hypervisor-tpm.md)) |
| `OSMatesGuestAgent` | adapter | Application, Domain | `GuestAgentClient`: the agent's protocol over a stream connection, with the guest untrusted ([ADR-0016](adr/0016-guest-agent.md)) |
| `OSMatesMCP` | adapter | Application, Domain, ImageIO | `MCPServer` (both MCP eras), `VirtualMachineToolbox`, `StdioTransport` ([ADR-0012](adr/0012-mcp-server.md)) |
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
| `VirtualMachineService` | app, CLI, MCP tools | `VirtualMachineSupervisor` (daemon), `XPCVirtualMachineService` (clients) | the supervisor wired with fakes |
| `WorkerCoordinator` | `VirtualMachineRunner` | `VirtualMachineSupervisor` (daemon), `XPCWorkerCoordinator` (worker) | `FakeWorkerCoordinator` |
| `MachineControl` | `VirtualMachineSupervisor`: screenshots, input, snapshots and guest requests of running machines | `VirtualMachineRunner` (worker), `XPCMachineControl` (daemon) | `FakeMachineControl` |
| `GuestAgent` | `VirtualMachineRunner` | `GuestAgentClient`, connected by `VirtualizationMachine` | `FakeGuestAgent` |
| `WorkerLauncher` | `VirtualMachineSupervisor` | `WorkspaceWorkerLauncher` | `FakeWorkerLauncher` |
| `NetworkProvider` | `VirtualMachineSupervisor` | `VmnetNetworkProvider` | `FakeNetworkProvider` |
| `VirtualMachineEngine`, `RunningMachine` | `VirtualMachineRunner` | `VirtualizationEngine`, `HypervisorEngine`, and `EngineRouter`, which picks one by boot method | `FakeEngine`, `FakeMachine` |
| `MachineStore` | `MachineLibrary` | `FileMachineStore` | `FakeMachineStore` |
| `ImageProvider` | `MachineLibrary` | `ImageCache` | `FakeImageProvider` |
| `HostResolvers` | `MachineLibrary` | `SystemResolvers` | `FakeHostResolvers` |
| `RestoreImageCatalog` | `MachineLibrary` | `RestoreImages` | `FakeRestoreImageCatalog` |
| `SecretStore` | `MachineLibrary`: a macOS account's password until its first boot | `KeychainSecretStore` | `FakeSecretStore` |

## Use cases

| Use case | Runs in | Does |
|---|---|---|
| `VirtualMachineSupervisor` (actor) | `osmatesd` | validates specs; launches and stops workers; answers check-ins; acquires shared networks; records reported states; marks machines whose worker exited as failed; adopts machines that rejoin after a restart; checks input against the display and forwards screenshots and input to the worker; validates guest requests and forwards them to the worker, waiting while the machine starts; creates, starts and deletes library machines; installs a macOS machine through a worker before it joins the library, and forgets its password once it has booted; takes snapshots through the worker of a running machine, and reverts machines, stopping them first |
| `MachineLibrary` (actor) | `osmatesd` | stages macOS machines with a restore image and the spec that installs it; creates machines from catalog images: reserves the name, gets the base image, and writes the bundle with a cloud-init seed; lists, finds and deletes machines; turns a machine into the spec a worker runs; writes the seed again before a boot, with the current guest agent; keeps snapshots: stages, commits, lists, deletes and reverts them ([ADR-0013](adr/0013-live-snapshots.md)) |
| `VirtualMachineRunner` (actor) | each worker | checks in; builds and starts the machine; turns its events into state reports; rejoins a restarted supervisor and moves the machine to a new shared network; serves `MachineControl`; installs macOS when the spec carries a restore image, reporting progress; keeps the connection to the guest agent, opening it again when it closes, and sets the guest's clock after a restore; shuts the machine down, asking the guest first |

The app, the CLI and the MCP tools have no use cases of their own; `GuestFileTransfer` gives them whole files over
the service's chunk operations. Each CLI command, MCP tool call and XPC
request maps to `VirtualMachineService` operations.

## Composition roots

| Target | Wires |
|---|---|
| `OSMatesDaemon/main.swift` | `FileMachineStore` (with the guest agents from the app's resources), `ImageCache`, `RestoreImages`, `KeychainSecretStore` and `SystemResolvers` into `MachineLibrary`; the library, `VmnetNetworkProvider` and `WorkspaceWorkerLauncher` into `VirtualMachineSupervisor`, exposed through `DaemonListener` |
| `OSMatesWorker/WorkerAppDelegate.swift` | `XPCWorkerCoordinator` and an `EngineRouter` over `VirtualizationEngine` (with `NetworkBinder`, `MachineWindow` to show the display, and `GuestAgentClient` for the guest agent's port) and `HypervisorEngine` (whose framebuffer shows in the same `MachineWindow`, with `GuestAgentClient` for its serial port) into `VirtualMachineRunner`; the connection's interruptions into `rejoin()` |
| `OSMates/OSMatesApp.swift` | `LaunchAgentRegistration` and `XPCVirtualMachineService` into the `@Observable` `ServiceModel` |
| `OSMatesCLI/OSMatesCommand.swift` | `XPCVirtualMachineService` for every command; `osmates mcp` puts it behind `VirtualMachineToolbox` and `MCPServer` on stdio |

Dependencies are passed through initialisers (Pure DI); there is no container.

## Repository layout

```
OSMates.xcodeproj/       committed project; one synchronized folder per target; shared scheme
OSMates/                 app target (SwiftUI)
OSMatesWorker/           worker app target (AppKit); one instance per VM
OSMatesDaemon/           osmatesd target and its LaunchAgent property list
OSMatesCLI/              osmates command-line tool target
Packages/OSMatesKit/     local Swift package: Sources/<Module>, Tests/<Module>Tests
osmates-agent/           the guest agent, a Rust crate built for arm64 Linux, macOS and Windows (ADR-0016, 0019, 0028)
ThirdParty/              files from other projects that the app carries, unchanged, with their licenses (ADR-0030)
Configs/Shared.xcconfig  settings shared by every target
scripts/                 longer procedures, such as building the Linux test guest and the guest agent
docs/                    roadmap, architecture, ADRs, spike reports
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
- **Formatting:** `swift format` with `.swift-format` at the root, `cargo fmt` and `cargo clippy` for the guest
  agent; `.editorconfig` for editors. `make format` formats and `make lint` checks.
- **Tests:** Swift Testing. `make test` runs the unit tests in `Packages/OSMatesKit/Tests` and the guest agent's
  `cargo test`.
  `make integration` builds and signs the app, builds the Linux test guest and runs
  `OSMatesIntegrationTests` against real VMs. A platform limitation is kept as a `withKnownIssue` canary, which
  fails once Apple fixes it.
- **Project file:** edit it in Xcode. Source files need no project change, because folders are synchronized
  ([ADR-0006](adr/0006-project-structure-and-tooling.md)).
- **Decisions:** anything that changes these rules or the process model gets an ADR.

## Known platform constraints (macOS 27.0)

Found by spikes S1, S2, S3 and S3b, and in phase 1, and kept as tests or canaries in `OSMatesIntegrationTests`:

| Constraint | Consequence |
|---|---|
| A vmnet network ends with the process that created it, and VMs on it get no callback | When `osmatesd` restarts, machines on a shared network move to a new network: about 4 s offline and a new address (spike S3b) |
| A vmnet network with an explicit subnet carries no traffic | No subnets, DHCP reservations or vmnet port forwarding yet; addresses come from the guest agent |
| `osmatesd` keeps its state in memory | Workers rejoin a restarted daemon, which adopts their machines (spike S3b) |
| Every worker instance shows the same name in the Dock | VMs are told apart by Dock icon and window title |
| Local Network Privacy can block a process's connections to guest addresses ("Local network prohibited") | Host-to-guest control uses the guest agent over vsock rather than TCP to the guest's address ([ADR-0016](adr/0016-guest-agent.md)) |
| Virtualization.framework has no public API for a display's pixels or for input | Screenshots come from the worker's own window through ScreenCaptureKit; input is AppKit events sent to the view, a technique kept under a canary ([ADR-0011](adr/0011-display-capture-and-input.md)) |
| The NAT gateway's DNS proxy does not answer when another process holds an IPv4 address on port 53, such as dnsmasq from Laravel Valet | The cloud-init seed adds the host's name servers to the guest's DNS ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)) |
| APFS keeps only large gaps between writes as holes, and fills smaller ones with zeros on disk | Unpacked images get holes punched wherever no data was written |
