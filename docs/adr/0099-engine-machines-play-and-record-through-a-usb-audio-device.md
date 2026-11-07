# ADR-0099: Engine machines play and record through a USB Audio Class 2 device

- Status: accepted. Roadmap WE-07. Amends:
  - [ADR-0020](0020-hypervisor-devices.md) point 5: nine root hub ports, a port's newest slot owns it, isochronous
    transfers and their bounds, MFINDEX on the guest's counter and its wrap events;
  - [ADR-0023](0023-optical-discs.md) point 2: sound on port 9 of nine; discs keep ports 4 to 8;
  - [ADR-0048](0048-the-machine-window.md) points 3 and 4: Machine > Sound and the window's Sound item;
  - [ADR-0055](0055-windows-suite-on-a-base-install.md) point 1: the `sound` step after `display`;
  - [ADR-0057](0057-device-ids.md)'s table: `1209:0004` is the audio device;
  - [ADR-0064](0064-hypervisor-memory-and-suspend.md) points 9 and 10: the audio device's state, the isochronous
    endpoints, and the scheduler parked by the quiesce;
  - [ADR-0070](0070-engine-threads-run-at-user-initiated-qos.md) point 1: the xHCI's isochronous thread runs at
    user-initiated QoS too;
  - [ADR-0079](0079-snapshots-and-machine-settings.md) points 6, 8 and 9: `mute` and `microphone` join the setting
    changes, the Sound pane, `vm set`'s flags;
  - [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md) point 2: settled microphone states
    are recorded events;
  - [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md) point 7: the `xhci` target takes Isoch TRBs,
    with OSMates Audio on port 9 and the scheduler's wakes, and `usb-audio` fuzzes the device and the machine's sound
    behind it.
  Decision 1 is amended by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): sound keeps
  port 9, of ten; the relative mouse is on port 10.
  Points 10 to 13 are amended by
  [ADR-0144](0144-a-macos-machine-on-virtualization-plays-and-records-with-the-sound-it-started-with.md) (2026-11-03):
  macOS machines on Virtualization.framework take `mute` and `microphone` from their next start, without
  measures of the guest's sound; there the guest records silence under a lease because a run launched with a lease has
  no source and a run that records the Mac takes no lease.
  The window's menu is amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 15): Sound is in the I/O menu, I/O > Sound, built by the same `MachineMenus.fillSound`
  as the toolbar's Sound item: Mute and Microphone, checked as the machine has them, then under Status what the Mac does
  with each. Evidence: `MachineWindowMenusTests` (`soundChecksItsSwitchesAndSaysWhatTheMacDoes`,
  `soundThatDoesNotChangeOnlyShows`), `EngineMenuUITests.testSoundMenuMutesTheMachine`.
- Date: 2026-10-28
- Evidence: `USBAudioDeviceTests`, `IsochronousScheduleTests`, `IsochronousSchedulerTests` (the thread's name and
  QoS, its start, its early wake for an earlier target only, its 50 ms rechecks while the guest's counter stands
  still, its park and its stop), `XHCITests` (among them `linkTRBsCountAgainstTheWake`, `holdsAtMost896JudgedTDs`,
  `failsATDWhoseEndpointWentAwaySinceItRang`, `aWrapWhileEventsBackUpWaitsForTheNext`,
  `restoresAnEndpointWhosePayloadSoftwareLeftZero`, `movesAPortToItsNewestSlot` and, with the scheduler's thread,
  `theThreadMovesATDOnceEventsAreRead`), `DeviceStateTests`, `SoundRateTests`, `MachineSoundTests` (among them
  `triesTheMacsInputAgain` and `dropsWhatAPauseLeft`), `MicrophonePolicyTests`, `SoundSettingsTests`,
  `SampleRingTests`, `InputConverterTests`, `OutputWriteTests`, `AuditDetailTests`, `VirtualMachineEventTests`,
  `VirtualMachineRunnerTests` (`tellsTheMachineOfALeaseBeforeARestoredGuestRuns`), `VirtualMachineSupervisorTests`,
  `MachineLibraryTests`, `JobQueueTests.aThrowawayRunIsMuted`, `AgentGateTests` (`anAgentLearnsNoMacSoundDevice`,
  `anAgentsCloneIsMuted`), `MachineSettingsModelTests`, `VirtualMachineToolboxSoundTests` and
  `VirtualMachineToolboxTests.agentsLearnNoMacSoundDevice`, `PrivacyLogTests`, `PowerAssertionsTests`;
  `HypervisorFuzzTests` with the `xhci` target's `seed-audio-streams` and `seed-audio-bounds` and the `usb-audio`
  target's `seed-enumeration` and `seed-streams`; the day-1 enumeration probe on a clone of `winbase-dd8add0`
  (Windows 11 on Arm, build 26300) and on Ubuntu 26.04 on the engine, which took shape A. Review found, and this ADR
  fixed before its merge: Link TRBs that cost the scheduler's wakes nothing, with a fresh 2^16 for each endpoint; a
  wrap check that came back at once while events backed up; an older slot's isochronous endpoint that halted; a Max
  ESIT Payload a restore refused; a microphone that stayed unavailable after one failed start of the Mac's input, and
  a backlog of the Mac's input after a pause of the guest's capture; the Mac's device names in the info resource; the
  lease reaching a restored guest only after it ran; the sample ring freed twice when the Mac's output or input did
  not start. The first run of `usb-audio` found standard replies, such as GET_STATUS's two bytes, that went whole to a
  setup asking fewer; the device now cuts every reply to wLength, as the other USB devices do (`crash-557488764e2c`,
  `USBAudioDeviceTests.cutsEveryReplyToItsLength`). Then nothing more: 60 seconds of the harness's own mutation ran
  1,214,106 inputs of `usb-audio` and 82,747 of `xhci`, and `make fuzz FUZZ_SECONDS=60 FUZZ_TARGETS=xhci,usb-audio`
  247,554 of `usb-audio` to a coverage of 2,424 and 46,712 of `xhci` to 5,358. To come, in the group run after the
  merge:
  `IntegrationTests.HypervisorEngine.playsAndRecordsThroughUSBAudio` (Ubuntu 26.04, `snd-usb-audio`),
  `IntegrationTests.CoreAudioSound`, the Windows suite's `sound` and `device-ids` steps, the scheduler's wake
  lateness on a quiet and a loaded Mac, the worker's CPU while Windows plays, each endpoint's first TDs, and whether
  step 8 ran.

## Context

Windows machines on the engine had no sound. Windows has no in-box virtio-sound driver and virtio-win has none.
USB Audio Class 2 has in-box drivers on both guests: Windows' `usbaudio2.sys` since 10 1703 and Linux'
`snd-usb-audio`. Microsoft documents what its driver takes: "The driver supports one single clock source only. If a
device implements multiple clock source entities and a clock selector, the driver uses the clock source that is
selected by default."; "There's currently limited support for devices using a shared clock for multiple endpoints.";
asynchronous OUT with an explicit feedback endpoint only; packets within one audio slot of nominal; alternate
setting 0 without endpoints; a fixed clock with Sampling Frequency GET CUR and GET RANGE. Linux' UAC2 gadget has one
fixed clock per direction and no selector, streams on Windows 10, and sends high-speed feedback as Q16.16 frames per
packet, which Windows and macOS read so and Linux detects.

A day-0 check on a throwaway clone of the Windows suite's base found `usbaudio2.sys` and `usbaudio2.inf` in Windows 11
on Arm. A day-1 probe, before any isochronous code, gave the engine port 9, the device's descriptors, its class
requests and alternate settings. Windows bound the function's `MI_00` to `usbaudio2.inf` without a problem code and
listed `Speakers (OSMates Audio)` and `Microphone (OSMates Audio)`; it asked each clock's frequency, RANGE then CUR,
never its validity or a SET CUR, and opened and closed both streams' alternates. Ubuntu 26.04's kernel 7.0.0-38 had
`snd-usb-audio` in `linux-modules`, bound the three interfaces and listed playback, 2 channels, asynchronous with sync
endpoint `0x81`, and capture, 1 channel, asynchronous, both 16-bit at 48 kHz.

The engine's xHCI had no isochronous transfers. Its MFINDEX counted `ContinuousClock`, which runs on through the
holds that freeze the guest's counter and over host sleep, and it posted no wrap event. Its eight ports were taken
by the keyboard, the tablet, the serial port and up to five discs, whose first port Windows Setup's boot option
names. All its transfer work so far was paced by the guest's doorbells on the vCPU thread: Address Device did not
check whether another slot held the port, Configure Endpoint took any type and interval the guest wrote, and a TD
had no cap on its TRBs. Isochronous work runs on a clock instead, so what the guest writes would decide how much work
a host thread does every millisecond.

[ADR-0070](0070-engine-threads-run-at-user-initiated-qos.md) runs the engine's threads at user-initiated QoS and
rejects user-interactive and `thread_policy_set`.

On the Mac three clocks meet: the guest's bus, the output device and the input device. Every worker shares one bundle
identifier, so one microphone grant covers every machine, agents' included, as a protected folder's grant for a share
already does ([ADR-0043](0043-shared-folders.md) point 7). The macOS 27 SDK adds realtime-safe initializers for
`AVAudioSourceNode` and `AVAudioSinkNode`, which the compiler checks as nonblocking and the header calls preferred;
they are unavailable in Swift: "Swift is not supported for use with audio realtime threads".

## Decision

1. **Device.** Every engine machine has one high-speed composite device, `OSMates Audio`, `1209:0004`, on root hub
   port 9: the ID the table no longer used. The root hub has nine ports; discs keep ports 4 to 8. An IAD (class 01,
   subclass 00, protocol 0x20) groups AudioControl (interface 0), the speaker's AudioStreaming OUT (1) and the
   microphone's AudioStreaming IN (2). Clock 1 feeds the speaker's path, clock 2 the microphone's, both internal and
   fixed at 48 kHz, with no selector: shape A, 226 bytes at high speed, as the probe took it. No feature unit: the
   guest's volume is software, the Mac's is final. No hot plug.
2. **Formats and endpoints.** Speaker PCM 16-bit stereo, microphone PCM 16-bit mono, 48 kHz, one alternate setting
   each. OUT `0x01` asynchronous, 196 bytes every 1 ms, with feedback IN `0x81`, 4 bytes every 1 ms; IN `0x82`
   asynchronous, 98 bytes every 1 ms. The clocks answer Sampling Frequency GET CUR and GET RANGE; anything else
   stalls, a SET CUR too.
3. **Drift.** The speaker's feedback comes from a PI loop on the Mac-side ring's level, 47 to 49 frames a packet in
   Q16.16. Microphone packets carry 47, 48 or 49 frames by the level of its ring. Muted, without a Mac device or with
   the test file host, the device runs on the bus clock: feedback exactly 48.0, packets of 48 frames.
4. **Isochronous transfers.** A doorbell judges the TDs it finds, as a controller judges a TD when it fetches it: SIA
   TDs go back to back, or from the first boundary at least IST ahead of the doorbell when a stream starts or after an
   empty ring; Frame ID TDs go to their frame when it lies within [now + IST + 1, now + 895] frames at the doorbell.
   A TD outside the window or for an interval already taken gets Missed Service. A scheduler thread moves each TD's
   data at its time, late or not, so a late wake misses nothing. An empty ring at its service time gets one Ring
   Underrun or Overrun and waits for the doorbell. Isochronous endpoints never halt on the bus: an older slot's TD
   ends with USB Transaction Error and its endpoint goes on to the next. IST is two frames.
5. **Bounds.** Isochronous TDs move only on endpoints the port's device declares isochronous in its current alternate
   setting, at no shorter interval than its descriptor's; elsewhere they end with TRB Error, at the doorbell, or when
   their time comes if software set another alternate since. The newest slot addressed to a port owns it; an older
   slot's transfers end with USB Transaction Error. A TD has at most 8 TRBs and one packet; past either it ends with
   TRB Error and its endpoint goes to Error until software moves its dequeue pointer. An endpoint holds at most 896
   judged TDs. A doorbell fetches at most 2^16 TRBs, Link TRBs among them
   ([ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md) point 9); a wake fetches at most 1024 to
   judge, Link TRBs among them, for every endpoint together and only on declared ones, and moves at most 1024. A
   restore fetches each saved judged TD within 2^16 TRBs, as its doorbell or wake did. A Max ESIT Payload that
   software left zero is taken as the packet size, burst and Mult give it, at most the context's 24 bits. While events
   wait for room, no isochronous TD is served and no wrap event posted; when room returns each endpoint skips the
   intervals that passed and posts one Missed Service.
6. **Scheduler.** One thread per controller, `xHCI isochronous`, at user-initiated QoS, as the vCPUs, waking at each
   target of guest time while a stream runs, every 50 ms while the guest's counter stands still, and parked when no
   stream runs, while a save quiesces the controller and once it stops. It waits on a semaphore with a deadline of
   the host's uptime clock, so a doorbell with an earlier target wakes it. Each wake lets the device read the Mac's
   frames outside the controller's lock, then moves data under it. The worker's latency-critical activity keeps App
   Nap off and idle sleep allowed.
7. **MFINDEX.** It counts the guest's counter from Run/Stop: it stands still while a hold freezes the guest and does
   not jump over host sleep, and a save keeps the counter at Run/Stop. With EWE set, an MFINDEX Wrap Event goes out at
   each wrap of the guest's counter, through a check that comes back until the counter got there; a wrap while
   events wait for room passes unposted, and the check comes back at the next one.
8. **Mac side.** An adapter, `OSMatesAudio`, on `AVAudioEngine`, with the ring and the two realtime blocks in an
   Objective-C target, `OSMatesAudioRealtime`, built on the realtime-safe initializers with function-effect warnings
   as errors. The worker maps the adapter's objects into the engine's sound host. Output and input are separate
   engines on the Mac's default devices, which they follow; the input engine exists only while the guest captures
   and takes the input's first channel, which `AVAudioConverter` brings to 48 kHz 16-bit mono. The I/O buffer is 256
   frames, the ring's target 10 ms. The microphone's frames wait in the worker at most 20 ms: what the Mac's input took
   while the guest paused its capture goes, oldest first. An adapter whose output or input does not start throws and
   leaves nothing behind.
9. **Settled use.** Output starts at the guest's first nonzero frame, at most once a second, and stops after 30
   seconds of zeros or 2 seconds after the guest's OUT transfers stop. What the guest plays while the Mac's output
   starts, up to the ring's 10 ms target, plays first, so the ring starts at its target. Capture is wanted only while
   IN transfers flow and stops 2 seconds after they stop. Both go by the host's time, so a held guest's streams stop
   too. The Mac's streams start and stop on a queue of the machine's sound, never with the controller's lock held.
10. **Microphone.** Off on every new machine and every clone. Off, the guest records zeros and macOS is never asked.
    The worker asks macOS when the person turns the microphone on for a running or paused machine, or at the first
    capture of a machine started with it on, when macOS has not answered; the guest records zeros until a yes. While
    an agent's lease drives the machine the guest records zeros and macOS is not asked; the worker tells the machine
    of the lease, apart from the settings, before the guest starts or a restored one runs. When the Mac's input does
    not start, the microphone is unavailable and the problem reported once; while the guest captures it is tried again
    a second later each time, and at once when the person turns the microphone off and on. The rules are a pure domain
    type, `MicrophonePolicy`. The worker holds the microphone, with `com.apple.security.device.audio-input` and
    `NSMicrophoneUsageDescription`; osmatesd and the app never open it.
11. **Mute.** Muted, the Mac hears nothing, but the guest's sound is still taken and measured. Machines an agent
    makes or clones, throwaway runs and the agent-sandbox preset start muted; the person's do not, and the person's
    clones keep their source's.
12. **Settings.** `config.json` has `sound` (`muted`, `microphone`); on an engine machine its absence means muted with
    the microphone off. `mute` and `microphone` change at any time through `osmates vm set --[no-]mute
    --[no-]microphone`, Machine Settings' Sound pane, the window's Sound item and Machine > Sound: the worker applies,
    osmatesd records; a spec-file machine takes them too. Machines on Virtualization.framework refuse them. MCP reads
    them in `vm_info` and changes nothing.
13. **Status.** `vm info` shows the frames each stream took, the output's peak, its Mac device and underruns, OSMates'
    share of the latency beside the device's, the microphone's state and macOS's answer; `vm_info` shows the same
    without the Mac's device names, in its text and its structured content, as does the `osmates://<vm>/info`
    resource, and osmatesd's gate leaves them out of every agent's machine info. The window shows the settings, the
    microphone's state and the Mac's devices, which change only when they settle. `vm events` shows settled microphone
    states and sound problems.
14. **Audit.** The trail records the `mute` and `microphone` changes and each settled microphone state.
15. **Saved states.** The audio device saves its standard requests' state and alternate settings; the xHCI saves each
    endpoint's type and payload, each isochronous endpoint's judged TDs and last target, and each port's slot. The
    Mac side starts again once the restored guest's transfers flow. Settings are not part of a snapshot: a revert keeps
    today's mute and microphone.
16. **Tests' file host.** A Debug worker reads `TestSound`, a folder for its machine's identifier, at each stream
    start: the guest's output goes to `output.raw` and its microphone reads `input.raw`, which `vm info` names as the
    device `TestSound files`, with no permission asked. A Release build never reads it.

## Consequences

- Windows and Linux guests play and record with their own drivers. Windows names the endpoints
  `Speakers (OSMates Audio)` and `Microphone (OSMates Audio)`.
- Whatever the guest writes, the isochronous thread moves at most the audio device's three endpoints' packets, about
  three TDs a millisecond.
- The xHCI has what WE-16's passthrough needs for isochronous devices; plugging and unplugging are WE-16's, and port 9
  stays sound's.
- OSMates' share of the latency is at most 25 ms each way: the output's ring keeps 10 ms, which its preroll starts it
  at, and the microphone's frames wait 10 ms, at most 20 ms after a pause of the guest's capture. The device's own,
  which Bluetooth raises, is shown beside it.
- One microphone grant covers every worker. A guest that escapes into any worker's process inherits it; the
  per-machine setting, off by default and on no clone, and the hold while an agent drives are the worker's code.
- A guest whose sound server keeps capture running gets the indicator on a machine with the microphone on; probing
  the device does not.
- A worker whose guest keeps a stream open wakes every millisecond, without keeping the Mac from idle sleep once the
  guest falls silent.
- Machines made before this change have the device, muted.
- The package has its first Objective-C target, kept to the ring and the two realtime blocks; `make lint` does not
  check it.
- `1209:0004` is a test ID of pid.codes, unregistered, as the table records.
- Memory snapshots and suspensions from before this change do not restore
  ([ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) point 12).

## Not chosen

- virtio-sound: no Windows driver. UAC1: full speed only, no clocks. Intel HDA: another vendor's IDs and codec.
- Two audio functions, each with one clock: the probe found Windows and Linux take one function with two clocks.
- A switch that removes the device: muting covers it. Hot plug: WE-16 brings it with passthrough.
- The isochronous thread at user-interactive QoS, an audio workgroup or a time-constraint policy: ADR-0070 keeps the
  engine at user-initiated, and the thread takes the controller's lock and reads guest memory, which a realtime thread
  must not. A measurement of misses on a loaded Mac would reopen it, after a longer IST and ring.
- `mach_wait_until` for the scheduler's waits: a doorbell could not wake it before its deadline.
- Judging Frame ID windows when the scheduler runs: a late wake would turn on-time TDs into Missed Service.
- Refusing a second Address Device on a port: a guest that re-enumerates without Disable Slot works on hardware.
- Asking for the microphone from the app or osmatesd: TCC keys the grant to the process that records.
- Capturing in osmatesd and handing frames to workers: a realtime path across processes, and a microphone that drops
  at every restart or update of osmatesd while machines run, for a boundary the per-machine setting already draws.
- A downmix of every input channel: an interface with many inputs buries the microphone on its first.
- Swift render blocks: the SDK's checked realtime initializers are C and Objective-C only. A hand-made AUHAL: the
  same C callback with more setup.
- Apple's voice processing on the Mac side: it changes what the guest records.
- An MCP tool for sound: settings stay the person's (ADR-0079).
