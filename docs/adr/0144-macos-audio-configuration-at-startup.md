---
status: proposed
date: 2026-11-03
---

# ADR-0144: A macOS machine on Virtualization.framework plays and records with the sound it started with

## Context

macOS machines on Virtualization.framework had no sound: the configuration had no audio device and the worker refused
`mute` and `microphone`.

The framework has one audio device, `VZVirtioSoundDeviceConfiguration`. Each stream takes one host object: an output
stream `VZHostAudioOutputStreamSink`, which plays on the device `AudioQueueNewOutput` uses, an input stream
`VZHostAudioInputStreamSource`, which records the device `AudioQueueNewInput` uses. No other sink or source exists.
Without a sink the framework swallows the guest's sound; without a source it gives the guest silence. Devices are
configuration only: nothing changes a running machine's streams. Apple's macOS sample gives its installer and its
machine one sound device and validates that configuration for save and restore.

The probes answered what Apple does not say. A restore into a configuration with another sink fails with
`VZErrorRestore`, "the file format is not compatible with this version of the OS"; the same sink restores, muted or
not. The framework's own service, `com.apple.Virtualization.VirtualMachine`, runs the device's I/O on the Mac, and asks
TCC for the microphone with the process that configured the machine as the responsible one. It has a Core Audio process
object from the start of a run whose output has a sink, and runs output 0.6 s after the guest starts to play; a muted
run has none. A silent guest leaves the Mac's output and its power assertion within 30 seconds.

An app that configures an input stream needs `NSMicrophoneUsageDescription`, which every worker has, with
`com.apple.security.device.audio-input`. OSMates' engine applies mute and microphone at once and gives the guest zeros
while an agent's lease drives the machine. Here a run's streams are fixed at its start, and a lease can start at any
time.

macOS 27's `VZCustomVirtioDevice` could carry a virtio-snd device of OSMates' own behind the engine's Mac side.

## Decision

1. **Device.** Every macOS machine on Virtualization.framework has one `VZVirtioSoundDeviceConfiguration` with an
   input stream and an output stream, in every configuration the worker builds: its runs, its creation's install and
   its set-up boots. The guest sees the same device whatever the settings, so a setting never changes the hardware a
   saved state holds. The domain's `takesSound` names the machines with sound: the engine's, and macOS.
2. **Streams.** Not muted, the output stream plays on the Mac's default output through `VZHostAudioOutputStreamSink`;
   muted, it has no sink and the Mac plays nothing. With the microphone on in this run, the input stream records the
   Mac's default input through `VZHostAudioInputStreamSource`; otherwise it has no source, the guest records silence
   and the Mac's input is never opened. A Mac without a default input device gets no source; the worker reads Core
   Audio's default input once a run, and only for a run that can have a source. No level, frame count, latency or
   device choice: the framework gives none.
3. **One choice a run.** osmatesd decides the run's `FrameworkSound` (`plays`, `records`) when it launches the machine,
   after its last wait and a sweep of expired leases, in the turn of its actor that makes the run's record, and puts it
   in the spec: `plays` unless muted, `records` with the microphone on and no lease on the machine, active or paused;
   a creation's boots neither. Whatever a spec file says of it is replaced. It holds until the run ends, whatever the
   settings do. A restarted osmatesd reads it from the worker's assignment.
4. **Settings.** `mute` and `microphone` change at any time through `vm set`, the Sound pane, the window's Sound item
   and Machine > Sound. The worker of a running or paused machine takes the setting without touching the device,
   osmatesd records it, and the next cold start takes it. `config.json` without `sound` means muted with the
   microphone off, as on the engine. A machine from a spec file takes both from its spec file when it starts, and a
   change is refused (`soundNotOnThisMachine`).
5. **ADR-0099's rules.** The microphone is off on every new machine and clone. Machines an agent makes or clones,
   throwaway runs and the agent-sandbox preset start muted; the person's clones keep their source's.
6. **Silence while an agent holds the lease.** A run launched while the machine has a lease, active or paused, has no
   source for the whole run, also after the lease ends. While a run records the Mac, osmatesd refuses every lease of
   the machine, new or renewed, with `controlRefusedForMicrophone`, before it takes the lease or a session's snapshot,
   until the run ends. The refusal follows the permission check, so an agent that may not see the machine learns
   nothing of its microphone. The person's own commands take no lease.
7. **Permission.** OSMates never asks macOS for these machines. macOS asks when the framework opens the Mac's input
   for a run with a source, with the worker's usage text, and one grant covers every worker. A run without a source
   never opens it, so a microphone that is off, a lease at the launch and a machine an agent made never bring a
   prompt. The status shows the worker's `recordPermission`, read and never requested, every 2 seconds while a run
   records and macOS has not answered.
8. **Saved states.** The framework restores no other sink, so a suspension and a memory snapshot keep their run's
   `FrameworkSound` as they keep Rosetta, and the resume or the revert takes it whatever today's settings say, a spec
   file's suspension too. The kept set is the one the worker built: its `source` says whether the input stream had
   one, which the worker reports to osmatesd and a restore builds again without reading the Mac's input, so a Mac
   that gained an input since adds none. A lease of a suspended machine whose saved run records is refused, and so is
   one while a revert restores such memory. A revert to such memory starts the reverted disk instead, with a start
   note, as memory that does not load does, while the machine has a lease, or when a program in the guest asked for
   it and the microphone is off now; the guest's notice says why.
9. **Status.** `vm info`, `vm_info`, the `info` resource, the window and the pane show the settings and the run's
   `thisRun`; a suspended machine's is the saved run's. The microphone reads `connected` while the run can record the
   Mac, `untilStop` when turned off while it still can, `nextStart` when on but not in this run and no agent drives,
   `heldForAgent` while an agent drives a run without a source, `denied` after macOS's no and `unavailable` for a run
   that records without a source, as on a Mac without an input. While the worker does not answer, `vm info` works the
   state out from the run's streams. The menu bar shows the microphone for `live`, `connected` and `untilStop`, and the app asks each
   running macOS machine's state once at a load. Settled states reach the events and the audit trail as ADR-0099 has
   them.
10. **Linux.** Linux machines on Virtualization.framework use the same code. Updated 2026-11-10: a Linux machine there
    has the device only where its creation gave it settings, which the Debian 13 desktop and Omarchy templates do
    (the amendment of that date below). The others refuse `mute` and `microphone` with "This Linux machine has no
    sound device: only machines on OSMates' own engine, and Debian 13 Desktop and Omarchy machines and their clones,
    have one."

## Consequences

- macOS guests play on the Mac's default output and, when allowed, record from its default input.
- On Virtualization.framework mute and microphone take effect at the next cold start; on the engine they stay
  immediate. A suspended machine resumes with the sound it was saved with.
- Turned off while the machine runs, the microphone still reaches the guest until it stops. The pane, the window and
  `vm info` say so, and Pause holds the guest.
- No agent drives a macOS machine whose run records the Mac, or whose suspension does. The person turns the microphone
  off and restarts it, or starts a suspended one from its disk. A program in the guest cannot bring the microphone back
  with a revert once the person turned it off.
- A run started while an agent's session holds the machine records silence, also once the session ends.
- `vm info` cannot say whether the guest plays or records, how loud or how late. Core Audio charges the I/O to the
  framework's service, which no public API ties to one machine, so the integration step watches it with one guest
  running.
- Existing macOS machines get the device at their next cold start, muted. Their memory snapshots and suspensions do
  not restore, as their saved hardware has no sound device; the start offers the start from the disk, as for any
  saved memory that does not load.
- A saved run with a source whose Mac has since lost its default input builds without the source, which may not
  restore either; the start from the disk is the way back there too. A saved run without a source restores without
  one whatever input the Mac has gained.
- A spec file's machine on Virtualization.framework shows its sound in its window, whose Mute and Microphone are off:
  its spec file decides both.
- The framework's process records under the worker's grant; the residual risk of one grant for every worker stays.
- No parser of guest bytes is added: the device is the framework's, in its own process.

## Alternatives

- A virtio-snd device of OSMates' own through `VZCustomVirtioDevice`: it would give live settings, the microphone restriction during a lease,
  levels and device choice through `OSMatesAudio`, but the framework already has a maintained device, and it adds a
  device model, a parser of guest bytes with its fuzz target, its own save and restore and realtime pacing on one
  serial queue; whether macOS's guest driver binds it is unknown. ADR-0073 turned down a virtio-blk of its own for the
  same costs, and the egress-filter decision rejected a network device.
- Restarting the machine when a lease starts: agents would lose the guest's state to take the lease.
- Saving, then restoring into another configuration at each lease: it writes the guest's memory each time, and the
  probe found the restore refuses another sink.
- Today's settings at a resume: the restore fails for any other sink.
- Muting the guest's input through its agent: the guest is what the rule keeps the microphone from.
- Switching the Mac's default input: it changes the whole Mac.
- Letting the lease through while the run records: it breaks ADR-0099 point 10.
- Refusing before the permission check: it would tell an agent without access that the machine records.
- Refusing the settings while the machine runs: the change is for the next start anyway.
- Leaving the device out of muted or agents' machines: the guest would lose its devices, and saved states their
  hardware.
- Asking macOS from the worker at the start: macOS asks when the framework opens the input, and an early ask prompts
  for runs whose guest never records.
- One device per stream, as Apple's Linux sample has: the macOS guest lists both streams of the one device.

## Amendments

- This decision changes points 10 to 13 of [ADR-0099](0099-engine-uses-usb-audio.md): macOS
  machines on Virtualization.framework take `mute` and `microphone` too, from their next start, with no measure of
  what the guest plays, and the microphone restriction while an agent drives is a run without the Mac's input and a refused lease;
- This decision changes point 9 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): a machine whose run records the Mac's
  microphone takes no lease;
- This decision changes points 3 and 4 of [ADR-0048](0048-the-machine-window.md) and point 8 of
  [ADR-0079](0079-snapshots-and-machine-settings.md): Machine > Sound, the window's Sound item and the Sound pane on
  those machines;
- This decision changes point 15 of [ADR-0111](0111-running-machines-in-menu-bar.md): the microphone
  symbol while a run can record the Mac, and the load's question for those machines;
- This decision changes point 16 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): a suspension and a memory snapshot record the run's
  streams, which its resume and its revert take;
- This decision changes point 11 of [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md): a
  program's revert to memory that records the Mac's microphone starts the reverted disk while the microphone is off.
- The window's menu is amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): Machine > Sound is I/O > Sound, one builder with the toolbar's Sound item, its
  changes still from the next start.
- Point 10, 2026-11-10: Linux desktops play and record from their creation.
  - Checked per image from the kernel packages each image installs. `debian-13-desktop` runs Debian's `generic` arm64
    image, kernel `6.12.115+deb13.1-arm64`: `CONFIG_SND_VIRTIO=m`, and `virtio_snd.ko.xz` ships in
    `linux-image-*-arm64`. Its `xfce4` depends on `xfce4-pulseaudio-plugin`, whose recommends `pulseaudio |
    pipewire-pulse` bring PulseAudio 17 with `pactl`. `omarchy` runs `linux-omarchy` 7.3 with `CONFIG_SND_VIRTIO=m`
    and PipeWire with WirePlumber. `ubuntu-26.04` runs `7.0.0-38-generic` with `CONFIG_SND_VIRTIO=m`, the module in
    `linux-modules` (26.04 has no `linux-modules-extra` on arm64). `fedora-44` runs `6.19.10-300.fc44` with
    `CONFIG_SND_VIRTIO=m`, but its module is in `kernel-modules`, which the Cloud Base Generic image leaves out: it
    has `kernel-core` and `kernel-modules-core`. Debian's `cloud-arm64` flavour has no sound at all.
  - Decision per image: `debian-13-desktop` and `omarchy` get the device. `debian-13`, `ubuntu-26.04` and the agents'
    template have the driver but are servers with no sound server, so they keep their hardware. `fedora-44` lacks
    the driver. A disk image's or an import's kernel is unknown, so neither gets the device.
  - Record: `MachineTemplate` gains `sound`, true for every engine and macOS template and for those two. The
    creation writes the settings of point 5 into `config.json` for such a template, and for a Linux machine on
    Virtualization.framework `takesSound` is having them. Clones keep them, so the device stays from the machine's
    first boot to its last. A spec file's Linux machine has the device when its spec says `sound`; the check that
    refused it goes.
  - Network name: the framework gives the network device slot 1 whatever else a configuration has. Linux guests'
    kernel logs show it at `00:01.0` with the next device at `00:05.0`, beside 5, 7 and 9 other devices; this
    decision's probe of 2026-11-03 shows macOS's `ethernet@1` with and without the sound device, which took a slot
    after the shares, vsock and graphics devices. The sound device takes a later slot, so the guest keeps `enp0s1`.
    cloud-init's network configuration matches the MAC address anyway, and it is written at a first boot that already
    has the device.
  - Without `virtio_snd`: no library image gives the device to a guest without the driver. A desktop guest that
    unloads or blacklists the module is left. Both desktops have 3D acceleration, which already rules out suspension
    and memory snapshots (ADR-0157). With it off, a suspension the framework does not restore makes the start offer
    the start from the disk, as any saved memory that does not load does. Whether the framework restores a
    suspension of such a guest is not measured yet.
  - Consequences: a Debian or Ubuntu server given a desktop through user-data has no sound; a later setting could
    add the device while the machine is shut down.
- Point 10 is amended by [ADR-0187](0187-linux-on-the-engine.md): a Linux machine on OSMates' own engine has the
  engine's USB audio device, so the refusal names those machines too.
- Points 1 and 10, 2026-11-22: a Linux machine on Virtualization.framework has two `VZVirtioSoundDeviceConfiguration`
  devices, an output-only one, then an input-only one, as Apple's Linux guide and its Audio article configure them;
  macOS keeps the one device with both streams. Linux's `virtio_snd` makes each stream of a device a PCM device of one
  card, numbered as the framework lists the streams, so the one device gave capture on PCM 0 and playback on PCM 1.
  PulseAudio's and PipeWire's profiles for a card without its own configuration open PCM 0 alone: the card had an input
  profile only and the default sink was `auto_null`, on Omarchy's PipeWire and on Xfce's PulseAudio. With a device per
  stream each card's PCM 0 is its stream, so the default sink and the default source are the cards'. The cards take two
  PCI slots after the network device's. A Linux desktop's saved state from before has other hardware; nothing is
  released.

Tests: `IntegrationTests.MacOS.checksMacOS`, `MachineWindowMenusTests.soundChecksItsSwitchesAndSaysWhatTheMacDoes`, `FrameworkSoundTests`, `SoundSettingsTests`, `VirtualMachineSpecTests`, `MachineSettingChangeTests`, `MachineConfigurationTests`, `VirtualMachineSoundDeviceTests`, `FrameworkSoundStateTests`, `VirtualMachineSupervisorFrameworkSoundTests`, `VirtualMachineSupervisorTests.aSpecFilesSuspensionResumesWithItsSavedSoundAndTakesNoLease`, `VirtualMachineSupervisorTests.anInstallationsBootsAreSilent`, `VirtualMachineSupervisorLeaseTests`, `AgentGateTests`, `MachineLibraryTests`, `MachineLibraryImportTests.anImportTakesItsSystemsTemplate`, `VirtualMachineRunnerTests`, `VirtualMachineRunnerSuspendTests.recordsTheRunsFrameworkSoundAsBuilt`, `MachineSettingsModelTests`, `MachineWindowModelTests`, `MenuBarContentTests`, `LibraryModelTests.asksTheMicrophoneOfARunningMacOSMachineWithItOff`, `VirtualMachineToolboxSoundTests`, `ServiceErrorTextTests.controlRefusedForMicrophoneSaysWhoCanChangeIt`, `ExplanationTextTests`, `PrivacyLogTests.findsTheFrameworksMicrophoneRequestOnlyWhenItCanPrompt`, `FrameworkSoundTests.aBuildHasASourceOnlyWhereTheRunRecordsAndTheMacHasAnInput`, `FrameworkSoundTests.aRunFollowsTheSettingsWhateverItsSource`, `SoundSettingsTests.aLinuxMachineWithoutSettingsRefusesSound`, `SoundSettingsTests.aLinuxDesktopTakesSoundWithItsSettings`, `SoundSettingsTests.takesSoundOnMacOS`, `SoundSettingsTests.onlyLinuxOnVirtualizationGoesWithoutSound`, `VirtualMachineSpecTests.aMacOSMachineOnVirtualizationTakesSound`, `VirtualMachineSpecTests.aLinuxMachineOnVirtualizationTakesSoundOnlyWithSettings`, `VirtualMachineSpecTests.theEngineTakesSoundOnEverySystem`, `VirtualMachineSpecTests.validateIgnoresFrameworkSound`, `MachineSettingChangeTests.muteAndMicrophoneValidateForMacOSOnVirtualization`, `MachineSettingChangeTests.theyAreRefusedForLinuxOnVirtualization`, `MachineSettingChangeTests.aLinuxDesktopTakesThem`, `MachineConfigurationTests.aMacOSMachineWithoutSoundIsQuiet`, `MachineConfigurationTests.aLinuxMachineOnVirtualizationHasNone`, `MachineConfigurationTests.aLinuxDesktopWithSettingsHasSound`, `MachineTemplateTests.onlyTheLinuxDesktopsHaveSound`, `FrameworkSoundStateTests.theEngineBuildsTheSourceOnceAndKeepsASavedRunsSet`, `VirtualMachineSupervisorFrameworkSoundTests.anExpiredLeaseDoesNotHoldTheInput`, `VirtualMachineSupervisorFrameworkSoundTests.infoWithoutTheWorkersAnswerKeepsTheRunsMicrophone`, `VirtualMachineSupervisorFrameworkSoundTests.aMemorySnapshotKeepsTheSourceTheWorkerBuilt`, `VirtualMachineSupervisorFrameworkSoundTests.aGuestsRevertToRecordingMemoryNeedsTheMicrophoneOn`, `VirtualMachineSupervisorLeaseTests.aLeaseIsRefusedWhileTheRunRecordsTheMac`, `VirtualMachineSupervisorLeaseTests.aRenewalIsRefusedToo`, `VirtualMachineSupervisorLeaseTests.aLeaseIsTakenOnceThatRunEnds`, `VirtualMachineSupervisorLeaseTests.aLeaseOfARunWithoutTheInputIsTaken`, `VirtualMachineSupervisorLeaseTests.aSuspendedRecordingRunTakesNoLease`, `VirtualMachineSupervisorLeaseTests.aLeaseTakenWhileTheLaunchWaitsLeavesTheInputOut`, `VirtualMachineSupervisorLeaseTests.aLeaseIsRefusedWhileARevertRestoresRecordingMemory`, `AgentGateTests.anAgentWithoutAccessLearnsNothingOfTheMicrophone`, `AgentGateTests.anAgentsStartOfAMacOSMachineHasNoInput`, `MachineLibraryTests.aPersonsMacOSMachinePlaysWithTheMicrophoneOff`, `MachineLibraryTests.anAgentsMacOSMachineIsMuted`, `MachineLibraryTests.anAgentsMacOSCloneIsMuted`, `MachineLibraryTests.aPersonsMacOSCloneKeepsItsSourcesMuteWithTheMicrophoneOff`, `MachineLibraryTests.aLinuxMachineOnVirtualizationHasNoSound`, `MachineLibraryTests.aPersonsLinuxDesktopPlaysWithTheMicrophoneOff`, `MachineLibraryTests.anAgentsLinuxDesktopIsMutedAndItsClonesKeepTheDevice`, `VirtualMachineRunnerTests.tellsAMacOSMachineOnVirtualizationWhetherAnAgentDrives`, `VirtualMachineRunnerTests.aConnectedMicrophoneAtTheStartIsRecorded`, `MachineSettingsModelTests.aMacOSMachineOnVirtualizationHasTheSoundPane`, `MachineSettingsModelTests.thePaneSaysThisRunKeepsItsSound`, `MachineSettingsModelTests.aLinuxMachineOnVirtualizationHasNone`, `MachineSettingsModelTests.aLinuxDesktopHasTheSoundPane`, `MachineWindowModelTests.aLinuxDesktopHasSoundFromItsSpec`, `VirtualMachineSoundDeviceTests.aLinuxDesktopHasAnOutputDeviceThenAnInputDeviceAndKeepsTheOthers`, `VirtualMachineSoundDeviceTests.aLinuxDesktopsDevicesAreTheSameWhateverTheSettings`, `VirtualMachineSupervisorFrameworkSoundTests.aLinuxDesktopsLaunchSetsTheRunsSoundAndAServersHasNone`, `IntegrationTests.LinuxDesktop`, `MachineWindowModelTests.aMacOSMachineOnVirtualizationHasSound`, `MachineWindowModelTests.aSpecFilesMacOSMachineOnlyShowsItsSound`, `MenuBarContentTests.connectedAndUntilStopShowTheMicrophone`, `MenuBarContentTests.nextStartAndHeldDoNot`, `VirtualMachineToolboxSoundTests.describesARunThatKeepsItsSound`, `VirtualMachineToolboxSoundTests.anAgentLearnsNoMacDeviceOnVirtualization`, `microphone`.
