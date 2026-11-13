---
status: proposed
date: 2026-11-12
---

# ADR-0187: A Linux machine runs on OSMates' own engine when its creation chooses it, and its agent answers there over virtio-vsock

## Context

Linux machines ran on Virtualization.framework, Windows on OSMates' engine
([ADR-0018](0018-hypervisor-engine.md), [ADR-0024](0024-windows-machines.md)). The engine already boots Linux: the
integration tests start Debian and Ubuntu cloud images on it through EDK2, suspend them in a row and read the Mac's
battery in them. What each engine gives a Linux guest differs:

- The engine has the Mac's battery and AC adapter ([ADR-0050](0050-hypervisor-battery.md)), a mouse with back and
  forward buttons ([ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md)), and the USB audio device every
  engine machine has, which Linux binds with `snd-usb-audio` ([ADR-0099](0099-engine-uses-usb-audio.md)).
- Virtualization.framework has Rosetta ([ADR-0134](0134-optional-rosetta-for-linux-programs.md)), Secure Boot with
  Apple's default keys ([ADR-0167](0167-secure-boot-for-signed-linux-loaders.md)) and the accelerated GPU
  ([ADR-0157](0157-accelerated-linux-graphics.md)). Its pointing device has three buttons
  ([ADR-0011](0011-display-capture-and-input.md)), it has no battery API, and a Linux server has no sound device.
- Both save memory, suspend, snapshot and clone ([ADR-0064](0064-hypervisor-memory-and-suspend.md)).

These rules were spread as `engine == .virtualization` and `operatingSystem == .linux` checks across the domain,
the creator, `vm info` and the settings.

The Linux agent listens on vsock port 1023 and serves every connection the host opens, from host context 2 only
([ADR-0016](0016-guest-agent.md)). The worker opens several at once: the agent's own, the guest's DNS
([ADR-0015](0015-linux-machines-from-cloud-images.md)), a view's capture and the accelerated machine's input
([ADR-0174](0174-remote-view-and-control.md), [ADR-0175](0175-accelerated-linux-input-through-the-agent.md)).
Windows on the engine has its agent on a USB serial port of the CDC Abstract Control Model, since Windows has no
driver for virtio's socket device ([ADR-0028](0028-windows-guest-agent.md)). That port carries one connection at a
time, signalled by DTR and DCD, at about 50 MB/s out of the guest and 4 MB/s in.

The virtio socket device (VIRTIO 1.3, 5.10) has three queues, receive, transmit and event; a configuration of one
field, the guest's context; and stream connections with credit (5.10.6.3): each packet's header says how much its
sender can buffer and how much it took, and a sender sends no more than its peer has room for. A shutdown says an end
sends or receives no more, and a reset ends a connection or answers a packet of none. The event
`VIRTIO_VSOCK_EVENT_TRANSPORT_RESET` tells the driver that every connection it had is gone, as after a migration.
Linux's `vmw_vsock_virtio_transport` binds the device by its virtio ID and is in the kernels of Debian 13, Ubuntu
26.04 and Fedora 44; it posts receive buffers of 4 KiB and a header, sends packets of at most 64 KiB, and keeps event
buffers posted.

## Decision

1. **One table.** `VirtualMachineEngineKind.capabilities(for:)` in the domain says what a machine of each system has
   on each engine: battery, five mouse buttons, sound, memory snapshots and suspend, Rosetta, Secure Boot, 3D
   acceleration. `standard(for:)` and `choices(for:)` give each system's engines: Linux takes either, standard
   Virtualization.framework; Windows the engine; macOS Virtualization.framework. `takesSound`, `takesRosetta`,
   `takesSecureBoot`, `takesAcceleratedGraphics`, a template's Secure Boot and the creation's checks read the table,
   and `EngineFacts` says what a machine has there and lacks against its system's other engine.
2. **Chosen at creation.** `MachineRequest.engine` names it, from `vm create --engine`, `vm_create`'s `engine` and
   the creator's Engine picker; nil takes the template's. A Linux server from a cloud image takes either: Debian 13,
   Ubuntu 26.04 and Fedora 44. A desktop's set-up, an installer, the template for agents, a disk image and another
   app's machine stay on Virtualization.framework, whose console and devices their set-up was made for. A request for
   an engine its template does not run on, for Secure Boot or for 3D on the engine is refused with the field
   `engine` or `secureBoot`.
3. **Recorded.** `config.json` keeps `chosenEngine` only when it is not the system's standard engine; absent is the
   standard one. The machine never changes engine; a clone, a snapshot's clone and a throwaway run's clone keep it.
   `MachineDetails.engine`, which the API publishes, is always present.
4. **The engine's machine.** A Linux machine on the engine boots `firmware.fd` and `nvram.bin` in its bundle, copied
   at its creation from EDK2 without Secure Boot ([ADR-0018](0018-hypervisor-engine.md) point 5), with the standard
   processor ([ADR-0096](0096-machines-keep-their-processor-model.md)), no TPM, and a clock that counts UTC from each
   start. Its seed is a read-only disk after its own. cloud-init's console script points the kernel at `ttyAMA0`, the
   PL011, where it points a Virtualization.framework machine at `hvc0`. It gets a VM Generation ID as a Windows
   machine does, renewed at a revert, a clone and on another volume, which Linux's `vmgenid` reads. Its sound settings
   are made muted for an agent's creation and with the microphone off ([ADR-0099](0099-engine-uses-usb-audio.md)).
5. **The agent's transport.** Linux keeps vsock on the engine: the engine gives every guest that is not Windows a
   virtio socket device, `1af4:1053` with class 07:80:00, in the PCI slot after the file system's, which takes one
   disk's room on bus 0. Windows keeps its serial port. The Linux agent keeps one transport, its host check and its
   connections for DNS and capture on both engines, needs no new driver, and moves bytes at memory speed.
6. **The device.** Guest context 3. `VIRTIO_VSOCK_F_STREAM` alone. Only the host connects: the device sends a request
   from a host port of its own, from 49152 up, and the guest's response or reset answers it within 5 seconds; a
   guest whose driver has not started, or that is restored and has not had its reset event, is refused at once.
   Each connection keeps at most 256 KiB of the host's bytes and gives the guest 256 KiB of credit; it tells the guest
   its credit again once a quarter came free, or when asked. A packet from another context or to another one is
   dropped; a packet of no connection, and a request the guest starts, get a reset; bytes past the credit, a second
   request and a response to nothing reset the connection. At most 32 connections. The host end of a connection is
   one side of a socket pair, whose bytes two threads move; a shutdown of either end reaches the other, and a reset
   follows once both ends are done or the guest closed.
7. **Saved state.** The device saves its transport and the receive and event buffers it holds. The connections are
   the host processes' and end with the run: a restored device puts `VIRTIO_VSOCK_EVENT_TRANSPORT_RESET` in an event
   buffer before it takes a host connection, and the runner connects again, as after a restore on
   Virtualization.framework.
8. **What a machine says.** `vm info` and `vm_info` name the engine and what the machine has there and lacks, from
   `EngineFacts`; settings it turned on keep lines of their own, and a machine with 3D acceleration on leaves memory
   snapshots out, which its 3D line says it has none of. A spec file's machine has no setting lines, so its facts
   name the settings its spec turns on. `MachineInfo` carries the facts as `engine`. The app
   names the engine in the machine's info and, read-only, in Settings' Hardware; for Linux, it and the creator's
   Engine footnote say only what tells the engines apart (`EngineFacts.distinguishing`), so memory snapshots, which
   both have, go unsaid. The creation's checks in `MachineRequest.problems` are the only ones: the command line
   passes `--engine` on for every image, and a template on one engine takes its own and refuses the other.

## Consequences

- Debian 13, Ubuntu 26.04 and Fedora 44 from their cloud images run on either engine, with `vm exec`, files,
  snapshots, suspend, clones and `osmates run` through the same agent on both.
- A Linux machine on the engine sees the Mac's battery, takes back and forward buttons, plays and records through
  OSMates Audio, and has no Rosetta, Secure Boot or 3D acceleration.
- The engine has two agent transports, by the guest's system; a Linux guest on the engine also has the serial port,
  which `cdc_acm` binds and nothing uses.
- A Linux guest on the engine attaches at most 26 disks.
- A Linux machine on the engine takes up to 4 displays, which Machine Settings offers since Linux draws every one
  ([ADR-0188](0188-several-displays-on-the-engine.md)).
- A connection opened while a restored guest has not yet handled its reset event may be reset by it once; the runner
  opens another.
- `virtio-vsock` fuzzes the device as a driver reaches it, with the host's ends opening, giving, taking and closing
  ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)).
- `vm_create`'s `engine` and the screen tools' `display`, which names any machine on the engine, change the
  `tools/list` sizes and digests: full's takes 62,741 of 64,000 bytes, operator's 48,187 and read-only's 16,281
  ([ADR-0120](0120-mcp-tool-list-size-budget.md)).

## Alternatives

- The USB serial port for Linux too: one connection at a time, so no DNS or capture connection beside the agent's;
  a second transport in the Linux agent with its DTR and DCD handshake; and a fraction of vsock's throughput.
- Several serial ports, one for each connection: a fixed number of channels, a device per channel, and still the
  serial handshake in the agent.
- A virtio console port for the agent: one stream per port as well, and the Linux agent would still need a transport
  of its own on the engine.
- Desktops, installers and disk images on the engine too: their set-up reads `hvc0` and assumes
  Virtualization.framework's devices; the table and the template's `takesEngineChoice` let a later change add them.
- A required `engine` in `config.json`: every machine's file would have had to be written again.

## Amendments

- Points 1 and 2 and the consequence on what the engine lacks are amended by
  [ADR-0193](0193-accelerated-gpu-on-the-engine.md) on 2026-11-12: the table gives a Linux machine on the engine 3D
  acceleration, through the engine's accelerated GPU. A request for 3D on the engine is no longer refused, Machine
  Settings shows the 3D switch for such a machine with a display, and a machine with it on has no memory snapshots or
  suspend there either. Rosetta and Secure Boot stay Virtualization.framework's.
- The table is amended by [ADR-0198](0198-usb-camera-on-the-engine.md): the engine gives Windows and Linux a camera,
  `camera`, a setting that is off until the person turns it on.
- The table is amended by [ADR-0199](0199-fido-security-key-on-the-engine.md) on 2026-11-13: the engine gives Windows
  and Linux a FIDO2 security key, `securityKey`, a setting that is off until the person turns it on.
- Point 1 is amended by [ADR-0205](0205-nested-virtualization-at-el2.md) on 2026-11-13: the table gains nested
  virtualization, for Windows and Linux on the engine and Linux on Virtualization.framework, and
  `takesNestedVirtualization` reads it. Whether this Mac offers it is each engine's `EngineLimits`, outside the table.

Tests: `EngineChoiceTests`, `MachineLibraryEngineTests`, `VirtioSocketTests`, `SocketConnectionsTests`,
`FileMachineStoreTests.stagesAMachinesOwnFirmware`, `FileMachineStoreTests.leavesNoFirmwareBehindWhenStagingFails`,
`VirtualMachineSupervisorDriverTests.refusesBothOptionsWhereTheyDoNotApply`,
`MachineStateTests.roundTripsEveryDeviceKind`, `HypervisorFuzzTests.virtio-vsock`, `CloudInitSeedTests`,
`SoundSettingsTests`, `VirtualMachineToolboxRosettaTests`, `VirtualMachineToolboxSecureBootTests`,
`VirtualMachineToolboxEngineTests`, `MachineCreatorModelTests.onlyALinuxServerOffersTheEngine`,
`MachineSettingsModelTests.hardwareNamesTheEngineAndWhatItChanges`,
`LibraryWordsTests.anEngineNoteSaysWhatTheChoiceChanges`, `IntegrationTests.LinuxOnTheEngine`,
`IntegrationTests.HypervisorEngine`, `IntegrationTests.CloudImages`.
