# OSMates architecture

OSMates runs macOS, Linux and Windows virtual machines on Apple silicon Macs and lets AI agents operate
them over MCP. This document describes how the code is organised and the rules that keep it that way.
Decisions and their reasons are recorded as ADRs in [`docs/adr`](adr/).

## Constraints

- Public, documented Apple APIs and open standards only ([ADR-0002](adr/0002-public-apis-only.md)). Three grey areas
  are recorded with their canaries and fallbacks: a client hands `osmatesd` an installation file as a descriptor
  ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); the cost of APFS giving a clone its own data, which
  the copy of a disk image pays in the copier's call ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md));
  and Terminal runs the `.command` file the app opens for Open in Terminal, though which apps may open documents in it
  is not documented, with `LibraryUITests.testOpenInTerminalReachesTheMachine` as the canary and the SSH section's
  Copy as the fallback ([ADR-0056](adr/0056-ssh.md)).
- macOS 27 or later on Apple silicon ([ADR-0003](adr/0003-macos-27-minimum.md)).

## Processes

```
 user session (no root, no privileged helper)

 OSMates.app ──────────┐                        osmates (CLI, and the MCP stdio server)
 library, creator,     │ XPC                     │ XPC
 registers LaunchAgent ▼                         ▼
                ┌──────────────────────────────────────────────┐
                │ osmatesd: LaunchAgent (SMAppService.agent)   │
                │ VirtualMachineSupervisor: launches workers,  │
                │ records their states, owns shared networks   │
                │ MachineLibrary: machine bundles and images   │
                │ JobQueue: long operations and their output   │
                └──────────────────────────────────────────────┘
                   │ launches (NSWorkspace)  ▲ XPC: check-in, state reports
                   ▼                         │
                OSMatesWorker.app × N, one instance per running VM
                VirtualMachineRunner: owns the VZVirtualMachine, its devices and its window
                       │
                       ▼ com.apple.Virtualization.VirtualMachine (one per VM, ends with the worker)
                guest operating system
                osmates-agent: root, vsock port 1023, answers the worker only (ADR-0016);
                               in Windows a LocalSystem service on a USB serial port (ADR-0028),
                               which starts a session helper in the signed-in user's session for
                               desktop programs (ADR-0041), the display (ADR-0044) and files
                               dropped on the window or dragged off it (ADR-0043), and keeps one there while the
                               clipboard is used (ADR-0045) and for the accessibility tree, which it reads through
                               UI Automation on a thread of its own (ADR-0058);
                               the channels, frame, hello and update/* are its bootstrap, the same
                               in every build (ADR-0040); in Windows it finds its port by the port's
                               product string (ADR-0057)
```

| Process | Bundle identifier | Lifetime | Owns |
|---|---|---|---|
| `OSMates.app` | `com.osmates.OSMates` | while the user has it open | the library window, the creator and Settings ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); registering the LaunchAgent; no machine |
| `osmatesd` | `com.osmates.OSMates.Daemon` | started on demand by launchd, per user | the list of machines and their states; the machine library and the image cache ([ADR-0014](adr/0014-machine-bundles.md), [ADR-0015](adr/0015-linux-machines-from-cloud-images.md)), and the library's trash ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)); shared vmnet networks ([ADR-0008](adr/0008-vmnet-network-ownership.md)); jobs and their output ([ADR-0031](adr/0031-jobs.md)); the machines' events ([ADR-0035](adr/0035-frames-events-and-input.md)) |
| `OSMatesWorker.app` | `com.osmates.OSMates.Worker` | one instance per running VM; a stopped machine's window may outlive the machine, until it is closed, started again or deleted ([ADR-0048](adr/0048-the-machine-window.md), [ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) | the machine's window, its menus, toolbar and keyboard capture ([ADR-0048](adr/0048-the-machine-window.md)); the `VZVirtualMachine`, or the Hypervisor.framework VM ([ADR-0018](adr/0018-hypervisor-engine.md)) with the file server of its shares ([ADR-0043](adr/0043-shared-folders.md)), its own vmnet network, its Dock tile ([ADR-0009](adr/0009-per-vm-dock-identity.md), [ADR-0061](adr/0061-app-icon.md)) |
| `osmates` | `com.osmates.OSMates.CLI` | one command, an agent's MCP session (`osmates mcp`), or ssh's ProxyCommand (`osmates ssh-proxy`), which connects to a guest for the person's ssh and hands ssh the socket ([ADR-0056](adr/0056-ssh.md)) | nothing; it is a client of `osmatesd` |

A VM lives exactly as long as the process that owns its `VZVirtualMachine`
([ADR-0005](adr/0005-process-model.md)). The UI never owns a VM, so quitting or crashing the UI stops no VM,
and one VM crashing cannot take down another.

Creating a machine ([ADR-0047](adr/0047-library-window-and-machine-creator.md)):

1. A client starts a `createMachine(request)` job with a name, a template from the catalog and the machine's
   resources. An ISO or IPSW travels as a descriptor the client opened, so `osmatesd` has no path to the person's
   file.
2. The library checks the request with the domain's rule and the space on the library's volume, then records the
   creation in its staging bundle, `creation.json`, and the account's password in the Keychain.
3. It downloads and verifies the image the first time, into the image cache, as a read-only RAW disk
   ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)), or copies the handed file into the staging bundle
   through its descriptor, and loads an IPSW from that copy.
4. A Linux machine gets a root disk cloned from the cached image and grown, and a cloud-init seed
   ([ADR-0014](adr/0014-machine-bundles.md)); a worker installs macOS or Windows into the others.
5. The staging bundle joins the library. A creation that fails or is cut by a restart stays, interrupted, for Resume
   or Delete; a restarted `osmatesd` resumes downloads by itself, and an install worker that rejoins goes on.

Starting a machine:

1. A client sends `startMachine(named:)` to `osmatesd`, which turns the machine's bundle into a spec, or sends
   `start(spec)` with a spec of its own.
2. The supervisor validates the spec, records it as `starting` and launches a new worker instance with
   `--machine <identifier>`.
3. The worker checks in and receives its assignment: the spec, plus a lease on a shared network if the spec asks
   for one, and the folders no share may reach. A shared network travels as an XPC attachment.
4. The worker builds the machine, opens the folders it shares on the engine, starts it, then reports `running`,
   `paused` while its host volume is full ([ADR-0046](adr/0046-hypervisor-disk-io.md)), its TPM cannot save its state
   ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) or the person paused it
   ([ADR-0048](adr/0048-the-machine-window.md)), `stopped`, `failed` or a lost network. A damaged TPM state fails the
   start with the file and the ways out ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)). A share whose
   folder it cannot open is left out, and its events say why ([ADR-0043](adr/0043-shared-folders.md)).
5. If a worker exits without reporting a final state, the supervisor marks its machine `failed`.
6. To see or drive a machine, a client asks `osmatesd` for a screenshot or input actions. The supervisor checks
   the actions' shape and forwards them to the worker over the session the worker opened, which checks their points
   against what the display shows ([ADR-0011](adr/0011-display-capture-and-input.md),
   [ADR-0044](adr/0044-display-follows-the-window.md)). A machine's display changes size when the person resizes its
   window and with `vm resize`: a Windows machine's through the GPU and the guest agent, a Virtualization.framework
   machine's through the framework, when the guest takes it ([ADR-0048](adr/0048-the-machine-window.md)). Input
   actions go as named; a machine's keyboard shortcuts apply only to the person's keys in its window
   ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)).
7. To run a program or move a file in the guest, a client asks `osmatesd`, which validates the request and
   forwards it to the worker. The worker connects to the guest agent over vsock, or the serial port of the
   Hypervisor.framework engine, and asks it ([ADR-0016](adr/0016-guest-agent.md),
   [ADR-0028](adr/0028-windows-guest-agent.md)). An agent of any build but the app's is replaced with the app's
   first ([ADR-0040](adr/0040-guest-agent-updates-itself.md)).
8. If `osmatesd` exits, every worker's XPC session ends. Each worker rejoins the daemon that launchd starts
   next, which adopts the machine. A machine on a shared network moves to the network the new daemon creates
   ([ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md)).
9. An operation that can take long runs as a job in `osmatesd`: a client starts it, gets an id, and waits for it
   at most 30 seconds at a time ([ADR-0031](adr/0031-jobs.md)).
10. While a machine runs, its worker asks the guest agent what the screen shows and reports changes to
    `osmatesd`, which numbers them as events ([ADR-0035](adr/0035-frames-events-and-input.md)).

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
  Resources/WindowsDrivers/              virtio-win's GPU, network and file system drivers and WinFsp's installer,
                                         for Windows machines' answer disc
  Resources/GuestAgents.json             each system's agent with its SHA-256, which workers update agents to
```

## Layers

OSMates uses ports and adapters with a technology-free core ([ADR-0004](adr/0004-layered-architecture.md)).
Source dependencies point inward only.

```
   OSMates      OSMatesWorker      OSMatesDaemon      OSMatesCLI         composition roots (Xcode targets)
       │              │                  │                 │
       ▼              ▼                  ▼                 ▼
   OSMatesXPC   OSMatesVirtualization   OSMatesVmnet   OSMatesPlatform   OSMatesMCP   OSMatesClients    adapters
   OSMatesPresentation   OSMatesStorage   OSMatesImages   OSMatesGuestAgent   OSMatesVision   OSMatesSSH
                OSMatesHypervisor ──► OSMatesTPM   OSMatesFUSE
       │                         │            │              │
       ▼                         ▼            ▼              ▼
   OSMatesContracts ──────────► OSMatesApplication ◄──────── OSMatesTesting (fakes)
                                         │
                                         ▼
                                   OSMatesDomain
```

| Module | Layer | Imports | Contains |
|---|---|---|---|
| `OSMatesDomain` | domain | Foundation | `VirtualMachineID`, `VirtualMachineSpec`, `BootMethod`, `UEFIBoot`, `DiskSpec`, `NetworkSpec`, `NetworkAttachment`, `IPv4Address`, `MACAddress`, `VirtualMachineState`, `VirtualMachineStatus`, `DisplaySpec`, `Screenshot`, `InputAction`, `Keystroke`, `HeldInput`, `USKeyboardLayout`, `MachineConfiguration`, `MachineBundle`, `MachineRequest`, `GuestImage` (with the catalog), `VendorKey`, `FileDigest`, `CloudInitSeed`, `SnapshotRecord`, `GuestCommand`, `GuestCommandResult`, `GuestFileChunk`, `GuestFileWrite`, `GuestInfo`, `GuestProcessRequest`, `GuestArchitecture`, `GuestRequest`, `GuestSessionState`, `JobRequest`, `JobStatus`, `Verification`, `VirtualMachineEvent`, `MachineInfo`, `CloneRequest`, `DisplayState`, `GuestDisplayState`, `DisplayResizeResult`, `FrameChange`, `ScreenText`, `RestoreImage`, `GuestProvisioning`, `WindowsAnswerFile`, `WindowsDriver`, `FirmwareVariableStore`, `SecureBoot` (with Microsoft's certificates and arm64 revocations), `UEFIBootOption`, `UEFIDevicePathNode` ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)), `GuestAgentIdentity`, `GuestAgentBuild`, `GuestAgentPackage`, `GuestAgentManifest`, `GuestText`, `MachineSettingChange`, `ClipboardSharing`, `ClipboardContent`, `ClipboardImage`, `ClipboardLimits`, `GuestClipboardState`, `ClipboardSet`, `ClipboardStage`, `ClipboardStatus` ([ADR-0045](adr/0045-clipboard.md)), `SharedFolder`, `ShareStatus`, `SharePaths`, `DropEffect`, `GuestDraggedFile`, `DraggedFile`, `WindowsInstaller` ([ADR-0043](adr/0043-shared-folders.md)), `MachineTemplate`, `MachineResources`, `HostCapacity`, `EngineLimits`, `MachineRequestProblem`, `StorageEstimate`, `InstallationFileInfo`, `MachineCreation`, `CreationStep`, `CreationStatus`, `LibraryListing`, `ListedMachine`, `DisplayPreset`, `MachineThumbnail` ([ADR-0047](adr/0047-library-window-and-machine-creator.md)), `PauseReason`, `MacKeyCodes`, `SendKeys` ([ADR-0048](adr/0048-the-machine-window.md)), `AccessibilityTreeRequest`, `AccessibilityTree`, `AccessibilityElement`, `AccessibilityRole`, `AccessibilityState`, `ElementBox`, `ElementAction`, `ElementActionResult` and their limits ([ADR-0058](adr/0058-windows-accessibility-tree.md)), `ShortcutProfile`, `MacKeyboardKind`, `KeyTransition` ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), `HostBattery` ([ADR-0050](adr/0050-hypervisor-battery.md)), `DiskUsage` with the rules for a fragmented disk and for a compaction that may leave one, `DiskLayout`, `DiskCompaction` ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)), `SSHPublicKey`, `SSHHostKeys`, `SSHHostKeyPin`, `SSHRoute`, `SSHHostNames` (the one rule for a machine's ssh names), `SSHNames`, `SSHEndpoint`, `SSHHostEntry`, `SSHConfiguration` ([ADR-0056](adr/0056-ssh.md)), and their validation, the display rule of each engine and system among it ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `OSMatesApplication` | application | Domain | the use cases, the ports they own, `ServiceError`, `HandedFile` (a descriptor a client opened and the file's name) |
| `OSMatesContracts` | published language | Application, Domain | `DaemonRequest`, `DaemonReply`, `DaemonContract` (version, Mach service name) |
| `OSMatesXPC` | adapter | Application, Contracts, Domain, XPC | `DaemonConnection`, `DaemonListener`, the message envelope, which carries a handed file as a file descriptor and refuses any other attachment to a request, `XPCVirtualMachineService`, `XPCWorkerCoordinator`, `XPCMachineControl`, `HandedFiles`, which opens a file for a client to hand over ([ADR-0047](adr/0047-library-window-and-machine-creator.md)) |
| `OSMatesVmnet` | adapter | Application, Domain, vmnet | `VmnetNetwork`, `VmnetNetworkProvider`, `VmnetInterface` for the frames of a network device OSMates emulates, with vmnet's checksum offload and TSO ([ADR-0042](adr/0042-virtio-net.md)) |
| `OSMatesVirtualization` | adapter | Application, Domain, Virtualization, AppKit, ScreenCaptureKit | `VirtualizationEngine`, `VirtualizationMachine` (with its connection to the guest agent's vsock port), the configuration builder (with the macOS guest tools share), `InputSynthesizer`, `DisplayCapture`, `DisplayStream`, which counts the display's frames ([ADR-0035](adr/0035-frames-events-and-input.md)); thumbnails from the stream's newest frame or one capture at their size ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); the person's pause, and displays that change size at the end of a reconfiguration, a Mac display made for its window's screen, with the stream following the view's frame; `PersonInput`, which hands the view the person's keys and pointer from the window in order, paced as `InputSynthesizer` paces agents'  ([ADR-0048](adr/0048-the-machine-window.md)): a macOS guest's own events, and for a Linux guest events made from the window's key transitions, which carry the modifiers the person and agents hold, as agents' do ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)); the time a machine is paused, which its agent's deadlines leave out, snapshots whose flushes and clones run off the main thread while it is paused, and disks that share their data with a clone separated before the guest runs ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |
| `OSMatesPlatform` | adapter | Application, Domain, AppKit, ServiceManagement, SystemConfiguration, Security, CryptoKit, ImageIO, UniformTypeIdentifiers, OSLog, IOKit, Carbon, ApplicationServices | `WorkspaceWorkerLauncher`, `LaunchAgentRegistration`, `SystemResolvers`, `KeychainSecretStore`, `SystemProcessMonitor`, `HostFiles` (files, SHA-256 and `bsdtar` on the host), `ProcessLog`, `GuestAgentPackages` (the app's guest agents, read into memory and checked, [ADR-0040](adr/0040-guest-agent-updates-itself.md)), `SystemPasteboard` (the Mac's pasteboard, read only inside a paste, [ADR-0045](adr/0045-clipboard.md)), `HostPowerSource` (the Mac's internal battery from IOKit's power sources, [ADR-0050](adr/0050-hypervisor-battery.md)), `MacKeyEvent` (a key event's key by its keyboard's kind, and the modifiers the Mac had down) and `SymbolicHotKeys` (Accessibility trust and Carbon's hot key mode, [ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), `LocalHostName` (the name a machine's bare ssh name must not take, [ADR-0056](adr/0056-ssh.md)), `TerminalScript` and `VSCode`, which open a machine in the default app for `.command` files and in VS Code's Remote-SSH ([ADR-0056](adr/0056-ssh.md)) |
| `OSMatesStorage` | adapter | Application, Domain | `FileMachineStore`: machine bundles, root disks cloned with APFS, the cloud-init seed written with `hdiutil` ([ADR-0014](adr/0014-machine-bundles.md)); a Windows machine's installation media, answer file disc ([ADR-0024](adr/0024-windows-machines.md)), which boots Setup with the media's boot files, read from the ISO mounted read-only with `diskutil`, and its El Torito image, and Secure Boot variables with Microsoft's keys and revocations and a `BootNext` to that disc ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)); clones ([ADR-0033](adr/0033-clones-and-runs.md)); reverts that swap the TPM's state folder whole ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)); creations' records, handed files copied with `fcopyfile`, thumbnails and the library volume's space ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); a machine's SSH key made with `ssh-keygen` and its pinned host keys in the bundle's `ssh/`, removed at once by a delete, whose bundle then goes to the trash, and OSMates' ssh_config ([ADR-0056](adr/0056-ssh.md)); `FileJobOutputStore` ([ADR-0031](adr/0031-jobs.md)); `APFSDiskImageCopier`, which clones a file and gives the copy its own data, or a shared file its own; `LibraryTrash`, the library's `.trash`, which deletes go through, removed in the background one at a time with throttled I/O; reverts that swap files with `RENAME_SWAP`; a disk's extents and 1 MiB units with data, and its compaction into those units ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |
| `OSMatesImages` | adapter | Application, Domain, CryptoKit, Compression, Security, Virtualization | `ImageCache`: downloading vendor images, verifying their checksums and the vendors' OpenPGP signatures, and unpacking tar.xz and qcow2 into sparse RAW disks ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)), with progress, cancellation that keeps the partial file, resumption by HTTP range, one download for the creations of an image, and partial files of older digests and builds removed ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); downloading macOS restore images, which `RestoreImages` looks up ([ADR-0017](adr/0017-macos-machines.md)); fetching EDK2 from Debian's signed archive ([ADR-0018](adr/0018-hypervisor-engine.md)) |
| `OSMatesHypervisor` | adapter | Application, Domain, TPM, Hypervisor | `HypervisorEngine`, `HypervisorMachine`: OSMates' own engine for machines that boot UEFI firmware, with the vCPUs, GICv3, PSCI, PL011, PL031, CFI flash and device tree of QEMU's virt layout ([ADR-0018](adr/0018-hypervisor-engine.md)); fw_cfg, ramfb, PCIe, NVMe, and xHCI with a USB keyboard and tablet ([ADR-0020](adr/0020-hypervisor-devices.md)) that wake their suspended ports ([ADR-0059](adr/0059-usb-remote-wakeup.md)); NVMe queues that work off the vCPU threads, flush with `F_FULLFSYNC` and hold the machine while the host's volume is full ([ADR-0046](adr/0046-hypervisor-disk-io.md)), and reset within their advertised timeout while a host call is stuck ([ADR-0052](adr/0052-nvme-resets-without-waiting-for-the-host.md)); a virtio GPU over PCI with an EDID, beside the ramfb ([ADR-0030](adr/0030-virtio-gpu.md)), whose size follows display events and the window's requests ([ADR-0044](adr/0044-display-follows-the-window.md)); a virtio-net device on its vmnet link, on a virtio transport with indirect descriptors and the event index whose devices may work off the vCPU threads ([ADR-0042](adr/0042-virtio-net.md)); a virtio-fs device whose requests a `FileServer` from the composition root answers, and the display's view, which hands the person's pointer to the runner for the guest's tablet, takes files dropped on a Windows machine and carries a drag of the guest's files off it ([ADR-0043](adr/0043-shared-folders.md)), takes no keys itself: the window's router hands the person's to the guest's keyboard ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), and draws from a display link only when there is something new to show; the person's pause, a hold whose guest time stands still ([ADR-0048](adr/0048-the-machine-window.md)), as a snapshot's does too, which gives each copy its own data before it ends, on a queue of its own, and disks that share their data with a clone separated before the guest runs ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)); USB DVD-ROM drives for optical discs ([ADR-0023](adr/0023-optical-discs.md)); a USB serial port for the guest agent ([ADR-0028](adr/0028-windows-guest-agent.md)), named `OSMates Serial Port` for the agent to find it ([ADR-0057](adr/0057-device-ids.md)); the IDs that name a device's maker or model in `DeviceIdentifiers`, with OSMates' PCI subsystem `1af4:1101` on every function, and a table of every ID the guest sees and its status ([ADR-0057](adr/0057-device-ids.md)); an ACPI power button ([ADR-0027](adr/0027-power-button.md)), a battery and an AC adapter that follow the Mac's and are absent on a Mac without a battery, both notified through the generic event device's event selector ([ADR-0050](adr/0050-hypervisor-battery.md)); ACPI tables and their AML ([ADR-0021](adr/0021-hypervisor-acpi.md)); SMBIOS tables whose system UUID is the machine's identifier ([ADR-0039](adr/0039-hypervisor-smbios.md)); the TPM's FIFO interface ([ADR-0022](adr/0022-hypervisor-tpm.md)), its physical presence interface as on QEMU's virt machine, and a hold while its state cannot be saved ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)); snapshots of the disks while the vCPUs are held out of the guest ([ADR-0029](adr/0029-hypervisor-snapshots.md)), after the TPM's command in flight ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) |
| `OSMatesFUSE` | adapter | Domain, Darwin | `FUSEServer`: Linux's FUSE 7.31 over a machine's shares under a read-only root, with nodes by parent, name and identity, no link followed, bounds, and Linux's flags and errors ([ADR-0043](adr/0043-shared-folders.md)) |
| `OSMatesTPM` | adapter | libtpms and libcrypto (`CLibTPMS`, built by `scripts/build-libtpms.sh`), CryptoKit | `TPM`: a TPM 2.0 from libtpms whose state persists in a directory ([ADR-0022](adr/0022-hypervisor-tpm.md)); `TPMStateFile`, the header with the state's length and SHA-256; files replaced whole and flushed with `F_FULLFSYNC`, checked with libtpms before it starts, and saves that wait instead of failing while they cannot be made ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) |
| `OSMatesGuestAgent` | adapter | Application, Domain, CryptoKit, ImageIO | `GuestAgentChannel`: the bootstrap every build keeps, the vsock port, the frame, `hello` with the agent's identity and the update methods ([ADR-0040](adr/0040-guest-agent-updates-itself.md)), with reply deadlines on the guest's clock ([ADR-0046](adr/0046-hypervisor-disk-io.md)); `GuestAgentClient`: the agent's protocol over a channel, with the guest untrusted ([ADR-0016](adr/0016-guest-agent.md), [ADR-0032](adr/0032-agent-protocol-2.md)), the clipboard's images as PNG and as the agent's BGRA ([ADR-0045](adr/0045-clipboard.md)), and accessibility trees checked against their requests ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| `OSMatesVision` | adapter | Application, Domain, Vision | `VisionTextRecognizer`: the text in an image, with boxes ([ADR-0036](adr/0036-mcp-surface.md)) |
| `OSMatesMCP` | adapter | Application, Domain, ImageIO | `MCPServer` (both MCP eras, tasks, resources, subscriptions), `VirtualMachineToolbox` with its tools, input vocabulary, coordinate spaces and resources, `ToolProfile`, `StdioTransport` ([ADR-0012](adr/0012-mcp-server.md), [ADR-0036](adr/0036-mcp-surface.md)); `AccessibilityOutline`, the text of an accessibility tree with the guest's strings escaped, which the CLI shares ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| `OSMatesPresentation` | adapter | Application, Domain, Observation | the app's `@MainActor @Observable` models: `LibraryModel`, which follows `osmatesd`'s events and the jobs of creations it starts, opens a running machine in a terminal or VS Code after `osmatesd` sets ssh up, through the closures of `SSHSetup`, and shows the ssh names the listing carries ([ADR-0056](adr/0056-ssh.md)), and builds `MachineCreatorModel` with its own ports, `LibraryEntry`, with the paused state and an installation's pause ([ADR-0046](adr/0046-hypervisor-disk-io.md)) and a compaction's progress ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)), and `CreationProgress`; the worker's `MachineWindowModel`, which follows the runner's `MachineReport`s, with the window's rules: `KeyRouter`, `CaptureState`, `FullScreenPresentation`, `MachineCommands`, `MachineTraits`, `StopPolicy`, `DisplayLayout` and `DisplayWindowSizing` ([ADR-0048](adr/0048-the-machine-window.md)), with `KeyRouter`'s keyboard shortcuts, `SystemShortcutPolicy` and `SystemShortcuts` ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)); typed values and errors, no text, no SwiftUI or AppKit ([ADR-0047](adr/0047-library-window-and-machine-creator.md)) |
| `OSMatesClients` | adapter | Application, Domain | `ClientRegistrar`: adds and removes the `osmates` server in the user configuration of MCP clients, editing their JSONC and TOML files in place, or through the client's own command ([ADR-0036](adr/0036-mcp-surface.md)); `SSHConfigEditor`, which adds and removes the marked `Include` of OSMates' ssh_config, whose default place it holds, at the top of `~/.ssh/config`, and counts one the person wrote, and `SSHUserConfiguration`, which reads the person's ssh host patterns through their includes; `ClientRegistrar` and `SSHConfigEditor` write through `ConfigurationFileWriter` ([ADR-0056](adr/0056-ssh.md)) |
| `OSMatesSSH` | adapter | Domain, Darwin, Network | `SSHDialer`: the Mac's networks, a connect to a guest's addresses within a budget, tried again for 30 seconds while Network.framework says macOS denies the local network, and the socket handed over with `SCM_RIGHTS` ([ADR-0056](adr/0056-ssh.md)) |
| `OSMatesTesting` | test support | Application, Domain, CryptoKit | one fake per port; `PrivacyLog`, which finds requests of `osmatesd` and workers in tccd's log for the integration and UI tests ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); `WindowsSuitePlan` and `WindowsBaseManifest`, the Windows suite's steps and what decides on its base ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md)); `DiskStepBounds`, the windows of the disk steps and what they hold the guest's writes to ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |

Rules:

1. Domain and Application import nothing but Foundation and each other. They never import Virtualization,
   vmnet, XPC, AppKit, SwiftUI or ServiceManagement.
2. An adapter never imports another adapter. Where two have to meet, the composition root connects them. The
   worker's `NetworkBinder` turns a vmnet network into the device attachment that `VirtualizationEngine` asks
   for through a closure, and into the link of standard library types that `HypervisorEngine` asks for; the worker
   gives `HypervisorEngine` the `FUSEServer` as a `FileServer` of closures, and `HostPowerSource` as a `PowerSource`.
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
| `VirtualMachineService` | app's models, CLI, MCP tools, `DisposableRun` and `FileTransfers` in jobs | `VirtualMachineSupervisor` (daemon), `XPCVirtualMachineService` (clients) | the supervisor wired with fakes |
| `JobService` | app's models, CLI, MCP tools | `JobQueue` (daemon), `XPCVirtualMachineService` (clients) | the queue wired with fakes |
| `WorkerCoordinator` | `VirtualMachineRunner` | `VirtualMachineSupervisor` (daemon), `XPCWorkerCoordinator` (worker) | `FakeWorkerCoordinator` |
| `MachineControl` | `VirtualMachineSupervisor`: screenshots and thumbnails, the display's state, waits and size, input, snapshots, guest requests, the agent's status, the worker's log, setting changes, the clipboard's status and the shares of running machines, and the person's pause and resume ([ADR-0048](adr/0048-the-machine-window.md)) | `VirtualMachineRunner` (worker), `XPCMachineControl` (daemon) | `FakeMachineControl` |
| `GuestAgent`, `GuestAgentUpdater` | `VirtualMachineRunner`, through the `GuestAgentConnection` a machine connects, and its `DisplayResizing` for `setDisplay`; accessibility trees and actions with the runner's epoch ([ADR-0058](adr/0058-windows-accessibility-tree.md)) | `GuestAgentClient` and `GuestAgentChannel`, connected by `VirtualizationMachine` and `HypervisorMachine` | `FakeGuestAgent` |
| `WorkerLauncher` | `VirtualMachineSupervisor` | `WorkspaceWorkerLauncher` | `FakeWorkerLauncher` |
| `NetworkProvider` | `VirtualMachineSupervisor` | `VmnetNetworkProvider` | `FakeNetworkProvider` |
| `VirtualMachineEngine`, `RunningMachine` | `VirtualMachineRunner`, and its `DisplayResizing` for `resizeDisplay`; `pause` and `resume` for the person, and `canRequestStop`, which a shutdown waits for ([ADR-0048](adr/0048-the-machine-window.md)) | `VirtualizationEngine`, `HypervisorEngine`, and `EngineRouter`, which picks one by boot method | `FakeEngine`, `FakeMachine` |
| `MachineStore` | `MachineLibrary` | `FileMachineStore` | `FakeMachineStore` |
| `DiskImageCopier` | `HypervisorMachine` and `VirtualizationMachine` in a snapshot's hold, both engines before a guest runs ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) | `APFSDiskImageCopier`, which the worker hands both engines | `FakeDiskImageCopier` |
| `PersonSSHConfiguration` | `MachineLibrary`: the names the person's ssh configuration uses ([ADR-0056](adr/0056-ssh.md)) | `SSHUserConfiguration` | `FakePersonSSHConfiguration` |
| `ImageProvider` | `MachineLibrary` | `ImageCache` | `FakeImageProvider` |
| `HostResolvers` | `MachineLibrary` | `SystemResolvers` | `FakeHostResolvers` |
| `RestoreImageCatalog` | `MachineLibrary` | `RestoreImages` | `FakeRestoreImageCatalog` |
| `SecretStore` | `MachineLibrary`: the password of a macOS or Windows account, for signing in ([ADR-0034](adr/0034-signing-in.md)) | `KeychainSecretStore` | `FakeSecretStore` |
| `ProcessMonitor` | `VirtualMachineSupervisor`: the host process that owns a machine | `SystemProcessMonitor` | `FakeProcessMonitor` |
| `JobOutputStore` | `JobQueue` | `FileJobOutputStore` | `FakeJobOutputStore` |
| `HostFileSystem` | `FileTransfers`, `DisposableRun`, `ClipboardFiles`, `ClipboardSync`, the runner's drops and drags | `HostFiles` | `FakeHostFileSystem` |
| `HostPasteboard` | `ClipboardSync`, which writes and clears it and reads its change count, never its content ([ADR-0045](adr/0045-clipboard.md)) | `SystemPasteboard` | `FakeHostPasteboard` |
| `HostSystemShortcuts` | `SystemShortcuts`, which reads the trust when the window's capture starts and turns the Mac's system shortcuts off until it ends ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) | `SymbolicHotKeys` | `FakeHostSystemShortcuts` |
| `TextRecognizer` | the `screen_text` tool, `osmates vm text` | `VisionTextRecognizer` | `FakeTextRecognizer` |
| `GuestProcessChannel` | everything that streams a guest process | `AgentProcessChannel` (worker), `ServiceProcessChannel` (daemon and clients) | `FakeGuestAgent` behind either |
| `GuestClipboard` | `ClipboardFiles`, `ClipboardSync`, the CLI and MCP tools | `AgentGuestClipboard` (worker), `ServiceGuestClipboard` (daemon and clients) | `FakeGuestAgent` behind either |

## Use cases

| Use case | Runs in | Does |
|---|---|---|
| `VirtualMachineSupervisor` (actor) | `osmatesd` | runs creations in tasks it keeps, claims one a resume runs, reports their steps, cancels them on delete, lists the library with install workers folded into their creations, adopts install workers that rejoin and sorts recorded creations into resumable and interrupted at start, serves thumbnails and writes the newest into the bundle ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); validates specs; launches and stops workers; answers check-ins; acquires shared networks; records reported states, with a paused machine's reason; marks machines whose worker exited as failed; adopts machines that rejoin after a restart; checks the shape of input and forwards screenshots, display waits and input to the worker; validates display sizes with the domain's rule, with the machine's scale when a request has none, forwards them to the worker or stores them for a stopped machine, keeps the display it accepts and the sizes the guest shows; validates guest requests and forwards them to the worker, waiting while the machine starts; applies a setting change to a running machine's worker first and then records it, one at a time for a machine, shares among them, checked against the machine library and the image cache, which the assignment hands the worker too ([ADR-0043](adr/0043-shared-folders.md)); creates, clones, starts and deletes library machines; installs a macOS machine through a worker before it joins the library; takes snapshots through the worker of a running machine, and reverts machines, stopping them first; shows a paused machine's screen, display state and thumbnail, refuses its new guest requests, the guest's clipboard, input, display waits and sizes, snapshots and clones with the reason it reported, lets requests about a process already running wait for the guest, applies its setting changes, and gives a creation whose install worker pauses the reason, in its job's progress too, without counting the pause against the installation's time ([ADR-0046](adr/0046-hypervisor-disk-io.md)); forwards the person's pause and resume to the worker, takes snapshots of a machine the person paused, and resizes Virtualization.framework displays without a scale ([ADR-0048](adr/0048-the-machine-window.md)); signs in with the password from the Keychain; gives ssh a running library machine's endpoint, with its key authorized through `SSHAccess` and its guest's host keys pinned at the first request and checked at every later one, refusing a machine being reverted, compacted or deleted, and lists each library machine with its ssh names ([ADR-0056](adr/0056-ssh.md)); stops a machine whose owner exits and deletes an ephemeral one that stops; deletes a machine once its worker has ended, or 10 seconds after its stop, refuses to start, clone, snapshot, revert, compact or delete it again meanwhile, and keeps it if it runs when the wait ends; keeps the events; counts a library disk's layout off the request path, after a stop, a clone, a revert or a compaction and once for a stopped machine asked about, but never a throwaway run's clone, and drops a count the disk changed under; compacts a stopped machine's disk for a job once the volume has room, lists the job with the machine and refuses to start, clone, snapshot, revert or delete the machine meanwhile ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |
| `JobQueue` (actor) | `osmatesd` | runs long operations as jobs over the supervisor, keeps their status and output, cancels them, and forgets them an hour after they end; creations run only as jobs, whose progress is the creation's step and its machine's pause ([ADR-0046](adr/0046-hypervisor-disk-io.md)), and a restarted daemon resumes downloads as jobs ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); compactions run as jobs with their fraction done ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |
| `FileTransfers` | `osmatesd`, in a job | copies a file with a SHA-256 check of both ends, and a folder as a tar stream through a guest process (`GuestArchiveStream`) |
| `ClipboardSync` (actor) | each worker | carries a Windows guest's clipboard to the Mac while its window is key, and the Mac's to the guest on Edit > Paste, by the machine's setting; leaves out what is over the limits; gives files in a share as their paths ([ADR-0043](adr/0043-shared-folders.md)); reports the channel's state ([ADR-0045](adr/0045-clipboard.md)); while the machine is paused, says so, pastes nothing, watches nothing and copies no pending files ([ADR-0046](adr/0046-hypervisor-disk-io.md)) |
| `ClipboardFiles` | a worker, or `osmatesd` in a job | the clipboard's files as one tar stream: `bsdtar` on the Mac and the agent's `osmates-agent archive` as the user at the screen, which takes any name Windows does (`GuestArchiveStream`); names as the agent writes them, and nothing but files and folders from the guest |
| `DisposableRun` | `osmatesd`, in a job | one command in a throwaway clone, without shares: clone, start, sign in for a desktop program, copy in, run, copy out, stop |
| `MachineLibrary` (actor) | `osmatesd` | keeps the templates and checks requests with the domain's rule and the host's limits; records creations with their password before anything is downloaded, receives handed files, estimates and checks the space a creation needs, and restages an installation ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); stages macOS machines with a restore image and the spec that installs it; creates machines from catalog images: reserves the name, gets the base image, and writes the bundle with a cloud-init seed; lists, finds and deletes machines; turns a machine into the spec a worker runs; writes the seed again before a boot, with the current guest agent; keeps snapshots: stages, commits, lists, deletes and reverts them ([ADR-0013](adr/0013-live-snapshots.md)); checks a compaction's space with the domain's rule and compacts the disk; a space check that comes up short waits for the trash's deletes first ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)); gives a machine that joins the library its SSH key, and keeps OSMates' ssh_config current, one write after another, with the names each machine is served by, which a listing checks again against the person's ssh configuration ([ADR-0056](adr/0056-ssh.md)) |
| `SSHAccess` | `osmatesd`, for an endpoint | through the guest agent: authorizes the machine's key for an account, as that account in Linux and macOS and as LocalSystem in Windows, and reads sshd's host keys, which only the host checks ([ADR-0056](adr/0056-ssh.md)) |
| `DisplayResizing` (actor) | each worker | changes a running machine's display one change at a time: on the engine the device's event and acknowledgement, the agent's `display/set` for Windows once a user's desktop shows, and the size shown; on Virtualization.framework the reconfiguration, whose end within 5 seconds shows the size ([ADR-0048](adr/0048-the-machine-window.md)); a new request replaces one that waits; what the driver or Windows cannot take yet waits for the driver, the agent or a sign-in, and a change a pause holds or cuts, in the device, in the agent or before the size shows, waits as for the agent until the guest runs ([ADR-0046](adr/0046-hypervisor-disk-io.md)); logs each step's time ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `VirtualMachineRunner` (actor) | each worker | checks in; builds and starts the machine; turns its events into state reports; rejoins a restarted supervisor and moves the machine to a new shared network; serves `MachineControl`; installs macOS when the spec carries a restore image, reporting progress; keeps the connection to the guest agent, opening it again when it closes, and sets the guest's clock after a restore and after a pause, off its event loop and again on a heartbeat when the agent does not answer; reports `paused` with the reason while the machine holds its guest, again to a rejoined supervisor, and meanwhile refuses input, pastes, display waits and sizes, snapshots, new guest requests, drops and copies of dragged files, also those that waited for the input turn, gives a drag off the window no files, drops the window's input but its releases, a button's where the pointer was, holds the window's size and the size shown for the guest's return, and tells `ClipboardSync` and `DisplayResizing` before osmatesd ([ADR-0046](adr/0046-hypervisor-disk-io.md)); replaces an agent of another build with the app's before it serves, sends an update again that a restart of the guest cut short, and refuses one it could not replace ([ADR-0040](adr/0040-guest-agent-updates-itself.md)); has the guest flush its disks before a snapshot without memory; pastes through the guest's clipboard, also the person's paste, in one input turn; sends the person's pointer on an engine machine's window in input turns, as any caller's; lets go of the keys and buttons callers' actions left down when the machine pauses and when its session with osmatesd ends ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)); checks input against what the display shows; owns `DisplayResizing`, which window requests, `vm resize`, the agent and sign-ins feed, and records the sizes the guest shows that the machine's rule takes while a user is signed in; keeps the machine's `ClipboardSync` and serves the guest's clipboard to `osmatesd` in chunks, withholding what came from the Mac or is concealed; applies setting changes one at a time; opens the machine's shares before it starts and changes them while it runs, a share it cannot open left out at start and refused later; drops files the person dragged onto the window, a share's that folders lead to by its path and others copied in, and takes the files of a drag the person carries off it, a share's as the Mac's own and others copied once dropped, holding the input turn ([ADR-0043](adr/0043-shared-folders.md)); watches the guest and reports what its screen shows; shuts the machine down once, one still starting, restoring or taking a snapshot once the guest can be asked, through the guest agent's `power/off` or the power button when the agent cannot, turns it off after 30 seconds or at once when the host holds it, saying why, and reports nothing but the shutdown once it starts ([ADR-0049](adr/0049-shut-down-through-the-guest-agent.md)); pauses and resumes for the person, refusing to lift the host's hold, and lifts the person's pause before a shutdown, also one still being applied, within the shutdown's grace, takes a person-paused machine's snapshot without the guest's flush, one at a time with pauses and resumes, asks the guest to shut down for the window with the power button and without forcing it, stops it at once for Force Stop, streams `MachineReport`s to the window, and lets the machine go once it stopped ([ADR-0048](adr/0048-the-machine-window.md)); during a snapshot sends no heartbeat, says so after a second, and has a shutdown wait for it, up to 2 minutes, before the guest's grace, and after a running machine's snapshot sets the guest's clock ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)); keeps an accessibility epoch, renewed with each connection to the agent, reads a tree again once when it was read at another display size, runs an action after the input already queued but outside the input turn, and logs each request's counts and times, never a value ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |

The app, the CLI and the MCP tools have no use cases of their own. `GuestFileTransfer` gives them whole files over
the service's chunk operations, `GuestClipboardTransfer` whole parts of a guest's clipboard through `ChunkPipeline`,
`GuestRequests` typed calls over its one guest request, and `ElementActing`'s `actAndVerify` an element action with
its `ElementActionOutcome`, from the effect the agent reads back or else a change of the screen
([ADR-0058](adr/0058-windows-accessibility-tree.md)). Each CLI command, MCP tool call and XPC request maps to
`VirtualMachineService` and `JobService` operations.

## Composition roots

| Target | Wires |
|---|---|
| `OSMatesDaemon/main.swift` | the library's leftovers and trash, taken up before the supervisor resumes ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)); the host's capacity, with Virtualization.framework's allowed ranges; `FileMachineStore` (with the guest agents that `GuestAgents.json` names in the app's resources, the Windows drivers and WinFsp in `WindowsDrivers`, and OSMates' ssh_config), `ImageCache`, `RestoreImages`, `KeychainSecretStore`, `SystemResolvers`, the CLI beside `osmatesd` as ssh's ProxyCommand, `SSHUserConfiguration` and the Mac's name into `MachineLibrary`, which writes the ssh_config at start ([ADR-0056](adr/0056-ssh.md)); the library, `VmnetNetworkProvider`, `WorkspaceWorkerLauncher` and `SystemProcessMonitor` into `VirtualMachineSupervisor`; the supervisor, `FileJobOutputStore` and `HostFiles` into `JobQueue`, which resumes recorded downloads at start; both exposed through `DaemonListener` |
| `OSMatesWorker/WorkerAppDelegate.swift` | `XPCWorkerCoordinator`, and an `EngineRouter` over `VirtualizationEngine` (with `NetworkBinder`, the machine's window to show the display, and `GuestAgentClient` for the guest agent's port, with the machine's paused time) and `HypervisorEngine` (whose framebuffer shows in the same window, with `GuestAgentClient` for its serial port, `NetworkBinder`'s `VmnetInterface` for its network device's link, a `FUSEServer` per machine for its file system, which keeps shares out of the protected folders the assignment carries, the window's drop of files and drag of them off it, and `HostPowerSource` for its battery), both with one `APFSDiskImageCopier` ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)), into `VirtualMachineRunner`, with the app's agents from `GuestAgentPackages`, `ProcessLog` for the worker's log, and `SystemPasteboard` and `HostFiles` for the clipboard; the connection's interruptions into `rejoin()`; the open-file limit, raised to the system's for the file server ([ADR-0043](adr/0043-shared-folders.md)); a user-initiated, latency-critical activity while the machine runs, which keeps App Nap off a worker whose window is hidden ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)); the runner and an `XPCVirtualMachineService` on the worker's own connection into `MachineWindowModel`, which `MachineWindowController` shows with the main menu, the toolbar, the Dock menu and `InputCapture`, which hands keys to Virtualization.framework's view through `PersonInput` and to the engine's keyboard through the runner's input turns, with `SystemShortcuts` over `SymbolicHotKeys` ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)), and `StopPolicy` once the machine stops: the window stays with Start, or the worker ends ([ADR-0048](adr/0048-the-machine-window.md)) |
| `OSMates/OSMatesApp.swift` | one `DaemonConnection` and `XPCVirtualMachineService` for both ports into `LibraryModel`, with the connection's interruptions, which builds the creator's model with them; an `SSHSetup` over `SSHConfigEditor`, `TerminalScript`, `VSCode` and `SSHDialer`'s networks, with the CLI in the app's `Helpers` ([ADR-0056](adr/0056-ssh.md)); `LaunchAgentRegistration` into `BackgroundService`; the library `Window`, its commands and `Settings` ([ADR-0047](adr/0047-library-window-and-machine-creator.md)) |
| `OSMatesCLI/OSMatesCommand.swift` | `XPCVirtualMachineService` for every command; `osmates mcp` puts it, a `ToolProfile`, `VisionTextRecognizer` and `HandedFiles.open` behind `VirtualMachineToolbox` and `MCPServer` on stdio |
| `OSMatesCLI/MCPClientCommands.swift` | `ClientRegistrar` with the user's home and environment, for `osmates mcp install`, `uninstall` and `clients` |
| `OSMatesCLI/SSHCommands.swift` | `osmates ssh`, which runs `/usr/bin/ssh` on OSMates' ssh_config after the endpoint; `osmates ssh-proxy`, `SSHDialer` behind ssh's ProxyCommand; `osmates ssh-config` over `SSHConfigEditor`, with the names the library listing carries ([ADR-0056](adr/0056-ssh.md)) |

Dependencies are passed through initialisers (Pure DI); there is no container.

## Repository layout

```
OSMates.xcodeproj/       committed project; one synchronized folder per target; the package in a Packages group; one scheme
UnitTests.xctestplan     the scheme's test plan: the package's unit test targets (ADR-0038)
UITests.xctestplan       the scheme's second plan: the app's UI tests, which `make uitest` runs (ADR-0047)
OSMates/                 app target (SwiftUI): the library, the creator, Settings
Icon/                    OSMates.icon, the Icon Composer app icon of the app and the worker (ADR-0061)
OSMatesUITests/          the app's UI tests (XCTest and XCUIAutomation)
OSMatesWorker/           worker app target (AppKit); one instance per VM: the machine's window, menus and toolbar
OSMatesDaemon/           osmatesd target and its LaunchAgent property list
OSMatesCLI/              osmates command-line tool target
Packages/OSMatesKit/     local Swift package, a folder of the project: Sources/<Module>, Tests/<Module>Tests
osmates-agent/           the guest agent, a Rust crate built for arm64 Linux, macOS and Windows (ADR-0016, 0019, 0028, 0032)
plugins/osmates/         the Claude Code plugin: the MCP server and a skill; .claude-plugin/ is its marketplace
ThirdParty/              files from other projects that the app carries, unchanged, with their licenses (ADR-0030, ADR-0043)
Configs/Shared.xcconfig  settings shared by every target
scripts/                 longer procedures, such as building the Linux test guest and the guest agent
docs/                    roadmap, architecture, ADRs, spike reports
.github/workflows/       CI: lint, unit tests, unsigned build, test build for Xcode; the nightly client contract tests
Makefile                 build, build-tests, test, integration, windows-base, uitest, contract, format, lint, check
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
- **Device IDs:** [ADR-0057](adr/0057-device-ids.md) has the table of every ID a guest sees: who gave it, whether
  it is registered, what defines it and where the code has it. A new device's IDs go in it and in
  `DeviceIdentifiers`.
- **Logging:** `os.Logger` with subsystem `com.osmates.OSMates` and one category per process or module.
- **IPC:** XPC with `XPCPeerRequirement.isFromSameTeam()` on both ends
  ([ADR-0007](adr/0007-ipc-contracts-and-wire-format.md)).
- **Formatting:** `swift format` with `.swift-format` at the root, `cargo fmt` and `cargo clippy` for the guest
  agent; `.editorconfig` for editors. `make format` formats and `make lint` checks.
- **Tests:** Swift Testing. `make test` runs the unit tests in `Packages/OSMatesKit/Tests` and the guest agent's
  `cargo test`. In Xcode, the `OSMates` scheme runs the same Swift tests through `UnitTests.xctestplan`, which
  `make build-tests` builds ([ADR-0038](adr/0038-xcode-test-plan.md)).
  `make integration` builds and signs the app, builds the Linux test guest and runs
  `OSMatesIntegrationTests` against real VMs. The Windows suite installs from the ISO or runs on an APFS clone of a
  base that `make windows-base` keeps ([ADR-0055](adr/0055-windows-suite-on-a-base-install.md)). A platform
  limitation is kept as a `withKnownIssue` canary, which fails once Apple fixes it. The app's UI tests use XCTest
  and XCUIAutomation, as Apple advises for UI tests, in `UITests.xctestplan`; `make uitest` runs them against the
  signed build and needs Automation Mode
  ([ADR-0047](adr/0047-library-window-and-machine-creator.md)); the machine window's tests need no other machine
  running ([ADR-0048](adr/0048-the-machine-window.md)). `make contract` runs real MCP clients against a machine; they call models, so it runs
  on request and nightly ([ADR-0036](adr/0036-mcp-surface.md)).
- **Project file:** edit it in Xcode. Source files need no project change, because folders are synchronized and
  the package is a folder of the project ([ADR-0006](adr/0006-project-structure-and-tooling.md),
  [ADR-0038](adr/0038-xcode-test-plan.md)).
- **Decisions:** anything that changes these rules or the process model gets an ADR.

## Known platform constraints (macOS 27.0)

Found by spikes S1, S2, S3, S3b and S8, and in phase 1, and kept as tests or canaries in `OSMatesIntegrationTests`,
but for vmnet's offloads, which spike S8's probe (`docs/spikes/probes/s8`) checks again:

| Constraint | Consequence |
|---|---|
| A vmnet network ends with the process that created it, and VMs on it get no callback | When `osmatesd` restarts, machines on a shared network move to a new network: about 4 s offline and a new address (spike S3b) |
| A vmnet network with an explicit subnet carries no traffic | No subnets, DHCP reservations or vmnet port forwarding yet; addresses come from the guest agent |
| `osmatesd` keeps its state in memory | Workers rejoin a restarted daemon, which adopts their machines (spike S3b) |
| Every worker instance shows the same name in the Dock | VMs are told apart by Dock icon and window title |
| Every worker instance has one bundle identifier, and an XCUIAutomation proxy acts on any instance of it | The machine window's UI tests run only while no other machine's worker runs ([ADR-0048](adr/0048-the-machine-window.md)) |
| Local Network Privacy can block a process's connections to guest addresses ("Local network prohibited") | Host-to-guest control uses the guest agent over vsock rather than TCP to the guest's address ([ADR-0016](adr/0016-guest-agent.md)). Only the person's ssh connects, through `osmates ssh-proxy`, which counts against the app responsible for that ssh; the app and the CLI declare `NSLocalNetworkUsageDescription`, and the dialer waits 30 seconds on a denial so that the alert can be answered ([ADR-0056](adr/0056-ssh.md)) |
| OpenSSH Server is a Windows feature that Windows Update supplies, and Setup and the first logon run without a network | Windows machines get SSH once the person adds OpenSSH Server; the errors give Microsoft's commands ([ADR-0056](adr/0056-ssh.md)) |
| Adding OpenSSH Server makes its firewall rule for the Private profile only, and Windows counts OSMates' network as Public | The errors' commands end with `Set-NetFirewallRule -Name OpenSSH-Server-In-TCP -Profile Any`, and a Windows guest that does not answer gets that command ([ADR-0056](adr/0056-ssh.md)) |
| Terminal asks before it opens an `ssh://` URL from another app, unless the host is in `~/.ssh/known_hosts` | Open in Terminal opens a `.command` file that runs `osmates ssh <name>` instead ([ADR-0056](adr/0056-ssh.md)) |
| Virtualization.framework has no public API for a display's pixels or for input | Screenshots come from the worker's own window through ScreenCaptureKit; input is AppKit events sent to the view, a technique kept under a canary ([ADR-0011](adr/0011-display-capture-and-input.md)) |
| The NAT gateway's DNS proxy does not answer when another process holds an IPv4 address on port 53, such as dnsmasq from Laravel Valet | The cloud-init seed adds the host's name servers to the guest's DNS ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)) |
| APFS keeps only large gaps between writes as holes, and fills smaller ones with zeros on disk | Unpacked images get holes punched wherever no data was written |
| Virtualization.framework does not tell when a display's frame changes | The worker counts frames from a ScreenCaptureKit stream of its own window while someone watches ([ADR-0035](adr/0035-frames-events-and-input.md)) |
| Virtualization.framework does not document how its view shows a display of another aspect, what `sizeInPixels` reads after a request the guest ignores, or what the view does with a Command key-down passed to `keyDown(with:)` | The window letterboxes the view at the shown aspect, a size counts as shown only at the end of its reconfiguration, and the UI tests are the canary ([ADR-0048](adr/0048-the-machine-window.md)) |
| A local event monitor does not see the events of menu tracking and window drags | Keys typed while a menu is open go to the menu, not the guest ([ADR-0048](adr/0048-the-machine-window.md)); the guest lets go of the person's other keys and buttons when a menu starts tracking or the window starts to move, even one still held, and of a modifier released meanwhile at the window's next event or within half a second ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) |
| macOS keeps ⌘Space, Mission Control and, outside a full screen that hides the Dock, ⌘Tab unless an app trusted for Accessibility turns its hot keys off while it is frontmost | Windows and Linux machines' windows take them only once the person trusts the worker from Machine > Keyboard Shortcuts, which also lets the process running the engine's devices control the Mac's interface; a macOS guest's window on Virtualization.framework takes them through `capturesSystemKeys` ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) |
| Virtualization.framework's USB keyboard drops the Mac's JIS codes, Help and the context menu key, whatever keyboard type an event carries | Agents are refused those keys on Linux machines there; the engine's keyboard has them ([ADR-0054](adr/0054-keyboard-shortcuts-and-layouts.md)) |
| The framework's keyboard and pointing device reach the guest on paths of their own, and its pointing device has three buttons | Input pauses 50 ms when it moves between them; back and forward are refused on these machines |
| macOS has no public way for a daemon to ask whether the screen is locked | A macOS guest's lock state is unknown; signing in at its lock screen needs the caller to say that it is one ([ADR-0034](adr/0034-signing-in.md)) |
| Windows reads its USB serial port 4 KiB at a time | The agent's channel in Windows carries about 90 MB/s each way ([ADR-0032](adr/0032-agent-protocol-2.md)) |
| Windows keeps a job's processes in the job's session, and a handle cannot be inherited across sessions | A desktop program is created by a session helper the agent starts in the user's session ([ADR-0041](adr/0041-programs-on-the-users-desktop.md)) |
| macOS has no public API for the clock speed of a CPU core | SMBIOS gives the processor's speeds as unknown; Windows shows a speed of its own ([ADR-0039](adr/0039-hypervisor-smbios.md)) |
| `viogpudo` does not change Windows' mode on a display event, and `viogpuap`, which does, reads the size through a driver-private escape | The guest agent sets the mode with `SetDisplayConfig` from the user's session helper ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `viogpudo` sizes its framebuffer memory once, when it starts, from BAR 0 and its largest mode, and refuses larger modes | The GPU's BAR 0 is 64 MiB, which holds any size of the engine's rule ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `viogpudo` takes a configuration change only by MSI-X | Without MSI-X a new size waits for the driver's next start ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| No documented Windows API sets one monitor's scale, and the per-monitor default comes from an unpublished formula | The scale is `Win8DpiScaling` and `LogPixels` in the user's settings, written on the user's desktop, which apply at the next sign-in ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| `SetDisplayConfig` refuses a secure desktop such as the elevation prompt, and nobody's desktop shows at the login screen | A new size waits there for the user's desktop; WE-20 is to change that ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| macOS documents its battery's charge only in percent, without its capacity in energy or a cycle count | The guest's battery is normalized to 10,000 mWh with no cycle count ([ADR-0050](adr/0050-hypervisor-battery.md)) |
| Virtualization.framework has no API for a guest's battery or power source | Its Linux and macOS machines show no battery ([ADR-0050](adr/0050-hypervisor-battery.md)) |
| Microsoft's loaders do not start from EDK2's volume of a disc's UDF file system: `cdboot_noprompt.efi` and `cdboot.efi` return `Not Found`, Windows Boot Manager `Invalid Parameter`; the El Torito image of Microsoft's media is `cdboot.efi`, which waits for a key | The answer disc carries the media's boot files with `efisys_noprompt.bin` as its El Torito image, and the firmware boots it once through `BootNext`; the ISO stays as it is ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) |
| Attestation trusts an endorsement key certificate only from the TPM makers Microsoft lists, and Debian's EDK2 for Arm runs no physical presence request | The TPM has no such certificate, so Windows logs events 1040 and 1041 at each boot, and it cannot be cleared through PPI ([ADR-0051](adr/0051-firmware-trust-setup-and-tpm-state.md)) |
| Windows takes a press of the power button while its power plan has the display off as a request to turn the display on, and does not shut down | `vm stop` asks the guest agent's `power/off` first; the press is the fallback, and a machine turned off after it says so ([ADR-0049](adr/0049-shut-down-through-the-guest-agent.md)). The window's Shut Down stays a press, since `power/off` closes apps without asking to save, so there a first press only turns the display on ([ADR-0048](adr/0048-the-machine-window.md)) |
| A display the power plan turned off shows no new mode until it is on again | The session helper turns it on with `SetThreadExecutionState` before it sets a mode ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| A sign-out leaves LogonUI running in its session, with no user, for a moment after the console has moved on | The agent reports a login screen only for a session that still has the console and is not unlocked ([ADR-0044](adr/0044-display-follows-the-window.md)) |
| Windows' StorNVMe sends no Doorbell Buffer Config, also when the controller offers it, and Hypervisor.framework's own work takes 39 to 46 percent of a vCPU's time under disk load | Every submission and completion queue head update of Windows traps, and NVMe's commands run off the vCPU that rang; Windows reads 4 KiB at random at 67,000 to 86,000 IOPS, short of WE-04's 100,000 ([ADR-0046](adr/0046-hypervisor-disk-io.md)) |
| APFS gives the first file written after a clone its own data stream, in time that grows with its extents: 20 to 23 s for a Windows disk of 296,000 | The copy is written in the hold with the guest's clock stopped, or before its guest starts; a fragmented image makes holds longer until it is compacted ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)). The NVMe controller still rides out a stall with resets ([ADR-0052](adr/0052-nvme-resets-without-waiting-for-the-host.md)) |
| Deleting an image whose blocks another shares takes APFS tens of seconds and can slow every file's `F_FULLFSYNC` | Deletes run in the background, one at a time, with throttled I/O ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |
| `setiopolicy_np` refuses a thread's I/O policy on a GCD worker thread (EINVAL), and a thread's own I/O policy takes its QoS class away | The library's trash removes on a thread of its own, which sets `IOPOL_THROTTLE` once and runs at the default CPU priority ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |
| Once the data is written back, on a sync or by itself within about 30 s, APFS fills with zeros a gap under 16 MiB between writes, and a file's end under 16 MiB after its last write | A compaction punches each gap back into a hole once the unit after it is written, so the copy takes its data and about one gap at a time ([ADR-0053](adr/0053-disk-image-copies-take-the-clone-work.md)) |
| A frame written to a vmnet interface carries no segment size, and vmnet does not tell the segment size of the TCP frames it coalesces | The network device cuts the guest's large sends into frames of the MTU itself, and gives coalesced frames the largest segment size the MTU allows ([ADR-0042](adr/0042-virtio-net.md)) |
| vmnet's virtio header mode marks a coalesced frame as not segmented and sets `RSC_INFO`, which VIRTIO 1.3 forbids without `RSC_EXT` (spike S8) | The interface starts with checksum offload and TSO, and the device writes its own headers ([ADR-0042](adr/0042-virtio-net.md)) |
| No document says how privacy checks treat a file descriptor handed to another process | Clients hand `osmatesd` the installation file they opened; `IntegrationTests.Library.handsInstallationFilesWithoutAPrivacyRequest` checks that macOS asks neither `osmatesd` nor a worker, and the fallback is the path again ([ADR-0047](adr/0047-library-window-and-machine-creator.md)) |
| macOS asks the person before an app reads the general pasteboard, except in a paste the person makes, and lists an app in System Settings only after it has asked | A worker reads the Mac's pasteboard only inside Edit > Paste in its machine's window ([ADR-0045](adr/0045-clipboard.md)) |
| Windows keeps a clipboard per window station, and the agent runs in session 0's | The clipboard is served by a session helper in the user's session ([ADR-0045](adr/0045-clipboard.md)) |
| Windows denies the clipboard to the user's desktop while the screen is locked | The agent answers `-32008` naming the lock, and the clipboard waits for the user to unlock the screen ([ADR-0045](adr/0045-clipboard.md)) |
| `virtiofs.exe` lists directories with `READDIRPLUS` only and keeps every node it is given until it deletes the node's file, its service stops or the guest restarts | A listing gives node 0 to an entry the guest has no node of, but for a link; the file server bounds its nodes at 262144, drops those whose name went elsewhere first, and answers `ENFILE` past them ([ADR-0043](adr/0043-shared-folders.md)) |
| `virtiofs.exe` ends when its whole volume is flushed, which Windows does before it hibernates, also for Fast Startup at a shutdown | The first logon turns hibernation off and has Windows restart the service when it ends; `disk/flush` writes only volumes with extents on a disk ([ADR-0043](adr/0043-shared-folders.md)) |
| A drag in Windows is OLE's, which the source's process runs while it holds the pointer | A window of the session helper's own under the pointer reads the drag's files and ends it there ([ADR-0043](adr/0043-shared-folders.md)) |
| OLE brings a drag to another program's window only while a mouse button is down, and `DoDragDrop` begins only once its thread has a mouse message | The session helper presses the left button on a window of its own at the drop's point, leaves the press for `DoDragDrop` to begin with, and lets the button go once the window there takes the files ([ADR-0043](adr/0043-shared-folders.md)) |
| When another app takes a file promise, AppKit asks the promise's delegate for its queue on a queue of File Coordination's, though the SDK marks the method main actor | The display's view answers it, and the file's name, off the main actor ([ADR-0043](adr/0043-shared-folders.md)) |
| `viofs` 0.1.302 locks a read's buffer, an address in `virtiofs.exe`, in the handler of a sequential queue, which KMDF can call from its completion DPC in another process | Reads of a share in Windows can fail with `ERROR_SWAPERROR`; the guest agent reads such a read again, three reads in all, and other programs' reads can still fail until virtio-win ships its fix ([ADR-0062](adr/0062-share-reads-that-viofs-fails.md)) |
| `virtiofs.exe` refuses a path longer than 259 bytes in UTF-8 from its drive's root | Deep trees and long names in a share cannot be opened in Windows ([ADR-0043](adr/0043-shared-folders.md)) |
| A firmlink gives a Mac folder two paths, and `F_GETPATH` the one through `/Users` | The worker compares a share's folder with the protected folders and the other shares by `F_GETPATH_NOFIRMLINK` ([ADR-0043](adr/0043-shared-folders.md)) |
| A medium-integrity program cannot reach an elevated program's UI without `uiAccess`, which needs a signed program in a protected folder; no program of the user's can read the secure desktop of a User Account Control prompt | A window elevated under the user's account is listed `denied` without its controls, and a tree while a prompt shows answers `-32008` naming the prompt ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| A client that may reach its own UI makes UI Automation's calls from a thread that owns no window, in the MTA; a provider can block past UI Automation's timeouts | The session helper reads the tree on a thread of its own, sets the timeouts to the time left, and ends itself when a call is stuck 2 seconds past its deadline ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| Windows draws a ghost of a hung window, a window of `dwm.exe` in front of it, and the GetWindow chain lists neither Start nor Search while they show | The hung window is listed `unresponsive`, its ghost as Windows draws it, and, while the foreground window is not in the chain, the roots take UI Automation's root children that the chain lacks ([ADR-0058](adr/0058-windows-accessibility-tree.md)) |
| `virtiofs.exe` reads FUSE error numbers as Microsoft's C runtime numbers them, not as Linux does | Read-only shares answer `EACCES`, which Windows shows as Access denied; a few uncommon errors show as other ones ([ADR-0043](adr/0043-shared-folders.md)) |
| `virtiofs.exe` deletes a file when its handle closes, where WinFsp drops the error, and opens a volume's root by looking up `.` | A read-only share shows no write permission, which makes WinFsp refuse the delete, and `LOOKUP` alone takes `.` and `..` ([ADR-0043](adr/0043-shared-folders.md)) |
| macOS asks the person before a process reads Documents, Desktop or Downloads | The daemon checks a share's path without opening it, and the worker that serves it is the process macOS asks ([ADR-0043](adr/0043-shared-folders.md)) |
