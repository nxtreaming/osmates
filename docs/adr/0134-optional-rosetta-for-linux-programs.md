---
status: proposed
date: 2026-10-31
---

# ADR-0134: A Linux machine runs x86_64 programs through Rosetta when the person turns it on

## Context

- Virtualization.framework shares Rosetta with an arm64 Linux guest through `VZLinuxRosettaDirectoryShare` on a
  virtio-fs device. Its class property `availability` answers `notSupported`, `notInstalled` or `installed`; its
  initializer fails when Rosetta is not available; `installRosetta` "prompts the user through the download and install
  flow"; from macOS 14 its caching options name a socket for a Rosetta daemon.
- Apple's "Running Intel Binaries in Linux VMs": "macOS 27 directly integrates support for Intel binary translation,
  without needing to install Rosetta", and "Testing for availability starting in macOS 27 always returns installed and
  installRosetta(completionHandler:) always returns immediately." OSMates needs macOS 27
  ([ADR-0003](0003-macos-27-minimum.md)). The macOS 27.0 release note "If Rosetta was previously installed, it is not
  automatically restored after upgrading to macOS 27.0" (163213094) concerns Rosetta for Mac apps: on a Mac with 27.0.1
  the Linux runtime belongs to macOS's own data package, not to the Rosetta package.
- The same article's guest steps: mount the tag, then `update-binfmts --install rosetta` with the x86_64 ELF magic and
  mask, `--credentials yes --preserve yes --fix-binary yes`. Statically linked programs run as they are; dynamically
  linked ones need their libraries in the guest. It gives no guest step for the caching daemon. It also says: "The
  remaining steps required to activate Intel binary translation in a Linux guest aren't commands that your app can
  execute or that you can script from inside your application to a Linux VM; someone must perform them either
  interactively or as part of a script while logged in to the Linux guest. You must communicate these requirements to
  someone using your app." The framework gives the host app no way into the guest. OSMates' guest agent is a program
  inside the guest, set up with the machine and running there as root; it performs the steps when the person turns the
  setting on, and the guide gives the person the steps to run by hand.
- `update-binfmts` comes from a package cloud images do not carry. It writes the kernel's
  `/proc/sys/fs/binfmt_misc/register` (Linux `binfmt-misc.rst`): `:name:type:offset:magic:mask:interpreter:flags`.
  `C` takes the program's credentials and implies `O`; `F` opens the interpreter when the entry is registered, so it
  stays available "regardless of how the environment changes" (mount namespaces, chroots, containers). Later entries
  match first; a name already registered fails with `EEXIST`.
- systemd-binfmt, run without arguments, flushes every entry and registers those of the binfmt.d files, `/run/binfmt.d`
  among them. Debian restarts it whenever a package installs a file in `/usr/lib/binfmt.d`.
- Docker applies a restart policy only after a container has started successfully, so a container that meets a guest
  without the entry at boot stays down.
- The guest agent runs as root and already mounts the shares device that the worker gives every machine
  ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md)). Its unit is a plain service in `multi-user.target`.
- Saved memory restores only into a configuration it is compatible with; a suspension and a snapshot with memory
  already record whether their run had the macOS tools share (ADR-0093 point 13). A snapshot's memory that does not
  load leaves osmatesd booting the reverted disk.
- Linux's virtio-fs answers a mount of a tag the machine does not have with `EINVAL` ("tag not found").
- One public report: a kernel with 16 KiB pages in a Virtualization.framework guest could not run Rosetta. Debian 13
  ships one, and Debian machines may move to it
  ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)).

## Decision

1. **The setting.** `config.json` has `rosetta`, absent and off by default, for Linux machines on
   Virtualization.framework only. It adds a device, so it changes only while the machine is shut down: a running,
   suspended or reverting machine refuses it as it refuses a CPU change. Any other machine refuses it: "Rosetta runs
   x86_64 Linux programs, so only a Linux machine on Virtualization.framework has it." Agents cannot change it
   ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)). Every clone keeps it; a revert leaves it. A spec file
   may say `rosetta`. A change is a `settingsChanged` event and an audit line `rosetta`.
2. **The share.** For a run whose spec has `rosetta`, the worker appends one more virtio-fs device, tag `rosetta`, with
   `VZLinuxRosettaDirectoryShare()`, after the shares device, so the other devices keep their order. It sets no caching
   options. An initializer that fails anyway fails the start with its error.
3. **Availability at each start.** `osmatesd` reads `VZLinuxRosettaDirectoryShare.availability` at each launch of a
   spec with `rosetta`. Without `installed` the machine starts without the share, and its start's detail, a
   `rosettaUnavailable` event and `vm info` say why: "Rosetta for Linux isn't installed on this Mac", or "this Mac
   doesn't support Rosetta for Linux", with no install step: on macOS 27 Rosetta for Linux comes with the system, and
   `softwareupdate --install-rosetta` installs only the Rosetta that runs Intel Mac apps. OSMates never calls
   `installRosetta`. A Debug `osmatesd` takes the answer from its
   defaults key `TestRosettaAvailability` (`notInstalled` or `notSupported`) when set, for testing, as
   `TestRoomToRun` does ([ADR-0104](0104-shared-errors-and-recovery-actions.md)); a release
   build has no such key.
4. **Saved memory.** A suspension and a snapshot with memory record `rosetta`: whether their run had the share. A resume
   and a revert to memory take the share as recorded, whatever the setting says now; the next cold start follows the
   setting. A suspension recorded with the share, on a Mac that answers anything but `installed`, is refused before a
   worker starts, with the reason and the action that starts it from its disk; the suspension stays until then. A
   revert to such a snapshot starts the reverted disk instead, as when its memory does not load, and says why.
5. **The guest.** The Linux agent, as root:
   - mounts the tag `rosetta` read-only, `nosuid` and `nodev` at `/run/osmates/rosetta` first, unless the tag is
     mounted somewhere already; a mount the kernel answers with `EINVAL` means the machine has no share (virtiofs
     answers a tag it does not have so), and the agent stops there without touching binfmt_misc;
   - mounts binfmt_misc at `/proc/sys/fs/binfmt_misc` when `register` is missing there, and names a kernel without it;
   - counts an enabled entry `rosetta` that names `/run/osmates/rosetta/rosetta` as its own; counts an enabled entry
     `rosetta` whose interpreter lies on a virtio-fs mount of the tag `rosetta` as the guest's own, which also serves;
     names a disabled entry, or one for another interpreter, and leaves it;
   - mounts the tag at `/run/osmates/rosetta` if the guest's own mount elsewhere was all there was;
   - writes the line below to `/run/binfmt.d/zz-osmates-rosetta.conf`, so that a later systemd-binfmt registers it
     again, after the guest's packaged files, and then to `register`, reading the entry again on `EEXIST`:
     `:rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/run/osmates/rosetta/rosetta:PCF`,
     Apple's magic, mask and flags;
   - after a restore, when asked `again`, removes its entry, detaches the mount and does all of it anew, so new
     programs open the runtime by a fresh lookup. The kernel keeps a tag's superblock while an x86_64 program from
     before the save holds it, so the mount is a fresh session only once none runs.

   `/run` and the kernel's entry end with the boot, so turning Rosetta off leaves no mount and no binfmt_misc entry
   after the next boot; the unit stays and finds no share. The Windows and macOS
   agents answer `-32007`.
6. **When it runs.** At each boot from the machine's second, `osmates-rosetta.service`, which the seed's per-boot
   script writes and enables on every systemd guest, runs `osmates-agent rosetta` after systemd-binfmt and before
   `sysinit.target`, so every service and every container restart policy finds the entry. In the boot that writes the
   unit, Rosetta comes only when the agent connects. Without the share it does nothing past the one mount. An error
   exit goes to the journal without failing the unit; a mount that hangs past the unit's 10 seconds fails it, and the
   boot goes on, since nothing requires it. The worker also asks `rosetta/register` each time the agent
   connects, before it hands the agent out, for at most 10 seconds, so a command right after the start finds the
   entry; after a restore it asks with `again`. OpenRC guests register only then.
7. **What the host keeps of the answer.** `rosettaRegistered`, which says whether the guest's own entry serves, once a
   run, and `rosettaNotRegistered` with the guest's reason once for each new reason; the worker sends its last answer
   again after a rejoin. An answer that comes after the worker's 10 second wait still counts up to 30 seconds after
   the request. `vm info --json` and `vm_info` carry `rosetta` for every Linux machine on
   Virtualization.framework: the setting, the Mac's answer (at the start while it runs), whether this run has the share
   and the guest's answer, and while the machine is suspended whether its saved memory has the share. The reason is
   guest text ([ADR-0102](0102-guest-content-is-marked-and-bounded.md)).
8. **Surfaces.** `vm set --rosetta | --no-rosetta`. `vm info` and `vm_info` show a Rosetta line while the setting is on,
   or while a resumed or suspended run differs from it, from "Rosetta: on, for x86_64 Linux programs from the machine's
   next start." to "Rosetta: on; the guest runs x86_64 Linux programs through it." A suspended machine's line says what
   its resume does: it has Rosetta, it goes without, or it starts only from its disk on a Mac without Rosetta.
   `vm_info`'s description stays as it is ([ADR-0120](0120-mcp-tool-list-size-budget.md)). Machine
   Settings > Hardware, for Linux machines: "Run x86_64 programs with Rosetta" in the section that is disabled while the
   machine runs or is suspended, with a caption, and a line when the Mac lacks Rosetta, when a suspension with Rosetta
   can only start from its disk, or when the guest did not set it up. No creator option: a new machine stays stopped
   until it is started.
9. **Nothing that needs x86_64 Linux.** No x86_64 image, library, container runtime or emulator is installed or
   offered; no caching daemon; no patched kernel.

## Consequences

- On macOS 27 a Mac always answers `installed`, so the start without Rosetta happens only through the Debug key. A
  later macOS that answers otherwise (macOS 28) takes the same path with no new code.
- A machine with Rosetta has one more virtio-fs PCI device. Library machines match their network by MAC address; an
  image that matches its interface by name may see another name. Integration checks compare the names.
- Every systemd library machine's boot unit tries the mount once a boot; on a machine without the share the kernel logs
  that the tag `rosetta` was not found, and the unit ends at once.
- Static x86_64 programs run; dynamic ones need their x86_64 libraries in the guest, which containers bring.
- The kernel matches the newest entry first. At boot the unit registers after systemd-binfmt, and a rerun of
  systemd-binfmt (a package that adds a binfmt.d file restarts it) registers files in name order, where
  `zz-osmates-rosetta.conf` comes after qemu-user's and other packaged files: Rosetta serves first either way. An
  x86_64 handler the guest registers by hand afterwards serves until the next boot or rerun; OSMates' entry stays, and
  `vm info` cannot tell.
- A guest without the agent sees the share and registers nothing; the guide gives the commands to run by hand, and the
  agent later counts that entry as the guest's own.
- `vm info` shows the guest's last answer; an entry the guest removes by hand shows again only at the next connection.
- The C flag runs Rosetta with a setuid x86_64 program's credentials inside the guest, as Apple's steps ask.
- Translations are not cached, so a program's first runs are slower than with the daemon.
- Whether Rosetta runs under a kernel with 16 KiB pages remains unverified. Until then nothing checks the page size; if it does not run there and Debian machines move to such a kernel, the agent's refusal
  and the Hardware pane's note follow.
- If the framework cannot save a configuration with the share, a machine with Rosetta cannot be suspended or keep its
  memory in snapshots: Suspend is not offered, a Mac sleep pauses it and a logout shuts it down (ADR-0064).

## Alternatives

- cloud-init writing a binfmt.d file and a mount unit on the disk: it runs at the first boot while the setting changes
  later, its files stay after the setting goes off, and the host learns nothing.
- Registering only when the agent connects: services and containers that start at boot run before it.
- Ordering services after the agent: its unit counts as started once it forks, before any registration.
- `update-binfmts` in the guest: the package is not there, and the kernel's file does the same.
- The share on every Linux machine with the switch only in the guest: off would still hand the guest Rosetta, and
  saved memory would keep a device the setting does not name.
- Installing Rosetta for the person, or an Install button: never without the person, and on macOS 27 nothing is
  missing, so the button would never show.
- Caching options: Apple documents the host's half only; the guest would run a daemon whose interface is not
  documented.
- Apple's TSO kernel patch: a kernel OSMates would build and ship.
- On by default: Rosetta is optional, and an agent's machine gets no more than the person gives it.

## Amendments

- This decision changes [ADR-0032](0032-agent-protocol-2.md): adds `rosetta/register`, which the Windows and macOS agents answer with
  `-32007`;
- This decision changes points 6, 8 and 9 of [ADR-0079](0079-snapshots-and-machine-settings.md): the `rosetta` setting, changed while the
  machine is shut down, in the Hardware pane and as `vm set --rosetta`;
- This decision changes point 16 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) and point 13 of
  [ADR-0093](0093-daemon-updates-restore-running-machines.md): a suspension and a snapshot with
  memory record whether their run had the Rosetta share, and a resume or a revert to that memory keeps it so;
- This decision changes [ADR-0090](0090-linux-machines-from-arm-disk-images.md): the seed's per-boot script also writes and enables
  `osmates-rosetta.service`.
- Amended by [ADR-0187](0187-linux-on-the-engine.md): a Linux machine on OSMates' own engine has no Rosetta, which
  the engine table says and `vm set --rosetta` refuses.
- The mount, 2026-11-22: virtio-fs carries no labels, so SELinux reads the runtime as `unlabeled_t`, which `container_t`
  may not `map`, and a program in a container exits 139. When SELinux runs and its policy has
  `system_u:object_r:container_ro_file_t:s0`, checked through `/sys/fs/selinux/context` as libselinux's
  `security_check_context` does, the agent mounts the tag with that `context=`. The reference policy's `container.te`
  gives `container_domain` `exec_file_perms`, which has `map`, `execute` and `execute_no_trans`, on
  `container_ro_file_t`, and container-selinux gives it `map` and `execute` too; unconfined domains may map and execute
  any `file_type`, which `files_mountpoint` makes it. Another policy, or none, mounts as before, and so does a policy
  that refuses the label to the agent (`EACCES` or `EPERM`), so Rosetta stays for programs outside containers.

Tests: `IntegrationTests.CloudImages`, `RosettaTests`, `MachineConfigurationTests`, `MachineSettingChangeTests.rosettaChangesWhileStopped`, `VirtualMachineSpecTests.rosettaNeedsLinuxOnVirtualization`, `SuspensionTests.recordsRosetta`, `SnapshotRecordTests.recordsRosetta`, `VirtualMachineEventTests.rosettaEvents`, `AuditDetailTests.recordsRosetta`, `CloudInitSeedTests.bootUnitRegistersRosettaBeforeSysinit`, `VirtualMachineSupervisorRosettaTests`, `VirtualMachineRunnerRosettaTests`, `MachineLibraryTests.clonesKeepRosetta`, `AgentGateTests.agentsCannotTurnOnRosetta`, `VirtualMachineConfigurationBuilderTests`, `GuestAgentClientTests`, `agent-replies`, `VirtualMachineToolboxRosettaTests`, `MachineSettingsModelTests`, `SurfaceParityTests`, `ExplanationTextTests`, `CommandLineRecoveryTests.savedMemoryWithRosettaOnAMacWithoutItPrintsTheStartFromDisk`, `GuestFieldsTests`, `HostileGuestTests.fillsEveryGuestField`, `MachineSettingsUITests.testHardwarePaneTurnsOnRosetta`, `MachineConfigurationTests.rosettaIsOffWhenAbsent`, `MachineConfigurationTests.onlyALinuxMachineTakesRosetta`, `VirtualMachineConfigurationBuilderTests.addsTheRosettaShareLast`, `VirtualMachineConfigurationBuilderTests.addsNoRosettaShareWithoutTheSetting`, `VirtualMachineConfigurationBuilderTests.aRosettaShareThatCannotBeMadeFailsTheStart`, `VirtualMachineConfigurationBuilderTests.makesTheRealRosettaShare`, `GuestAgentClientTests.registersRosetta`, `GuestAgentClientTests.aRefusalIsTheGuestsWordsCut`, `GuestAgentClientTests.closesTheConnectionOnAnAnswerWithoutByGuest`, `MachineSettingsModelTests.setsRosettaOnlyForLinux`, `MachineSettingsModelTests.aSuspensionWithRosettaOnAMacWithoutItStartsOnlyFromItsDisk`, `runsAnX86ProgramThroughRosetta`, `runsTheFixtureOnFedoraWithSELinux`, `mounts_the_share_with_a_label_containers_map_under_selinux`, `mounts_the_share_without_a_label_otherwise`, `main_takes_setup_and_session_on_macos_only`, `validate`.
