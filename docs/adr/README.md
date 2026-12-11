# Architecture decisions

An architecture decision record (ADR) explains a decision, its context and its consequences.
Keep each record and its number when a later decision replaces it.

A record's status says where its decision stands:

- `proposed`: `main` does not implement the decision yet, or it is a spike whose result is still to come.
- `accepted`: `main` implements the decision.
- `superseded by ADR-NNNN`: a later ADR replaced the decision. The record stays for its context.
- `deprecated`: the decision no longer applies, and no ADR replaced it.

To add a decision, copy [template.md](template.md), use the next number after the highest
existing ADR, and name it `NNNN-short-slug.md`. Use three to six lowercase words in the slug.
Fill in the date, status and sections, then add its number, title and status to this table.
Keep the table in number order and update it by hand when a title or status changes.
`make lint` checks that every numbered ADR is listed. Numbers 0069, 0116, 0119, 0128, 0135
and 0137 to 0140 were never used.

| Number | Title | Status |
| --- | --- | --- |
| 0001 | [Record architecture decisions](0001-record-architecture-decisions.md) | accepted |
| 0002 | [Public, documented APIs and open standards only](0002-public-apis-only.md) | accepted |
| 0003 | [Require macOS 27 on Apple silicon](0003-macos-27-minimum.md) | superseded by ADR-0221 |
| 0004 | [Layered architecture with ports and adapters](0004-layered-architecture.md) | accepted |
| 0005 | [UI app, supervising LaunchAgent and one worker app per VM](0005-process-model.md) | accepted |
| 0006 | [Committed Xcode project, one local package, swift-format and a Makefile](0006-project-structure-and-tooling.md) | accepted |
| 0007 | [IPC contracts and the XPC wire format](0007-ipc-contracts-and-wire-format.md) | accepted |
| 0008 | [vmnet network ownership](0008-vmnet-network-ownership.md) | accepted |
| 0009 | [A VM's identity in the Dock is its icon and its window, not a generated app](0009-per-vm-dock-identity.md) | accepted |
| 0010 | [Workers rejoin a restarted daemon and move to its shared networks](0010-workers-rejoin-a-restarted-daemon.md) | accepted |
| 0011 | [Agents see and control a machine through its display window](0011-display-capture-and-input.md) | accepted |
| 0012 | [A dual-era MCP server of our own, served by `osmates mcp`](0012-mcp-server.md) | accepted |
| 0013 | [Live snapshots pause, save, flush and clone, without restarting the machine](0013-live-snapshots.md) | accepted |
| 0014 | [Each machine is a bundle in a library that osmatesd owns](0014-machine-bundles.md) | accepted |
| 0015 | [Linux machines come from vendor cloud images, verified, cloned and configured by cloud-init](0015-linux-machines-from-cloud-images.md) | accepted |
| 0016 | [A Rust guest agent serves JSON-RPC over vsock to the host alone](0016-guest-agent.md) | accepted |
| 0017 | [macOS machines are installed from Apple's restore images and provisioned on first boot](0017-macos-machines.md) | accepted |
| 0018 | [Windows runs on OSMates' own engine on Hypervisor.framework](0018-hypervisor-engine.md) | accepted |
| 0019 | [macOS guests get the agent as an installer package on a shared folder](0019-macos-guest-agent.md) | accepted |
| 0020 | [The Hypervisor.framework engine gets QEMU's ramfb, PCIe, NVMe and xHCI with USB HID devices](0020-hypervisor-devices.md) | accepted |
| 0021 | [The Hypervisor.framework engine describes the machine to the OS with ACPI](0021-hypervisor-acpi.md) | accepted |
| 0022 | [The Hypervisor.framework engine has a TPM 2.0 from libtpms behind the FIFO interface](0022-hypervisor-tpm.md) | accepted |
| 0023 | [Optical discs are DVD-ROM discs in USB mass storage drives](0023-optical-discs.md) | accepted |
| 0024 | [Windows machines install from the user's ISO image with an answer file](0024-windows-machines.md) | accepted |
| 0025 | [A machine's Secure Boot trusts its own platform key and Microsoft's certificates of 2011 and 2023](0025-secure-boot-keys.md) | accepted |
| 0026 | [The Hypervisor.framework engine's network adapter is a USB NCM device on a vmnet interface](0026-hypervisor-network.md) | superseded by ADR-0042 |
| 0027 | [The Hypervisor.framework engine's machines have an ACPI power button](0027-power-button.md) | accepted |
| 0028 | [Windows guests run the agent as a service over a USB serial port](0028-windows-guest-agent.md) | accepted |
| 0029 | [Snapshots on the Hypervisor.framework engine hold the disks, the variables and the TPM, not the memory](0029-hypervisor-snapshots.md) | accepted |
| 0030 | [Windows draws on a virtio GPU, with the display driver of virtio-win](0030-virtio-gpu.md) | accepted |
| 0031 | [Long operations run as jobs in osmatesd](0031-long-operations-run-as-jobs.md) | accepted |
| 0032 | [Agent protocol 2: processes that outlive requests, bytes beside the JSON, checked transfers](0032-agent-protocol-2.md) | accepted |
| 0033 | [Clones get a new identity, may be ephemeral and owned, and serve throwaway runs](0033-clones-and-runs.md) | accepted |
| 0034 | [OSMates types the account's password, and never on a guess](0034-signing-in.md) | accepted |
| 0035 | [Frames are counted, the guest is watched, and input says whether it showed](0035-frames-events-and-input.md) | accepted |
| 0036 | [The MCP tools speak the clients' vocabularies, in text first, behind a profile](0036-mcp-surface.md) | accepted |
| 0037 | [Signing in waits for the login screen to stand still](0037-sign-in-waits-for-the-screen.md) | accepted |
| 0038 | [Xcode runs the package's unit tests through a test plan](0038-xcode-test-plan.md) | accepted |
| 0039 | [The Hypervisor.framework engine gives SMBIOS tables, whose system UUID is the machine's identifier](0039-hypervisor-smbios.md) | accepted |
| 0040 | [The guest agent updates itself to the app's build](0040-guest-agent-updates-itself.md) | accepted |
| 0041 | [A program asks for the desktop of the user at the screen and for an architecture](0041-programs-on-the-users-desktop.md) | accepted |
| 0042 | [The engine's network is a virtio-net device, with virtio-win's NetKVM in Windows](0042-virtio-net.md) | accepted |
| 0043 | [Windows machines see folders of the Mac through virtio-fs, and files drag both ways across their window](0043-shared-folders.md) | accepted |
| 0044 | [Windows takes its display size from the window and its scale from the machine](0044-display-follows-the-window.md) | accepted |
| 0045 | [Guest clipboard transfers, empty text and clear](0045-clipboard.md) | accepted |
| 0046 | [The engine's NVMe disks work off the vCPU threads, flush to permanent storage, and pause the machine while the host's volume is full](0046-hypervisor-disk-io.md) | accepted |
| 0047 | [The app is a library of machines over osmatesd, and a new machine is a creation the daemon keeps](0047-library-window-and-machine-creator.md) | accepted |
| 0048 | [A machine's window holds the keyboard while its display has focus, sizes the display on both engines, and carries the machine's controls](0048-the-machine-window.md) | accepted |
| 0049 | [`vm stop` shuts a guest down through its agent, and presses the power button when it cannot](0049-shut-down-through-the-guest-agent.md) | accepted |
| 0050 | [Machines on the Hypervisor.framework engine see the Mac's battery](0050-hypervisor-battery.md) | accepted |
| 0051 | [A Windows machine trusts and revokes what a current PC does, and keeps its TPM's state whole](0051-firmware-trust-setup-and-tpm-state.md) | accepted |
| 0052 | [The engine's NVMe controller resets without waiting for the host's disk](0052-nvme-resets-without-host-waits.md) | accepted |
| 0053 | [A disk image's copy pays APFS's clone work, deletes leave in the background, and a fragmented image can be compacted](0053-disk-image-cloning-and-compaction.md) | accepted |
| 0054 | [Keyboard shortcuts per machine, the Mac's system shortcuts, ISO and JIS keys, and no key left held](0054-keyboard-shortcuts-and-layouts.md) | accepted |
| 0055 | [The Windows suite runs on a clone of a base install](0055-windows-suite-on-a-base-install.md) | accepted |
| 0056 | [ssh reaches a machine with a key of its own and a host key pinned through its guest agent](0056-ssh.md) | accepted |
| 0057 | [Every PCI function has OSMates' subsystem ID, and the agent finds its serial port by name](0057-device-ids.md) | accepted |
| 0058 | [Agents read a Windows guest's controls through UI Automation and act on them by ref](0058-windows-accessibility-tree.md) | accepted |
| 0059 | [The engine's USB keyboard and tablet wake their suspended ports](0059-usb-remote-wakeup.md) | accepted |
| 0060 | [A stop waits while Windows works on its shutdown, a restart loop stops the machine, and a stop can be forced](0060-stops-wait-for-windows-servicing.md) | accepted |
| 0061 | [One Icon Composer icon for the app and the worker; a running machine's Dock tile is its screen with that icon](0061-app-icon.md) | accepted |
| 0062 | [Reads of a share that viofs fails are read again until virtio-win ships its fix](0062-share-reads-that-viofs-fails.md) | accepted |
| 0063 | [A creation's worker ends with its creation](0063-creation-workers-end-with-creation.md) | accepted |
| 0064 | [The engine saves a running machine's processors, devices and memory, for snapshots with memory and to suspend it](0064-hypervisor-memory-and-suspend.md) | accepted |
| 0065 | [A Windows machine's real-time clock keeps local time in the zone its agent reports](0065-windows-clock-keeps-local-time.md) | accepted |
| 0066 | [Keys reach the guest at a measured pace](0066-keys-at-a-measured-pace.md) | accepted |
| 0067 | [Agents' scrolls on Virtualization.framework follow the guest's pointing device](0067-scrolls-follow-the-guests-pointing-device.md) | accepted |
| 0068 | [The newest restore image is looked up in a process of its own](0068-restore-image-lookup-process.md) | accepted |
| 0070 | [The engine's vCPU, disk, serial and network threads, and a worker's requests, run at user-initiated QoS](0070-engine-threads-use-user-initiated-qos.md) | accepted |
| 0071 | [Guest programs outlive a silent agent, and waits on the guest or the Mac's display end with a reason](0071-guest-programs-outlive-a-silent-agent.md) | accepted |
| 0072 | [Only the guest's own stop ends an installation](0072-guest-side-faults.md) | accepted |
| 0073 | [Machines keep room on their volume, devices never hold a vCPU on the host's disk, and a guest kernel's panic stops its machine](0073-guest-disk-space-and-kernel-faults.md) | accepted |
| 0074 | [Held input ends with its caller and background windows wait for the person](0074-input-lifetime-and-background-windows.md) | accepted |
| 0075 | [The engine's NVMe disks give the blocks a guest frees back to the Mac, and machines show what their disk takes](0075-disks-give-freed-blocks-back.md) | accepted |
| 0076 | [The engine describes its processors and caches, and tells how busy each machine is and what it costs the Mac](0076-processors-caches-and-activity.md) | accepted |
| 0077 | [Agents act on a machine only as far as the person allows, the Mac approves what crosses into it, and one session drives a machine at a time](0077-agent-permissions-approvals-and-leases.md) | accepted |
| 0078 | [A machine's network starts within limits, and its guest's network, names and clock are reported](0078-network-start-and-readiness.md) | accepted |
| 0079 | [The app shows each machine's snapshots and settings; snapshots keep the screen and come before reverts](0079-snapshots-and-machine-settings.md) | accepted |
| 0080 | [A new macOS machine installs its guest agent in a set-up boot of its creation](0080-macos-creation-installs-guest-agent.md) | accepted |
| 0081 | [Agents read a macOS guest's controls through AX, in a helper app a person allows once](0081-macos-accessibility-tree.md) | accepted |
| 0082 | [Workspaces come out of a machine as a git diff, and Virtualization.framework machines get shares](0082-workspaces-and-shares-on-virtualization.md) | accepted |
| 0083 | [A release is signed with Developer ID, notarized once as its disk image, and updates through Sparkle](0083-notarized-releases-and-sparkle-updates.md) | accepted |
| 0084 | [Port forwards listen on the Mac's loopback and reach the guest through its agent](0084-port-forwards-through-the-guest-agent.md) | accepted |
| 0085 | [The window shows the agent's pointer, and the person's touch takes the machine from the agent](0085-the-agents-pointer-and-taking-control.md) | accepted |
| 0086 | [Egress is filtered in the worker, and on Virtualization.framework only while a policy limits it](0086-worker-enforces-network-egress-policy.md) | accepted |
| 0087 | [The build writes the open-source notices and an SPDX SBOM, and each release puts its SBOM and WinFsp's source beside the disk image](0087-open-source-notices-and-sbom.md) | accepted |
| 0088 | [A stopped machine's disk grows, never shrinks, and its guest's system volume grows with it](0088-growing-machine-disks-and-guest-volumes.md) | accepted |
| 0089 | [The Windows guest agent carries a version resource and ships unsigned](0089-windows-agent-versioning-and-signing.md) | accepted |
| 0090 | [Linux machines come from any arm64 UEFI disk image, by file or URL, with the person's user-data](0090-linux-machines-from-arm-disk-images.md) | accepted |
| 0091 | [Quitting a machine asks first, and a setting can suspend or shut it down without asking](0091-quitting-a-machine-asks-first.md) | accepted |
| 0092 | [User docs live in this repository, and osmates.com publishes each release's](0092-publishing-docs-with-each-release.md) | accepted |
| 0093 | [An update while machines run drains the old osmatesd, registers the new one and brings the machines back](0093-daemon-updates-restore-running-machines.md) | accepted |
| 0094 | [A machine's first start on another version of OSMates saves it first, and earlier releases stay downloadable](0094-snapshots-before-machine-version-changes.md) | accepted |
| 0095 | [Companies pay per user for the official builds, and a license file shows it without locking anything](0095-paid-builds-and-license-files.md) | superseded by ADR-0141 |
| 0096 | [A machine on the engine keeps the processor it was made with](0096-machines-keep-their-processor-model.md) | accepted |
| 0097 | [The engine's guest memory comes from hv_vm_allocate, which the worker's footprint counts once](0097-guest-memory-counted-once.md) | accepted |
| 0098 | [osmatesd alone writes an audit trail with a hash chain, which outlives machines and names a changed line](0098-persistent-audit-trail-with-hash-chains.md) | accepted |
| 0099 | [Engine machines play and record through a USB Audio Class 2 device](0099-engine-uses-usb-audio.md) | accepted |
| 0100 | [Diagnostics are one archive of text that the app and the command line gather alike](0100-shared-diagnostics-archive-for-all-clients.md) | accepted |
| 0101 | [An agent's session is recorded beside the audit trail on the machines the person chose, and exports as a trajectory](0101-recording-and-exporting-agent-sessions.md) | accepted |
| 0102 | [What a guest made reaches agents marked, bounded and apart from OSMates' words](0102-guest-content-is-marked-and-bounded.md) | accepted |
| 0103 | [A threat model names each trust boundary, and every parser of untrusted bytes has a fuzz target](0103-fuzzing-parsers-of-untrusted-data.md) | accepted |
| 0104 | [A failure says what to do once, and the app, the command line and MCP render it](0104-shared-errors-and-recovery-actions.md) | accepted |
| 0105 | [The engine's TPM is a Command Response Buffer, except for Windows, which keeps the FIFO](0105-tpm-interfaces-for-windows-and-linux.md) | accepted |
| 0106 | [The first run registers osmatesd by itself, says what OSMates sends, and makes a Debian machine in one click](0106-first-launch-setup-and-machine-creation.md) | accepted |
| 0107 | [Agents have a window of their own, and each machine's settings say which agents may use it](0107-agent-window-and-machine-access-settings.md) | accepted |
| 0108 | [Input names the frame its points come from, and a display that showed another size since refuses it](0108-input-coordinates-reference-display-frames.md) | accepted |
| 0109 | [A machine pauses while the Mac sleeps, sets its guest's clock when the Mac wakes, and may keep the Mac awake while it runs](0109-machine-sleep-and-wake-behavior.md) | accepted |
| 0110 | [osmatesd decides what the person is told, and only the app tells them](0110-daemon-decides-app-delivers-notifications.md) | accepted |
| 0111 | [The menu bar extra lists running machines while OSMates runs, once the person turns it on](0111-running-machines-in-menu-bar.md) | accepted |
| 0112 | [The macOS suite runs on a clone of a base install, and Linux tests keep a machine each](0112-macos-tests-use-base-install-clones.md) | accepted |
| 0113 | [Engine wheels turn by parts of a notch, Control-click is the secondary click, and Capture Pointer holds a relative mouse](0113-precise-scrolling-and-relative-pointer-capture.md) | accepted |
| 0114 | [Windows drivers change after a snapshot, the firmware framebuffer is the display's way back, graphics run on WARP, and OSMates never activates Windows](0114-windows-driver-updates-and-display-recovery.md) | accepted |
| 0115 | [A Windows ISO is read before its copy, and Windows installs the edition, language, region, keyboards and time zone chosen](0115-windows-installation-media-and-regional-settings.md) | accepted |
| 0117 | [A Windows machine from another Mac app comes in by its disk and keeps its system UUID](0117-imported-windows-machines-keep-system-uuid.md) | accepted |
| 0118 | [A night's soak of Windows on the engine comes before each release of the default channel](0118-windows-overnight-soak-before-release.md) | accepted |
| 0120 | [The tool list has a size budget that CI holds, and each tool is one kind of operation](0120-mcp-tool-list-size-budget.md) | accepted |
| 0121 | [Hermes Agent is registered in the config.yaml it reads, edited as block YAML](0121-agent-registration-uses-block-yaml.md) | accepted |
| 0122 | [A file opened with OSMates or dropped on its library opens the creator of its kind](0122-file-opening-selects-machine-creator.md) | accepted |
| 0123 | [A machine can start when the person logs in](0123-machine-start-at-login.md) | accepted |
| 0124 | [A listing opens no disk, space is counted as du counts it, and machine bundles stay out of backups](0124-machine-listing-storage-accounting-and-backups.md) | accepted |
| 0125 | [A new macOS machine takes its language, region, time zone and keyboard in its set-up](0125-macos-creation-applies-regional-settings.md) | accepted |
| 0126 | [Crash reports and usage statistics stay off until the person turns them on, and name nothing of theirs](0126-optional-crash-reports-and-usage-statistics.md) | accepted |
| 0127 | [osmates goes on the PATH through a link the app makes in ~/.local/bin, and a Homebrew cask links it too](0127-command-line-installation-and-homebrew-cask.md) | accepted |
| 0129 | [Files a guest hands the Mac arrive quarantined, as downloads do](0129-quarantining-files-transferred-from-guests.md) | accepted |
| 0130 | [The API is versioned with OSMates, and its JSON Schemas are published](0130-api-versioning-and-published-json-schemas.md) | accepted |
| 0131 | [Programs in a guest may ask for their machine's snapshots, reverts and restarts once the person allows it](0131-guest-initiated-snapshots-reverts-and-restarts.md) | accepted |
| 0132 | [A macOS machine starts only where its hardware model runs, and says when iCloud may ask again](0132-macos-hardware-compatibility-and-icloud-identity.md) | accepted |
| 0133 | [A macOS machine is saved while Software Update offers it an update, and before OSMates installs one](0133-macos-snapshots-before-os-updates.md) | accepted |
| 0134 | [A Linux machine runs x86_64 programs through Rosetta when the person turns it on](0134-optional-rosetta-for-linux-programs.md) | accepted |
| 0136 | [Debian desktop creation with Xfce and resizing through X11 and Hyprland Lua](0136-debian-desktop-creation-with-xfce.md) | accepted |
| 0141 | [The license file is withdrawn, and OSMates says nothing about payment until paid editions are decided](0141-license-files-and-payment-messages-removed.md) | accepted |
| 0142 | [Element reads come interactive, as a skeleton or as the changes since a read, within a byte budget a read](0142-bounded-accessibility-reads-and-incremental-updates.md) | accepted |
| 0143 | [Agents drive machines with `osmates agent`, in the session MCP opens, and print what the tools return](0143-agent-commands-share-mcp-sessions.md) | accepted |
| 0144 | [A macOS machine on Virtualization.framework plays and records with the sound it started with](0144-macos-audio-configuration-at-startup.md) | accepted |
| 0145 | [A Windows sign-in types once the login screen's password box has the keyboard](0145-windows-login-waits-for-password-focus.md) | accepted |
| 0146 | [Agents read a Linux desktop's controls through AT-SPI, in a helper that runs as the signed-in user](0146-linux-accessibility-through-user-session-helper.md) | accepted |
| 0147 | [Linux and macOS machines from other apps come in by their disks, and a machine's disks go out as RAW or qcow2](0147-importing-machines-and-exporting-disks.md) | accepted |
| 0148 | [Library machines join host-only and shared networks by name, and a network lives while a machine uses it](0148-named-host-only-and-shared-networks.md) | accepted |
| 0149 | [A running machine's worker keeps to a memory budget, and OSMates says when it passes it](0149-worker-memory-budget-and-notifications.md) | accepted |
| 0150 | [MCP clients on this Mac reach OSMates over HTTP through `osmates-remoted`, with tokens the person makes](0150-local-mcp-over-authenticated-http.md) | accepted |
| 0151 | [The person's Macs pair on this network, and an agent on one drives another's machines with `osmates mcp --mac`](0151-mac-pairing-and-remote-machine-control.md) | accepted |
| 0152 | [A disc goes in and out while the machine runs](0152-optical-disc-changes-while-running.md) | accepted |
| 0153 | [A guest never reaches the Mac's loopback, and host is the Mac at any other address](0153-guest-isolation-from-host-loopback.md) | accepted |
| 0154 | [A beta's Mac links to osmates.com for its gated updates, and each release is announced in Discord](0154-beta-updates-and-release-announcements.md) | superseded by ADR-0216 |
| 0155 | [The library is the one window for machines and agents, and every surface takes its actions and words from one engine](0155-library-window-and-shared-engine.md) | accepted |
| 0156 | [Omarchy installs from its signed ISO with a CIDATA drive, and the worker signs in on its console once](0156-omarchy-installs-from-its-signed-iso.md) | accepted |
| 0157 | [A Linux machine with 3D acceleration draws OpenGL ES 3.0 through virglrenderer on ANGLE and Metal](0157-accelerated-linux-graphics.md) | accepted |
| 0158 | [A machine's watchdog restarts it when its guest agent stops answering](0158-watchdog-restarts-unresponsive-machines.md) | accepted |
| 0159 | [Machines live in a library on any APFS volume, and one whose volume is not attached is offline](0159-machine-libraries-on-any-volume.md) | accepted |
| 0160 | [A guest holds a placeholder, and osmatesd puts the Keychain's value in its place on the way to the service](0160-proxy-credentials.md) | accepted |
| 0161 | [A shut-down machine becomes a template that never starts or changes, and new machines are its APFS clones](0161-templates-for-new-machines.md) | accepted |
| 0162 | [Runs and clones that name no machine take a template for agents, which the first such job makes from Debian's cloud image](0162-template-for-agents.md) | accepted |
| 0163 | [`osmates code` opens a coding agent in a lasting Linux machine that holds a folder as its workspace, and snapshots it at each open](0163-coding-agent-machines.md) | accepted |
| 0164 | [OSMates comes as Free, Pro and Team, and osmatesd decides each Mac's edition through one port](0164-free-pro-and-team-editions.md) | accepted |
| 0165 | [A new Linux machine takes its locale, time zone and keyboard from cloud-init, and OSMates types only on US there](0165-linux-creation-sets-locale-time-zone-and-keyboard.md) | accepted |
| 0166 | [A Linux machine with 3D acceleration runs Vulkan through Venus on KosmicKrisp, in a render server of its own](0166-vulkan-through-venus-on-kosmickrisp.md) | accepted |
| 0167 | [A Linux machine starts with Secure Boot when its boot loader is signed with Apple's default keys](0167-secure-boot-for-signed-linux-loaders.md) | accepted |
| 0168 | [osmatesd notes the files of writable shares that the Mac runs, and says what a machine changed](0168-writable-shares-report-return-paths.md) | accepted |
| 0169 | [Before 1.0 the API labels every value, names a case without values and writes one shape on both surfaces](0169-api-shapes-before-version-one.md) | accepted |
| 0170 | [OSMates follows the Mac's memory pressure, heat and displays, and a suite feigns each for one machine](0170-host-memory-heat-and-displays.md) | accepted |
| 0171 | [Benchmarks measure one guest at a time with `make benchmark`, and `osmates mcp` is checked with the MCP SDK's client](0171-benchmarks-and-mcp-conformance-runs.md) | accepted |
| 0172 | [A Windows machine's firmware is updated between a BitLocker suspend and resume, and its Secure Boot store stays Windows'](0172-firmware-updates-between-bitlocker-suspend-and-resume.md) | accepted |
| 0173 | [A Linux installer's official ISO installs from an answer disc made from the machine's seed: Ubuntu Server through autoinstall, Fedora Server through a kickstart](0173-linux-installers-from-an-answer-disc.md) | accepted |
| 0174 | [A paired Mac views and drives this Mac's machines, with frames from the engine or from inside the guest](0174-remote-view-and-control.md) | accepted |
| 0175 | [A Linux machine with 3D acceleration takes its keyboard and pointer from the guest agent's uinput devices](0175-accelerated-linux-input-through-the-agent.md) | accepted |
| 0176 | [A macOS clone keeps its source's machine identifier only when asked, and osmatesd never runs two machines with one at once](0176-macos-clones-that-keep-the-machine-identifier.md) | accepted |
| 0177 | [A macOS guest that can use less than half of its memory says so, with Apple's bug and the ways out](0177-macos-guests-short-of-memory-after-an-update.md) | accepted |
| 0178 | [A Linux guest on the engine wakes from suspend to idle by its keyboard, through a root port's PME](0178-linux-wakes-through-root-port-pme.md) | accepted |
| 0179 | [macos-xcode copies the Mac's Xcode into a macOS machine, sets it up for unattended tests and ends as a template](0179-macos-template-for-xcode-work.md) | accepted |
| 0180 | [Shortcuts, Spotlight and Siri start, stop, suspend and snapshot library machines through the app's App Intents](0180-app-intents-for-library-machines.md) | accepted |
| 0181 | [The app's Mac programs run with Enhanced Security, memory tagging in soft mode, and pointer authentication where every library has an arm64e slice](0181-enhanced-security-for-mac-programs.md) | accepted |
| 0182 | [Programs outside OSMates drive it through its command line: agents with `osmates agent call`, the person's tools with `--json` commands](0182-outside-programs-drive-the-command-line.md) | accepted |
| 0183 | [A change to another project's code is a commit on OSMates' fork of it, and the build takes that commit](0183-third-party-changes-in-forks.md) | accepted |
| 0184 | [CI jobs run in throwaway clones: GitHub's runner with a just-in-time configuration in each clone, and GitLab Runner's custom executor on `osmates runner gitlab`](0184-ci-jobs-in-throwaway-clones.md) | accepted |
| 0185 | [A test matrix runs one script in throwaway clones of several machines at once and writes a JUnit report](0185-test-matrix-with-junit-reports.md) | accepted |
| 0186 | [A template goes through any OCI registry as an artifact of 32 MiB chunks, and a pull is checked whole before it joins the library](0186-templates-through-oci-registries.md) | accepted |
| 0187 | [A Linux machine runs on OSMates' own engine when its creation chooses it, and its agent answers there over virtio-vsock](0187-linux-on-the-engine.md) | accepted |
| 0188 | [A Windows machine on the engine has up to 4 displays, each a virtio GPU scanout with a window of its own](0188-several-displays-on-the-engine.md) | accepted |
| 0189 | [The engine's EDID offers the display's size at 120 Hz in a CTA-861 extension, and its window draws at the Mac screen's rate](0189-120-hz-on-the-engine.md) | accepted |
| 0190 | [Windows takes a new display mode at the sign-in screen and UAC prompts from a LocalSystem helper on the Winlogon desktop](0190-display-modes-on-the-winlogon-desktop.md) | accepted |
| 0191 | [The person gives OSMates a USB device in macOS's menu, and a running machine's worker passes it through](0191-usb-devices-of-the-mac-in-virtualization-machines.md) | accepted |
| 0192 | [The engine plugs a USB device of the Mac into a port of its own and passes its transfers through IOUSBHost](0192-usb-devices-of-the-mac-on-the-engine.md) | accepted |
| 0193 | [A machine with 3D acceleration on the engine has the virgl GPU in its display's PCI slot, with its host-visible region behind a 64-bit BAR above RAM](0193-accelerated-gpu-on-the-engine.md) | accepted |
| 0194 | [Cloud MCP clients reach this Mac through the person's Tailscale Funnel, with OAuth on the Mac](0194-cloud-clients-through-tailscale-funnel.md) | accepted |
| 0195 | [An organization manages OSMates through its MDM's managed preferences, which win over the person's settings](0195-organization-policy-through-managed-preferences.md) | accepted |
| 0196 | [The audit trail exports as JSON Lines that keep each record's hash, and osmatesd exports it each day into a folder an organization names](0196-audit-export-for-organizations.md) | accepted |
| 0197 | [An organization's templates come from repositories it names, and a pull checks their cosign signatures against its keys](0197-organization-images-and-their-signatures.md) | accepted |
| 0198 | [A machine on the engine has a USB Video Class camera that shows the Mac's camera, while the person turns it on](0198-usb-camera-on-the-engine.md) | accepted |
| 0199 | [A machine on the engine has a FIDO2 security key whose every use the person confirms on the Mac, with passkeys sealed by the Secure Enclave](0199-fido-security-key-on-the-engine.md) | accepted |
| 0200 | [The app runs the person's own coding agent over ACP, and the agent drives machines through `osmates mcp`](0200-the-persons-own-agent-over-acp.md) | accepted |
| 0201 | [The creator's setup assistant drafts a machine with Apple's on-device model, and only the person creates it](0201-setup-assistant-on-apples-on-device-model.md) | accepted |
| 0202 | [A Debug worker shows one Windows app in a Mac window of its own, cut from the display by the frames its agent sends, to decide on seamless app windows](0202-app-window-spike.md) | superseded by ADR-0249 |
| 0203 | [An agent's task runs on throwaway clones as trajectory entries: ATIF steps, inputs timed on the video, a manifest with checksums](0203-agent-trajectories-for-training.md) | accepted |
| 0204 | [Fedora Workstation, CentOS Stream and openSUSE Leap install from their official ISOs with an answer disc, and any arm64 ISO installs by hand in the machine's window](0204-more-linux-isos-and-installs-by-hand.md) | accepted |
| 0205 | [A machine runs its own hypervisor where the Mac offers it: at EL2 on the engine, in Virtualization.framework's nested mode for Linux](0205-nested-virtualization-at-el2.md) | accepted |
| 0206 | [A Windows display on the engine reaches a 5K screen's size at Windows' own 200%, and HDR shows a guest's 16-bit floating-point scanout in EDR](0206-retina-and-hdr-displays-for-windows.md) | accepted |
| 0207 | [A Windows Server ISO is refused as Windows Server until Microsoft publishes Windows Server for Arm, and FreeBSD runs on the engine from its cloud image without the guest agent](0207-windows-server-and-freebsd-on-the-engine.md) | accepted |
| 0208 | [The engine streams each isochronous endpoint of a device of the Mac's through a bounded ring, at the Mac's frames](0208-isochronous-usb-devices-on-the-engine.md) | accepted |
| 0209 | [A bridged machine is on a vmnet interface its worker opens in bridged mode, without root; a root helper is the fallback](0209-bridged-networks-without-root.md) | proposed |
| 0210 | [A Linux guest decodes video in software until a kernel it runs has virtio-media's driver; then the device is a VideoToolbox decoder on both engines](0210-video-decode-in-linux-guests.md) | proposed |
| 0211 | [A week's soak runs one Windows clone on the engine for 7 days and judges its worker's memory by its budget and its growth](0211-week-long-soak-of-one-machine.md) | accepted |
| 0212 | [The official app signs in to its account in osmatesd and trusts only the entitlement keys it carries](0212-account-sign-in-and-entitlements.md) | accepted |
| 0213 | [The disk image shows the drag to Applications, and a copy opened elsewhere asks to be moved there first](0213-drag-to-install-disk-image.md) | accepted |
| 0214 | [The user guide lives in osmates/docs, which checks it against the reference this repository generates](0214-user-guide-in-its-own-repository.md) | accepted |
| 0215 | [A Linux account takes a password at its creation, which a desktop needs, and the guest gets only its SHA-512-crypt hash](0215-linux-account-passwords.md) | accepted |
| 0216 | [Releases of both channels come from one public appcast at downloads.osmates.com, and the app carries no beta link](0216-one-public-appcast-for-both-channels.md) | accepted |
| 0217 | [Settings is a sidebar of eight panes with a search that finds single settings, and a test keeps its index in step with the panes](0217-settings-sidebar-and-search.md) | accepted |
| 0218 | [Settings opens in a window of its own with one toolbar, Back and Forward over a history of the panes shown, and a sidebar that always shows](0218-settings-window-toolbar-and-history.md) | accepted |
| 0219 | [Machine Settings has the Settings window's sidebar, search and history, over an index of what each machine shows](0219-machine-settings-sidebar-search-and-history.md) | accepted |
| 0220 | [The modules the helpers share with another program are one framework the app embeds, and the helpers ship arm64e alone](0220-shared-framework-and-arm64e-helpers.md) | accepted |
| 0221 | [Support the current and the previous macOS from 26.4, with macOS 27 features behind availability gates](0221-current-and-previous-macos.md) | accepted |
| 0222 | [Pro is sold before 1.0 as early access, whose year of updates starts on 1.0's release day](0222-pro-early-access-before-one-point-zero.md) | accepted |
| 0223 | [Linux desktops run on the OSMates engine on every macOS, with Apple Virtualization a choice](0223-linux-desktops-on-the-engine.md) | accepted |
| 0226 | [A Linux machine's displays extend one desktop across their windows and the Mac's screens, with the pointer on each through the layout its agent reports](0226-displays-extend-one-desktop.md) | accepted |
| 0227 | [The engine starts the first boot option at once and gives Linux an entropy device](0227-engine-starts-without-waiting.md) | accepted |
| 0228 | [An ISO on another volume installs: the boot check reads El Torito, Apple Virtualization gets a copy, and macOS's refusal says where to allow it](0228-isos-on-other-volumes.md) | accepted |
| 0229 | [The repository is public with its history, under the MIT License, with DCO sign-off and a trademark policy](0229-public-repository-under-mit.md) | accepted |
| 0230 | [Releases are built on GitHub Actions from a signed tag and published on GitHub, and downloads.osmates.com redirects there](0230-releases-built-and-hosted-on-github.md) | accepted |
| 0231 | [Native means the current macOS design language, with Liquid Glass on controls and bars](0231-current-macos-design-language.md) | accepted |
| 0232 | [The background service, the report switches and a creation's progress are worded once, and the library names each service problem with its next step](0232-shared-service-report-and-creation-words.md) | accepted |
| 0233 | [A creation can ask osmatesd to start its machine once it is ready, also after OSMates quits](0233-creations-start-their-machine-when-ready.md) | accepted |
| 0234 | [Ubuntu 26.04 LTS Desktop is Ubuntu's cloud image with Ubuntu Desktop's default selection, set up in the creation as Debian's desktop is](0234-ubuntu-desktop-from-the-cloud-image.md) | accepted |
| 0235 | [A machine has a name people choose and a host name for ssh and its guest, and both can change](0235-machine-names-and-host-names.md) | accepted |
| 0236 | [The first run is a Welcome window that asks the goal and creates a first machine from it](0236-welcome-window-asks-the-goal.md) | proposed |
| 0237 | [A shut-down macOS machine starts once in macOS Recovery](0237-macos-machines-start-in-recovery.md) | accepted |
| 0238 | [OSMates Free is for every use, and what a company needs first is in every edition](0238-free-for-every-use.md) | accepted |
| 0239 | [A Mac its team approved sends the team a daily report of its machines, which MIT code builds and shows](0239-macs-report-to-their-team.md) | proposed |
| 0240 | [osmatesd finds a newer release and tells it once, and the app shows it without a window of its own](0240-osmatesd-finds-newer-releases.md) | accepted |
| 0241 | [`osmates mcp` serves the agent skill through the MCP skills extension](0241-mcp-serves-the-agent-skill.md) | accepted |
| 0242 | [A refusal of a machine's network access reaches the agent as the person's choice, and the agent asks the person for the destination](0242-agents-ask-for-refused-destinations.md) | accepted |
| 0243 | [One place says what a machine reaches past its disks, and the person isolates it with one command](0243-machine-reach-and-isolation.md) | accepted |
| 0244 | [A system tool's failure keeps its command, exit status and words, and a caller maps only what its rule recognizes](0244-system-tool-failures-keep-their-words.md) | accepted |
| 0245 | [The release soak checks each display's size by numbers, at scale 1 and 2, on three kinds of machine](0245-display-sizes-checked-by-numbers.md) | accepted |
| 0246 | [A view captures a Wayland desktop through the ScreenCast portal, and the person's grant comes back with its restore token](0246-wayland-screens-through-the-screencast-portal.md) | accepted |
| 0247 | [CI runs the host-side tests on GitHub's macOS 26 runner, from the build on macOS 27](0247-host-tests-on-macos-26-in-ci.md) | accepted |
| 0248 | [A Windows machine with 3D saves its memory with its GPU stopped by its agent](0248-windows-3d-saves-memory-with-the-gpu-stopped.md) | accepted |
| 0249 | [Windows apps show in Mac windows of their own, and each app gets a launcher in Applications](0249-windows-apps-in-mac-windows.md) | accepted |
| 0250 | [The agent listens again when macOS takes its vsock port, and a host connection waits 5 seconds for an answer](0250-agent-keeps-its-vsock-port.md) | accepted |
