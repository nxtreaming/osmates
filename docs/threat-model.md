# OSMates threat model

OSMates runs other people's operating systems and lets AI agents drive them. The guest is untrusted: what it sends
the host is validated, and a guest never reaches the Mac but through what OSMates hands it
([ADR-0016](adr/0016-guest-agent.md), [ADR-0043](adr/0043-shared-folders.md)). An agent on MCP is held to what the
person allowed, a profile and a lease of the machine
([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md)). This document says where untrusted bytes enter,
which code reads them, in which process and thread, and what a fault there costs. Every parser of untrusted bytes has
a row in [Parsers](#parsers), with a fuzz target or the reason it has none
([ADR-0103](adr/0103-fuzzing-parsers-of-untrusted-data.md)). `ThreatModelTests` checks that
table against the fuzz corpus.

## Assets

- The person's account on the Mac: their files, Keychain items, `~/.ssh`, and anything that runs as them.
- Other machines: their disks, memory, shares and saved states.
- The Mac's loopback services and the networks the Mac reaches.
- Secrets kept out of guests.
- The audit trail ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md)).
- The integrity of the images OSMates downloads and boots ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md),
  [ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)).
- The Mac's Gatekeeper checks on files that arrive from elsewhere.
- A guest's own integrity against its unprivileged programs, where the agent runs as root or LocalSystem.
- The Mac's microphone, which one grant gives every worker
  ([ADR-0099](adr/0099-engine-uses-usb-audio.md)).
- The Mac's camera, which one grant gives every worker too ([ADR-0198](adr/0198-usb-camera-on-the-engine.md)).
- In the official app, the account's refresh token in the login keychain and this Mac's entitlement, which `osmatesd`
  alone holds ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)).

## Scope

### In scope: an agent escaping its guest

An AI agent that works in a guest, or a program it starts there, may try to reach the Mac through a fault in a device
model or in the guest agent channel. That is an escape, which [SECURITY.md](../SECURITY.md) treats as a
vulnerability.

- What it holds: the whole guest. As root or LocalSystem it controls the kernel and drivers, what they write to devices
  and put in RAM, and which program answers on the agent's port in place of `osmates-agent`.
- Paths: the device models of the machine's worker
  ([Guest to the worker's device models](#guest-to-the-workers-device-models)); the render server, which runs the
  guest's Vulkan commands and, for a Windows guest with 3D, its Direct3D calls, and the worker, which reads
  that server's answers ([The render server to the worker](#the-render-server-to-the-worker)); the agent's frames and
  replies, which the worker reads, and the parts of them `osmatesd` reads
  ([Guest agent to the host](#guest-agent-to-the-host)). The other ways a guest's bytes reach the Mac are the other
  [Trust boundaries](#trust-boundaries).
- Process separation: each machine runs in a worker of its own, apart from the app, `osmatesd` and the other machines
  ([ADR-0005](adr/0005-process-model.md)). A trap there stops that machine as a pulled plug would; `osmatesd` marks it
  failed and the other machines go on. A Virtualization.framework machine's devices run in Apple's XPC service, not in
  the worker. The render server runs in processes of its own, one for each Vulkan or Direct3D context, so a fault there
  ends that context alone ([ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md)). `osmatesd`, which every
  machine shares, parses a few of a guest's outputs, each with its row in [Parsers](#parsers), such as the workspace
  stream, host keys, a recorded program's output and a macOS guest's update list. A trap there costs the requests and
  jobs in flight, and the machines go on.
- Sandbox: App Sandbox for the render server and its contexts' processes, with no exception to it, so a guest that
  takes one over has no network, none of the person's documents and none of the worker's privacy grants, and can start
  no program. The sandbox leaves it the login keychain's encrypted file, among what ADR-0254 lists. Where the sandbox
  can't start, neither does 3D ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)). None for the worker
  ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)). Both run with the hardened runtime and no exception to it:
  memory they write never runs as code, and they load only libraries Apple or OSMates signed. An exploit in the worker
  has to reuse the worker's own code, which can still start any program as the person.
- Validation: the host checks every byte the guest makes before it acts on it. `GuestMemory` bounds every guest
  address with its whole extent, a device copies a guest structure once and checks the copy, and arithmetic on an
  address not yet checked reports its overflow (ADR-0103 point 11). Rings, transfers, resources and frames have counts
  and sizes the host fixes before it allocates. The channel sizes a frame before it reads it, holds a reply to its
  request's shape and treats whatever answers on the port as the guest's
  ([ADR-0032](adr/0032-agent-protocol-2.md)). OSMates' device models and the channel's readers are Swift, which keeps
  its bounds and overflow checks in shipped builds, so most faults in them trap and stop one machine instead of
  writing past a buffer.
- Fuzzing: every parser of a guest's bytes has a row in [Parsers](#parsers), with its fuzz target or the reason it has
  none ([ADR-0103](adr/0103-fuzzing-parsers-of-untrusted-data.md)). `make test` replays every corpus and runs a fixed
  number of mutations a target; `make fuzz` runs each target with coverage and AddressSanitizer. A finding is fixed
  when it is found, and its input joins the corpus.
- Not defended:
  - Code that runs in a worker runs as the person, with the worker's entitlements and its microphone grant: it reads
    and writes the person's files and other machines' bundles, and reaches the network and the Mac's loopback. App
    Sandbox for the worker is left to a change of its own (ADR-0103).
  - A worker can check in as another machine and be handed that machine's `tpmKey`. osmatesd hands a machine's key only
    to the connection that checked in or rejoined for it, which stops a confused worker, not a compromised one, until
    workers are sandboxed and authenticated ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 16).
  - C and C++ that read a guest's bytes in the worker and the render server: libtpms, libcrypto, virglrenderer,
    libepoxy, ANGLE, Venus' decoder and KosmicKrisp's compiler, and, for a Windows guest with 3D, the Direct3D
    renderer's decoder and DXMT. Upstream fuzzes some of them, not as OSMates builds them;
    AddressSanitizer does not see libtpms and libcrypto. The render server's part of them, all after ANGLE, runs in App
    Sandbox, whose own limits are the row of [Processes](#processes) and ADR-0254's.
  - What fuzzing does not find: a value the guest changes between two reads, a race, and a logic flaw a valid request
    reaches. Reviews and unit tests keep those.
  - Apple's code and the hardware: the kernel's hypervisor, Hypervisor.framework, Virtualization.framework's devices
    and the CPU. Apple's updates fix their faults; OSMates adds no defence of its own.
  - [Residual risks](#residual-risks) has the rest.

### Out of scope: a covert channel between cooperating guests

Two guests on one Mac that both mean to exchange data can signal each other through hardware they share, such as the
timing of the CPU's caches. OSMates does not try to close that channel.

- No byte of it crosses OSMates' code: both ends are programs the guests run on purpose, so there is nothing to check
  or fuzz.
- macOS has no public API that pins a vCPU's thread to a core or partitions a cache, so OSMates cannot keep two
  machines off shared hardware.
- A cache channel needs both machines running at once. Run them at different times, or on different Macs, to keep them
  apart.
- Only the cooperating case is out of scope. A guest that reads another machine's or the Mac's secrets through the same
  hardware, without their help, attacks the CPU or macOS; Apple's updates fix that, and OSMates adds no defence of its
  own.
- The open paths between machines stay in scope: a shared or host-only network both are on
  ([Network to the worker](#network-to-the-worker)), a folder both share, and the Mac's clipboard. A machine limited
  to an allowlist, or blocked, drops connections from other machines without a rule
  ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)).

## Processes

[Architecture](architecture.md#process-map) has the processes and what each owns. The app, `osmatesd`, the worker,
`osmates` and `osmates-remoted` run most of their code in one framework, `OSMatesCore.framework`, which the app embeds
in `Contents/Frameworks` and each finds through its own `@executable_path` rpaths, never an environment variable
([ADR-0220](adr/0220-shared-framework-and-arm64e-helpers.md)). The hardened runtime's library validation loads it only
signed with OSMates' Team ID, as every library they load but Apple's; none of the five carries an exception to it. A
fault in the framework's code costs the process it runs in, as a fault in the program's own code would. Their security
side:

| Process | Runs as | Sandbox and entitlements | Untrusted bytes it reads | A crash costs | Code execution gives |
|---|---|---|---|---|---|
| `OSMates.app` | the person | hardened runtime, Enhanced Security's runtime protections ([ADR-0181](adr/0181-enhanced-security-for-mac-programs.md)); no App Sandbox | `osmates://` links any app opens, files opened with it or dropped on it, Sparkle's signed feed, the address an account sign-in's page answers at, which it hands to `osmatesd` unread, and an activation file the person picks, which it reads up to 16 KiB and hands on ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)), a recording's index, casts, trees, screens and videos, which the guest made ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md)), the logs and console text diagnostics collects ([ADR-0100](adr/0100-shared-diagnostics-archive-for-all-clients.md)), App Intents' parameters from Shortcuts, Spotlight and Siri: a machine identifier, a query's text and a snapshot's name ([ADR-0180](adr/0180-app-intents-for-library-machines.md)) | its windows; machines go on ([ADR-0005](adr/0005-process-model.md)) | the person's account |
| `osmatesd` | the person | hardened runtime, Enhanced Security's runtime protections, `com.apple.security.virtualization`; no App Sandbox | signatures and checksum lists of downloads, the agent's workspace stream, a macOS disk's GPT, a Linux disk's tables and ESP at a cold start, a guest's SSH host keys, the line each of its readers prints, a recorded program's output, which it writes as a cast, a recording's index, whose casts and videos it ends when an `osmatesd` before it left the recording open, programs' requests a worker relays from its guest ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)), the marks of changed chunks a roaming machine's worker leaves in its bundle ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 18), HTTP/1.1 requests from granted guests and the answers and WebSocket frames of the services they reach through its credential proxy ([ADR-0160](adr/0160-proxy-credentials.md)), GitHub's REST API answers for runner pools, bounded and never followed through a redirect ([ADR-0184](adr/0184-ci-jobs-in-throwaway-clones.md)), and in the official app the account service's answers, its entitlements, a sign-in's callback address and activation files ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)) | requests and jobs in flight and their handles ([ADR-0031](adr/0031-long-operations-run-as-jobs.md) point 9); machines go on and their workers rejoin ([ADR-0010](adr/0010-workers-rejoin-a-restarted-daemon.md)); downloads resume | the person's account |
| `osmatesd --unpack-image` | the person | as `osmatesd`; no sandbox ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)) | a downloaded or handed disk image: qcow2, tar, xz, raw, ASIF through `diskutil`, and its EFI boot files | one creation | the person's account |
| `osmatesd --read-windows-media` | the person | as `osmatesd`; no sandbox; only its standard input and pipes, through posix_spawn with `POSIX_SPAWN_CLOEXEC_DEFAULT` ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)) | a handed Windows ISO: its UDF volume, `install.wim` or `install.esd` and their XML image list | one inspection or creation | the person's account |
| `osmatesd --import-machine` | the person | as `osmatesd`; no sandbox; only the handed descriptors from 3 on and its pipes, through posix_spawn with `POSIX_SPAWN_CLOEXEC_DEFAULT` ([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)), and `diskutil` for an ASIF disk, on a copy in the staging bundle ([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)) | another app's Windows, Linux or macOS machine folder: VMDK descriptors, extents and grains, expanding images and their DiskDescriptor.xml, qcow2, RAW, ASIF, a VMX file, config.plist, a macOS machine's hardware model, machine identifier and auxiliary storage, and the disks' EFI boot files and GPTs | one import | the person's account |
| `osmatesd --latest-restore-image` | the person | as `osmatesd` | Apple's restore image catalog, read by Virtualization.framework ([ADR-0068](adr/0068-restore-image-lookup-process.md)) | one lookup | the person's account |
| `osmatesd --login`, the login job | the person | as `osmatesd` | no guest bytes: its own session record and the library's `config.json` files, which `osmatesd` wrote ([ADR-0123](adr/0123-machine-start-at-login.md)) | that login's start of the machines set to start at login | the person's account |
| `OSMatesWorker.app` | the person | hardened runtime, Enhanced Security's runtime protections, `com.apple.security.hypervisor`, `com.apple.security.virtualization`, `com.apple.security.device.audio-input`, `com.apple.security.device.camera` and `com.apple.developer.accessory-access.usb` ([ADR-0191](adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md)); no App Sandbox ([ADR-0091](adr/0091-quitting-a-machine-asks-first.md)) | on the engine, everything the guest writes to its devices; the agent's frames and replies; frames from the network; the frames, DNS, TLS ClientHellos and HTTP requests its egress filter reads, of every engine machine and of a Virtualization.framework run that started limited ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)); FUSE requests; an MCP client's clipboard PNG; the descriptors and strings of the USB devices the person gave OSMates and, on the engine, their answers to the guest's requests ([ADR-0192](adr/0192-usb-devices-of-the-mac-on-the-engine.md)) | its machine, stopped as a pulled plug would; `osmatesd` marks it failed; other machines go on | the person's account, with the hypervisor entitlement; exclusive access to every USB device the person gave OSMates, security keys among them; the Secure Enclave keys of its machine's own security key ([ADR-0199](adr/0199-fido-security-key-on-the-engine.md)) |
| `virgl_render_server`, the render server of Venus and Direct3D and its contexts' processes, and `slot-1` to `slot-16`, which start it | the person; `osmatesd` starts the server through the slot of the machine's worker, so that it has none of the worker's privacy grants ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md) point 9, [ADR-0255](adr/0255-render-server-slots-and-limits.md)), and the server starts the others | hardened runtime; App Sandbox with no exception to it, in a container for each slot that the server and its contexts' processes inherit, from a bundle of their own whose entitlements `osmatesd` and the worker read first ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md), [ADR-0255](adr/0255-render-server-slots-and-limits.md)); no Enhanced Security; a context's process can start no program, has at most 8192 descriptors of the quarter of the Mac's its server's contexts share, and writes no file past 1 GiB; its own variables of environment and its socket alone, through posix_spawn with `POSIX_SPAWN_CLOEXEC_DEFAULT`, in a process group the worker ends | a guest's Vulkan commands and shaders, which Venus decodes and KosmicKrisp compiles for Metal; for a Windows guest with 3D, on by default, the guest's Direct3D calls and shaders, which the Direct3D renderer decodes and DXMT runs and compiles for Metal; and the worker's requests | that context's Vulkan or Direct3D programs, or with the server every such context until the machine starts again; the machine goes on with OpenGL | what App Sandbox leaves: the files in `~/Library/Keychains` but the data protection keychain's, to read and to write, securityd by its items' access lists, windows on the screen, the pasteboard, opening a URL or an app, the GPU's driver and Metal's compiler service, and its slot's container and caches, 4 GiB at most, which only its own machine's contexts read; none of the person's documents, no network, no microphone or camera, no Accessibility, no signal outside its own server's processes |
| `com.apple.Virtualization.VirtualMachine` | the person | Apple's XPC service | a Virtualization.framework machine's device traffic | its machine | Apple's to answer |
| `osmates`, `osmates mcp`, `osmates agent` | the person | hardened runtime, Enhanced Security's runtime protections | an MCP client's messages and user-data; an agent's `osmates agent` arguments and JSON; the person's own commands; the environment and scripts GitLab Runner gives `osmates runner gitlab`, whose job numbers alone name a clone ([ADR-0184](adr/0184-ci-jobs-in-throwaway-clones.md)); a recording's index; the logs and console text diagnostics collects; an activation file `osmates account import` reads up to 16 KiB and hands to `osmatesd` ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)) | that command, or that agent's session | the person's account |
| a launcher, `~/Applications/OSMates/<machine>/<app>.app` | the person; LaunchServices starts it from the Dock, Spotlight or the Apps view, or `osmatesd` from the worker's request, when its app's window shows ([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)) | hardened runtime, Enhanced Security's runtime protections, signed ad hoc on the Mac by `osmatesd` from a copy of `OSMates App.app`, which links only system frameworks, `OSMatesSeamlessWire` and `OSMatesSeamlessHost`, never `OSMatesCore.framework` | the worker's messages: its app's windows' places and titles, IOSurfaces of the display, the guest's cursor, key answers; `osmatesd`'s answer | its app's Mac windows; the guest app runs on, and the worker shows its windows again when the launcher is opened | the person's account, and its one machine's display and input in the apps-only view, as the person's command line has them |
| `osmates-remoted`, Remote's helper | the person; launchd runs it at its registration, with `osmatesd`'s, at each login, and on `osmatesd`'s wake while Local, This Network, the tailnet browser or Cloud Clients is on, or a funnel OSMates added waits to be removed, or with all off for an outgoing dial alone: a pairing, `osmates mcp --mac`, or what the app asks of another Mac | hardened runtime, Enhanced Security's runtime protections; no App Sandbox: a sandboxed build can't read the app it runs from outside `/Applications` | HTTP requests on port 7330 of 127.0.0.1 and ::1 from any program of the person's user, parsed by NIOHTTP1, then MCP's headers, bearer tokens and JSON-RPC bodies; `osmatesd`'s replies ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)); while This Network is on, TLS ClientHellos and client certificates from other computers on port 7331, then the [remote API](remote-protocol.md)'s HTTP requests and WebSocket frames ([ADR-0263](adr/0263-the-remote-apis-server.md)); another Mac's HTTP answers on the dials it makes ([ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)); while the tailnet browser is on, TLS and HTTP requests from the person's tailnet on port 7332, WebAuthn data, push subscriptions, a signed-in page's view messages, and the output of Tailscale's own commands ([ADR-0174](adr/0174-remote-view-and-control.md)); while Cloud Clients are on, TLS and HTTP requests from anyone on the internet through the Funnel on 127.0.0.1:7333, OAuth forms, registrations, access tokens and MCP, and the client ID metadata documents it fetches ([ADR-0194](adr/0194-cloud-clients-through-tailscale-funnel.md)) | the sessions of its clients, which `osmatesd` keeps 2 minutes for the next helper; the browsers' sign-ins; the authorization requests a page waits on | the person's account, the helper's keychain items (this Mac's device key and certificate, the Web Push key), and the requests of every token's, paired device's, passkey's and cloud client's sessions |
| `bsdtar`, `ssh`, `diskutil`, `hdiutil` | the person | Apple's | a guest's tar for pulls, clipboard files and drags, a guest's sshd, ASIF images and ISOs | that pull, session or image | the person's account |
| `osmates-agent` | root, or LocalSystem in Windows | none in the guest | the host's frames, the session helpers' frames, the login screen helper's frames, gitignore files, clipboard bitmaps, the host's tar for `archive extract`, local programs' requests for `osmates-agent host` ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)) | its service manager starts it again and the host retries ([ADR-0016](adr/0016-guest-agent.md) point 4) | root or LocalSystem in that guest |
| the session helper, OSMates Agent.app in macOS | the signed-in guest user | none in the guest | the agent's frames over a pipe or a socket only root writes | it starts again for the next request | that guest user |
| the login screen's helper, Windows | LocalSystem, in the console session on the Winlogon desktop | none in the guest | the agent's frames over a pipe only LocalSystem opens, LogonUI's UI Automation properties and keyboard layout, the input desktop's name and the GPU's display mode, which it sets while Winlogon has the input ([ADR-0145](adr/0145-windows-login-waits-for-password-focus.md), [ADR-0190](adr/0190-display-modes-on-the-winlogon-desktop.md)) | it starts again for the next read or display change | LocalSystem in that guest |

A path or name from the person, an agent or a guest reaches a child process's arguments only where it cannot parse
as an option: as the value of an option that takes one, after `--`, as an absolute path, or after `./`. bsdtar packs
each item for a guest as `./name`, which it never reads as an option, an archive to copy in or a folder to change to,
and a substitution takes the `./` off each entry's name. ssh's `ProxyCommand` hands `osmates ssh-proxy` the account
after `--`, as a Windows guest may report one that starts with `-`; a box's template name that starts with `-` is
refused by the Vagrant provider before `osmates vm clone` sees it.

## Trust boundaries

### Guest to the worker's device models

- What crosses: MMIO and PCI configuration accesses, and what a guest's drivers put in RAM for a device to read by
  DMA: virtqueues, xHCI rings, contexts and TRBs, USB control, bulk and isochronous data, NVMe queues and PRP lists,
  fw_cfg's DMA descriptors, ramfb's configuration, TPM command buffers, the console's bytes.
- Entry points, on the Hypervisor.framework engine: `VirtualCPU.swift` (data aborts, PSCI, system registers, and the
  timers it hands `TimerWake.swift`), then
  `MMIO.swift`, `PCI.swift` with `PCIExpress.swift`, `VirtioPCI.swift`, `Virtqueue.swift`, `VirtioNet.swift`,
  `VirtioGPU.swift`, `AcceleratedVirtioGPU.swift` with `HostVisibleRegion.swift` and `OSMatesGPU/VirglDevice.swift`,
  `VirtioFileSystem.swift` with `OSMatesFUSE/FUSEServer.swift`, `VirtioSocket.swift` with
  `VirtioSocketProtocol.swift`, `XHCI.swift` with
  `IsochronousSchedule.swift`, `USBHID.swift`, `USBSecurityKey.swift` with `OSMatesSecurityKey/CTAPHID.swift`,
  `CBOR.swift` and `SecurityKeyAuthenticator.swift`, `USBSerialPort.swift`, `USBMassStorage.swift` with
  `OpticalDrive.swift`, `USBAudio.swift` with `MachineSound.swift`, `USBVideo.swift` and `UVC.swift` with
  `MachineCamera.swift`, `NVMe.swift` with `NVMeQueues.swift`,
  `FirmwareConfiguration.swift` with `Ramfb.swift` and `GenerationCounter.swift`, `PL011.swift`, `PL031.swift`,
  `Flash.swift`, `GenericEventDevice.swift`, `PowerSupply.swift`, `PhysicalPresence.swift`, `TPMInterface.swift` and
  `TPMCommandResponseBuffer.swift` with `TPMInterrupt.swift` and `OSMatesTPM/TPM.swift`. A Virtualization.framework
  machine's devices are Apple's, in its XPC service, but for the accelerated GPU of a Linux machine, which the worker
  serves ([ADR-0157](adr/0157-accelerated-linux-graphics.md)) and whose Venus contexts' commands go on to the render
  server unread ([ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md)). The engine's machine with 3D
  acceleration has that GPU too, on the engine's PCI transport, and the Mac's memory of its mapped blobs in the
  guest's addresses ([ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md)).
- Process and thread: the worker. Registers run on the vCPU thread that trapped. xHCI serves transfers and the USB
  devices on the vCPU that rang the doorbell, with the controller's lock held; the DVD drive reads its disc on a thread
  of its own; isochronous data moves on the controller's `xHCI isochronous` thread, with the lock held, and the
  machine's sound starts and stops the Mac's streams on a queue of its own. virtio-net, gpu, fs and vsock work on
  queues of their own, and each vsock connection's host end on two threads of its own. NVMe's admin commands run on a queue and its I/O on a pool. TPM commands run in libtpms on the TPM's queue.
  The console's output goes to its log on the vCPU thread.
- A crash costs the machine, stopped as a pulled plug would; writes the worker made stay in the Mac's cache, and other
  machines go on.
- Code execution runs as the person, with the hypervisor entitlement.
- Host memory a guest can make the worker take: 256 MiB of 2D GPU resources, or the accelerated GPU's
  `GPULimits`, 2 GiB of resources of which 2 GiB at most mapped into the guest, and a copy of 64 MiB at most for each
  scanout that shows a blob, 2^16 TRBs a doorbell, a bulk or interrupt
  transfer in parts of 1 MiB, a control transfer's data of its wLength, 64 KiB at most, an NVMe transfer of 128 KiB,
  896 judged isochronous TDs of at most 8 TRBs an endpoint, a vsock packet of 64 KiB and 256 KiB of a connection's
  bytes the host has yet to take, on at most 32 connections the host opened. The isochronous thread's work a wake: at most 1024
  TRBs fetched to judge, Link TRBs among them, and 1024 moved, whatever the guest writes, and it wakes at most each
  microframe. The timer wake thread, which runs real-time, does one pass over the vCPUs and one `hv_vcpus_exit` a wake,
  whatever the guest sets its timers to; it wakes at most every 100 µs and kicks a vCPU at most every 250 µs
  ([ADR-0253](adr/0253-timer-wake-for-vcpus.md)).
- Controls: `GuestMemory` bounds every access; a virtqueue refuses loops, long chains, nested indirect tables and
  buffers outside RAM; queue sizes are powers of 2 up to the device's; xHCI counts every TRB a doorbell or a wake of the
  isochronous thread fetches, Link TRBs among them, gives a device no more of a control transfer than its wLength, takes
  an output context, an event ring segment or a buffer only inside RAM, and an isochronous TD only on an endpoint its
  device declares, of at most 8 TRBs and one packet
  ([ADR-0099](adr/0099-engine-uses-usb-audio.md)); NVMe refuses SGLs and walks a
  PRP list only as far as the command's pages; fw_cfg's DMA writes what is left of an item and zeros past it, takes a
  write only into a writable item that holds all of it before it reads guest memory, and moves its offset only
  through the item's bytes; ramfb bounds its stride and height, and virtio-gpu a resource's width and
  height, before their product; the accelerated GPU maps a blob's host memory into the guest with `hv_vm_map` only
  at its BAR's address while the BAR decodes whole inside the high PCI window, where nothing else is mapped into the
  guest, in whole pages of the VM's stage 2, the Mac's 16 KiB or 4 KiB, that overlap no other mapping, moves the
  mappings with the BAR, and takes them out with `hv_vm_unmap` before the renderer lets the memory go, and maps a
  Windows guest's BAR 0 memory, which holds nothing but what the guest wrote there, under the same rules; the
  features a Linux guest's 3D driver took decide only whether its machine's next start has 4 KiB pages, a flag
  `osmatesd` records in its configuration, which costs that machine a few percent of speed and nothing else; the TPM's
  FIFO sizes a command before it reads it, and its CRB takes a command's size from its header, at most its 3968-byte
  buffer, at fixed addresses, so neither reads nor writes guest RAM; a restore checks every saved
  value as the guest's commands would ([ADR-0064](adr/0064-hypervisor-memory-and-suspend.md)); a
  device copies a guest structure once and checks the copy (ADR-0103 point 11). The DVD drive's START STOP UNIT and
  PREVENT ALLOW MEDIUM REMOVAL can only empty its own drive or keep the person's eject a request, which the person
  can force; a read holds the disc it reads, so an eject never closes a descriptor under it
  ([ADR-0152](adr/0152-optical-disc-changes-while-running.md)).
- Left: libtpms and libcrypto, which AddressSanitizer does not see; a value the guest changes between two reads,
  which fuzzing cannot find.

### The render server to the worker

- What crosses: what the render server and its Venus and Direct3D contexts' processes send the worker's virglrenderer.
  The server answers a context's creation. A context's process answers for a blob with a descriptor, its kind and how
  the guest is to cache it, asks for shared memory on a socket of its own, writes each ring's fence numbers into memory
  shared with the worker, and wakes it on the context's fence pipe, whose write end the proxy hands it. The guest's
  Vulkan and Direct3D commands run in those processes, so their answers are the guest's
  ([ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md),
  [ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md)).
- Entry points: virglrenderer's proxy, `src/proxy`, as OSMates builds it into the worker;
  `OSMatesVirgl/VirglRenderer.swift` and `OSMatesGPU/VirglDevice.swift`.
- Process and thread: the worker, the GPU's renderer thread, and for a context's shared memory a thread of the proxy's
  for each context.
- A crash costs the machine.
- Code execution runs as the person, with the worker's entitlements. It is the way out of the render server's sandbox,
  so the controls below hold against a context's process the guest has taken over
  ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)).
- Controls:
  - Messages: a reply has exactly the length and the descriptors its request is due, or that context's socket ends,
    and every descriptor too many is closed. A process that stops reading or answering has 60 seconds, in which that
    machine's 3D waits, as a context that compiles a large shader can be silent for 38 seconds on a busy Mac
    ([ADR-0255](adr/0255-render-server-slots-and-limits.md) point 10). A socket that ends retires the context's fences,
    and the guest's other contexts go on.
  - Memory: a machine's contexts have one limit for their processes and their shared memory, what the guest and macOS
    leave of the Mac's memory or half of it, and at most nine tenths of Metal's working set. The worker makes the shared
    memory, on a size a process asks for, and refuses what would pass the limit. Shared memory counts while any other
    process has a descriptor of it or maps it, whatever the context says. When the total passes the limit, the worker
    ends the context that holds the most, its shared memory counted. A Vulkan program's budget is its share of what is
    free, so programs that keep to theirs stay under the limit together. The worker counts the contexts' open files too,
    and past a quarter of the Mac's it ends the context with the most. The log's lines about it are bounded
    ([ADR-0255](adr/0255-render-server-slots-and-limits.md)).
  - Shared memory that comes back: the worker takes a blob or a context's fence memory only as POSIX shared memory of at
    least the length asked for, which can't shrink under the worker's map of it, and never maps a dma-buf or an opaque
    descriptor through virglrenderer, which would load Vulkan into the worker.
  - What the guest learns: a map's cache mode reaches it only as cached, uncached or write-combined.
  - Fences: they retire from the proxy's own list, by ring indexes it bounds to 64, and only as far as the shared
    memory marks, and the device answers only fences it has pending on that context's rings. A process can make its
    fence pipe readable as often as it likes: the worker's watch reads the pipe empty and wakes the renderer thread,
    wakes that come while the thread is busy merge into one poll, and a poll retires nothing the shared memory doesn't
    mark, so a flood costs that machine's renderer thread time and nothing more.
  - Processes: `osmatesd` starts the server from its own bundle with its socket alone, for the machine's current worker
    only. The worker notes each context's process and ends it with the machine, also one that left the server's process
    group, and at a forced stop or SIGTERM before anything waits for the renderer. A server that does not start leaves
    the renderer on OpenGL without virglrenderer's fork of the worker.
- Tests: virglrenderer's `tests/test_proxy_context.c` plays the server and a context that send wrong sizes, kinds,
  lengths and descriptors, too many of each, or nothing. `RenderServerSandboxTests` tries the person's files, the
  network, a signal to the worker, a program and a locked page from inside a context's process, and ends one context
  among others. In `opensNoLibraryAContextLeft` a context writes files under the libraries' names into the container,
  and the next contexts open the bundle's. `keepsEachSlotsFilesApartAndEmptiesThem` plants locked files in every folder a
  slot may write and one folder no one may read, which another slot's contexts can't open and emptying removes, and
  `endsTheContextsOfASlotThatFillsTheDisk` writes past a slot's limit. `givesEveryContextTheSameFiles` reads the limit on
  open files of 16 contexts.
  `givesTheDriverOnlyPipelineCachesItSigned` gives Venus changed, unsigned and foreign pipeline caches.
  `VirglRendererTests.endsAContextThatTakesTooMuch` has one context take memory or open files past the limit among others,
  `endsAContextThatDoesNotAnswer` ends one that holds the renderer, and `refusesSharedMemoryPastTheLimit` asks for more
  shared memory than is left. `tellsVulkanProgramsTheLimit` reads the heap and the budget two Vulkan programs see. In
  `test_memory_counts_while_anyone_has_it` a context keeps shared memory mapped, in a memory entry or in a message after
  it said it gave it back.
- Left: the proxy is C, which OSMates does not fuzz. A process that never signals a fence stalls only its own guest's
  Vulkan or Direct3D programs. A process's processor time and the GPU's have no bound.

### Guest agent to the host

- What crosses: the agent's frames: its hello, replies, events, file chunks, process output, clipboard text and BGRA
  images, accessibility trees, tunnel data, the workspace stream, share and disk status, network information, the
  host key files the host reads through it, and the programs' requests `host/next` hands the worker, which osmatesd
  then answers ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)).
- Transport: vsock port 1023 on Virtualization.framework ([ADR-0016](adr/0016-guest-agent.md)) and on the engine's
  socket device for Linux ([ADR-0187](adr/0187-linux-on-the-engine.md)), the USB serial port for Windows on the engine
  ([ADR-0028](adr/0028-windows-guest-agent.md)), port 1024 while a macOS machine is made
  ([ADR-0080](adr/0080-macos-creation-installs-guest-agent.md)).
- Entry points: `OSMatesGuestAgent/GuestAgentChannel.swift` (frames), `GuestAgentClient.swift` (replies),
  `ClipboardPixels.swift`, `OSMatesDomain/WorkspaceStream.swift` and `GitPatch.swift`, `OSMatesDomain/SSH.swift`
  through `SSHAccess.readHostKeys`.
- Process: the worker for frames and replies; `osmatesd` for the workspace stream and the host keys.
- A crash costs the machine in the worker, or the requests in flight in `osmatesd`.
- Code execution runs as the person.
- Host memory: a message of 1 MiB at most, 64 unanswered requests, a host key file of 16 KiB.
- Controls: the bootstrap, the same in every build ([ADR-0040](adr/0040-guest-agent-updates-itself.md)); sizes checked
  before a frame is read; replies held to their request's shape ([ADR-0032](adr/0032-agent-protocol-2.md)), their hex
  ids and digests ASCII only, an address's numbers ASCII digits without a sign; paths in a patch quoted; host key types
  and lengths fixed. A `host/next` reply out of shape closes the connection; the worker relays at most 10 calls a
  minute, one at a time, and `osmatesd` takes them only from the machine's current worker, checks the person's grant
  before anything is written, and answers with its own words.
  A macOS guest's `locale/get` strings are bounded and kept as the
  guest's; a layout ID reaches the Mac's Text Input Sources only as a filter value, and only once it is letters,
  digits, dots, hyphens and underscores, at most 128 bytes, of Apple's prefix. A key map is read only for a layout the
  Mac has installed, and the worker keeps the last 8, whatever layout and keyboard type the guest names
  ([ADR-0125](adr/0125-macos-creation-applies-regional-settings.md)).
  The worker keeps up to 8 checked accessibility trees a machine as reads, under 16 MiB, and compares two in one pass
  with stacks and hash maps keyed by the bounded strings, without recursion; every count and change it adds is the
  host's own, and an agent's session compares only with reads it got
  ([ADR-0142](adr/0142-bounded-accessibility-reads-and-incremental-updates.md)).
  A macOS guest's `usableMemory` in `session/state` is a count of bytes above zero that fits 64 bits, else the
  connection closes; below half of the machine's memory it only names an amount in an event, `vm info` and the
  machine's window, and decides nothing ([ADR-0177](adr/0177-macos-guests-short-of-memory-after-an-update.md)).
  The Xcode boot of macos-xcode shares the Mac's Xcode read-only, without events, for that boot alone, and runs fixed
  commands whose account and paths are arguments, never script text; a step's status decides only whether the
  creation goes on, and its words are the guest's, cut to 512 bytes
  ([ADR-0179](adr/0179-macos-template-for-xcode-work.md)).
  A `trust/set` answer is one of the states its request can have, else the connection closes; it is the guest's claim
  of its trust in the credential authority, which `vm info`, `vm_info` and Machine Settings > Agents report as such,
  and a refusal's reason is the guest's words, escaped in the app ([ADR-0160](adr/0160-proxy-credentials.md)).
  A `bitlocker/status`, `bitlocker/suspend` or `bitlocker/resume` answer is codes and counts in Microsoft's ranges,
  else the connection closes, and a refusal's reason is the guest's words. osmatesd alone sends them, through the
  worker, and the host sends only the integer 1; a guest that lies gets its own recovery prompt
  ([ADR-0172](adr/0172-firmware-updates-between-bitlocker-suspend-and-resume.md)).
  A `device/drivers` answer is at most 64 devices, each an instance of printable ASCII up to 200 bytes, a published
  INF's file name, a version of up to four 16-bit numbers and a problem code of a present device up to 255, else the
  connection closes; the worker compares the version with the Windows 3D driver package's and passes the INF's name
  only to `pnputil.exe /delete-driver` as one argument, so a guest that lies installs or removes its own drivers and
  nothing else. `device/install` answers one boolean, and the host sends only the package's staged INF path and the
  accelerated GPU's hardware ID ([ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md)). `device/stop` and
  `device/start` answer at most 64 instances of that form, which only the worker's log shows; the host sends only the
  accelerated GPU's hardware ID, and a guest that lies about them stops or keeps its own GPU, which its saved memory
  then holds stopped or refuses to save ([ADR-0248](adr/0248-windows-3d-saves-memory-with-the-gpu-stopped.md)).
  A Windows creation's first logon record, which `osmatesd` reads through the agent's process output, 4 KiB at most,
  counts only as a line that is one of the first logon's step names; the creation fails with the host's words for
  that step, and other lines are left out ([ADR-0072](adr/0072-guest-side-faults.md)).
  A capture connection, the second connection to port 1023 that `capture/open` switches for a view, carries only
  capture messages: formats, rects of pixels, frames' ends and held reasons, which `CaptureMessage` and
  `CaptureStream` bound before anything is kept: 4 MiB and 13 bytes a message, each side 64 to 8192 and at most
  16,777,216 pixels, every rect inside its format with its exact bytes, 1,024 rects a frame, a frame only against a
  credit the worker gave, sequences and full-request tokens in order, held reasons by code and never the guest's text.
  A guest that lies about its mode moves only where its own view's points land. In the guest the root agent hands the
  connection, not root, to a helper that runs as the signed-in user, on macOS only to the console user's session
  helper, whose code passed the agent's check, and serves a text console's framebuffer itself
  ([ADR-0174](adr/0174-remote-view-and-control.md)). On a Wayland desktop that helper takes the screen only through
  the ScreenCast portal, with the grant the person gives in the portal's own dialog, and through the PipeWire helper,
  which the root agent writes as root's file from the bytes the agent carries
  ([ADR-0246](adr/0246-wayland-screens-through-the-screencast-portal.md)).
  An input connection, the second connection to port 1023 that `input/open` switches for a Linux machine with 3D
  acceleration, carries only 8-byte events. The worker takes from it only the keyboard's lights, each a light Linux
  numbers on or off with a `SYN_REPORT` after the change, and closes it on anything else. It acts on no light, so a
  guest that lies about them changes nothing. The agent writes to its uinput devices only the keys,
  buttons, wheels and axes they have, within their ranges, and lets go of what the connection pressed when it ends
  ([ADR-0175](adr/0175-accelerated-linux-input-through-the-agent.md)).
  A DNS connection, the connection to port 1023 that `dns/open` switches for a Linux machine on NAT or a shared
  network, carries only the guest's queries, each under a tag of the agent's, at most 128 waiting and 4,096 bytes
  each. The worker answers them as the filter answers DNS over TCP, by the run's policy, so a guest that asks through
  its agent gets no name, address or binding a query through the network would not get; the names it resolves count
  for their flows only as the filter's own answers do. What the worker sends back is the agent's to check: each answer
  is the query's, and the Mac's search domains are host names, which the agent writes into systemd-resolved's
  configuration ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md), amended).
  A Windows guest's `windows/watch` answer is at most 128 windows, each frame inside its `outer` rectangle with at most
  64 pixels of border a side, coordinates within 32,767 either way, DPIs from 96 to 480, z values that do not repeat,
  titles, images and app ids cut to 256, 260 and 512 UTF-16 units; `apps/list` is at most 512 apps with names of at
  most 128 units and ids of 512 that do not repeat by their UTF-16 units, and digests and icon hashes of 64
  hexadecimal digits; an `apps/icon` answer is exactly 256 by 256 pixels of 4 bytes, else the connection closes
  (`GuestWindowList`, `GuestAppList`, `GuestAppIcon`). A closed connection does not end the apps-only view: the worker
  shows the whole display and asks again until the agent lists windows, and only the machine stopping, pausing or
  suspending, or the person, ends it. An app window's place is the part of the guest window on the display the host
  shows and in the screen's visible frame, never the size the guest names, so it covers neither the menu bar nor
  another screen, and every app window is at the normal level, so a guest that lies about its windows moves only its
  own pixels among the person's windows, never above another app's or the system's. The whole display's window comes
  over the app windows only while the worker or a launcher is the active app, and otherwise stays under the active
  app's windows. The host sends back only handles from the last list, frames it computed and fixed actions, and
  `apps/open` only an id from the last app list, which `ShellExecuteExW` opens as an apps folder item in the person's
  session. A new app list reaches `osmatesd` at most once each 30 seconds, the latest one, so a guest that keeps
  changing its apps does not keep `osmatesd` writing launchers. An icon reaches a launcher only as pixels `osmatesd`
  checked and draws itself; nothing decodes an image the guest made
  ([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).
- Left: what the replies say to people and models, which [Guest text to people and models](#guest-text-to-people-and-models)
  covers.

### Guest files and disks on the Mac

- What crosses: the GPT of a macOS machine's disk, which `osmatesd` reads to grow it
  ([ADR-0088](adr/0088-growing-machine-disks-and-guest-volumes.md)); a Linux machine's root disk at each cold start,
  whose partition tables, each volume's boot sector and an ESP's root, `\EFI` and folders of `\EFI` `osmatesd` reads
  for a boot loader ([ADR-0204](adr/0204-more-linux-isos-and-installs-by-hand.md)); files a guest hands the
  Mac: folder pulls, clipboard files, files dragged out of the window ([ADR-0043](adr/0043-shared-folders.md),
  [ADR-0045](adr/0045-clipboard.md)), writes into shares, and applied workspace patches
  ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md)); the console log of a desktop creation's set-up
  boot, which `osmatesd` reads on from its last read at most once a second, each byte once
  ([ADR-0136](adr/0136-debian-desktop-creation-with-xfce.md)), and of the template for agents' set-up boot
  ([ADR-0162](adr/0162-template-for-agents.md)); a Windows machine's `nvram.bin`, whose headers `osmatesd` reads
  before a firmware update and never writes
  ([ADR-0172](adr/0172-firmware-updates-between-bitlocker-suspend-and-resume.md)).
- Entry points: `OSMatesDomain/GUIDPartitionTable.swift` through `FileMachineStore.growthPlan`;
  `EFIBootCheck.holdsLoader` through `FileMachineStore.rootDiskHoldsLoader`, on a descriptor that follows no link and
  within the boot check's bounds; `FirmwareVariableStore.layout(of:fileSize:)` through
  `FileMachineStore.variableStoreLayout`, on the first MiB;
  `OSMatesDomain/DesktopSetUpReport.swift`, which takes only whole `OSMATES-DESKTOP ` lines, a progress clamped to
  100 and failure words of printable ASCII cut at 200, which the creation's failure keeps as the guest's;
  `TemplateSealReport` in `OSMatesDomain/AgentTemplate.swift`, which takes only whole `OSMATES-TEMPLATE ` lines,
  `sealed` alone and failure words held to the same rules; both through `OSMatesDomain/ConsoleReading.swift`, which
  ends a line at CR or LF and holds its first KiB;
  `OSMatesPlatform/HostFilesFromGuest.swift`, which unpacks a guest's tar with `/usr/bin/tar -x` without `-P` in a
  staging folder and moves it in, and `OSMatesPlatform/GuestFileQuarantine.swift`.
- Process: `osmatesd` for pulls, `run --copy-out` and `vm clipboard read --files`, the worker for drags and the
  window's clipboard, a `bsdtar` child of either, and on the engine the worker's FUSE server.
- A crash costs `osmatesd`'s requests in flight, or one pull.
- Code execution runs as the person, in `osmatesd`, `bsdtar` or the worker.
- Controls: bsdtar refuses `..` and entries a link would move; a share serves only its folder
  ([ADR-0043](adr/0043-shared-folders.md)); no share holds or sits in OSMates' own folders, and an agent's paths on
  the Mac refuse them ([ADR-0098](adr/0098-persistent-audit-trail-with-hash-chains.md) point
  12). bsdtar takes no extended attribute, AppleDouble metadata, ACL or flag from the stream; a guest's files unpack in
  the system's item replacement folder on the destination's volume, are checked and planned against the destination
  through descriptors, and every item but a link is quarantined as a download before it takes its name; the
  clipboard's and a drag's copies take only the listed names, plain, and replace nothing; the person's folders a copy
  merges into keep their modes and get no mark, and only a pull replaces their files and links of the same name; a
  copy to a volume without native extended attributes, or with a path past `PATH_MAX`, is refused before anything
  moves, and its staging folder goes at any depth without recursion
  ([ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)).
- Libraries on other volumes ([ADR-0159](adr/0159-machine-libraries-on-any-volume.md)): a drive can be changed on
  another computer while it is away, so a bundle that comes back is read as any bundle is, through `config.json`'s
  versioned decoding and its checks, and only from a library OSMates recorded; a library some other drive brings is
  not read. Each library is a folder no share or disc may hold or sit in. A bundle that is not named by its own
  identifier, or whose identifier another library holds, is never read past its configuration nor written.
- Shares a guest can write: `osmatesd` notes the files there that the Mac runs, git's hooks and configuration
  among them, at a machine's start, and at its stop or an agent session's end records each one added, changed or
  removed and tells the person. It reads through descriptors that follow no link, within bounds, and never reads a
  read-only share. `vm set --share` and the Sharing pane warn of a writable share that holds a repository
  ([ADR-0168](adr/0168-writable-shares-report-return-paths.md)).
- Left: shares and the files `git apply` writes from a workspace patch carry no quarantine on purpose: the person
  shares that folder, and OSMates applies no patch. Recording exports, diagnostics, screenshots and clipboard images are
  OSMates' own files. Quarantine makes Gatekeeper judge an app or a script once; one the person allows, or whose
  quarantine they remove, runs as them.
  A Windows firmware update leaves BitLocker's key in the clear on `disk.img` from the suspension to the resume, minutes,
  longer only if osmatesd or the Mac stops in between, until Windows' next start uses the count
  ([ADR-0172](adr/0172-firmware-updates-between-bitlocker-suspend-and-resume.md)).

### Network to the worker

- What crosses: Ethernet frames from the networks a machine is on. On the engine, vmnet hands them to the worker,
  which puts them in virtio-net's receive buffers and reads the offload headers of what the guest sends
  ([ADR-0042](adr/0042-virtio-net.md)). Virtualization.framework's network is Apple's on the direct path.
- What the egress filter reads ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)): every frame of an engine machine, and of a
  Virtualization.framework run whose policy limited it at its start, through `VZFileHandleNetworkDeviceAttachment`;
  both ways, the frames' link, IP, TCP, UDP, ICMP, ARP, neighbor discovery and DHCP headers; from the guest, DNS
  queries, a TLS ClientHello's SNI on 443 and HTTP request heads on 80; from the network, DNS answers from the
  gateway's proxy and dnssd's records.
- Entry points: `OSMatesVmnet`, `VirtioNet.swift`, `EthernetFrames.swift`, `OSMatesEgress` (`Frames.swift`,
  `DNSMessage.swift`, `TLSHold.swift`, `HTTPRequestStream.swift`, `LinkGuard.swift`), `FrameSocketPair.swift`.
- Process: the worker, on virtio-net's queue, the socket pair's pump threads and the filter's queue.
- A crash costs the machine.
- Code execution runs as the person, with the hypervisor entitlement.
- Controls: frame and header lengths checked before a header is read; the guest's MAC and addresses, and the Mac's
  MAC from the first DHCP server reply, pinned; refused flows reset or answered with ICMP at 100 a second; DNS
  answers bound to the question, rebinding answers stripped, TTLs held to 300 s; a hold of 16 KiB and 10 s for a
  ClientHello, 4 MiB and 1,024 flows in all; 16,384 flows; 64 queries in flight and 200 a second. In every mode, after
  the guest's MAC and source: frames to the Mac's loopback and the unspecified addresses (`0.0.0.0/8`, `127.0.0.0/8`,
  `::`, `::1`, `::ffff:0:0/96`, interface-local multicast, any other `lo0` address from a live list) dropped as
  `loopback`; UDP to any other IPv6 multicast group dropped; ICMP errors from the guest only whole and only about a
  packet sent to it from outside that set. `host` is the Mac at its other addresses, which ranges never reach; the
  relay never connects to the Mac or over `lo0`; in allowlist and blocked, broadcast and multicast by either destination
  carry only the link's own messages
  ([ADR-0153](adr/0153-guest-isolation-from-host-loopback.md)).
- Credential flows ([ADR-0160](adr/0160-proxy-credentials.md)): while a machine has grants, the filter diverts a SYN to
  an address its own DNS answered for a granted host and port, refuses UDP there with ICMP port unreachable so that
  HTTP/3 can't pass the proxy, and the worker's relay reads the guest's ClientHello, at most 16 KiB. A hello to a
  granted host goes to `osmatesd`'s listener on 127.0.0.1, which takes the connection only once the machine's own worker
  admitted its source port, and closes it when its server name is not the admitted host or it chose a protocol other
  than HTTP/1.1. `osmatesd` then reads the guest's requests and the service's answers, both untrusted: strict HTTP/1.1
  (RFC 9112), heads of at most 64 KiB and 100 fields, a value put only in its use's place, values in responses, trailers
  and WebSocket messages turned back into placeholders, compressed bodies and answers in parts refused, no part asked
  for, and the service reached by the grant's name with the system's trust and the machine's address rules. When a
  grant ends, so does every connection to the service that used it. Values live in `osmatesd` alone; the worker and
  the guest hold placeholders, routes and the authority's certificate. A crash of the proxy costs `osmatesd`, every
  machine's requests through it and its other work.
- Left in credential flows: a value the service itself cuts, encodes or keeps until the grant has ended passes the
  scan; a guest can sign in to a granted host with an account of its own, and keeps the tokens a service issues for the
  granted login.
- Left: an open Virtualization.framework run keeps its vmnet attachment, which the worker does not see; macOS drops its
  packets to `127.0.0.0/8`, but services on `::1` can receive its datagrams and services on other `lo0` addresses its
  connections, as `vm info` says (ADR-0153). Port forwards
  listen on loopback, where any local process can connect
  ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)). A name an allowlist allows can resolve to any
  public address, and a connection by SNI or Host can reach whatever answers there. Machines on one shared or
  host-only network reach each other and can send any frame to their neighbors; the egress filter's link checks
  cover only filtered runs ([ADR-0148](adr/0148-named-host-only-and-shared-networks.md)).

### Downloaded images and signatures

- What crosses: cloud images and their checksum lists and signatures, Debian's InRelease, Packages and firmware
  package, Apple's restore images.
- Entry points: `OSMatesImages/OpenPGP.swift` (v4 RSA keys, SHA-256 to SHA-512), `DebianArchive.swift`,
  `OSMatesDomain/ImageChecksum.swift`; then the unpacker: `QCOW2Reader.swift`, `TarReader.swift`, `ByteSource.swift`
  (xz through Compression), `ImageUnpacker.swift`, `OSMatesDomain/EFIBootCheck.swift` (the loader and its file) and
  `OSMatesImages/Authenticode.swift` (the loader's signatures).
- Process: `osmatesd` for signatures and checksums; `osmatesd --unpack-image` for the image.
- A crash costs the download in `osmatesd`, or one creation in the unpacker.
- Code execution runs as the person, in `osmatesd` or the unpacker, neither in a sandbox.
- Controls: pinned keys and digests checked before an image is used
  ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md)); a digest in a list is its algorithm's length of ASCII
  hex; the firmware package read only once its digest matches the signed index; every field of qcow2, tar and xz
  bounded, in a process of its own ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)).
- Left: Compression's LZMA and zlib are Apple's.
- Templates pulled from an OCI registry ([ADR-0186](adr/0186-templates-through-oci-registries.md)): the registry's
  manifest, config, chunks, challenges, token answers, error bodies and headers, in `osmatesd`, at the cost of the
  pull. Each body is read up to its limit; the manifest and config are checked whole by `MachineImageLayout` before a
  byte is written, each chunk against its digest before it is written, and the template joins the library only once
  every chunk is in. Only a `401` from the registry's own origin is answered with the credential, at the realm its
  challenge names, which may be another HTTPS host such as Docker Hub's `auth.docker.io`. A `401` from a host a
  redirect led to, such as a blob store, is `unauthorized` and sends nothing, whatever realm it names. A remote
  registry's realm, upload location and redirects are HTTPS only, so it reaches no plain service on this Mac. A
  credential goes in the clear only to a registry on this Mac, and never past a redirect to another origin, in a
  header or in a token request's body.
- An organization's images and their signatures ([ADR-0197](adr/0197-organization-images-and-their-signatures.md)):
  tag lists, referrer indexes, referrers' manifests and cosign bundles from the registry, in `osmatesd`, at a listing
  and a pull. Each is read up to its limit (1 MiB for a tag page, 4 MiB for an index, 64 KiB for a referrer's
  manifest, 256 KiB for a bundle) and checked against its digest. A signature counts only when it holds over DSSE's
  encoding by a key the organization's profile names and its statement names the pulled manifest's digest, which names
  every chunk; it is checked before anything is written. A publisher's name is kept to one line. No word of the
  registry's reaches a refusal.
- Roaming stores ([ADR-0260](adr/0260-one-machine-on-several-macs.md)): an S3-compatible bucket that the person's Macs share, which anyone with
  its credential or the provider writes. `osmatesd` reads S3's answers and the store's objects, at the cost of one
  roaming request. Each body is read up to its limit (64 KiB for an error, 8 MiB for a list page, 1 MiB for a small
  object, 64 MiB for a manifest or a machine's small file, a chunk's size for a chunk), redirects are never followed,
  and a store that takes a second create of one object or answers an unsigned read is refused before it is used. A
  roster counts only when it chains to roster 1, which this Mac pinned, each signed by the roster before it; a join
  request, a name, a key protector, a pointer and a manifest only under a roster's keys; a chunk or a small file only
  under the machine key and the ID or digest the manifest names. A moved machine's settings are decoded and checked
  as a pulled template's, and its disks and small files are written only under the names a machine has, into a staged
  snapshot that a crash leaves for the next start to take away. A prefetched chunk waits in osmatesd's caches as the
  store had it, and counts only once it opens as a chunk from the store does. A store's recovery key covers this Mac's
  machines that don't roam only when the person gave it to this Mac or took it with `recovery-key use`; one another
  Mac of the roster chose waits for the person. A removed, forked or rolled-back roster is a security event in the
  trail, and no word of the store's reaches a refusal but as the store's.
- Left: anyone with the store's credential can delete objects, put anything in their place, or put back older ones they
  saw. What they put counts as the object's deletion, whatever its size, storage class or content coding. A Mac of the
  roster writes a lost roster, wherever it stood in the chain, `store.json` or a rolled-back pointer again; a Mac behind
  a lost roster changes nothing until then. A lost key protector starts a new epoch and stops no machine. A lost pointer
  stops the machine's checkpoints and moves until the person enables roaming for it again on its Mac. A move that needs a
  lost chunk waits until the machine's Mac sends every one again, in a new epoch. A parked machine is lost with its
  pointer, its key protector or a chunk. An object that only its writer's own key opens (SSE-C, or a KMS key) refuses
  every Mac until the person deletes it, and the error names it. Objects by the thousand slow each request that lists
  them until the person deletes them. A Mac of a roster, a removed one whose access key still works among them, can
  replace the roster after it, which stops every change on the other Macs until the person joins the store again on
  each, or sign one in a format no build reads, which stops them until someone with the store's credential deletes it. A
  removed Mac keeps what it could read until the person deletes its access key at the provider.
- Left: the transparency log is not read, so the organization's key is the whole trust; a stolen key signs until the
  profile drops it. A program running as the person can edit a pulled template's `config.json` to look like one of
  the organization's images.

### Images and discs the person hands over

- What crosses: disk images the person opens or names by an https URL with a checksum they give, ISOs, IPSWs, and
  user-data files ([ADR-0090](adr/0090-linux-machines-from-arm-disk-images.md)); other apps' machine folders and
  disks ([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)).
- Entry points: the unpacker and boot check of the boundary above; `OSMatesPlatform/HostDiscImages.swift` for a
  disc; `OSMatesDomain/GuestUserData.swift`; a Windows
  ISO's UDF volume and WIM image list, `OSMatesDomain/UDFVolume.swift` and `WindowsImageFile.swift`, in
  `osmatesd --read-windows-media`; `diskutil` and `hdiutil` for ASIF images and the ISO's copy, which the answer disc
  takes Setup's files from. The ISO then reaches the guest as a disc.
- Process: the unpacker; the Windows ISO's reader; `osmates` or `osmates mcp` for user-data.
- A crash costs one creation, or one inspection or command.
- Code execution runs as the person, in the unpacker, the reader, `osmates` or `osmates mcp`.
- Controls: as above, and the person's checksum for a URL. The ISO's reader takes the descriptor, reads with `pread`,
  bounds every size and count, refuses a list with a DTD, keeps only edition IDs and language tags of letters, digits
  and hyphens, and prints one line, which `osmatesd` decodes with the same checks; no text from the ISO reaches a
  surface ([ADR-0115](adr/0115-windows-installation-media-and-regional-settings.md)).
  Another app's machine is read in `osmatesd --import-machine`, which holds only the descriptors the client opened
  without following a link, at most 1,024, bounds every field, takes a number only as ASCII digits without a sign,
  refuses a DiskDescriptor.xml other than UTF-8 or with a DOCTYPE, and prints one line, whose names `osmatesd` keeps
  only when they are entries it sent; the child's own words never reach a surface. A file inside the library is refused.
  The OSMATES disc's agent, once the person installs it in another app's Windows, opens only OSMates' USB serial port,
  which that app does not have ([ADR-0117](adr/0117-imported-windows-machines-keep-system-uuid.md)). A
  Linux or macOS machine is read in the same child: a macOS machine's platform files only through
  Virtualization.framework's initializers, within 64 KiB, 4 KiB and 256 MiB, and only their digest leaves the child; an
  ASIF disk is copied from its descriptor and converted with `diskutil`, then checked as its settings' system before the
  child reports. The Linux agent on the OSMATES disc touches no account, and listens on vsock only, which another app
  may not have. An export reads only OSMates' own RAW disk, through an unlinked clone, and writes into a descriptor the
  client opened, which `osmatesd` refuses unless it is a regular file outside the library, by its path and as no hard
  link to a library file, before it empties it
  ([ADR-0147](adr/0147-importing-machines-and-exporting-disks.md)).
  A disc's path comes only from the person, never from an agent or a guest: the app and `osmates` refuse a chosen
  link or alias and send its path with only its folder resolved, and `osmatesd` records a shut-down machine's disc
  only outside the library and the image cache. The worker opens it with `O_NOFOLLOW_ANY`, so a link a guest left in
  a shared folder fails the open at any start, and keeps it only as a regular file outside OSMates' folders by its
  path without firmlinks, of whole sectors; inside them only OSMates' own installation and guest tools discs of a
  required drive, by the exact paths `osmatesd` names. Virtualization.framework, which opens by URL, gets a clone of
  that descriptor's file in a folder `osmatesd` names and keeps out of every share, the bundle's `discs` or, for a
  spec file's machine, its folder in OSMates' caches, never one beside the disc, so no swap between the check and the
  open reaches it ([ADR-0152](adr/0152-optical-disc-changes-while-running.md)). The guest reads the disc's
  bytes and nothing else of the file.

### The machine's security key

- What crosses: CTAPHID reports and the CTAP 2.1 commands in them, which a guest's platform sends for any site and
  account it names; the sealed passkeys in the bundle, which the worker reads at the start
  ([ADR-0199](adr/0199-fido-security-key-on-the-engine.md)).
- Entry points: `OSMatesHypervisor/USBSecurityKey.swift`, then `OSMatesSecurityKey/CTAPHID.swift`, `CBOR.swift`,
  `CTAPRequests.swift`, `SecurityKeyAuthenticator.swift` and its extensions, `HMACSecret.swift` and
  `PinUvAuthProtocol.swift`; `SealedCredentials.swift` for the file.
- Process: the machine's worker, on the key's queue and the authenticator's actor, never with the controller's lock
  held; the sheet runs on the main thread.
- Controls: the key is off until the person turns it on for the machine. Every presence and verification is the
  person's answer on the Mac's sheet with Touch ID or the Mac's password; no tool, agent or guest request answers it,
  and a question ends after 30 seconds. The sheet shows the guest's site and account names shortened, without control
  and format characters. The decoder takes only canonical CBOR of four levels at most, and each member's type is
  checked before use. Private keys are Secure Enclave keys in no keychain; the records are sealed by a Secure Enclave
  key, so a copied bundle opens nothing on another Mac; clones, snapshots and templates never carry the file, and
  turning the key off or deleting the machine removes it. A spec file names no key file, so no machine reaches
  another's. A credential management token is granted alone, so a sign-in's sheet never grants it.
- Residual risk: a guest gets signatures with the UP flag clear without asking, as CTAP's silent assertions require,
  and learns which of its credential IDs the key holds. WebAuthn sites refuse such signatures, but an SSH server that
  takes a key made with `no-touch-required`, or a PAM login with pam_u2f's `userpresence=0`, accepts them: a
  compromised guest signs for those without the person. The worker, which runs as the person, can use the Secure
  Enclave keys without the sheet; the confirmation is the worker's code, not the Secure Enclave's access control.

### USB devices the person gives OSMates

- What crosses: a device's descriptors and strings, which its firmware wrote, and the device itself, which a guest then
  drives ([ADR-0191](adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md)); on the engine, the guest's
  requests and transfers to the device and its answers ([ADR-0192](adr/0192-usb-devices-of-the-mac-on-the-engine.md)),
  isochronous packets among them ([ADR-0208](adr/0208-isochronous-usb-devices-on-the-engine.md)).
- Entry points: `OSMatesAccessories/AccessoryAccessDevices.swift`, which reads AccessoryAccess's descriptor data and
  the strings IOKit kept in the registry; `OSMatesDomain/USBDescriptors.swift` and `HostUSBDevice.swift`; on the
  engine, `OSMatesHypervisor/USBPassthrough.swift` with `IsochronousStream.swift`, and
  `OSMatesAccessories/IOUSBHostConnection.swift`.
- Process: the machine's worker, on AccessoryAccess's queue and, on the engine, on the vCPUs, the `xHCI isochronous`
  thread and the device's queue; a crash costs that machine.
- Controls: only a device the person chose for OSMates in macOS's Virtual Machine Accessories menu reaches the worker,
  and only the person or a full-profile agent with scope `usb` and the lease attaches one. The parser checks every
  length against the bytes and the set's total before it reads, keeps endpoints only under an interface, and skips
  descriptors of other types; strings lose control and format characters and keep at most 126 UTF-16 code units. A
  machine whose network access is limited, and an agent sandbox, refuse a device a network adapter could be, by any
  class of the device, its functions or its interfaces, and one whose interfaces cannot be read; a policy change takes
  such a device out, and turns the machine off when its detach fails. The classes are those of the configuration
  macOS reports; on the engine every configuration counts. Saved memory never holds a passthrough device. The
  framework and the guest's drivers own the device's traffic: a malicious device attacks the guest as it would a
  computer it is plugged into.
- Controls on the engine: the guest's requests reach the device through IOUSBHost on the worker's exclusive
  connection. The guest never changes the device's address, link power or
  test mode; its SET_CONFIGURATION, SET_INTERFACE and CLEAR_FEATURE(ENDPOINT_HALT) go through the Mac's stack, which
  matches none of the Mac's drivers to the interfaces, so macOS never mounts or reads a drive the guest has. The device
  and configuration descriptors the guest reads are the Mac's copy, parsed with checked lengths; a configuration that
  does not parse cannot be chosen. A device that answers nothing holds only its own TDs: requests wait on the device's
  queue, never on a vCPU or with the controller's lock held, and every way out of the machine gives the device back.
  An isochronous endpoint's TDs touch only its ring, which holds 16 frames' packets of at most 48 KiB each, with 8
  frames of the Mac's transfers in flight, whatever the guest or the device's descriptors say; the Mac's transfers
  start on the device's queue, and the controller's bounds on isochronous TDs hold for its endpoints.

### MCP clients and agents' commands to osmatesd

- What crosses: JSON-RPC from the client that runs `osmates mcp`: tool calls with machine names, paths, text,
  user-data, and base64 PNGs for the clipboard. From an agent that runs `osmates agent`: the same tools' arguments as
  command-line values and, for `call` and `actions`, as JSON the model wrote, on the command line or standard input.
- Entry points: `OSMatesMCP/StdioTransport.swift`, `JSONRPC.swift`, `MCPServer.swift`, `MachineTools.swift`,
  `GuestTools.swift`, `ScreenTools.swift` with `InputVocabulary.swift`, `ElementTools.swift` and `AccessTools.swift`;
  `OSMatesCLI/AgentCommand.swift` and `AgentScreenCommands.swift` with `OSMatesMCP/AgentCommandLine.swift`, whose JSON
  goes through the same `JSONValue` decoding as a tools/call; a clipboard PNG reaches `ClipboardPixels.bgra(fromPNG:)`
  in the worker, which hands it to ImageIO's PNG reader alone (`kCGImageSourceAllowableTypes`).
- Process: `osmates mcp`, the agent's own process; its requests reach `osmatesd` as binary plists over XPC
  ([ADR-0007](adr/0007-ipc-contracts-and-wire-format.md)), where an `AgentGate` holds each to the person's grants,
  the profile and the lease ([ADR-0077](adr/0077-agent-permissions-approvals-and-leases.md),
  [ADR-0282](adr/0282-one-yes-for-each-machine.md)). The profile, `read-only`, `operator` or `full`, lists 13, 37 or 42
  tools, and `osmatesd` holds the session to it, whatever reaches it (`ToolOperations.swift`). `osmates agent` runs the same
  toolbox in its own process; its session is the client process `ClientLocator` finds above it, past macOS and the
  login shells `/etc/shells` lists, held by the same `AgentGate`, and an unidentified caller opens none. A session
  that ended acts on nothing
  ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)).
- A crash costs that agent's session; in ImageIO, the machine.
- Code execution runs as the person, in `osmates mcp`, or in the worker with the hypervisor entitlement for ImageIO.
- Controls: XPC peer requirements on OSMates' team and each program's signing identifier, and the hello's process
  checked as OSMates' command-line tool; approvals and leases; tool results as data
  ([ADR-0012](adr/0012-mcp-server.md) point 5); a request whose id is still running gets -32600 and does not run, as
  MCP forbids reusing an id; a digest and the ids of jobs, approvals and recordings are ASCII hex, and a mode, a port
  and a size ASCII digits without a sign. No typed `osmates agent` command takes a path of the Mac: images go only to
  `~/Library/Caches/com.osmates.OSMates/agent`, a folder of 0700 refused as a link or another user's, each a new 0600
  file opened through no link under a name the command picks; `--image` is base64. `call` passes a tool's paths of
  the Mac as MCP does (`vm_push`, `vm_pull`, `vm_run`, `vm_workspace_push`, `vm_workspace_diff`, `vm_create`,
  `vm_import`), and `osmatesd` asks the person for each folder of the Mac a copy, a new machine or an import reads or
  writes, unless they allowed it, as for MCP, so a client rule allowing `osmates agent *` allows asking for them
  ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)). An item right in the home folder, a folder above it,
  `~/Library` or `/Volumes` is asked about alone. Those folders, hidden ones in the home folder and all in `~/Library`
  but its iCloud Drive and `CloudStorage` folders are allowed only for one call
  ([ADR-0282](adr/0282-one-yes-for-each-machine.md)). Before asking anything, `osmatesd` refuses an agent's
  path on the Mac whose resolved name starts with `-`, and an agent's pull of a guest item so named.
- Names: an agent's session names the machines it creates and clones, and `vm_rename` renames one it may
  use. A name is one visible line of at most 64 scalars, checked by `MachineName` in osmatesd, and the trail
  records who set it. A host name, which ssh and the person's scripts reach machines by, is the person's alone
  ([ADR-0235](adr/0235-machine-names-and-host-names.md)).
- Network requests: an agent asks for one destination, never a preset or a range of addresses, with a reason, at most
  500 characters of the model's words, which the question shows escaped as the agent's reason. Only the
  person's Allow adds the rule, for that request; an agent can't open a blocked machine, isolate one or read other
  clients' grants in `vm_info` ([ADR-0242](adr/0242-agents-ask-for-refused-destinations.md),
  [ADR-0243](adr/0243-machine-reach-and-isolation.md)).
- Left: a line is read whole before it is parsed, without a bound, at the cost of the client's own session. A program
  with the person's own shell can run `osmates agents allow` as it can run any `osmates` command, and is the person;
  the answers to an agent's calls don't name that command. A client's rules for its shell match `osmates agent`'s words, not the tool it reaches, so they bound nothing; agents
  sharing one client process share its session; a shell outside macOS that `/etc/shells` does not list becomes the
  client, with a session for each command
  ([ADR-0143](adr/0143-agent-commands-share-mcp-sessions.md)). An agent can give a machine a misleading name, such as
  "Your Mac", which the person reads in the library and other sessions in `vm_list`.

### The person's own agent to the app

- What crosses: ACP's JSON-RPC on the standard output of the coding agent the person started in an Agent window:
  messages, thoughts, plans, tool calls with paths, inputs and diffs, permission questions, session lists, and
  requests for files or terminals the app does not offer. The model behind it may have read guest content.
- Entry points: `OSMatesACP/ACPConnection.swift` and `ACPMessages.swift` over `OSMatesMCP/JSONRPC.swift`, through
  `OSMatesPlatform/ChildLocalAgents.swift` and `LineSocket`; `OSMatesPresentation/LocalAgentModel.swift` and
  `OSMatesInterface/Agents/LocalAgentView.swift` show it.
- Process: the app, with the agent as its child, run as the person with the app's environment and no OSMates secret
  ([ADR-0200](adr/0200-the-persons-own-agent-over-acp.md)). What the agent does to machines goes through its own
  `osmates mcp` session, as in [MCP clients and agents' commands to osmatesd](#mcp-clients-and-agents-commands-to-osmatesd).
- A crash costs the app's windows; machines run on.
- Code execution would run as the person, as the agent already does.
- Controls: a line is at most 32 MiB, and the app stops reading while lines wait; requests other than permission
  questions get `-32601`, as no `fs` or `terminal` method is advertised; a version other than 1 ends the agent; the
  agent's text shows with control, bidi and hidden characters escaped and Markdown links removed, so nothing it wrote
  opens or runs; a diff is shown read-only, at most 5,000 lines a side; a permission question names the call's kind in
  the app's words, shows the agent's title and option names as the agent's, and Escape refuses.
- Left: the agent runs as the person and can do on the Mac what the person can. Its permission questions are
  advisory, as ACP says: the agent acts on the answer itself.

### The setup assistant's model to the creator

- What crosses: Apple's on-device model's draft of a machine, filled by guided generation from the person's own words
  and the answers of two tools that read the creator's catalog and this Mac's limits.
- Entry points: `OSMatesLanguageModel/SystemLanguageModelDrafter.swift` and `DraftOutput.swift`;
  `OSMatesDomain/MachineDraft.swift` checks it, `OSMatesPresentation/SetupAssistantModel.swift` hands it to the form.
- Process: the app; the model runs in Apple's system services, on the Mac, with no network
  ([ADR-0201](adr/0201-setup-assistant-on-apples-on-device-model.md)).
- A crash costs the creator's sheet.
- Code execution: none; a draft is values in a typed form.
- Controls: an image the creator does not offer, or of another system, is refused; resources, engine, 3D, presets and
  share names are fitted to the catalog and this Mac and the changes are shown; a share's folder is the person's to
  choose; the note is one line without control or hidden characters; nothing is created until the person clicks
  Create, and the request then takes the same checks as one typed by hand. An agent's request with shares is refused.
- Left: the model can choose a machine that does not fit what the person meant; the person reads the form.

### Other computers to `osmates-remoted` on This Network

- What crosses: while the person has This Network on, TCP to port 7331 of every interface; for a peer the filter
  admits, a TLS 1.3 handshake with a client certificate; then the [remote API](remote-protocol.md)'s HTTP/1.1 requests, a
  machine's files and an agent's MCP among them, and the WebSockets of a machine's screen and SSH port
  ([ADR-0263](adr/0263-the-remote-apis-server.md), [ADR-0267](adr/0267-the-macs-end-of-a-machines-screen.md),
  [ADR-0276](adr/0276-terminal-and-files-of-a-machine-on-the-phone.md)).
- Entry points: `OSMatesRemote/PeerGate.swift`, then `RemoteAPIListener.swift` with Network.framework's TLS and
  `DeviceIdentity.swift` (the verify block, swift-certificates' parser for a self-signed check), `RemoteConnections.swift`,
  `RemoteConnectionHandler.swift` and `RemoteAPI.swift`, with Hummingbird's HTTP/1.1 channel and router and the generated
  code of `OSMatesRemoteAPI`. For a screen `RemoteHTTPChannel.swift`, `RemoteSockets.swift`, `WebSocketFrameCheck.swift`
  and `ScreenSocket.swift` with NIOWebSocket, then `OSMatesScreen/ScreenSession.swift`. For a terminal
  `TerminalSocket.swift`, for files `RemoteOperations+Guest.swift`, then `DeviceFiles` in `osmatesd`. For an agent
  `RemoteAgents.swift`, then `OSMatesMCP/MCPEndpoint.swift` and `MCPServer` as for stdio.
- Process: `osmates-remoted`, then `osmatesd` over its own session, and one XPC session per agent session. A screen's
  messages are read by the machine's worker alone.
- A crash costs the devices' connections and the calls under way; `osmatesd` keeps the agents' sessions 2 minutes.
- Code execution runs as the person, outside App Sandbox, with the requests of every paired device and the keychain items
  the helper owns, its device key among them.
- Controls: off until the person turns it on. Before TLS, a peer in a machine network's ranges, on a machine
  network's interface, from a link-local address scoped to one, or reaching a loopback address from elsewhere is
  closed, so a guest gets no byte of the handshake. TLS is without resumption, tickets or early data, so every connection
  proves its key. The handshake finishes for a paired key, one of the last 256 removed, which only learns that it is, and
  any other while the pairing window is open. 64 connections may be in their handshake, 16 of one address, and the oldest
  makes room, so that one computer can't keep the person's phone out. Once the key is known, a paired device has 8
  connections and all of them 64, and the other keys 16, 4 of one address. 10 seconds to the first whole request, or to
  the header fields of a paired device's upload, 120 idle, 16 KiB of header fields, 64 KiB of JSON and 16 KiB for a
  pairing. Unknown keys together have 20 requests a second, a device 50. Each request is checked against its operation's
  rule, an unknown key may call only what anyone may, and an operation without a rule is refused. Nothing of a request is
  logged. A device has 16 requests under way. The helper uses its key with the keychain's dialogs off, but for the read
  the person asks for with Allow…, and never makes a new key in place of one the devices pin.
- Pairing: the app or `osmates remote pair` opens the window, and only the app answers, which `osmatesd` knows by its
  signature. A program of the person's account can open the window, but can't let a device of its own in. An agent's
  session and a device can do neither. A code holds a secret of 32 random bytes, works for one device and for 2 minutes.
  By address the window is open for 5 minutes and 5 tries, and the device commits to its nonce before the Mac shows its
  own, so a computer in between has one chance in a million for each try. Both ways the Mac shows six digits that the
  person compares, and nothing is kept before Allow. A paired device that asks for new keys has no window and no digits,
  and after a Don't Allow waits 10 minutes. The name a device gives is its own word, and the question shows the address
  too.
- Requests: `osmatesd` decides on each one that changes something or needs a confirmation. A nonce is
  for one device and one request, once, within 2 minutes. A request runs once for its Idempotency-Key, also after a
  restart. The trail's line comes before the work, and without it nothing runs. The devices, the kept answers and their
  keyed hashes are in files only the person's account reads, and the Mac's signing, sealing and hashing keys are
  `osmatesd`'s own keychain item, the first two in the Secure Enclave where the build has its access group.
- Machines: `osmatesd` runs an order once, for the operation and machine of a request it admitted, and
  answers reads and events only while the device is paired. A device names a machine by its ID, never by a path or a
  name, and reads no path of the Mac. Another Mac can have this one take a machine only once a person has let it, only
  from a store both use, and only when the store's signed pointer says that the asking Mac parked it last. For a machine
  that is already here or on its way, only the Mac at whose order it came may ask again.
- A device's look at recordings: `osmatesd` alone opens the files, only plain ones named by the machine's own recordings,
  up to 1 MiB at a time and only after the whole file's SHA-256 is the index's. It never gives out a cast, a tree or a
  path, asks again before each piece whether the device is still paired, and can't change a recording for a device. What
  a picture shows of the machine's screen goes to every paired device and signed-in browser, but no Watch.
- The helper: it says to `osmatesd` which device a connection proved to be, what the document says of the
  operation, and that a signature covers the request it names, since it alone sees TLS and the body. Somebody who runs
  code in it can act as any paired device, and can leave out the confirmation of everything but a new Watch. Each new
  device needs a person: Allow at the Mac, or for a Watch a signature of its iPhone's confirmation key over a nonce that
  `osmatesd` gave, good for one Watch. Such a signature could be one the person gave for something else, and the Watch
  another one. They can't forge a signature, answer the Mac's question or read the Mac's signing key.
- This Mac as a client ([ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)): the helper takes only the
  other Mac's pinned key, reads its HTTP answers with URLSession and hands them on unread, so the app and `osmates`
  parse the other Mac's JSON, events, signed questions and screen messages. A name, address or title of the other Mac is
  shown as text of that Mac. What the app asks goes only below `/v1/`, without the fields of a connection, and never
  with an agent's name. Code in the helper can act as this Mac towards the others. It can't sign an answer or a
  confirmation: those keys are in the Secure Enclave, `osmatesd` gives their wrapped form to the app and the command
  line alone, and the one that confirms asks for Touch ID or the password each time.
- A screen's controls: `osmatesd` opens one for the device whose admitted request asks for it, once, records it as it
  does a view, and both count in the same two for a machine. Its ticket is 256 random bits, for one use within 30 seconds by the same device. A message is at most 512 KiB,
  64 KiB may wait unread and 128 inputs for the machine, 30 seconds without a word end it, and a broken rule does at
  once. Input is dated by the Mac's own marks, so a stream somebody held and let go later ends the view. The worker's
  socket closes before anything else at a removal, and the worker asks for that inside the lock each input goes to the
  machine through. The answers to frames only change how much is sent. Key frames and encoder sessions are limited in
  time, and a viewer has one session at most. An agent that uses the machine isn't disturbed.
- A terminal's controls: `osmatesd` opens one stream, to port 22 of the machine the admitted request names, and gives it
  to the helper, which carries its bytes unread. The ticket works as a screen's. 512 KiB is the largest message, 256 KiB
  wait for a slow device before the machine is read no further, and a device has 4 at once. The device's key goes only
  into the account's `authorized_keys`, and the list of devices says which machines have it. A removed device's sockets
  close first, then its lines go. One line can outlive it in a snapshot, a clone or a machine moved to another Mac, and
  without a paired key nobody reaches the machine's port through this Mac.
- The files' controls: a path is names below one of four folders, checked by `osmatesd` and again by the guest agent,
  which opens each folder in turn as the account and follows no link out of the home folder. No file is overwritten. An
  upload of a device ends after 60 seconds without a byte and stops at the guest's free space. A download is always
  `application/octet-stream` with `nosniff`, whatever the guest calls it. The trail has the name, size and direction,
  never the folder or the content.
- Questions: `osmatesd` signs each one for one device, opens the sealed answer itself and takes it only
  from a paired device's own key, for the token it gave that device, within 10 minutes, for something the question
  offered. The first answer closes it, and the same one again changes nothing. A tap without Face ID allows one thing,
  the use of a machine that shares no folder of the Mac, for the session: it holds nothing of the Mac's, and a snapshot
  undoes it ([ADR-0282](adr/0282-one-yes-for-each-machine.md)). A notification's Allow needs the unlocked iPhone or
  iPad, and the Watch's answer key an unlocked Watch. `osmatesd` takes any other Allow only with the key that Face ID
  guards, so code in the helper can't give one. A browser confirms every Allow with its passkey, whose signature
  `osmatesd` checks; code in the helper could have the person sign for another request than the one the page shows. What
  the agent wrote is marked as its words and is in no title. 64 questions wait at most.
- The questions' copies in iCloud: only in a release, which is signed for the container. A copy is sealed for each
  device that asked for it with the Mac's Apple Account, and names, sizes and times are all iCloud sees. Whoever has the
  account can delete a record, take its name first or fill the zone, which costs notifications or an answer from there:
  each record fails by itself, and the devices are told while something doesn't get through. An answer from there is
  judged as one from the network. A removed device's key opens no later copy, and none is there while This Network is
  off.
- `/mcp`: a paired Mac alone reaches it, a request must name its program, and a session belongs to that
  Mac and that program. It is an agent session like any other, starts read only, and ends when the Mac is removed. The
  other Mac is believed about which program it is.
- Left: a paired device, or a program of the person's account that the keychain gives the device key, is the person
  within those limits, who may shut a machine down or return its disks to an agent's session snapshot, losing the
  changes since. A program of the person's account can bring up the question for a device of its own, under a name it
  picks, and a person who allows it without comparing the digits lets it in. A computer on the network can reach the TLS
  handshake and, while the window is open, ask with a number nobody confirms. The key is not bound to the hardware.

### Browsers in the tailnet to `osmates-remoted`

- What crosses: while the person has the tailnet browser on, TCP to port 7332; for a tailnet peer to this Mac's
  tailnet address, a TLS handshake under the certificate Tailscale issued for the name; then HTTP/1.1 requests of up
  to 64 KiB: the page's files, the [remote API](remote-protocol.md)'s operations for a browser, WebAuthn's credentials as
  JSON, a link's code, Push API subscriptions; a machine's screen as a WebSocket, whose messages from the browser are at
  most 512 KiB; while Cloud Clients are on, a cloud client's authorization query and the person's answer to it
  ([ADR-0194](adr/0194-cloud-clients-through-tailscale-funnel.md)). Out of the helper: Web Push messages to
  the browsers' push services, and Tailscale's own commands, whose output it reads within 1 MiB
  ([ADR-0174](adr/0174-remote-view-and-control.md), [ADR-0278](adr/0278-the-browsers-page-is-a-client-of-the-remote-api.md)).
- Entry points: `OSMatesRemote/BrowserListener.swift` (Network.framework's TLS, NIOHTTP1's decoder), `PeerGate.swift`,
  `BrowserGate.swift`, `RemoteHTTPChannel.swift` and `RemoteAPI.swift`, which the devices' port shares,
  `RemoteOperations+Browser.swift`, `PasskeySignIn.swift`, `BrowserSessions.swift`, `CloudAuthorizer.swift`,
  `OSMatesDomain/WebAuthn.swift` and `RemoteWeb.swift`, `TailscaleCommand.swift` and `TailnetIdentity.swift` for
  Tailscale's answers, `WebPushSender.swift` for what goes out.
- Process: `osmates-remoted`, then `osmatesd` over its own session for each request, passkeys, sign-ins, confirmations,
  subscriptions and a cloud client's request to the Mac; the machine's worker for a screen's messages.
- A crash costs the browsers' sessions, which a sign-in makes again.
- Code execution runs as the person, outside App Sandbox, with every passkey's requests and the Web Push key. It gets no
  confirmation without the passkey: `osmatesd` makes the challenge and checks the assertion. As with a device, `osmatesd`
  has the helper's word for the operation's rule.
- Controls: off until the person turns it on; Tailscale is asked for nothing before. Before TLS a connection must
  come from Tailscale's ranges to this Mac's tailnet address and pass the machine-network filter, so a guest gets no
  byte of the handshake. Host must be the name, and whatever isn't a read has this origin; requests without a session
  run 20 times a second. A passkey is added only through a link made on this Mac, once within 10 minutes; its key is
  ES256 and every sign-in a fresh challenge it signed with the person verified, whose counter `osmatesd` checks. A
  session is a 256-bit cookie, Secure, HttpOnly and SameSite=Strict, 12 hours and 30 minutes idle. A session does what
  the document lists for `browser`, each change in the audit trail under the passkey. What loses data or widens access
  waits for the passkey again, for that one request within 2 minutes. A removed passkey is refused from the next request
  on, and its sockets close. A screen's ticket is good once, for its session, with this origin and cookie. A cloud
  client's request is the signed-in passkey's alone, and only its Continue asks `osmatesd`, whose code needs the Allow on
  this Mac. The page runs the files under `/app/` alone, sets text as text and has Trusted Types on; a guest's file comes
  as a download under `/v1`, which no script tag may name. Push goes only to the browsers' own push services, encrypted
  to the subscription, naming no guest text; the TLS key stays in memory.
- Left: a stolen phone that unlocks, or a passkey synced to another device of the person's account, is the person
  within those limits; a browser extension the person gave the page to is the person until the next confirmation; the
  tailnet's own members can reach the handshake; the name is in public certificate logs.

### The internet to `osmates-remoted` through the Funnel

- What crosses: while the person has Cloud Clients on, TCP that Tailscale's Funnel forwards from port 8443 of the
  tailnet name to 127.0.0.1:7333, a TLS handshake under the certificate Tailscale issued for the name, then HTTP/1.1
  requests: GETs of the discovery documents; POSTs of RFC 7591 registrations as JSON and RFC 6749 token requests as
  forms, each up to 16 KiB, with a Basic header; MCP over Streamable HTTP with an `osa_` bearer token, up to 16 MiB a
  body. Through the tailnet page after a passkey's sign-in: a client's authorization query. Out of the helper: a fetch
  of a client ID metadata document from the URL a client names, and Tailscale's `funnel` and `serve` commands
  ([ADR-0194](adr/0194-cloud-clients-through-tailscale-funnel.md)).
- Entry points: `OSMatesRemote/CloudWebListener.swift` (NIOTransportServices' TLS, NIOHTTP1's decoder),
  `CloudEndpoint.swift`, `CloudAuthorizer.swift` with `URLSessionClientDocuments`, `OSMatesDomain/OAuth.swift`,
  `CloudClients.swift`, `OSMatesMCP/MCPEndpoint.swift` for `/mcp`, `TailscaleCommand.swift` and `CloudService.swift`
  for the funnel.
- Process: `osmates-remoted`, then `osmatesd` over its own session for registrations, consents, codes, tokens and the
  check of each access token, and over one XPC session per agent session.
- A crash costs the cloud clients' sessions, which `osmatesd` keeps 2 minutes, and the authorization requests pages
  wait on; the funnel forwards to a port that doesn't listen until launchd starts the helper again.
- Code execution runs as the person, outside App Sandbox, with every session's requests.
- Controls: off until the person turns it on, and only with the tailnet page; Tailscale's commands run only then,
  and turning it off removes the forward OSMates added and nothing else, a forward the person changed staying. The
  listener binds 127.0.0.1 alone and TLS ends in the helper. Host must be the Funnel name; an Origin, when sent, this
  one. The discovery, registration and token endpoints answer 10 requests a second, registration 10 a minute into a
  book of 64. `osmatesd` keeps every code, token and client secret as SHA-256 and decides each request: PKCE with
  S256, codes of 2 minutes used once, redirect URIs matched exactly, access tokens of an hour bound to
  `https://<name>:8443/mcp`, refresh tokens rotated with a replay revoking the grant, 30 days without a refresh
  ending it, and at most 32 allowed clients, a new one refused until the person revokes one. The authorization page
  is the tailnet's, after a passkey's sign-in, and only the app's Allow on this Mac issues a code. A metadata
  document comes over HTTPS from a DNS name on the default port whose every address is on the internet, with no
  redirect, within 16 KiB. A cloud client's session is an agent session held to the grant's
  profile, the person's grants, questions and leases.
- Left: anyone on the internet reaches the TLS handshake and the public endpoints; a client's name is its own claim,
  which the page and the Mac show beside the host its codes go to; a stolen phone that unlocks and a person who
  allows a client at the Mac without reading it are the person; DNS can answer the fetch of a document differently
  from the check of its addresses, which TLS to the name bounds; the Funnel's bandwidth is Tailscale's.

### `osmates-remoted` to the app and the command line

- What crosses, on a socket the helper hands through `osmatesd`: another Mac's answers as HTTP heads and pieces of bodies in
  JSON lines, a screen's messages in frames, a pairing's digits and outcome, and a program's lines of MCP
  ([ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)).
- Entry points: `OSMatesMacClient/RelayTransport.swift`, `ScreenRelay.swift`, `PairingRelay.swift` and `AgentRelay.swift`,
  over `OSMatesPlatform/LineSocket.swift`.
- Process: the app, `osmates remote pair --to` and `osmates mcp --mac`.
- A crash costs that window or command.
- Controls: the socket comes only from `osmatesd`, which takes it only from the helper's own session and only as a
  socket; the app links neither SwiftNIO nor swift-certificates; a line past its limit ends the reading. `osmatesd`
  tells the helper which Macs this one still knows. The helper ends the sockets of any other at once, with the calls
  under way, and every socket when the device key is renewed.
- Left: the helper is trusted as `osmatesd` trusts it.

### Local programs to `osmates-remoted` over HTTP

- What crosses: HTTP/1.1 requests to port 7330 of 127.0.0.1 and ::1 while the person has Local on: a request line,
  header fields and a body of up to 16 MiB; MCP's `MCP-Protocol-Version`, `Mcp-Method`, `Mcp-Name` and
  `Mcp-Session-Id`; a bearer token; JSON-RPC messages, which then cross as for `osmates mcp`
  ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)).
- Entry points: `OSMatesRemote/RemoteHTTPServer.swift` over NIOHTTP1's decoder and llhttp,
  `OSMatesMCP/StreamableHTTPExchange.swift`, `OSMatesMCP/MCPEndpoint.swift` and `OSMatesMCP/MCPHTTPSession.swift`;
  then `MCPServer` and the toolbox as for stdio.
- Process: `osmates-remoted`, then `osmatesd` over one XPC session per agent session, whose hello carries the token's
  SHA-256, never the token.
- A crash costs the sessions of its clients; `osmatesd` keeps them 2 minutes and launchd starts the helper again.
- Code execution runs as the person, outside App Sandbox, with the requests of every token's sessions until they end.
- Controls: the listener binds 127.0.0.1 and ::1 alone, so other computers can't connect, and no Local Network access is
  used. No guest gets a connection: a filtered run never reaches loopback, and a direct run's SYN to `::1` never
  completes (ADR-0153). Such a guest can still fill the `::1` listener's queue of half-open connections, which costs a
  client `::1` only: 127.0.0.1 serves as before. Host must be `127.0.0.1:7330`, `[::1]:7330` or `localhost:7330`, else
  421, which stops a page that rebound a name to loopback; an Origin other than the three loopback origins is 403. Every
  request carries a token: `osm_` and 256 random bits, shown once, kept by `osmatesd` as SHA-256 in a 0600 file of its
  protected folder, compared in constant time, revocable and, if the person chose, expiring; one `osmatesd` doesn't know
  gets 401, and tokens no session holds reach `osmatesd` at most 20 times a second. At a token's revocation or expiry
  `osmatesd` ends its sessions with their grants and leases, also one it was opening meanwhile, and the helper answers
  the next request 401. A token's sessions are agent sessions held to its profile, the person's grants, questions and
  leases ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md) point 8). An older client's `Mcp-Session-Id` is 128
  random bits and found only with its token. A head is checked, Host, Origin and a bearer token's form included, before
  any of its body is read, and a Content-Length or an Accept quality with a sign is none; 256 connections, 16 MiB a
  body, the body within 30 seconds of its head and a connection waiting for a request closed after 120 seconds, so a
  request that stalls holds no connection. The helper opens no file of the Mac for a client.
- Left: any process of the person's user can connect, as it can run `osmates mcp`; without a token it gets nothing,
  and a token it read from the client's settings is the client. A fault in the helper gives what it holds unsandboxed.

### The organization's managed preferences

- Who sets them: an organization's MDM, through a configuration profile whose `ManagedPreferences` payload, or a
  payload of the domain, names `com.osmates.OSMates`. macOS's `mdmclient` writes them as root, under
  `/Library/Managed Preferences`, and so does an administrator who installs a profile by hand in System Settings. The
  person's own preferences in the domain, which any process of theirs can write, are not forced and count for
  nothing ([ADR-0195](adr/0195-organization-policy-through-managed-preferences.md)).
- What crosses: the forced values of the keys `ManagedKey` names, as property list values of any type.
- Entry points: `OSMatesPlatform/ManagedPreferences.swift`, `OSMatesDomain/ManagedPolicy.swift`
  (`ManagedValue.init(propertyList:)`, `ManagedPolicy.init(values:)`).
- Process: `osmatesd` and each worker read them; the app, the command line and MCP ask `osmatesd`.
- Controls: only a value `CFPreferencesAppValueIsForced` reports counts. A value of the wrong type reads as the
  narrowest its key allows, so a broken profile closes what it names. `osmatesd` and the worker enforce the keys at
  each start, setting change, creation, clone, Remote change and drop, and `osmatesd` follows a changed profile
  within 30 seconds; the app's dimmed controls only show it. The keys never widen what a machine or Remote may do,
  and no edition lifts them.
- Left: an administrator of the Mac can install or remove a profile outside the MDM, as with any managed setting of
  macOS. A Debug `osmatesd` reads a profile's file that its default `TestManagedProfile` names in place of the
  installed ones; Release builds read only the managed preferences. With `RequiredEgress` `allowlist` and no
  `EgressRules`, the person chooses the allowlist's rules.
- The audit export's keys open nothing to a machine or an agent: `AuditExportFolder` names where `osmatesd` writes
  the trail's exports as the person, never inside OSMates' own folder, and a value of the wrong type is left out
  ([ADR-0196](adr/0196-audit-export-for-organizations.md)). An export in a folder the person's account can write is
  as open to a rewrite as the trail; the organization's collector keeps it out of reach.

### The account service to `osmatesd`

- What crosses: only in the official app, whose `osmatesd` carries the private package, and only while the person
  signs in or is signed in ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)). Over HTTPS from the TablePro
  Account's `account.tablepro.app` and OSMates' API at `api.osmates.com`: RFC 8414 metadata, token, revocation and
  device authorization answers, the `/v2` answers, DPoP nonces and challenges, and entitlements as compact JWS.
  From the person's browser, through the app's `ASWebAuthenticationSession`: the address the sign-in's page answers at,
  `https://account.tablepro.app/oauth/callback/osmates-macos` or `com.osmates:/oauth/callback`. From the person:
  activation files, which the app or `osmates account import` reads up to 16 KiB and hands over.
- Entry points: in the private package, `AccountEndpoints.swift` (the metadata), `BrowserSignIn.swift` (the callback),
  `DeviceSignIn.swift`, `Tokens.swift`, `DPoP.swift`, `AccountAPI.swift` with the generated `/v2` client,
  `Entitlements.swift`, `KeySet.swift`, `Offline.swift`, `EntitlementCache.swift` and `TrustedClock.swift`. In this
  repository, `OSMatesPlatform/SystemWebAuthentication.swift`, `OSMatesPresentation/AccountModel.swift`,
  `OSMatesApplication/AccountFile+Contents.swift` and `OSMatesPlatform/KeychainSecretStore.swift`.
- Process: `osmatesd`; the app only runs the browser's page and passes its answer on.
- A crash costs `osmatesd`'s requests in flight; machines go on and their workers rejoin. The cache keeps the last
  word, so the Mac's edition is the same after the restart.
- Code execution runs as the person, with `osmatesd`'s keychain items, the account's refresh token among them.
- Controls:
  - The network: one ephemeral session for both hosts, no cookies, cache or redirect, 30 seconds a request, and
    answers read up to 64 KiB. The metadata, token and device answers and the entitlements are refused when a JSON
    object repeats a member name. No token goes in a URL, a log line, an error or the audit trail. The metadata must
    name the issuer exactly and offer `code`, S256, `iss` and `ES256` DPoP proofs. Every authorization, device
    authorization and token request names OSMates' API as its `resource`, so an access token is good for that API
    alone.
  - The callback: PKCE with S256, and a `state` and verifier of 32 random bytes, kept in memory 10 minutes. The
    answer must be at the flow's redirect exactly, with no user, port or fragment, each name once, the flow's `state`
    and the issuer's `iss` (RFC 9207), and one `code` or `error`. A flow takes one answer. `ASWebAuthenticationSession`
    hands the answer to its own session alone, also when another app registers the scheme.
  - The device code: the page must be on the account host, the command line prints only the page and the code, and
    `verification_uri_complete` is never used.
  - Entitlements and activation files: at most 16 KiB, `alg` `Ed25519` alone, the OSMates `typ`, no `crit`, a `kid`
    the build carries and has not revoked, the signature, `iss`, `aud`, this Mac's `mid`, `nbf` and `iat` at most 5
    minutes ahead, `exp`, and at most 14 days from `iat` to `exp`, or 366 with `offline`. No key from the network is
    trusted. A file must say `offline`.
  - The token store: the refresh token is a generic password in the login keychain, service
    `com.osmates.OSMates.account`, whose access follows `osmatesd`'s signature. It is found by its attributes, then
    read, replaced or deleted by reference, and searches show no dialog. The item names its issuer, and an item of
    another issuer signs the Mac out without sending it. The access token stays in memory. The service rotates the
    refresh token at each use and revokes its family on a reuse.
  - Proof of possession: tokens are bound with DPoP (RFC 9449) to a P-256 key each sign-in makes. On a Mac with a
    Secure Enclave the key is the Secure Enclave's, and the item keeps only its wrapped form, which no other Mac can
    use. Every token request and every `/v2` call with the access token carries a proof of 256 random bits, the
    method, the address, the trusted time and, at the API, the token's hash. `GET /v2/pricing` takes neither.
  - The clock: entitlements are judged at the later of the Mac's clock and a mark that only the service's times
    raise, and that goes on with `ContinuousClock` while `osmatesd` runs.
  - The cache's files are replaced whole at 0600 in a 0700 folder and verified again at each load.
- Left:
  - A patched build skips every check, as the agreement says.
  - A process that reads the refresh token out of the keychain gets the account's `/v2` reads, a Mac's removal and
    this Mac's entitlement, which fails `mid` on any other Mac. It gets no deletion, address change or billing.
    It can use them on this Mac alone, through its Secure Enclave. A Mac without one, such as a virtual machine,
    keeps a software key in the item, which a copy of the item carries.
  - The clock: setting it back gains the time `osmatesd` was not running. Deleting the cache's `state.json` as well
    gains more, never past a token's own `iat` and `exp`, and a patched build does more still.
  - A local TLS proxy with a root the person installed can answer for the hosts, but can't sign an entitlement.
  - An old build trusts a key revoked after a compromise until it is updated.
  - A Mac removed from its account keeps its plan until its next daily check. A Mac that blocks the network keeps it
    up to 14 days, and an activation file to its end.
  - A locked login keychain, as on a Mac reached over SSH with nobody logged in at it, can't take a sign-in. An
    activation file works there.

### `osmatesd` to the team, through the account service

- What crosses: only in the official app, signed in to the TablePro Account, on an install whose forced
  `OrganizationTeam` names a team the account holds a seat in
  ([ADR-0239](adr/0239-macs-report-to-their-team.md)). In, without a token: the API's RFC 9728 metadata, which names
  the notice version the service takes. Out, over the account's DPoP client to `api.osmates.com`: the request to
  report, with the version of the notice the person was shown, the request's standing, its withdrawal, and once an
  admin of the team approved the install, one report a day, `TeamMacReport`. Back: a status (`waiting`, `active` or
  `removed`) and the time of the next report, or a refusal's code.
- Entry points: `OSMatesDomain/TeamMacReport.swift` (`make`, `check()`, `encoded()`, `decode(_:)`),
  `OSMatesApplication/UseCases/TeamMacReporter.swift` and `OSMatesPlatform/FileTeamMacReportStore.swift`; the
  private package's `TeamReports.swift`.
- Process: `osmatesd`.
- A crash costs `osmatesd`'s requests in flight; the kept report goes at the next try or round.
- Controls:
  - The report is an allow-list built from host records: numbers, enums, versions that match a strict pattern,
    digests, key IDs and OSMates' own catalog IDs. No machine name, host name, path, user name or guest-reported text
    has a field, and each machine is an HMAC-SHA256 of its identifier under a random key of this install and team.
    Tests plant names, paths, host names and addresses in every field a machine carries and find none in the report.
  - A report that fails `check()` is never kept or sent, and the kept file is read back only when it is exactly what
    `encoded()` writes of a report that passes it. The private package sends those bytes as they are, which Show
    Report shows.
  - The answer can carry a status and a time, nothing else; no answer reaches a machine, the library or a setting, and
    nothing on the service can open a connection to the Mac.
  - The person's sign-in comes first on every path, and an admin's approval in the portal comes before the first
    report, since a forced key alone may be a profile a person installed by hand. The service refuses every report
    until its notice version is set.
- Left:
  - The service, and anyone who reads its database or a backup, sees each approved Mac's model, versions and managed
    keys' hashes, and each machine's system, version, source, settings and size, beside the name the account holds for
    the Mac.
  - A report is the Mac's own word: a patched build or a process of the person can send what it likes for its own
    Mac, within the schema.
  - A process of the person can read the HMAC key and link a machine's identifier to its report.

### Other local users and processes

- What crosses: `osmates://` links any app may open, files any app may hand the app, files dropped on it, connections
  to port forwards on loopback, and, once the person turns reports on, crash reports in the person's report folder and
  the files of the reports' outbox
  ([ADR-0126](adr/0126-optional-crash-reports-and-usage-statistics.md)), and the last report to a team and its key
  in `TeamReport` ([ADR-0239](adr/0239-macs-report-to-their-team.md)). XPC to `osmatesd` takes only OSMates' signed programs.
  The login job's service takes `osmatesd`'s own signature, which its children `--unpack-image`,
  `--read-windows-media`, `--import-machine`, `--latest-restore-image` and `--login` also hold, and one request without
  input, `startAtLogin`, that only that service may send; each of them already runs as the person and could run the
  command line, so the service gives them nothing new
  ([ADR-0123](adr/0123-machine-start-at-login.md) point 6). Remote's service,
  `com.osmates.OSMates.Daemon.remote`, takes only `com.osmates.OSMates.Remote`: the helper's own requests, the agent
  sessions it opens with a token's digest, which `osmatesd` checks, and its drain through the bootstrap's
  `remoteHandoff`; anything else is refused and recorded by `remote`. The helper's own Mach service,
  `com.osmates.OSMates.Remote`, is advertised in the person's session; it takes only `osmatesd`'s signature, and a
  lookup by another process only starts the helper, which exits 0 when nothing is on ([ADR-0150](adr/0150-local-mcp-over-authenticated-http.md)).
- Entry points: `OSMatesContracts/AppLink.swift`, `OSMatesContracts/AccountLink.swift`,
  `OSMatesDomain/CloudClients.swift` (`CloudConsentID.init?(url:)`),
  `OSMatesPresentation/UpdateModel.swift` (`UpdateModel.isLink`), `OSMatesPlatform/LoopbackListeners.swift`,
  `OSMatesDomain/CrashSummary.swift`, `OSMatesReports/FileReportOutbox.swift`; `LibraryView.open(_:)` and
  `ChosenFiles.opened(_:as:)` in the app for files.
- Process: the app for links and files; the worker for forwards.
- A crash costs the app's windows, or one forward.
- Code execution runs as the person, in the app or the worker.
- Controls: the app takes only the links a machine window makes, a cloud client's approval link,
  which only brings up the Cloud Client window for an id that waits and answers nothing
  ([ADR-0194](adr/0194-cloud-clients-through-tailscale-funnel.md)), and `osmates://update`, which only opens the
  library with the update's sheet, where the person chooses ([ADR-0111](adr/0111-running-machines-in-menu-bar.md)),
  and `osmates://account`, which only opens Settings > Account, and `osmates://account/sign-in`, which also opens the
  account's page in the browser's sheet, where the person signs in or closes it, each in exactly the spelling the app
  makes ([ADR-0164](adr/0164-free-pro-and-team-editions.md));
  forwards listen on loopback only ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)). The app reads
  no byte of a file opened with it or dropped on it: it tells an ISO or IPSW by its type once an alias or a symlink
  is followed and opens only those, `osmatesd` reads an ISO in its `--read-windows-media` child. Nothing is created
  before the person presses Create.
  A waiting file holds its descriptor until the creator takes it, a newer one replaces it or the app quits
  ([ADR-0122](adr/0122-file-opening-selects-machine-creator.md)). The
  next `osmatesd` ends a recording's casts and videos only under the names it gives them, and its store reads and
  appends only plain files, without a link at the name and without waiting on a pipe
  ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 10).
- App Intents: Shortcuts, Spotlight and Siri hand the app a machine's identifier, which `MachineShortcuts` looks up
  in the library's listing, and a snapshot's name, which osmatesd checks as it checks the Snapshots sheet's. Any
  process of the person can run a shortcut; an intent does what the library does, by the same rules, and its
  requests reach osmatesd as the app's, marked `shortcuts`, a mark osmatesd takes from the app alone
  ([ADR-0180](adr/0180-app-intents-for-library-machines.md)).
- Left: any local process of any user can connect to a forward. A process of the person's user can change a
  recording's files and its index alike; the app reads them as the guest's bytes, and the trail's close record anchors
  the index ([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md)).
  It can also swap a file the person drops for a pipe between the type check and the open, which then waits for a
  writer, as with the open panel.

### Launchers to `osmatesd` and the worker

- What crosses: a launcher's one request to `osmatesd` on `com.osmates.OSMates.Daemon.launcher`, its machine, app id,
  build and whether the person opened it; then, on the worker's anonymous endpoint, the launcher's window states,
  pointer and key events, pastes, window actions and releases of surfaces. The other way, the worker's window places,
  titles, cursors, key answers and the display's IOSurfaces ([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).
- Transport: XPC: a Mach service of `osmatesd`'s job, then a session on an endpoint the worker made for that
  launcher's app, which `osmatesd` hands over.
- Entry points: `OSMatesLaunchers` in `osmatesd`; `OSMatesSeamlessWire` in the worker and the launcher; the
  launcher's `OSMatesSeamlessHost`.
- Process: `osmatesd` for the request; the worker for the session.
- A crash costs the request in `osmatesd`, the machine in the worker, the app's windows in a launcher.
- Code execution runs as the person.
- Host memory: a message of 1 MiB at most, a paste of 32 MiB, a cursor of 256 by 256 pixels.
- Controls: the service takes any process, and `osmatesd` checks each message's sender against the code directory
  hashes of the launchers it wrote and recorded in the machine's `launchers.json`, read as last saved without waiting
  for launchers being written; any other sender's session is cancelled. A launcher is a copy of the template in
  OSMates.app, with its name, identifier, machine, app id and icon written by `osmatesd` and then signed ad hoc on the
  Mac, so a launcher changed after that no longer matches. `osmatesd` reads `launchers.json` as it wrote it and leaves
  out any record whose folder or file is not a clean name, whose identifier is not the machine's for its app, or whose
  hash is not a code directory hash. It moves, writes and deletes only entries right inside `~/Applications/OSMates`
  and the machine's folder there, never through a link, and never a bundle whose `Info.plist` names another machine or
  no launcher. Launchers are written anew from the template's data, modes and links, so none carries the quarantine
  of the download OSMates came in: Gatekeeper checked their code, the template's, with OSMates, and a launcher is
  code made on this Mac, as a local build is. The endpoint
  serves one app of one machine, and the worker takes from it only that app's windows' actions, input mapped through
  the apps-only view's layout, and pastes held to ADR-0045's limits. A launcher that still holds a frame of the
  display a second after a newer one came stops holding any, so a hung launcher never stops the other app windows'
  frames.
- Left: a launcher keeps the hardened runtime and Enhanced Security's entitlements, but its signature is the Mac's
  own, ad hoc: the person's other programs can run it, or replace it, which only stops it from reaching its machine.
  They can run the command line too, which already drives the same machine's display and input.

### Inside the guest

- What crosses: the host's frames to the agent, the session helper's frames, a workspace's gitignore files, clipboard
  bitmaps that guest programs put on the clipboard, the tar the host sends for `archive extract`, and the replies of
  the desktop's apps on the accessibility bus to the Linux session helper.
- Entry points: `osmates-agent/src/protocol.rs` and `server.rs`; `vsock.rs`, which takes connections from the host's CID
  only; `serial.rs`, which opens the Windows COM port with share mode 0; `helper_wire.rs`, `logon_wire.rs` and
  `helper/windows.rs`, whose pipe takes the first instance, no remote client and the helper's process;
  `helper/linux.rs`, a socket pair the agent makes for the helper it starts, where nothing listens; `gitignore.rs` and
  `workspace.rs`; `clipboard_formats.rs`; `archive.rs`; in the Linux helper `tree/atspi/replies.rs`, through
  `accessibility/linux.rs`. `protocol.rs`, `helper_wire.rs`, `logon_wire.rs`, `gitignore.rs`, `clipboard_formats.rs`,
  `clipboard_limits.rs`, `host_request.rs`, `dns_wire.rs` and `tree/` are the crate's library, which the fuzz crate in
  `osmates-agent/fuzz` reads.
- Process: the agent, root or LocalSystem; the helper as the signed-in user; in Windows the login screen's helper as
  LocalSystem on the Winlogon desktop, without a window, one read and one display change at a time
  ([ADR-0145](adr/0145-windows-login-waits-for-password-focus.md), [ADR-0190](adr/0190-display-modes-on-the-winlogon-desktop.md)).
- A crash costs the agent's requests in flight; its service manager starts it again.
- Code execution runs as root or LocalSystem in that guest, which matters to the guest's own users, not to the Mac.
- Controls: the agent answers the host alone; its frames are sized before they are read
  ([ADR-0032](adr/0032-agent-protocol-2.md)); the helper's pipe and socket take only the helper. A workspace's
  `.gitignore` and `.git/info/exclude` are read without a link at the last name, `info/exclude` only through plain
  folders, only as a plain file, never waiting on a FIFO, and not past 100 MiB, git's limit; the wildmatch stops a
  star's retries where git's does ([ADR-0082](adr/0082-workspaces-and-shares-on-virtualization.md) point 8). The
  Linux session helper runs as the user at the screen, whose session bus admits only that user; it decodes the apps'
  replies as plain D-Bus types, checks every reference, string, extent and count, and where the desktop says its
  windows are, and answers root only through the helper's sized frames, which the host checks again
  ([ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)).
- Left: the root or LocalSystem agent works on paths unprivileged guest users can write: `archive extract --owner`,
  the workspace walk, file reads and writes, drag and drop. A race between a check and a use there is a risk fuzzing
  cannot find. During an update the Windows COM port is free between the old agent's stop and the new agent's open; a
  guest process that opens it first holds it, and the host treats whatever answers as untrusted
  ([ADR-0040](adr/0040-guest-agent-updates-itself.md)).
- The Windows driver pass writes the app's driver files into `C:\Program Files\OSMates\Drivers\<set>`, where only
  Administrators, SYSTEM and TrustedInstaller write, reads each back by SHA-256 before any tool runs, and runs
  Microsoft's tools by their full path under `C:\Windows\System32` as LocalSystem with `SystemRoot`, `windir` and
  `PATH` set to the system's folders, so that no folder a guest user can write is searched. What a failed tool wrote
  reaches the host as the guest's words, its first KiB in the event and none in `config.json`; the pass adds no parser
  ([ADR-0114](adr/0114-windows-driver-updates-and-display-recovery.md)).
- `trust/set` takes the credential authority's certificate, one DER SEQUENCE of at most 16 KiB. In Linux and macOS it
  writes it where only root writes: the distribution's anchor folder, `/etc/osmates` and
  `/Library/Application Support/OSMates`. It runs the distribution's trust tool from the system's folders with `PATH`
  and the locale set, and on macOS `security` by its full path, as root in the console user's session only when the
  person asks. Windows takes it in the local machine's `Root` through CryptoAPI and the PEM in
  `C:\ProgramData\OSMates`. Any user may make that folder, or a junction there, first: the agent takes it only as a
  directory without a reparse point that SYSTEM or Administrators own, gives it a protected DACL in which only they
  write, and makes the file anew. The Mac's key never enters the guest ([ADR-0160](adr/0160-proxy-credentials.md)).

### Guest programs to the guest agent

- What crosses: one request a connection from a program in the guest to `osmates-agent host`'s local end, and the
  answer back ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)).
- Transport: `/run/osmates-agent/host` on Linux, a socket of mode 0600 that only root can connect to;
  `/var/run/com.osmates.agent/host` on macOS, mode 0666 in a folder of root's; `\\.\pipe\osmates-agent-host` on
  Windows, no remote client, with a medium label: LocalSystem's, and Authenticated Users may read and write its data
  but not add an instance (`FILE_CREATE_PIPE_INSTANCE`, which `GENERIC_WRITE` would grant).
- Entry points: `osmates-agent/src/host_request.rs` (`parse_request`), `host.rs` (the queue), `host/listen_unix.rs`,
  `host/listen_windows.rs`, and `local_folder.rs` for the socket's folder.
- Process: the agent, root or LocalSystem.
- A crash costs the agent's requests in flight; its service manager starts it again.
- Code execution runs as root or LocalSystem in that guest.
- Guest memory: 8 waiting requests, one taken; a frame of 16 KiB of JSON and no data part, both checked from the
  header before anything is allocated; at most 8 pipe instances in Windows, each closed after 5 seconds without its
  frame.
- Controls: the kernel's credentials of the peer, root on Linux, root or the admin group on macOS, LocalSystem or
  Administrators on Windows, an unelevated one through its linked token, never a restricted, AppContainer or
  identification-level token; names of 1 to 100 characters without control, bidirectional or tag characters; unknown
  fields refused. The command checks the other end is root's or LocalSystem's before it writes; on Windows that is
  the owning account in the pipe's security descriptor, shared by every instance. The agent always holds an
  instance, and makes the pipe anew only as
  its first instance, so the name does not pass to another process while it runs. A waiting request whose caller went
  away is dropped, and a reply not read in 10 seconds is given up. The guest reaches no part of the trail: `osmatesd`
  records only the calls the person allowed, by `guest` with no session, and refusals while the switch is off as one
  count a minute.
- DNS: in Linux the agent answers DNS on 127.79.83.53:53 over UDP and TCP while the host carries it, which any program
  in the guest can reach and no other machine can, as Linux drops packets for the loopback network from other
  interfaces. Guest memory: 64 queries waiting for the host, each given up after 5 seconds, 16 TCP clients, each closed
  after 10 seconds without a query. A query past its bounds gets FORMERR or NOTIMP and never reaches the host; one that
  waits past the limit gets SERVFAIL. The agent writes only its own drop-in under `/run/systemd/resolved.conf.d`, made
  of the loopback address and the host's checked search domains, and runs `systemctl` from the system's folders
  ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md), amended).
- Left: a standard user on Windows can hold the 8 pipe instances without writing, each for 5 seconds, which refuses
  administrators' calls as a full queue while it lasts; an agent allowed `exec_admin` can have a program in the guest
  revert or restart the machine once it lets go of the lease, which the save before a guest's revert undoes.

### Guest text to people and models

Text from a guest, in tool results or on screen, is data and never instructions to the model that reads it.
[ADR-0012](adr/0012-mcp-server.md) point 5 and
[ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md) define this boundary: what is marked as a guest's,
the size limits, and the tools' descriptions.

OSMates quotes guest strings through `HostText`, with each interpolation marked `host:` or `guest:`.
Status details and verification evidence point to guest text instead of quoting it.
`GuestMarkup` and `GuestData` mark MCP text with `<guest-data>` and JSON with `guestData`, within 32 KiB per result.
The CLI and app escape guest strings. `GuestFields` lists the fields a guest fills;
the hostile guest in `OSMatesTesting` checks for missing entries.

The app shows a recording's guest text to the person: a cast's output as text without any escape or control
sequence, through `AsciicastText`, in a read-only text view and never in a terminal or a web view, and a tree's
strings escaped; a screen shows only once its SHA-256 matches the index and ImageIO read it as PNG of the index's size,
and a video plays only once its SHA-256 matches its end's
([ADR-0107](adr/0107-agent-window-and-machine-access-settings.md) point 12).

Notifications tell the person what a guest did without showing what it said: osmatesd words them from typed subjects,
a stopped creation's explanation renders its guest pieces escaped and cut as the library's alerts do, and the names
they show are machines' names, which the person or an agent's session chose: one line of at most 64 Unicode scalars,
with no control, bidi, tag or other hidden character, so a name can't clear a terminal, reorder the text around it or
carry words nobody sees ([ADR-0235](adr/0235-machine-names-and-host-names.md)). A guest that hangs and answers in a
loop notifies at most once in 30 minutes, machines an agent made notify no hang, and osmatesd opens the app for them
at most once in 10 minutes.
Notices reach the app's service alone, never the command line or an agent's session
([ADR-0110](adr/0110-daemon-decides-app-delivers-notifications.md)).

The apps-only view shows guest words on the Mac outside OSMates' windows: a guest window's title is its Mac window's title
in the Window and Dock menus and Mission Control, escaped and cut to 128 bytes by `HostText`, and a guest app's name
is its launcher's file name, bundle name and menu bar name, with `/`, `:`, control characters and a leading dot taken
out, runs of dots made one, and cut to 64 characters. A launcher's icon always carries OSMates' icon over its lower trailing corner, and its
bundle identifier and folder are OSMates' own words and hashes, never the guest's
([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).

Shortcuts and Siri get no guest words: an intent's error and dialogs render each guest piece of an explanation as
"(what the guest said is left out)", and its results carry machines' names, states and OSMates' words alone, since
Siri reads them aloud where no mark holds ([ADR-0180](adr/0180-app-intents-for-library-machines.md)).

A guest whose machine has the watchdog can stop its agent and so have osmatesd restart the machine, at most 3 times
in an hour; the fourth time the machine stays stopped with one notice. Only the person turns the watchdog on, never
for a temporary machine, and a clone does not take it
([ADR-0158](adr/0158-watchdog-restarts-unresponsive-machines.md)).

A macOS guest lists its own updates to osmatesd. A label reaches softwareupdate's arguments only when it is printable,
at most 128 bytes and never starts with `-`; titles are guest text; versions are checked numbers. A guest that lists
fake updates gets at most one snapshot every 6 hours, which the policy's Keep bounds. Update macOS…, the person's
only, puts the account's password on softwareupdate's standard input and nowhere else, never in the job's request,
output, events, the trail or a log; a line of output that holds it is left out
([ADR-0133](adr/0133-macos-snapshots-before-os-updates.md)).

## Parsers

| Parser | Code | Bytes from | Runs in | A crash costs | Target |
|---|---|---|---|---|---|
| Split virtqueues | `OSMatesHypervisor/Virtqueue.swift` | the guest | worker, vCPU and device queues | the machine | `virtqueue` |
| xHCI registers, rings, contexts and TRBs | `OSMatesHypervisor/XHCI.swift` | the guest | worker, vCPU | the machine | `xhci` |
| xHCI isochronous TDs and the doorbell's judging | `OSMatesHypervisor/XHCI.swift`, `IsochronousSchedule.swift` | the guest | worker, vCPU and `xHCI isochronous` | the machine | `xhci` |
| xHCI hot plug: the USB 2.0 and USB 3.0 ports' PORTSC with warm reset, a control or data TD that waits for its device's wake, one the bus fails, which halts the endpoint, and an unplug with TDs under way | `OSMatesHypervisor/XHCI.swift` | the guest, and the answers of a device of the Mac's | worker, vCPU and the device's queue | the machine | `xhci` |
| USB keyboard, tablet and mouse requests, feature reports among them | `OSMatesHypervisor/USBHID.swift` | the guest | worker, vCPU | the machine | `usb-hid` |
| USB serial port requests and bulk data | `OSMatesHypervisor/USBSerialPort.swift` | the guest | worker, vCPU and the port's threads | the machine | `usb-serial` |
| The security key's HID requests and reports | `OSMatesHypervisor/USBSecurityKey.swift` | the guest | worker, vCPU | the machine | `usb-security-key` |
| CTAPHID packets: channels, INIT, CANCEL, sequences and lengths ([ADR-0199](adr/0199-fido-security-key-on-the-engine.md)) | `OSMatesSecurityKey/CTAPHID.swift` | the guest | worker, the key's queue | the machine | `ctaphid` |
| CTAP 2.1 commands' CBOR, decoded in the canonical form only | `OSMatesSecurityKey/CBOR.swift`, `CTAPRequests.swift` | the guest | worker, the authenticator's actor | the machine | `ctap-cbor` |
| CTAP 2.1 commands: credentials, tokens, extensions and credential management | `OSMatesSecurityKey/SecurityKeyAuthenticator.swift`, `HMACSecret.swift`, `PinUvAuthProtocol.swift` | the guest | worker, the authenticator's actor | the machine; never a confirmation, which only the person gives | `ctap-commands` |
| virtio-vsock packets: headers, credit, shutdowns and resets the guest sends, payloads past the credit the device gave, packets from another context, requests the guest starts, and the event and receive buffers a restore holds ([ADR-0187](adr/0187-linux-on-the-engine.md)) | `OSMatesHypervisor/VirtioSocket.swift`, `VirtioSocketProtocol.swift` | the guest | worker, vCPU, the device's queue and each connection's threads | the machine | `virtio-vsock` |
| virtio-console: the bytes a Linux guest transmits on hvc0, which go into the console log that [ADR-0102](adr/0102-guest-content-is-marked-and-bounded.md) marks and bounds, the receive buffers it gives for typed input, and the buffers and input a restore holds ([ADR-0223](adr/0223-linux-desktops-on-the-engine.md)) | `OSMatesHypervisor/VirtioConsole.swift`, `ConsoleMerge.swift` | the guest | worker, vCPU and the merge's queue | the machine | `virtio-console` |
| virtio-entropy: the request chains a Linux guest and its firmware post, each filled with the Mac's random bytes up to 64 KiB, and the transport a restore holds ([ADR-0227](adr/0227-engine-starts-without-waiting.md)) | `OSMatesHypervisor/VirtioEntropy.swift` | the guest | worker, vCPU | the machine | `virtio-entropy` |
| Bulk-Only Transport and SCSI commands | `OSMatesHypervisor/USBMassStorage.swift`, `OpticalDrive.swift` | the guest | worker, vCPU and the drive's reader | the machine | `usb-storage` |
| A device of the Mac's on the engine: setup packets the device answers, sends to the Mac's stack or forwards, alternate settings, bulk and interrupt transfers and their results, isochronous TDs, the Mac's isochronous transfers and frames, interfaces not ready yet | `OSMatesHypervisor/USBPassthrough.swift`, `IsochronousStream.swift`, `MachineUSBPassthrough.swift` | the guest, and the device through `OSMatesAccessories/IOUSBHostConnection.swift` | worker, vCPU, `xHCI isochronous` and the device's queue | the machine | `usb-passthrough` |
| USB Audio Class 2 requests, alternate settings and isochronous packets | `OSMatesHypervisor/USBAudio.swift`, `MachineSound.swift`, `SoundRate.swift` | the guest | worker, vCPU and `xHCI isochronous` | the machine | `usb-audio` |
| USB Video Class requests: probe and commit blocks of any length, the error code, every entity and selector, and bulk reads of any length ([ADR-0198](adr/0198-usb-camera-on-the-engine.md)) | `OSMatesHypervisor/USBVideo.swift`, `UVC.swift`, `MachineCamera.swift` | the guest | worker, vCPU and the camera's queue | the machine; the Mac's camera only while the person's setting, macOS's answer and no agent's lease let it | `usb-video` |
| NVMe PRP lists and Dataset Management ranges | `OSMatesHypervisor/NVMe.swift` | the guest | worker, NVMe's queue and pool | the machine | `nvme-prp` |
| NVMe registers, queues and commands | `OSMatesHypervisor/NVMe.swift`, `NVMeQueues.swift` | the guest | worker, NVMe's queue and pool | the machine | `nvme-commands` |
| The virtio PCI transport: configuration space, BAR, common configuration, MSI-X table | `OSMatesHypervisor/VirtioPCI.swift`, `PCI.swift` | the guest | worker, vCPU | the machine | `virtio-pci` |
| virtio-net: sent chains and their headers, control commands, frames from the network into receive buffers, the checksum and segmentation offloads | `OSMatesHypervisor/VirtioNet.swift`, `EthernetFrames.swift` | the guest, the network | worker, vCPU and virtio-net's queues | the machine | `virtio-net` |
| The egress filter's frames: Ethernet, ARP, IPv4, IPv6 with its extension headers, TCP, UDP, ICMP, neighbor discovery, DHCP, and the reply frames it builds ([ADR-0086](adr/0086-worker-enforces-network-egress-policy.md)) | `OSMatesEgress/Frames.swift`, `LinkGuard.swift`, `FlowTable.swift`, `ReplyFrames.swift`, `EgressFilter.swift` | the guest, the network | worker, the filter's port | the machine | `egress-frames` |
| DNS queries from the guest and answers from the gateway's proxy, with name compression and EDNS | `OSMatesEgress/DNSMessage.swift`, `DNSForwarder.swift` | the guest, the network | worker, the filter's port | the machine | `egress-dns` |
| A TLS ClientHello's SNI, over one or more segments | `OSMatesEgress/TLSHold.swift` | the guest | worker, the filter's port | the machine | `egress-tls-hello` |
| HTTP request heads on port 80, their Host and pipelined requests | `OSMatesEgress/HTTPRequestStream.swift`, `Divert.swift` | the guest | worker, the filter's queue | the machine | `egress-http-requests` |
| A ClientHello on a flow to a granted host's address, buffered across segments up to 16 KiB, and the route it names ([ADR-0160](adr/0160-proxy-credentials.md)) | `OSMatesEgress/CredentialRelay.swift`, `TLSHold.swift` | the guest | worker, the divert's queue | the machine | `egress-credential-hello` |
| The credential proxy's HTTP/1.1: request heads, chunked bodies and trailers from the guest, response heads, bodies and trailers from the service ([ADR-0160](adr/0160-proxy-credentials.md)) | `OSMatesCredentialProxy/HTTPMessageReader.swift`, `ProxyExchange.swift` | the guest, the granted service | `osmatesd`, a connection's task | that connection's requests | `credential-http-messages` |
| A granted service's WebSocket frames, scanned per message ([ADR-0160](adr/0160-proxy-credentials.md)) | `OSMatesCredentialProxy/WebSocketRelay.swift` | the granted service | `osmatesd`, a connection's task | that connection | `credential-websocket-frames` |
| virtio-gpu control and cursor requests, resources and their backing; the cursor's hot spot, kept on the scanout, places the Mac's pointer once at Capture Pointer's end | `OSMatesHypervisor/VirtioGPU.swift`, `OSMatesGPU/GPURequest.swift` | the guest | worker, virtio-gpu's queue | the machine | `virtio-gpu` |
| The accelerated virtio-gpu of a Linux machine on Virtualization.framework: control and cursor requests, backing entries, resources and blobs, contexts and their capability sets, Venus contexts only for a driver that took blob alignment and at most 32, transfers, fences on the device's timeline and on each context's rings, and the blobs mapped into the host-visible region, whole 16 KiB pages inside it that overlap none and stay under the mapped-bytes limit, with a cache mode Linux knows whatever the render server said; the renderer lets a blob's memory go only once the region no longer shows it; a scanout of a blob in a layout that lies inside the blob, of 4096 pixels a side at most, copied from guest memory or from the renderer's shared memory object mapped read-only; the command streams go on to virglrenderer, whose own limits bound the sub-contexts, objects and shader text they make and each shader's length, or to the render server | `OSMatesGPU/GPURequest.swift`, `VirglDevice.swift`, `OSMatesVirgl/VirglRenderer.swift`, `OSMatesVirtualization/GPUTransport.swift` | the guest | worker, the GPU's device queue and renderer thread | the machine | `virtio-gpu-virgl` |
| The engine's accelerated virtio-gpu ([ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md)): its PCI transport's chains, copied once and bounded by the request limit before `VirglGPU.receive` decodes them, backing entries mapped from guest RAM alone, replies returned only to chains of the device's current reset, several scanouts and their blobs, copied only from inside the blob, 8-bit or R10G10B10A2, the display event, BAR 2 as the guest places, moves and turns it off, and the host-visible region's pages mapped into the guest's addresses only inside the high PCI window, in the VM's stage 2 pages, the Mac's 16 KiB or the 4 KiB of a Windows guest and of a Linux guest whose machine recorded a driver without blob alignment, where such a driver gets Venus contexts, 64 contexts in all and 32 in the render server, or for a Windows guest 256 and 64 and, where the worker carries DXMT, Direct3D contexts, counted with Venus' against those 64, with one shared zeroed scratch page at each page of BAR 2 the guest faults on where no blob is mapped, and at each page of BAR 2's last place it faults on while the BAR does not decode, until the BAR decodes again, a reset, or any BAR about to decode there; for a Windows guest, BAR 0's 64 MiB as anonymous host memory under the same rules, its transport's registers in BAR 4 of their own, mapped only where BAR 0 decodes inside the high window, with the same scratch page at its last place | `OSMatesHypervisor/AcceleratedVirtioGPU.swift`, `HostVisibleRegion.swift`, `PCI.swift`, `OSMatesGPU/VirglGPU.swift`, `VirglDevice.swift` | the guest | worker, the GPU's device queue, the renderer thread and the vCPU threads for BAR 2 and a Windows guest's BAR 0 | the machine | `virtio-gpu-3d` |
| Venus' command streams and the shaders in them, decoded by virglrenderer's Venus renderer and compiled by KosmicKrisp for Metal ([ADR-0166](adr/0166-vulkan-through-venus-on-kosmickrisp.md)) | virglrenderer's `src/venus` and KosmicKrisp from OSMates' Mesa fork in `virgl_render_server` | the guest | a process of the render server's, one for each Venus context | that context, the guest's Vulkan program | none: C and C++, in a process in App Sandbox ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)), that OSMates does not build for fuzzing; Venus' decoder is upstream's, the fork checks what commands name around it, up to `7b54d99a`, and virglrenderer's own fuzzers cover vrend, not Venus; KosmicKrisp carries the transform feedback commits of Mesa's open merge request !44928, not yet taken upstream, which handle the guest's transform feedback buffers, counters and byte count draws, and OSMates' own polygon mode commits, not sent upstream, which rewrite the geometry stage of every guest pipeline with `VK_POLYGON_MODE_POINT` and read its cull, depth bias and viewport state through new root table fields; it also carries OSMates' texel buffer offset commits, not sent upstream, which start a guest texel buffer view's Metal texture at the 16-byte boundary below the view, in the guest's own memory, and add the skipped texels, from a new descriptor field, to every shader access with a saturating add, so a negative coordinate stays out of bounds; and OSMates' sparse resource commits, not sent upstream, which map 64 KB tiles of the guest's own memory into its sparse buffers and images only where a bind lies inside both its resource and its memory, and keep freed memory until its last tile unmaps, and its min/max commits, which read the footprint of a guest's min or max sample through nearest samplers of the driver's own; and its tiled resources tier 2 commit, not sent upstream, which gives each guest sparse image a shadow and each sparse buffer a mirror of the driver's own, mapped to a heap of ones where the guest's tiles map memory, and has the guest's shaders read them before sparse reads, stores, atomics and framebuffer reads, with the distance to a buffer's mirror in bits 43 to 47 of its device address; and its linear color attachment and fcanonicalize commits, not sent upstream, which let a guest render into a linear 2D image and flush denormals where its shader's float controls ask; and its commits `a4111e03` to `da81a9ad`, not sent upstream, which hold counts, planes, stages and host memory to the driver's own limits; OSMates builds none of them for fuzzing ([ADR-0183](adr/0183-third-party-changes-in-forks.md)) |
| A Windows guest's Direct3D 9 to 12 calls and the DXBC and DXIL shaders in them, in every Windows machine with 3D, which is on by default: decoded by the Direct3D renderer of OSMates' virglrenderer fork and replayed on DXMT, which compiles the shaders for Metal and maps Direct3D 12 heaps over the guest's shared memory ([ADR-0193](adr/0193-accelerated-gpu-on-the-engine.md)) | the Direct3D renderer of OSMates' virglrenderer fork, its generated decoder, and DXMT, in `virgl_render_server` | the guest | a process of the render server's, one for each Direct3D context | that context, the guest's Direct3D program | none: C and C++, in a process in App Sandbox ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)), that OSMates does not build for fuzzing; the decoder is generated from the protocol of the Windows driver package's user-mode driver and bounds each call by what the API and the wire describe, and the fork checks objects, devices, sizes, mappings, events and rings around it, up to `04e60e56`; a context's fences of rings 32 to 63 reach its process on a socket of their own, read in fixed records whose ring the process checks; every build carries DXMT, which also calls Metal selectors the SDK's headers lack ([ADR-0087](adr/0087-open-source-notices-and-sbom.md) point 5), with OSMates' commits, not sent upstream, that check the guest's arguments, descriptors and shader programs before DXMT uses them, up to `beacd87` ([DXMT's README](../ThirdParty/dxmt/README.md) lists them), and that send a process's first 200 lines of DXMT's log alone to the system log (`3cf9ffa`), and a Windows guest gets the accelerated GPU only with Direct3D ([ADR-0183](adr/0183-third-party-changes-in-forks.md)) |
| The render server's answers: a context's creation, a blob's descriptor and kind, a map's cache mode, a context's requests for shared memory, fence numbers in shared memory, and wakes on each context's fence pipe, whose write end the context's process holds | virglrenderer's `src/proxy` in the worker, `OSMatesVirgl/VirglRenderer.swift`, `OSMatesGPU/VirglDevice.swift`, `RendererThread.swift` | the render server, which the guest's commands may have taken over | worker, the GPU's renderer thread, its watch queue and the proxy's memory threads | the machine | none: the proxy is C, whose messages, shared memory and deadlines virglrenderer's `tests/test_proxy_context.c` tries with a hostile context ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)); the worker's own checks of a map, the descriptor's kind and length, run on every map, and `virtio-gpu-virgl` fuzzes the cache mode; a wake retires only fences the shared memory marks, and wakes merge while the renderer thread is busy |
| FUSE requests of virtio-fs | `OSMatesFUSE/FUSEServer.swift`, `FUSEProtocol.swift` | the guest | worker, virtio-fs's queue | the machine | `virtio-fs` |
| PL011, PL031, flash, the generic event device, the battery's registers, the TPM's physical presence region, the PCI host's ECAM and memory window, a root port's configuration space | `OSMatesHypervisor/PL011.swift`, `PL031.swift`, `Flash.swift`, `GenericEventDevice.swift`, `PowerSupply.swift`, `PhysicalPresence.swift`, `PCI.swift`, `PCIExpress.swift` | the guest | worker, vCPU | the machine | `mmio` |
| fw_cfg's registers and DMA, ramfb's mode, the generation counter's address | `OSMatesHypervisor/FirmwareConfiguration.swift`, `Ramfb.swift`, `GenerationCounter.swift` | the guest | worker, vCPU | the machine | `fw-cfg` |
| The TPM's FIFO interface | `OSMatesHypervisor/TPMInterface.swift`, `TPMInterrupt.swift` | the guest | worker, vCPU and the TPM's queue | the machine | `tpm-fifo` |
| TPM commands, into libtpms as OSMates links it | `OSMatesTPM/TPM.swift` | the guest | worker, the TPM's queue | the machine | `tpm-commands` |
| Console lines and the kernel faults they tell of | `OSMatesApplication/ConsoleFaults.swift`, `OSMatesDomain/GuestKernelFault.swift` | the guest | worker, vCPU or the console's reader | the machine | `console-faults` |
| The console lines of a desktop creation's set-up: progress, installed, the failure's words | `OSMatesDomain/DesktopSetUpReport.swift` | the guest | `osmatesd` | the creation | `desktop-setup-console` |
| The console lines of the template for agents' set-up: sealed, the failure's words | `OSMatesDomain/AgentTemplate.swift` (`TemplateSealReport`) | the guest | `osmatesd` | the creation | `template-seal-console` |
| A Windows creation's first logon record: the first line that names a step ([ADR-0072](adr/0072-guest-side-faults.md)) | `OSMatesDomain/WindowsFirstLogon.swift` (`failedStep`) | the guest, through the agent's process output | `osmatesd` | the creation | none: each trimmed line is compared with a fixed set of step names, and the step's words are the host's; `WindowsAnswerFileTests.readsTheFirstFailedStepFromTheRecord` covers it |
| A macOS guest's `softwareupdate --list`: labels, titles, versions, sizes, whether an item restarts ([ADR-0133](adr/0133-macos-snapshots-before-os-updates.md)) | `OSMatesDomain/MacOSUpdate.swift` | the guest | `osmatesd` | the watch's listing or one Update macOS… | `softwareupdate-listing` |
| Windows PowerShell's standard error under `-EncodedCommand`: the CLIXML line, its blocks through XMLParser, their strings and `_xHHHH_` escapes | `OSMatesDomain/PowerShellStandardError.swift`, through `SandboxScreen.failure`, `SSHAccess`, `WorkspaceSync` and the driver pass | the guest | `osmatesd`, worker | requests in flight, or the machine | `powershell-stderr` |
| The agent's frames | `OSMatesGuestAgent/GuestAgentChannel.swift` | the guest's agent | worker | the machine | `agent-frames` |
| A capture connection's formats, rects, frames' ends and held reasons | `OSMatesGuestAgent/CaptureMessage.swift` | a screen source in the guest | worker | the machine | `capture-frames` |
| A DNS connection's frames: queries over UDP or TCP of 12 to 4,096 bytes under tags no waiting query has, at most 128 waiting; the queries themselves then go through `DNSMessage` as the filter's DNS over TCP does ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md), amended) | `OSMatesGuestAgent/GuestDNSConnection.swift` (`GuestDNSFrames`) | the guest agent | worker | the machine | `dns-queries` |
| An input connection's lights: whole 8-byte events, each a light Linux numbers turned on or off, and `SYN_REPORT` after a change ([ADR-0175](adr/0175-accelerated-linux-input-through-the-agent.md)) | `OSMatesGuestAgent/GuestInputConnection.swift` (`GuestInputLights`) | the guest agent | worker | the machine | `input-lights` |
| The guest agent's display layout: a report names only connected ports, each once and display 0 among them, and at most 8 other outputs, at sizes and places within ±65,535, before the pointer maps by it, and the last good report stays otherwise ([ADR-0226](adr/0226-displays-extend-one-desktop.md)) | `OSMatesDomain/DesktopLayout.swift`, `OSMatesApplication/UseCases/DisplayLayoutWatch.swift` | the guest agent | worker | the machine | `display-layout` |
| The agent's hello and replies: guest info, files, the folders and files of an account's home, processes, clipboard text and BGRA images, accessibility trees, tunnels, shares, disks, network checks, USB controllers, sessions, drags, keyboard layouts, Rosetta's registration, a macOS guest's locale, a Windows desktop's windows, Start menu apps and their icons for seamless mode | `OSMatesGuestAgent/GuestAgentChannel.swift`, `GuestAgentClient.swift`, `GuestAgentClient+HomeFiles.swift`, `ClipboardPixels.swift`; a checked tree's projections and comparison in `OSMatesDomain/AccessibilityRead.swift`, without recursion; the window list's, app list's and icon's checks in `OSMatesDomain/GuestWindowList.swift` | the guest's agent | worker | the machine | `agent-replies` |
| A launcher's request and an app window host's messages: window states, pointer and key events, pastes, actions, releases | `OSMatesSeamlessWire/WireCoding.swift` through `JSONDecoder` into fixed `Codable` types, sizes checked before decoding; `OSMatesLaunchers` for the request | a launcher whose code directory hash `osmatesd` recorded | `osmatesd`, worker | the request; the machine | none: the senders are launchers `osmatesd` wrote and pinned by hash, and the decoder is Foundation's over OSMates' own types, which the person's command line already reaches |
| The workspace stream and the patch made of it | `OSMatesDomain/WorkspaceStream.swift`, `GitPatch.swift` | the guest's agent | `osmatesd` | requests in flight | `workspace-stream` |
| A guest's SSH host keys | `OSMatesDomain/SSH.swift`, through `SSHAccess.readHostKeys` | the guest | `osmatesd` | requests in flight | `ssh-host-key` |
| A macOS disk's GPT and the plan to grow it | `OSMatesDomain/GUIDPartitionTable.swift` | the guest's disk | `osmatesd` | requests in flight | `gpt` |
| A Windows ISO's UDF volume: recognition sequence, anchor, volume descriptors, partition map, file set, file entries, allocation descriptors and file identifiers | `OSMatesDomain/UDFVolume.swift`, through `WindowsMedia.read` | the person, a handed file | `osmatesd --read-windows-media` | one inspection or creation | `udf` |
| A WIM's or ESD's header and its XML image list | `OSMatesDomain/WindowsImageFile.swift`, and `WindowsMediaReading`'s decoder in `osmatesd` | the person, a handed file | `osmatesd --read-windows-media`, then `osmatesd` | one inspection or creation | `wim-image-list` |
| A VMDK's descriptor, sparse extent header, grain directory and tables, compressed grains' markers and zlib headers, and delta chain | `OSMatesImages/VMDKDescriptor.swift`, `VMDKSparseExtent.swift`, `VMDKDisk.swift` | the person, another app's machine | `osmatesd --import-machine` | one import | `vmdk` |
| An expanding image's header and block table, and the DiskDescriptor.xml that chains them | `OSMatesImages/ExpandingImage.swift`, `DiskDescriptorXML.swift` | the person, another app's machine | `osmatesd --import-machine` | one import | `expanding-disk` |
| A qcow2 image: header, L1 and L2 tables, compressed clusters, snapshot table | `OSMatesImages/QCOW2Reader.swift`, through `ImageUnpacker` | downloads, handed images | `osmatesd --unpack-image` | one creation | `qcow2` |
| A tar's headers and GNU sparse maps | `OSMatesImages/TarReader.swift`, through `ImageUnpacker` | downloads, handed images | `osmatesd --unpack-image` | one creation | `tar` |
| The unpacker's reading of an xz stream, within ByteSource's limits | `OSMatesImages/ByteSource.swift`, `ImageUnpacker.swift` | downloads, handed images | `osmatesd --unpack-image` | one creation | `xz` |
| Vendors' OpenPGP signatures, detached and cleartext, against the pinned keys | `OSMatesImages/OpenPGP.swift` | downloads | `osmatesd` | the download | `openpgp` |
| An OCI registry's manifest and a template image's config: descriptors, annotations, paths, sizes, ranges and the template's settings ([ADR-0186](adr/0186-templates-through-oci-registries.md)) | `OSMatesDomain/MachineImage.swift` (`MachineImageLayout`), `OCIManifest.swift` | an OCI registry | `osmatesd` | the pull | `machine-image` |
| A cosign signature: a Sigstore bundle's DSSE envelope and its in-toto statement, and a referrer's manifest ([ADR-0197](adr/0197-organization-images-and-their-signatures.md)) | `OSMatesDomain/ImageSignature.swift` (`CosignSignature`), `OCIManifest.swift` | an OCI registry | `osmatesd` | the pull or the listing | `image-signature` |
| An OCI registry's challenges, token answers, error bodies, `Location`, `Link` and digest headers, tag lists and referrer indexes ([ADR-0186](adr/0186-templates-through-oci-registries.md), [ADR-0197](adr/0197-organization-images-and-their-signatures.md)) | `OSMatesImages/OCIRegistryClient.swift` | an OCI registry and its token server | `osmatesd` | the push, the pull or the listing | none: each body is read up to its limit (64 KiB, 1 MiB for a tag page, 4 MiB for an index) into Foundation's JSONDecoder or URL, a `Link` stays on the registry's origin, only a challenge from that origin is answered, the challenge scanner only drops characters it has read, and `OCIRegistryClientTests` and `OrganizationImagesTests` drive each against a registry in the test process |
| Checksum lists of downloads, and the digests the person or an MCP client gives | `OSMatesDomain/ImageChecksum.swift`, `GuestImage.swift` (`FileDigest.find`) | downloads, the person, an MCP client | `osmatesd`, `osmates`, `osmates mcp` | the download, or the command | `image-checksums` |
| User-data, gzip among it | `OSMatesDomain/GuestUserData.swift` | the person, an MCP client | `osmates`, `osmates mcp` | the command, or the session | `user-data` |
| An MCP client's lines: JSON-RPC requests and notifications, their ids and cancellations, tool calls and their arguments | `OSMatesMCP/StdioTransport.swift`, `JSONRPC.swift`, `MCPServer.swift`, `MachineTools.swift`, `GuestTools.swift`, `ScreenTools.swift`, `ElementTools.swift`, `AccessTools.swift` | an MCP client | `osmates mcp` | that agent's session; a line is read whole, at the client's own cost | `mcp-messages` |
| An MCP request over HTTP: Host, Origin, the bearer token, MCP's mirrored headers and their `=?base64?` names, the Mcp-Session-Id and the body against them, after NIOHTTP1's decoder | `OSMatesMCP/StreamableHTTPExchange.swift`, `OSMatesMCP/MCPEndpoint.swift` | a program of the person's user on loopback | `osmates-remoted` | the helper's sessions, which `osmatesd` keeps 2 minutes | `mcp-http` |
| A USB device's device descriptor, configuration descriptor set and strings: lengths, interfaces of every alternate setting, endpoints, interface associations | `OSMatesDomain/USBDescriptors.swift`, `HostUSBDevice.swift`, through `OSMatesAccessories/AccessoryAccessDevices.swift` | a device the person gave OSMates | worker, AccessoryAccess's queue | the machine | `usb-descriptors` |
| A browser's passkey at the tailnet name: WebAuthn's client data and authenticator data, a credential id, an SPKI key and a signature | `OSMatesDomain/WebAuthn.swift`, through `OSMatesRemote/PasskeySignIn.swift` and, for a confirmation, `OSMatesApplication/UseCases/DeviceAccess+Browsers.swift` | a browser in the person's tailnet | `osmates-remoted`; `osmatesd` for a confirmation | that sign-in; everything `osmatesd` runs | `webauthn` |
| What cloud clients send the authorization server: an authorization request's query, a token request's form and Basic header, an RFC 7591 registration, a client ID metadata document, redirect URIs and resource indicators | `OSMatesDomain/OAuth.swift`, through `OSMatesRemote/CloudEndpoint.swift` and `CloudAuthorizer.swift` | anyone on the internet, through the Funnel | `osmates-remoted` | the cloud clients' sessions | `oauth-forms` |
| A request to the remote API, from the first byte after TLS: the HTTP/1.1 head and body, the path and its parameters, the operation's rule for the caller, its JSON, and at `/mcp` the `OSMates-Agent` field | `OSMatesRemote/RemoteConnectionHandler.swift`, `RemoteAPI.swift`, `RemoteAgents.swift`, `AgentField.swift` of `OSMatesRemoteProtocol`, `RemoteCallMiddleware.swift`, `RemoteOperations.swift`, `ConfirmationSignature.swift` and `PublicKey.swift` of `OSMatesRemoteProtocol`, NIOHTTP1's decoder, Hummingbird's channel and router, `OSMatesRemoteAPI`'s generated code | a device whose key finished the handshake, in Debug builds | `osmates-remoted` | that connection | `remote-api-http` |
| A device's answer to a question: the JWE, the JWS in it, their headers and the claims; and a record's list of them, from the person's iCloud ([ADR-0273](adr/0273-questions-on-a-persons-devices.md)) | `OSMatesDomain/CompactJOSE.swift`, `RemoteQuestion.swift` and `QuestionLedger.swift`, through `OSMatesApplication/UseCases/DeviceAccess+Questions.swift` and `CloudQuestions.swift`, `OSMatesPlatform/CloudKitQuestions.swift` | a paired device, and through iCloud whoever has the person's Apple Account, in a release, which alone has the container | `osmatesd` | everything `osmatesd` runs | `remote-answer` |
| A request to the Funnel name's endpoint: Host, Origin, Content-Type and Content-Length, the path, a bearer token, the discovery documents' GETs, registrations, token requests and MCP, after NIOHTTP1's decoder | `OSMatesRemote/CloudEndpoint.swift`, `OSMatesMCP/MCPEndpoint.swift` | anyone on the internet, through the Funnel | `osmates-remoted` | the cloud clients' sessions | `cloud-http` |
| A request at the tailnet name: Host, Origin, the cookie, the path and its parameters, the JSON of passkeys, sign-ins, confirmations, push subscriptions, answers and a cloud client's authorization, and a screen's upgrade with its ticket, after NIOHTTP1's decoder ([ADR-0278](adr/0278-the-browsers-page-is-a-client-of-the-remote-api.md)) | `OSMatesRemote/BrowserListener.swift`, `BrowserGate.swift`, `BrowserFiles.swift`, `BrowserSessions.swift`, `PasskeySignIn.swift`, `CloudAuthorizer.swift`, `RemoteOperations+Browser.swift`, `RemoteCallMiddleware.swift`, Hummingbird's router, `OSMatesRemoteAPI`'s generated code | a computer in the person's tailnet | `osmates-remoted` | that browser's session | `tailnet-http` |
| The remote API's own formats: a pairing link from a QR code, the `OSMates-Agent` field, RFC 9421 confirmation signatures and their challenges, P-256 public keys as JSON Web Keys, and the signed and sealed tokens of questions and closings, as the app reads them ([ADR-0262](adr/0262-one-remote-api-from-an-openapi-document.md), [ADR-0274](adr/0274-questions-and-notifications-on-the-phone.md)) | `PairingLink.swift`, `AgentField.swift`, `ConfirmationSignature.swift`, `PublicKey.swift`, `Encoding.swift`, `SignedToken.swift`, `SealedToken.swift` and `QuestionTokens.swift` of `OSMatesRemoteProtocol`, in `Packages/OSMatesRemoteAPI` | a camera, another computer on the network or the person's VPN, whoever can write to the person's iCloud | the iPhone and iPad app and its notification extension | the app | none: `MutationTests` run seeded changes of each format. What `osmates-remoted` reads of them, signatures, keys and the agent's field, is in `remote-api-http` |
| The messages of a screen's socket: displays, codec records, frames, pointer images, sound, clipboard text, a view's request, input and marks ([ADR-0265](adr/0265-the-screens-messages-are-a-format-of-our-own.md)) | `HostMessage.swift`, `ViewerMessage.swift` and `MessageBytes.swift` of `OSMatesScreenWire`, in `Packages/OSMatesRemoteAPI`; `Browser/app/screen-wire.js` there for a page | a signed-in browser; a paired device, in Debug builds; for a viewer, its Mac, with a guest's pictures, text and sound in the messages | the worker | that view | `screen-messages` |
| A machine's SSH server and what its programs print, on the phone: SSH's packets, key exchange and channel messages, then the escape sequences ([ADR-0276](adr/0276-terminal-and-files-of-a-machine-on-the-phone.md)) | `OSMatesMobileTerminal/SSHShells.swift` over swift-nio-ssh, `OSMatesMobile/Terminal/ShellView.swift` over SwiftTerm | the guest | the iPhone and iPad app, in its sandbox | the app | none: both are libraries in Swift, and no code of OSMates reads the bytes. The guest can neither read nor set the clipboard, and a link opens only after a question |
| Another Mac's answers over its remote API: HTTP heads and bodies, the JSON of the document, server-sent events, and MCP at `/mcp` ([ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)) | Foundation's URLSession and JSONDecoder, the generated code of `OSMatesRemoteAPI`, swift-openapi-runtime's event reader | a paired Mac whose key is pinned | `osmates-remoted`, the app, `osmates` | that connection | none: Foundation's readers and swift-openapi-runtime's read into fixed types, and bodies are read up to a limit |
| The lines and frames between `osmates-remoted` and the app or `osmates`, which carry another Mac's answers ([ADR-0279](adr/0279-a-mac-is-a-client-of-another.md)) | `RelayMessages.swift`, `ScreenRelay.swift` and `AgentRelay.swift` of `OSMatesMacClient` | the other end of the socket, with what a paired Mac sent | `osmates-remoted`, the app, `osmates` | that connection | `relay-messages` |
| `osmates://` links: a cloud client's approval, a device's that asks to pair, the update's, the account's and a machine window's | `OSMatesDomain/CloudClients.swift`, `OSMatesPresentation/UpdateModel.swift`, `OSMatesPresentation/PairedDevicesModel.swift`, `OSMatesContracts/AccountLink.swift`, `OSMatesContracts/AppLink.swift`, through `LibraryView.open(_:)` | any local app | `OSMates.app` | its windows | `app-links` |
| The host's frames to the agent | `osmates-agent/src/protocol.rs` (`read_message`, `read_message_within`) | the host, or whatever holds the channel | the agent | its requests in flight | `agent_frame` |
| A program's DNS query on 127.79.83.53:53, over UDP or TCP: one question of the Internet class without compression, at most an OPT whose options fit it, within 4,096 bytes; the worker's frames on the DNS connection, each answer checked against the query it answers, its names pointing only back, within the size the query's transport takes, and the Mac's search domains as host names ([ADR-0015](adr/0015-linux-machines-from-cloud-images.md), amended) | `osmates-agent/src/dns_wire.rs`, `dns.rs` | any program in the guest; the host, or whatever holds the channel | the agent | the guest's names until the agent starts again | `agent_dns` |
| The worker's input events on the input connection: whole 8-byte events, each a key, a button, a wheel or an axis the agent's keyboard and tablet have, within their ranges, or `SYN_REPORT`; the connection's end lets go of what it pressed | `osmates-agent/src/input_wire.rs`, `input.rs` | the host, or whatever holds the channel | the agent | the machine's keyboard and pointer until the agent starts again | `agent_input` |
| What the desktop's own tools say of its outputs, read for display/layout and display/watch: `hyprctl -j monitors`, `kscreen-doctor -j`, the session helper's RandR and mutter reads, each output kept only on a port whose EDID in `/sys/class/drm` is OSMates' with its serial, within the bounds; display/arrange's and display/watch's params ([ADR-0226](adr/0226-displays-extend-one-desktop.md)) | `osmates-agent/src/display_wire.rs`, `display/layout.rs` | programs of the user at the screen | the agent, the session helper | the layout until the next read | `agent_display_layout` |
| The session helper's wire: frames, calls and their bytes, answers | `osmates-agent/src/helper_wire.rs` | the session helper, and the agent's answers to it | the agent, the helper | that session's requests | `agent_helper_wire` |
| The Windows login screen helper's request and answer: a focus read, the layout, a display mode ([ADR-0145](adr/0145-windows-login-waits-for-password-focus.md), [ADR-0190](adr/0190-display-modes-on-the-winlogon-desktop.md)) | `osmates-agent/src/logon_wire.rs` | the agent, and the helper's answer to it | the login screen's helper, the agent | that read or display change | `agent_helper_wire` |
| AT-SPI replies from the session's apps: references, roles, states, interface names, properties, texts, values, extents, action names ([ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)) | `osmates-agent/src/tree/atspi/replies.rs`, then `tree/atspi.rs`, `tree/atspi/source.rs` and `tree/walk.rs` | the session's apps | the Linux session helper, as the signed-in user | the read in flight | `agent_atspi_replies` |
| D-Bus message headers from the accessibility bus | zbus, in `osmates-agent/src/accessibility/linux.rs` | the bus daemon and the session's apps | the Linux session helper | the helper | none: a parser that runs as the account whose programs write its bytes; what it gives root crosses the helper's wire (`agent_helper_wire`) and the host's checks |
| Where a Wayland desktop shows its windows: Hyprland's `j/clients` and `j/monitors`, the KWin script's report, the answer of OSMates' GNOME Shell extension ([ADR-0146](adr/0146-linux-accessibility-through-user-session-helper.md)) | `osmates-agent/src/tree/atspi/places.rs`, through `accessibility/linux/places.rs` | the session's window manager or compositor, or another program of the user's in its place | the Linux session helper | the read in flight | none: a parser that runs as the account whose programs write its bytes; what it gives root crosses the helper's wire (`agent_helper_wire`) and the host's checks |
| A Wayland screen: the ScreenCast portal's answers, the PipeWire stream's format, buffers and damage, and the PipeWire helper's sizes, damage runs and pixels with their generations ([ADR-0246](adr/0246-wayland-screens-through-the-screencast-portal.md)) | `osmates-agent/src/capture/screencast.rs` (`Frames`), `capture/screencast/portal.rs`, `osmates-agent/linux/pipewire/osmates-agent-pipewire.c` | the desktop's portal and compositor, or another program of the user's in their place | the Linux session helper and `osmates-agent-pipewire`, as the signed-in user | the view | none: parsers that run as the account whose programs write their bytes; what they send crosses the capture connection and the worker's checks (`capture-frames`) |
| A workspace's gitignore rules and the paths they match | `osmates-agent/src/gitignore.rs`, through `workspace.rs` | guest users' files in the workspace | the agent's `workspace changes` | that diff | `agent_gitignore` |
| Clipboard bitmaps: a DIB's header, masks, color table and the rows GDI reads | `osmates-agent/src/clipboard_formats.rs`, through `clipboard/windows.rs` | guest programs, through the clipboard | the Windows session helper | that read | `agent_dib` |
| A VMX file and a config.plist beside a disk, an Apple backend's boot system, MacPlatform and drives, the VM.bundle layout, other disks, saved states and layers beside a disk, the folder's layout and state, and the survey's line | `OSMatesImages/VMXFile.swift`, `MachinePlist.swift`, `MachineImportSurvey.swift`, and `MachineImportReader`'s decoder in `osmatesd` | the person, another app's machine | `osmatesd --import-machine`, then `osmatesd` | one import | `machine-bundle` |
| A Windows machine's variable store headers: the firmware volume, its block map, the store's and the fault-tolerant working block's | `OSMatesDomain/FirmwareVariableStore.swift` (`layout`) | the guest, through the firmware's variables | `osmatesd` | one firmware update | `variable-store-layout` |
| A disk's GPT or MBR, FAT12, 16 and 32 directories and cluster chains, the arm64 loader's PE header and file, FAT long names, Windows Boot Manager and BitLocker sectors; at a Linux machine's cold start, its own disk's tables and an ESP's root, `\EFI` and folders of `\EFI` | `OSMatesDomain/EFIBootCheck.swift` (`check`, `loader`, `windowsBoot`, `holdsLoader`) | downloads, handed images, another app's machine, the guest's disk | `osmatesd --unpack-image`, `--import-machine`, `osmatesd` | one creation or import, or `osmatesd`'s requests in flight | `efi-boot-check` |
| The arm64 loader's Authenticode signatures: its PE headers, sections and certificate table, WIN_CERTIFICATE entries, PKCS#7 signed data in DER, `SpcIndirectDataContent`, signers' attributes and certificates, checked against the db of Virtualization.framework's default keys and dbx | `OSMatesImages/Authenticode.swift` on swift-asn1's DER parser, swift-certificates' certificate parsing and chain signatures, Security's check of a signer's signature | downloads, handed images | `osmatesd --unpack-image` | one creation | `authenticode` |
| A Linux machine's EFI variable store, when its Secure Boot is set | Virtualization.framework's `VZEFIVariableStore`, from `OSMatesVirtualization/SecureBootStore.swift` | the guest, through the firmware's runtime variables | worker | that machine's start | none: Apple's code |
| An imported boot disk's system, in the import's order: Windows Boot Manager, a macOS GPT with Apple_APFS_ISC and Apple_APFS, then the arm64 removable loader | `OSMatesDomain/ImportBootCheck.swift`, `MacOSBootCheck.swift` over `GUIDPartitionTable` | another app's machine | `osmatesd --import-machine` | one import | `efi-boot-check` |
| A recording's casts as the Output pane's text: escape and control sequences, carriage returns, backspaces and tabs | `OSMatesDomain/AsciicastText.swift`, through `RecordingFileReader` | the guest, through the recorded output | `OSMates.app` | its windows | `cast-text` |
| A recorded program's output into a cast: its control strings left out but titles, its UTF-8 across chunks, the cut | `OSMatesDomain/Asciicast.swift` (`AsciicastWriter`), from `SessionRecorder` | the guest's programs | `osmatesd` | requests in flight | `cast-writer` |
| A matrix's program output into its JUnit report: the last MiB of each stream as UTF-8, characters XML 1.0 has no place for as U+FFFD, markup escaped, attributes one line ([ADR-0185](adr/0185-test-matrix-with-junit-reports.md)) | `OSMatesDomain/JUnitReport.swift`, `TestMatrixRun.swift` (`KeptOutput`), from `OSMatesApplication/UseCases/TestMatrix.swift` | the guest's programs, through their run jobs | `osmates` | that command | none: Foundation's `XMLDocument` writes the escaping; `JUnitReportTests` validates the reports against the JUnit schema and reads the output back as text |
| A machine's egress log lines into its recording: whole lines from an offset, across the log's rotations, each read as a record of that machine and written again with the guest's strings capped ([ADR-0101](adr/0101-recording-and-exporting-agent-sessions.md) point 17) | `OSMatesStorage/FileEgressLog.swift` (`read`, plain files only), `OSMatesDomain/EgressLogCopy.swift`, from `SessionRecorder` | the worker's log of what the guest's traffic named, which a process of the person's user can change | `osmatesd` | requests in flight | none: `JSONDecoder` of `EgressRecord` within the recording's 64 MiB; `FileEgressLogTests` and `EgressLogCopyTests` cover the reads and the caps |
| A recording's index lines and the files they name, into the trajectory and the export | `OSMatesApplication/UseCases/RecordingTrajectory.swift`, `RecordingFileReader.swift`, `OSMatesDomain/SessionRecording.swift` (`RecordingFiles.isOwn`), `Trajectory.swift` | osmatesd's index, which a process of the person's user can change | `OSMates.app`, `osmates` | its windows, or the command | `recording-index` |
| The close of a recording left open: its index's last lines and the cast or video they name | `OSMatesApplication/UseCases/SessionRecorder.swift` (`closeLeftOpen`), `OSMatesStorage/FileRecordingStore.swift` (plain files only) | osmatesd's index, which a process of the person's user can change | `osmatesd` at its start | osmatesd's start | none: no target runs osmatesd's close; `SessionRecorderTests` and `FileRecordingStoreTests` cover its names and the store's plain-file reads |
| The newest lines of a console and of the logs diagnostics collect, cut within a limit and escaped | `OSMatesDomain/Diagnostics.swift` (`DiagnosticsText`), `OSMatesPlatform/ProcessLog.swift` | the guest's console, the worker's and the system's logs | `OSMates.app`, `osmates` | the collection | `diagnostics-text` |
| Image markers in diagnostics' text: base64 and data URLs of images, replaced line by line | `OSMatesDomain/ImageMarkers.swift`, `DiagnosticsArchive.swift` | the guest's console, logs | `OSMates.app`, `osmates` | the collection | `diagnostics-text` |
| Redaction of secrets and personal details in diagnostics' text | `OSMatesDomain/Redaction.swift` | the guest's console, logs | `OSMates.app`, `osmates` | the collection | `diagnostics-text` |
| A recording's screens | ImageIO held to PNG at the index's size, from `OSMatesPlatform/PNGScreen.swift`, after the SHA-256 the index gives | the guest's display, as osmatesd wrote it | `OSMates.app` | its windows | none: Apple's code, held to PNG by `kCGImageSourceAllowableTypes` |
| A recording's accessibility trees | `JSONDecoder` of `AccessibilityTree`, after the SHA-256 the index gives, held to a capture's shape and outlined without recursion, every string escaped | the guest's agent, as osmatesd wrote it | `OSMates.app` | its windows | none: Apple's code |
| A recording's videos | AVFoundation, from the Video pane of `Packages/OSMatesKit/Sources/OSMatesInterface/Agents/StepPane.swift`, after the SHA-256 the video's end gives | the guest's display, as osmatesd encoded it | `OSMates.app` | its windows | none: Apple's code |
| A recording's pictures and videos on an iPhone or iPad | ImageIO and AVFoundation, from `OSMatesMobile/Recordings/`, over the pinned connection, after the SHA-256 on the Mac | the guest's display, as osmatesd wrote it | the iPhone and iPad app | its windows | none: Apple's code |
| Crash reports into crash summaries and usage counts | `OSMatesDomain/IPSReport.swift`, `CrashSummary.swift` | any process of the person, through `~/Library/Logs/DiagnosticReports` | `OSMates.app` | its windows | `crash-summary` |
| Reports waiting in the outbox | `OSMatesReports/FileReportOutbox.swift`, then `ReportEnvelope.decode` | processes of the person | `OSMates.app` | the round | none: `JSONDecoder` into `ReportEnvelope`, then its check, and the file must be what the encoder writes of it |
| The last report to a team ([ADR-0239](adr/0239-macs-report-to-their-team.md)) | `OSMatesPlatform/FileTeamMacReportStore.swift`, then `TeamMacReport.decode` | processes of the person | `osmatesd` | that report, made again at the next round | none: `JSONDecoder` into `TeamMacReport` after a 256 KiB cap, then its check, and the file must be what the encoder writes of it |
| The reports endpoint's discovery answer | `OSMatesReports/URLSessionReportTransport.swift` | osmates.com | `OSMates.app` | the round | none: `JSONDecoder` of a 3-field struct after a 4 KiB cap |
| An account sign-in's callback address: exactly the flow's redirect, no user, port or fragment, each name once, its `state` and `iss`, and one `code` or `error` ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)) | the private package's `BrowserSignIn.swift`, from `OSMatesPlatform/SystemWebAuthentication.swift` | the account's page, through the person's browser | `osmatesd` | that sign-in | none: the private package's `browser-callback` target fuzzes it, with its corpus in that package |
| The account's entitlements: a compact JWS of at most 16 KiB, its header, claims and Ed25519 signature, against the keys the build carries ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)) | the private package's `Entitlements.swift`, `KeySet.swift`, `EntitlementCache.swift` | `api.osmates.com`, and the cache `osmatesd` wrote | `osmatesd` | that check; the cache's last word holds | none: the private package's `entitlement-jws` target fuzzes it, with the service's vectors as its seeds |
| An activation file: at most 16 KiB, white space around one token, then the entitlement's checks and `offline` ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)) | the private package's `Offline.swift`, after `OSMatesApplication/AccountFile+Contents.swift` reads it | the person, a file made on the TablePro Account | `osmatesd` | that import | none: the private package's `activation-file` target fuzzes it, with its corpus in that package |
| The account service's RFC 8414 and RFC 9728 metadata, token, revocation and device authorization answers ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md), [ADR-0239](adr/0239-macs-report-to-their-team.md)) | the private package's `AccountEndpoints.swift`, `TeamReports.swift`, `Tokens.swift`, `DeviceSignIn.swift` | `account.tablepro.app`, `api.osmates.com` | `osmatesd` | that request | none: `JSONDecoder` of small structs after a 64 KiB cap and a check for one JSON object without duplicate names, no redirect |
| The account hosts' `DPoP-Nonce` and `WWW-Authenticate` headers: a nonce of RFC 9449's characters, at most 1 KiB, and the `error` of each `DPoP` challenge, token68 credentials stepped over ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md)) | the private package's `DPoP.swift` (`DPoPNonces.isNonce`, `DPoPChallenge`) | `account.tablepro.app`, `api.osmates.com` | `osmatesd` | that request | none: the private package's `dpop-challenge` target fuzzes it, with its corpus in that package |
| The account service's `/v2` answers: the device, its entitlement, the account and its Macs, and the Mac's standing with its team ([ADR-0212](adr/0212-account-sign-in-and-entitlements.md), [ADR-0239](adr/0239-macs-report-to-their-team.md)) | the client swift-openapi-generator made in the private package, on swift-openapi-runtime and swift-openapi-urlsession, and `TeamReports.swift` for a report's answer | `api.osmates.com` | `osmatesd` | that refresh | none: generated `Codable` decoding, and a report's two members, after a 64 KiB cap, no redirect; the entitlement inside goes to its own row |
| Marks, escapes and bounds on the guest's text in MCP results: payload blocks and their pages, inline marks, listings, `HostText`, the JSON form | `OSMatesDomain/GuestMarkup.swift`, `GuestText.swift`, `HostText.swift`, `OSMatesMCP/GuestData.swift` | the guest | `osmates mcp` | the agent's session | `guest-data` |
| TPM CRB registers and command buffer | `OSMatesHypervisor/TPMCommandResponseBuffer.swift`, `TPMInterrupt.swift` | the guest | worker, vCPU and the TPM's queue | the machine | `tpm-crb` |
| Virtualization.framework's devices | Apple's | the guest | `com.apple.Virtualization.VirtualMachine` | the machine | none: Apple's code |
| The interrupt controller | Hypervisor.framework's GIC, in the kernel | the guest | macOS | the machine | none: Apple's code |
| PSCI calls, trapped system registers, data abort syndromes | `OSMatesHypervisor/VirtualCPU.swift` | the guest | worker, vCPU | the machine | none: a fixed decode that needs a vCPU; a translation fault in the GPU's host-visible region, or in BAR 2's last place while it does not decode, goes to its scratch page, and anything else fails the machine, after a line with the region's state when it lies in BAR 2's place |
| An MCP client's clipboard image | ImageIO, from `OSMatesGuestAgent/ClipboardPixels.swift` | an MCP client | worker | the machine | none: Apple's code, held to PNG by `kCGImageSourceAllowableTypes` |
| xz, gzip and zlib streams | Compression's LZMA and zlib | downloads, handed images, user-data, a VMDK's compressed grains | unpacker, the import's child, `osmates mcp` | one creation, or the session | none: Apple's code |
| A DiskDescriptor.xml | Foundation's `XMLParser`, on UTF-8 only, without external entities, after a DOCTYPE was refused and stopping at any declaration | another app's machine | `osmatesd --import-machine` | one import | none: Apple's code |
| A config.plist | Foundation's `PropertyListSerialization`, at most 1 MiB | another app's machine | `osmatesd --import-machine` | one import | none: Apple's code |
| A macOS machine's hardware model and machine identifier | Virtualization.framework's `VZMacHardwareModel(dataRepresentation:)` and `VZMacMachineIdentifier(dataRepresentation:)`, at most 64 KiB and 4 KiB, behind a check the `machine-bundle` target stubs | another app's machine | `osmatesd --import-machine` | one import | none: Apple's code |
| An ASIF disk | `diskutil image create from`, on a copy in the staging bundle, its standard input empty | another app's machine | `osmatesd --import-machine` | one import | none: Apple's code |
| A machine's own RAW disk, exported as RAW or qcow2 | `OSMatesImages/DiskExport.swift`, `QCOW2Writer.swift`, `SparseFileWriter.swift` | OSMates' library | `osmatesd` | one export | none: no parser; `QCOW2Writer`'s output is read back by `QCOW2Reader`, whose `qcow2` target fuzzes it, and checked by `qemu-img check` on the host |
| Folder pulls, clipboard files and drags | `/usr/bin/tar`, from `OSMatesPlatform/HostFilesFromGuest.swift` | the guest | `bsdtar`, a child of `osmatesd` or the worker | the pull | none: Apple's code |
| SSH sessions | `/usr/bin/ssh` | the guest's sshd | `ssh` | the person's session | none: Apple's code |
| ASIF images and ISOs | `diskutil`, `hdiutil` | the person, downloads | their own processes | that image | none: Apple's code |
| The restore image catalog | Virtualization.framework | Apple's servers | `osmatesd --latest-restore-image` | one lookup | none: Apple's code |
| A macOS machine's hardware model | Virtualization.framework's `VZMacHardwareModel(dataRepresentation:)`, from `OSMatesImages/RestoreImages.swift` and `OSMatesVirtualization/VirtualMachineConfigurationBuilder.swift` | the machine's bundle | `osmatesd`, worker | the start | none: Apple's code, which `osmatesd` hands at most 64 KiB of a regular file read without following a link ([ADR-0132](adr/0132-macos-hardware-compatibility-and-icloud-identity.md)) |
| Update feed and archives | Sparkle | downloads.osmates.com's 302 to the appcast on GitHub Pages, the public appcast of both channels, and the files of the GitHub releases it names ([ADR-0230](adr/0230-releases-built-and-hosted-on-github.md)) | `OSMates.app` and Sparkle's installer | the update | none: bytes authenticated before they are read; Sparkle checks the feed's and the archive's EdDSA signatures first ([ADR-0083](adr/0083-notarized-releases-and-sparkle-updates.md)) |
| Requests to `osmatesd` | `OSMatesXPC/MessageEnvelope.swift` | OSMates' signed programs | `osmatesd` | requests in flight | none: a peer that is OSMates' own program, held to its signature; an agent's values reach validation through MCP |
| Programs' requests to `osmates-agent host`: both lengths from the header before a 16 KiB frame is read, then the request and its names ([ADR-0131](adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)) | `osmates-agent/src/host_request.rs` (`parse_request`), `protocol.rs` (`read_message_within`) | programs in the guest | the agent | that request | `agent_host_request` |
| `archive extract` in the agent | `osmates-agent/src/archive.rs` | the host's tar | the agent | the push | none: a peer that is OSMates' own program; the agent trusts the host's tar as it trusts its requests |
| Debian's firmware package | `OSMatesImages/DebianArchive.swift` | a download | `osmatesd` | the creation | none: bytes authenticated before they are read; its SHA-256 matches the signed index first |
| Debian's InRelease and Packages | `OSMatesImages/DebianArchive.swift`, through `ImageCache` | a download | `osmatesd` | the creation | none: bytes authenticated before they are read; InRelease after its signature, Packages after the SHA-256 InRelease gives |
| The person's agent's lines: ACP's JSON-RPC responses, requests and notifications, session updates, tool calls with their content and diffs, permission questions | `OSMatesACP/ACPConnection.swift`, `ACPMessages.swift`, `OSMatesMCP/JSONRPC.swift`, `OSMatesDomain/LocalAgentSession.swift` | the person's own agent | app | the app's windows | `acp-messages` |
| Port forwards, tunnels, process output and file reads | `OSMatesMCP/GuestTools.swift`, the worker's tunnels | the guest | worker, `osmatesd` | nothing: they are not parsed | none: bytes passed on unread |
| TPM state files and a snapshot's volatile TPM state | `OSMatesTPM/TPM.swift`, `OSMatesDomain/TPMStateFile.swift` | the machine's bundle | worker | the machine's start | none: a format only libtpms writes, the guest choosing values inside it, not its layout; each file is opened with `AES.GCM` under the machine's `tpmKey`, its header and the machine's identifier as associated data, before libtpms reads it ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 16) |
| A machine's key protector, `key-protector.json`: a JWS over a JWE, with HPKE recipients ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 16) | `OSMatesDomain/KeyProtector.swift`, `JOSE.swift`, `JWS.swift`, `JWE.swift` | the machine's bundle | `osmatesd` | that machine's start, clone or `vm authorize` | none: at most 1 MiB, duplicate names refused; its signature is checked against a key this Mac trusts before its JWE is read, except by `vm authorize --recovery-key`, whose Mac that signed it may be gone: it takes any signer, opens the JWE with the recovery key and keeps the keys only when they open the machine's state |
| A roaming store's S3 answers: error bodies, list pages, `ETag` and status codes ([ADR-0260](adr/0260-one-machine-on-several-macs.md) points 2 to 4) | `OSMatesImages/S3Client.swift`, `S3XML.swift`, `S3Answers.swift`, `S3RoamingStore.swift` | an S3-compatible store | `osmatesd` | one roaming request | none: each body is read up to its limit (64 KiB for an error, 8 MiB for a list page) into XMLParser with external entities off, a key outside the store's prefix is refused, redirects are never followed, and `S3ClientTests`, `S3XMLTests` and `RoamingTests` drive each against `FakeS3` in the test process |
| A store's `store.json` ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 6) | `OSMatesDomain/RoamingStore.swift` (`RoamingStoreFile`) | an S3-compatible store | `osmatesd` | one roaming request | none: at most 1 MiB, through Foundation's JSON into fixed types, duplicate names and unknown `crit` refused; its ID is 32 hexadecimal digits |
| A store's roster, `rosters/<n>.json`: a JWS in its general serialization with its names' JWE ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 7) | `OSMatesDomain/Roster.swift`, `JWS.swift`, `JWE.swift`, `JOSE.swift` | an S3-compatible store | `osmatesd` | one roaming request | none: at most 1 MiB, through Foundation's JSON into fixed types, duplicate names and unknown `crit` refused; it counts only once it chains to roster 1, which this Mac pinned, with every signature the roster before it asks for; the names are opened only then. One that fails is read again leniently for its format, store, number, previous digest and an ES256 signature by the roster before, which alone keep it as a newer build's |
| A request to join a store, `requests/<device>.json`: a JWS signed by the key it carries, with its sealed name ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 7) | `OSMatesDomain/RoamingJoinRequest.swift`, `JWS.swift`, `JWE.swift` | an S3-compatible store | `osmatesd` | one roaming request | none: at most 1 MiB, through Foundation's JSON into fixed types, duplicate names and unknown `crit` refused; it is signed by the key it carries, names its store and the device ID of its object's name, and a Mac of the roster shows its fingerprint, over its keys and device ID, and approves it only while it shows the one the person confirmed |
| A store's key protector, `machines/<roamingID>/keys/<epoch>.json`: a JWS over a JWE, with HPKE recipients ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 15) | `OSMatesDomain/RoamingKeyProtector.swift`, `JWS.swift`, `JWE.swift` | an S3-compatible store | `osmatesd` | one roaming request | none: at most 1 MiB, through Foundation's JSON into fixed types, duplicate names and unknown `crit` refused; its signer must be a Mac of the roster it names, or the store's recovery key, and its JWE header must name its own machine and epoch. One that fails is read again leniently for its format, place and an ES256 signature by the newest roster, which alone keep it as a newer build's |
| A machine's pointer, `machines/<roamingID>/pointer.json`: a JWS ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 6) | `OSMatesDomain/RoamingPointer.swift`, `JWS.swift`, `JOSE.swift` | an S3-compatible store | `osmatesd` | one roaming request | none: at most 1 MiB, through Foundation's JSON into fixed types, duplicate names and unknown `crit` refused; its signer must be a Mac of the newest roster, the Mac it names when it names one, or a removed Mac whose removal records the pointer's sequence and digest, and it must name its own machine |
| A machine's manifest, `machines/<roamingID>/manifests/<digest>`: a JWE with the epoch's manifest key over a JWS ([ADR-0260](adr/0260-one-machine-on-several-macs.md) points 13 and 14) | `OSMatesDomain/RoamingManifest.swift`, `JWE.swift`, `JWS.swift`, `JOSE.swift` | an S3-compatible store | `osmatesd` | one roaming request | none: at most 64 MiB and of the SHA-256 that names it, through Foundation's JSON into fixed types; opened with the epoch's key, its signer a Mac of the roster, its payload naming the header's machine and epoch, a chunk size a power of two from 64 KiB to 4 MiB, chunks that cover each disk's size, a machine's disk and file names only, each once |
| A machine's chunks and small files, `machines/<roamingID>/chunks/` and `files/`: `AES.GCM`, then LZ4's raw blocks ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 14) | `OSMatesDomain/SealedObject.swift`, Compression's `COMPRESSION_LZ4_RAW` | an S3-compatible store, or osmatesd's caches for a chunk a prefetch kept (point 8) | `osmatesd` | one move here | none: opened with the epoch's key before Compression reads it, its associated data the machine, the chunk's ID or the file's digest and name; decompressed into a buffer one byte larger than a chunk's size or 64 MiB, and a chunk must have the size its place in the disk asks for |
| A moved machine's settings, its small file `config.json` ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 8) | `OSMatesDomain/MachineConfiguration.swift` (`MachineConfigurationMigration`) | an S3-compatible store | `osmatesd` | one move here | none: through Foundation's JSON into fixed types after the object above opened, then `validate()` as a pulled template's; it must have the bundle's identifier, and this Mac's own settings replace what `forImage()` leaves out |
| A roaming machine's marks of the chunks its run changed, `roaming/changes.json` ([ADR-0260](adr/0260-one-machine-on-several-macs.md) point 18) | `OSMatesDomain/DiskChanges.swift`, `OSMatesStorage/FileDiskChangeFiles.swift` | the machine's worker, at a clean stop; any program of the person's user, the worker among them, which has no App Sandbox, can write any machine's | `osmatesd` | that machine's next checkpoint | none: a format only OSMates writes; at most 64 MiB of a plain file not reached through a link, through Foundation's JSON into fixed types, its format, chunk size, disk names, counts of marks and stamps checked. A forged file, with stamps its writer read, leaves chunks of that machine's checkpoints as the last one had them until the next comparison finds them and sends them as read. Its writer can already write that machine's disks, so it gains nothing |
| A snapshot's saved device state | `OSMatesHypervisor/DeviceState.swift` and each device's `restore` | the machine's bundle | worker | the restore | none: a format only OSMates writes, the guest choosing values inside it, not its layout; each device checks every value on restore |
| An audit export read back: its header, the trail's lines, its end ([ADR-0196](adr/0196-audit-export-for-organizations.md)) | `OSMatesDomain/AuditExportReading.swift`, `AuditChainCheck.swift`, `AuditLine.swift` | whoever can write the folder the export is kept in | `osmates audit verify --against` | that check | `audit-export` |

## Not yet fuzzed

These input surfaces have no fuzz target. The list includes features not yet implemented.

- **Installer ISOs**: autoinstall, kickstart and preseed data.
- **Linux clipboard data**: X11 and Wayland clipboard data in the agent.
- **Remote API formats**: pairing links in `OSMatesRemoteProtocol`, which no program of the Mac reads.

## Residual risks

- In the apps-only view a guest draws its windows' pixels anywhere on one Mac screen below the menu bar, without OSMates'
  frame, in windows macOS names after the guest's apps. It can draw something that looks like a Mac dialog and take
  what the person types into it. The menu bar names the guest app, its Dock icon carries OSMates' corner, and its
  windows stay at the normal level, under any app's panel or alert
  ([ADR-0249](adr/0249-windows-apps-in-mac-windows.md)).
- Launchers are signed ad hoc on the person's Mac and listed by Spotlight and the Apps view under the guest app's name,
  which can be the name of a Mac app. Their icon's OSMates corner and their folder under `~/Applications/OSMates` tell
  them apart; osmatesd caps them at 256 a machine.
- An agent's session can name a machine to mislead the person or another session, such as "Your Mac". The name is one
  visible line, the trail records who set it, and commands that grant access name machines by identifier
  ([ADR-0235](adr/0235-machine-names-and-host-names.md)).
- A Linux account's password reaches the guest as a SHA-512-crypt hash at 500,000 rounds, and OSMates keeps the
  password nowhere. The hash is in the creation's staging bundle (0600) and in the setup media until the guest has
  taken it: a server's first seed keeps it until its guest agent first answers. Any process of the person's user reads
  it there, as it reads the person's user-data ([ADR-0215](adr/0215-linux-account-passwords.md)).
- The worker runs without App Sandbox. A memory fault in a device model, in the parsing of the agent's replies or in
  ImageIO runs as the person, with the hypervisor entitlement. This is the main residual risk.
- virglrenderer, libepoxy and ANGLE are C and C++ in the worker, and read what an accelerated Linux guest sends: its
  command streams, shaders and transfers. Upstream fuzzes them (virglrenderer in its tree, ANGLE in Chromium's
  ClusterFuzz), not as OSMates builds them, and OSMates' target stops at the device: it does not run them. Contexts
  have robust buffer access and robust resource initialization, so a guest's shaders read no memory past its buffers
  and its new resources show nothing the Mac's GPU held before. vrend counts the GL contexts, objects and shader text
  each context's streams make it hold, and fails a context whose stream would pass its half of the guest's limits or
  the guest's total, or declare a shader longer than Mesa writes, 16 MiB of text or 2^24 tokens; those limits are a
  commit on OSMates' fork of virglrenderer
  ([ADR-0261](adr/0261-fork-changes-stay-in-forks.md)). vrend maps the shared memory of a blob the guest gives a
  format with `PIPE_RESOURCE_SET_TYPE`, a Venus blob or a Direct3D context's shared texture, when its one linear plane,
  checked to lie inside the blob, has an offset and stride Metal takes, and Metal reads and writes the plane in place
  (ADR-0193 point 11): memory of that guest's own blob, mapped rounded up to whole pages of the
  Mac's. In a Debug build's run of a developer's own Windows 3D driver alone, the fork's shared images give vrend more
  of the guest's memory (ADR-0193 point 11): it reads and writes such a plane Metal cannot take through a buffer of
  its own at each copy or blit (the Windows amendment), and it keeps the guest's shareable textures in shared memory
  of their own, which Metal draws in place and the render server maps when the guest attaches the texture to a Venus
  context: memory of that guest's own surfaces, of the size vrend made, which Venus imports no larger than the file
  is. Any other run does neither, as before.
- Venus' render server runs a guest's Vulkan commands through virglrenderer's decoder and KosmicKrisp's shader
  compiler, C and C++ that read what the guest sends, in processes of their own in App Sandbox. The virglrenderer fork
  checks the counts, indices, offsets, sizes and subresources of the guest's commands against the objects and limits
  they name before the driver sees them, up to `7b54d99a`, and a command that doesn't fit ends its context. A guest
  that drives a fault there into code execution has what the sandbox leaves: the login keychain's file, encrypted as it
  is, securityd, windows on the screen, the pasteboard, opening a URL or an app, the GPU's driver and Metal's compiler
  service, an end to its machine's other contexts, and the container of its machine's slot
  ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)). Each machine's server runs in a slot of its own, which
  `osmatesd` empties before another machine uses it and after a revert or a delete, and which holds 4 GiB at most. Venus
  gives a program back only a pipeline cache it signed with the slot's key
  ([ADR-0255](adr/0255-render-server-slots-and-limits.md)). The memory of a guest's Vulkan and Direct3D programs is
  bounded for all of them together, by what the guest and macOS leave of the Mac's or half of it, so one program can
  have another ended.
- KosmicKrisp, in the same processes, is built from OSMates' Mesa fork, with the transform feedback commits of Mesa's
  open merge request !44928, not yet taken upstream. They handle the guest's transform feedback buffers, counters and
  byte count draws. The fork also carries OSMates' own polygon mode commits. They rewrite the
  geometry stage of every guest pipeline with `VK_POLYGON_MODE_POINT`, adding a passthrough geometry shader where the
  guest has none, and read its cull, depth bias and viewport state through new root table fields. The fork also carries
  OSMates' texel buffer offset commits. A guest texel buffer view's Metal texture starts at the
  16-byte boundary below the view, in the guest's own memory, and every texel buffer access in the guest's shaders adds
  the skipped texels from a new descriptor field with a saturating add, so a negative coordinate stays out of bounds.
  The fork also carries OSMates' sparse resource and min/max commits. A guest's sparse binds have
  the context's Metal command queue map 64 KB tiles of a heap into the guest's sparse buffers and images. A bind's heap
  is that of memory the same context allocated; memory the driver imported, as the guest's host-visible and exported
  memory is in the render server, binds as unbound. Metal leaves staying inside a resource and its heap to the caller,
  so the driver drops a bind that does not start on a tile, reaches past its buffer's or image's memory or past its own
  memory, or names a layer or level the image lacks; a probe with such binds finds them dropped and Metal's validation
  layer silent. Each mapped tile holds a reference on its memory, so memory the guest frees stays allocated, and
  resident, until its last tile unmaps or its resource goes; a freed heap is released only after the unmaps are queued.
  A 3D image's tail takes as many heap tiles as its levels take in a heap with GPU-optimized contents, which is what
  probes found Metal to use, and maps from the guest's memory only when bound whole to that many consecutive tiles of
  it; bound in pieces, it maps from a heap the driver makes for the image. Unbound tiles read as zero, and a write to
  one is dropped; Metal keeps it in its caches until a resource alias barrier, so the tier 2 commit has the guest's
  shaders check a shadow or mirror the driver maps to a heap of ones before each store, atomic and framebuffer read of
  a sparse resource. A sparse buffer's device address carries the distance to its mirror in bits 43 to 47; a guest that
  sets those bits in an address of its own makes a store read one word at that distance first, which a guest's shader
  can already do through any device address, so the tag gives it no reach it lacked. A min or max sample reads the
  texels of its footprint through two more samplers the driver makes from the guest's, nearest and with its address
  modes and borders. Its linear color attachment and fcanonicalize commits let a guest render into
  a linear 2D image and flush denormals where its shader's float controls ask. Its bounds commits hold query slots, clears, sampler planes, mip levels, pipeline stages, imported host memory, descriptor
  writes and host image copies to the driver's own tables and limits, and refuse or drop what the driver does not
  support. Three open merge requests of others size geometry and tessellation buffers in 64 bits (!47023), keep the
  shift of a shader's address offset in 32 bits (!46565) and mask the shifts of 8 and 16-bit integers by their width
  (!47560). The fork fails a guest's shader that carries inline assembly, which only a driver's own OpenCL C needs.
  `ThirdParty/mesa/README.md` lists each commit. OSMates builds none of these commits for fuzzing
  ([ADR-0261](adr/0261-fork-changes-stay-in-forks.md)).
- For a Windows guest with 3D, which every Windows machine on the engine has unless the person turns it off, the render
  server also runs the guest's Direct3D calls, in a process for each Direct3D context, under the terms of Venus' above:
  the Direct3D renderer of OSMates' virglrenderer fork decodes them with a decoder generated from the protocol of the
  signed Windows 3D package's user-mode driver, and DXMT replays them on Metal and compiles their DXBC and DXIL shaders
  for it, C and C++ that OSMates builds none of for fuzzing. A context's rings decode at once, each on a thread of its
  own, into one DXMT device.
  - The renderer's checks around the decoder (the fork's commits up to `04e60e56`): an object is called only through an
    interface it answers to, with objects of its own device, by rings that take the same locks for a command list, its
    allocator and a Direct3D 11 context, and it lasts until the commands that looked it up end. An update's payload and
    box are held to the subresource. A map goes only through the renderer's own map command, through a context of the
    resource's device, copies no more than the backend mapped, and ends with its resource. Shared memory stays while a
    stream, a poll or a shared handle uses it. An event must be one the context registered, a command waits for other
    rings' objects for at most a second in all, and a ring that stops ends its waits.
  - DXMT's checks (the fork's commits up to `beacd87`): a CPU descriptor handle is a number the device gives out, the
    slot of a live heap, that heap's generation, an index and a type, looked up in the device's table at each use.
    Indexes, counts, offsets, boxes, formats, enums, sample counts and blobs are checked against the object they
    address, in 64 bits, and a call that fails is refused or left out and logged. A command list holds what it records
    until its allocator is reset, an allocator records at most 256 MB between resets, and memory Metal doesn't give is
    `E_OUTOFMEMORY`. A call DXMT has nothing for is left out and counted.
  - Shader programs: DXBC is read only inside its chunk, with the registers, thread counts and control flow it declares
    checked, and held to 65,536 instructions. DXIL is read as bitcode alone, must pass LLVM's verifier and use only the
    types and operations DXC declares, and the converted program passes the verifier again before DXMT links its own
    code into it. The bitcode reader and the verifier are LLVM's C++. What the conversion of a program takes in memory
    counts toward the machine's limit ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)), which is what bounds
    it. Metal's compiler service compiles the result; a program can crash it, the service restarts and DXMT fails that
    pipeline.
  - What stays the guest's: GPU descriptor handles, root descriptors, indirect arguments and the addresses a query
    resolve or an immediate write names are the GPU's own addresses, and placed buffers are guest memory the GPU reads
    and writes while the guest can change them, as a Direct3D 12 program's upload and readback heaps are. A table
    view's loads, stores and atomics stop at the view's length, which never runs past its buffer, and a table CBV's
    reads at its size. A root descriptor has no length, as Direct3D 12 leaves it, nor has a Direct3D 11 constant
    buffer, which DXMT binds without its size, so a program's access through one reaches whatever GPU memory of the
    context's process lies at that address, other placed resources and DXMT's own allocations included.
  - DXMT's Direct3D 12 is upstream's unreleased code, and every such guest reaches it, Direct3D 9 through it too. Every
    build carries DXMT, built from OSMates' fork with LLVM 15's libraries, which also calls Metal selectors the SDK's
    headers lack, the one exception to public API alone ([ADR-0087](adr/0087-open-source-notices-and-sbom.md) point 5).
    Its log goes to the system log, a process's first 200 lines (`3cf9ffa`), so a guest that makes DXMT fail in a loop
    gets 200 lines in for each context it opens. Rings 32 to 63 of a context send their fences on a socket of their own
    to a thread of the context's process, which reads fixed records and checks each ring.
  - Since this reaches every Windows guest by default, a guest that drives that decoder, DXMT, its shader converter or
    LLVM into a fault gains the render server's process in App Sandbox, as with Venus
    ([ADR-0254](adr/0254-app-sandbox-for-the-render-server.md)).
- Enhanced Security's runtime protections in the app, osmatesd, the worker, the command line and the remote helper
  are guard objects, a hardened heap, a read-only loader and checks of loaded libraries and Mach messages. Memory
  tagging runs only on an M5 or later, and in soft mode, which reports a tag fault and goes on. Only osmatesd, the
  command line and the remote helper have pointer authentication, in Release builds, in their own code and in the
  shared framework's; the app and the worker run that framework's code without it, and the render server and the
  guest agent have none of the protections ([ADR-0181](adr/0181-enhanced-security-for-mac-programs.md),
  [ADR-0220](adr/0220-shared-framework-and-arm64e-helpers.md)).
- libtpms and libcrypto are C in the worker. libtpms is fuzzed upstream in OSS-Fuzz, not as OSMates builds it, and
  AddressSanitizer does not see either; libtpms also reads the TPM state a machine's bundle holds.
- One microphone grant serves every worker. A guest that escapes into any worker's process inherits it; the
  per-machine setting, off by default and on no clone, and the hold while an agent drives are the worker's code
  ([ADR-0099](adr/0099-engine-uses-usb-audio.md)). On Virtualization.framework
  the framework's own service records under the worker's grant, and the hold is `osmatesd`'s: a run launched under a
  lease has no source, a run that records takes no lease, and a program's revert does not bring back memory that
  records once the microphone is off
  ([ADR-0144](adr/0144-macos-audio-configuration-at-startup.md)).
- One camera grant serves every worker. A guest that escapes into any worker's process inherits it; the per-machine
  setting, off by default and on no clone, and the black frames while an agent drives are the worker's code
  ([ADR-0198](adr/0198-usb-camera-on-the-engine.md)).
- A guest can stop its own machine with an exception the engine does not emulate (`VirtualCPU.swift`). That costs
  that machine only.
- A guest can make its own frames stale or its own screenshots fail by changing what its display shows, its modes, its
  scanouts or its ramfb, which refuses its agents' pointer input that names a frame. That costs that machine only: an
  epoch is the display's own and allocates nothing
  ([ADR-0108](adr/0108-input-coordinates-reference-display-frames.md)).
- `make test`'s mutations have no coverage; only `make fuzz`'s libFuzzer has. The agent's targets run only in
  `make fuzz`, on a pinned nightly; `cargo test` replays their corpus.
- Any local process of any user can connect to a port forward on loopback
  ([ADR-0084](adr/0084-port-forwards-through-the-guest-agent.md)).
- Rosetta's share is Virtualization.framework's, read-only, and holds Apple's runtime: OSMates serves none of its bytes
  and sets no caching socket. Its binfmt_misc entry's `C` flag runs Rosetta with a setuid x86_64 program's credentials
  inside the guest, as Apple's steps ask; root in the guest could register any handler anyway. The boot unit runs the
  guest's own agent binary, so a guest that replaces it changes only what its own boot does
  ([ADR-0134](adr/0134-optional-rosetta-for-linux-programs.md)).
- A guest's network verdict after a wake of the Mac, true or false, can make its own network join again once per wake,
  a 2-second drop of its own link
  ([ADR-0109](adr/0109-machine-sleep-and-wake-behavior.md)).
- A guest writes files without quarantine into the folders the person shares with it
  ([ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)). The person is told of the files there the
  Mac runs only after the machine stops or an agent's session ends, and of no other file
  ([ADR-0168](adr/0168-writable-shares-report-return-paths.md)).
- `osmates code` grants the person's credential for the coding agent's API key when there is one: the guest holds a
  placeholder, and anything that runs there can use the key against the vendor's API while the grant lasts. Without
  one, and with a subscription's sign-in, the key or token is in the guest: anything that runs there reads it and can
  send it to any host the machine's allowlist has, the model APIs among them, and for Claude Code
  `platform.claude.com`, which an open adds for the harness's first-run check. The command says which at each open
  ([ADR-0163](adr/0163-coding-agent-machines.md), [ADR-0160](adr/0160-proxy-credentials.md)).
- A guest with a share of a volume's root reaches that volume's item replacement folder, and by swapping a folder for a
  link between the walk and the mark can make OSMates quarantine a file of the person's that it names; the mark goes by
  path, as Foundation sets it, while modes and renames go through descriptors
  ([ADR-0129](adr/0129-quarantining-files-transferred-from-guests.md)).
- The root or LocalSystem agent works on paths unprivileged guest users can write; a race between a check and a use
  there is not something fuzzing finds.
- During an update the Windows COM port is free between the old agent's stop and the new agent's open; a guest
  process that opens it first holds it, and the host treats whatever answers as untrusted.
- Apple's parsers: Virtualization.framework's devices, ImageIO, Compression, `bsdtar`, `ssh`, `diskutil` and
  `hdiutil`. Their faults are Apple's to fix; this document says where each runs.
- The official app's account checks hold against a forged or copied entitlement, a proxy and a clock set back while
  `osmatesd` runs, not against a patched build or a person who also deletes the cache's clock mark. Its tokens are
  bound with DPoP to a key that leaves the Mac only where it has no Secure Enclave
  ([The account service to `osmatesd`](#the-account-service-to-osmatesd)).
- A device that reads a guest structure twice can see two values. Devices copy once and check the copy (ADR-0103
  point 11); the fuzz targets run on one thread and cannot find a value the guest changes between two reads.
- Fuzzing finds traps, hangs, oversized allocations and the properties a target states, not logic flaws such as a
  share escape by a valid request; unit tests and reviews keep those.
- A shortcut run from an agent's shell is recorded as `app (shortcuts)` and names no client, where the same command
  would name its client ([ADR-0180](adr/0180-app-intents-for-library-machines.md)).
- Shut Down from a shortcut, Siri or an automation asks the guest without a question first, as the library's does. A
  guest with nothing unsaved shuts down, and none is turned off for it
  ([ADR-0271](adr/0271-a-persons-shut-down-only-asks.md)).
- On Virtualization.framework, a limited machine judges a USB device by the configuration macOS reports, the one it
  has now. The framework passes a guest's SET_CONFIGURATION to the device and shows OSMates no other configuration, so
  a device whose network adapter's interface is only in another configuration passes, and a guest that chooses that
  configuration reaches the network around the filter. The engine judges every configuration
  ([ADR-0191](adr/0191-usb-devices-of-the-mac-in-virtualization-machines.md) point 4,
  [ADR-0192](adr/0192-usb-devices-of-the-mac-on-the-engine.md) point 13).

## Fuzzing

See [Fuzz testing](development/testing.md#fuzz-testing) for running targets, replaying findings and adding coverage.
The [parser table](#parsers) records each input surface and its target or the reason it has none.
