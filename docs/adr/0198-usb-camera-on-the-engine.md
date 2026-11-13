---
status: proposed
date: 2026-11-13
---

# ADR-0198: A machine on the engine has a USB Video Class camera that shows the Mac's camera, while the person turns it on

## Context

Windows machines, and Linux machines on the engine ([ADR-0187](0187-linux-on-the-engine.md)), had no camera. The
engine refuses the Mac's own cameras: they stream isochronously, on the Mac controller's frame numbers, which the
guest's schedule does not follow ([ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) point 8).

USB Video Class 1.5 has inbox drivers on both guests: Windows' `usbvideo.sys` and Linux's `uvcvideo`. Its
specification and its payload specifications say what a camera needs:

- A video function is an interface collection that an Interface Association Descriptor groups, class `0E`, subclass
  `03` (UVC 2.4.1, 3.6), on a device of class `EF/02/01`. Its VideoControl interface (3.7) holds the terminals: a
  Camera Terminal (3.7.2.3) whose `bmControls` may be all zero, and an Output Terminal of type `TT_STREAMING` (3.7.2.2).
  The status interrupt endpoint is needed only for controls that change by themselves. Interfaces of UVC 1.5 have
  protocol `PC_PROTOCOL_15`, and the header's `bcdUVC` is `0x0150`.
- A VideoStreaming interface (3.9) streams on an isochronous endpoint, with alternate settings by bandwidth, or on a
  bulk one, in alternate setting 0 (2.4.3). Its formats and frames come from the payload specifications: MJPEG's
  format and frame descriptors (subtypes `06` and `07`) and the uncompressed ones (`04`, `05`) with YUY2's GUID
  `32595559-0000-0010-8000-00AA00389B71`, each with discrete frame intervals in 100 ns units, and a Color Matching
  descriptor (3.9.2.6).
- The host chooses a stream through the Video Probe and Commit Controls (4.3.1.1): it sets a probe, reads what the
  device made of it, and commits that. At UVC 1.5 the block is 48 bytes; UVC 1.0 had 26 and 1.1 had 34. The device
  fills `dwMaxVideoFrameSize` and `dwMaxPayloadTransferSize`. A request the device cannot do stalls, and the Request
  Error Code Control (4.2.1.2) tells why.
- Each payload begins with a header (2.4.3.3): `bHeaderLength`, then `bmHeaderInfo` with the frame ID bit, which each
  new frame toggles, end of frame and end of header; a time stamp and a clock reference are optional.

Linux's `uvcvideo` streams a bulk device from the commit on, takes a payload as ended by a short transfer or at
`dwMaxPayloadTransferSize`, and stops it with CLEAR_FEATURE(ENDPOINT_HALT) on the endpoint; its comment
in `uvc_video_stop_streaming` says Windows does the same, as UVC names no other way. Raspberry Pi's bulk UVC gadget,
which streams to Windows and Linux, sends one payload a frame with `dwMaxPayloadTransferSize` at the frame's size.

The engine's xHCI moves bulk data when the guest posts transfers and when a device wakes its port; a device that has
nothing yet answers with a NAK and the transfer waits. Isochronous data moves on the scheduler of
[ADR-0099](0099-engine-uses-usb-audio.md), which wakes at each interval its endpoints declare.

On the Mac, AVFoundation's `AVCaptureSession` reads a camera, `AVCaptureDevice.authorizationStatus(for:)` and
`requestAccess(for:)` hold the person's answer for the process that captures, which needs
`NSCameraUsageDescription` and, under the hardened runtime, `com.apple.security.device.camera`. macOS lights the
camera's indicator while a session runs. Every worker shares one bundle identifier, so one grant covers every
machine, as the microphone's does (ADR-0099 point 10). `AVCaptureDevice.systemPreferredCamera` is the camera macOS
prefers, Continuity Camera included. VideoToolbox's `VTPixelTransferSession` scales and converts a frame, and its JPEG
encoder writes baseline JPEGs.

## Decision

1. **Device.** `OSMates Camera`, `1209:0007`, a high-speed composite device whose IAD groups VideoControl (interface
   0: no status endpoint, a Camera Terminal without controls, ID 1, and a streaming Output Terminal fed by it, ID 2)
   and VideoStreaming (interface 1: one alternate setting, bulk IN `0x81`, 512 bytes, 64 at full speed), both
   `PC_PROTOCOL_15`, `bcdUVC` 1.5, `dwClockFrequency` 48 MHz. Its serial is the machine identity's `camera/0`.
2. **Port.** Root hub port 11, a USB 2.0 port for OSMates' own devices that come and go with a setting: the camera is
   plugged in while its setting is on and taken out when it goes off. Port 12 is the security key's
   ([ADR-0199](0199-fido-security-key-on-the-engine.md)). The Mac's devices move to ports 13 to 20 (USB 2.0) and 21 to
   28 (USB 3.0); the root hub has 28 ports.
3. **Bulk streaming.** The stream is on a bulk endpoint: both drivers take it, the guest's transfers pace it, and no
   bandwidth is reserved; the isochronous scheduler wakes for none of it. The stream starts at the commit's SET_CUR.
   CLEAR_FEATURE(ENDPOINT_HALT) on `0x81` drops the payload under way; the commit holds until another commit,
   SET_CONFIGURATION, a reset or the device's removal.
4. **Formats.** MJPEG, format 1: 1280 x 720 (the default), 1920 x 1080, 640 x 480 and 640 x 360, each at 30 and 15
   frames a second. YUY2, format 2: 640 x 480 and 640 x 360 at 30 and 15, 1280 x 720 at 10 and 5. The largest YUY2
   rate is 18.4 MB/s, a third of high-speed bulk's 53 MB/s. Each format has a Color Matching descriptor: BT.709
   primaries and transfer, BT.601's matrix. A frame's `dwMaxVideoFrameBufferSize` and `dwMaxVideoFrameSize` are two
   bytes a pixel for either format.
5. **Probe and commit.** SET_CUR takes 26, 34 or 48 bytes; the device keeps the format and frame asked if it has
   them, else stalls with out of range, takes the frame's interval nearest the one asked, or its default for 0, and
   fills the sizes, `dwClockFrequency` and `bmFramingInfo` 3. One payload carries one frame:
   `dwMaxPayloadTransferSize` is the frame's size plus its header. The probe answers GET_CUR, GET_MIN and GET_MAX
   (its frame's shortest and longest interval), GET_RES (zero), GET_DEF, GET_LEN (48) and GET_INFO (3); the commit
   answers GET_CUR, GET_LEN and GET_INFO. The Request Error Code Control answers GET_CUR and GET_INFO. Every other
   request stalls with its code: invalid control for the terminals and any other selector, invalid unit, invalid
   request, and wrong state before SET_CONFIGURATION. Each reply is cut to wLength.
6. **Payloads.** A two-byte header, end of header, end of frame and the frame ID, which each frame toggles; no time
   stamp. A payload spans as many transfers as the guest's are short of it; one whose last part filled a transfer
   exactly, shorter than the largest, ends with a zero-length packet. An MJPEG frame over the frame size, or a YUY2
   frame of another size, is not sent.
7. **Pacing.** Frames go at the committed interval by the guest's counter, which a hold stops. A transfer before its
   frame's time waits as a NAK, and the device wakes its port then. A frame more than an interval late starts the
   count again, so a guest that was held gets no burst. A frame that is not ready yet is asked for again 5 ms later.
8. **The Mac's camera.** `AVFoundationCamera` in `OSMatesVideo` opens the camera the setting names, by unique ID, then
   by name, or `systemPreferredCamera` without one, on an `AVCaptureSession` whose output is 420v. It takes the
   smallest format at least the stream's size that runs at its rate, else the largest at its rate, else the camera's
   own, and sets the frame duration only within the format's ranges. `CameraFrameConverter` scales each frame into
   the stream's size, letterboxed, with BT.601's matrix: into `yuvs`, whose bytes are YUY2's, or into the JPEG
   encoder's buffers at quality 0.8. The newest frame is kept. Black frames come from the same converter, without a
   camera.
9. **When the Mac's camera runs.** A pure domain type, `CameraPolicy`, decides, by the host's clock: off, idle,
   asking, denied, live, held for an agent, or unavailable. The Mac's camera runs only while live: the setting is on,
   macOS said yes, no agent's lease drives the machine and the guest read its stream in the last 2 seconds. Otherwise
   the guest gets black frames and the camera's light stays off. A new stream or another camera starts the capture
   afresh. A camera that does not start or goes away is unavailable, and is tried again each second while the guest
   streams. The capture starts and stops on the camera's own queue, never on a vCPU or with the controller's lock held.
10. **Permission.** The worker captures and asks, with `NSCameraUsageDescription` and
    `com.apple.security.device.camera`; osmatesd and the app never open a camera. macOS is asked once a run, when the
    person turns the camera on for a running or paused machine or at the first stream of a machine started with it
    on, while macOS has not answered and no agent drives the machine.
11. **Settings.** `config.json` has `camera` (`on`, `device`); absent is off, and a camera that is off and follows
    macOS's choice is absent. `osmates vm set --[no-]camera --camera-device <name|ID|default>`, Machine Settings >
    Devices (a Camera switch and a Mac Camera picker of the cameras macOS lists, the setting's own first among them
    when it is not), the window's Camera item and I/O > Camera change it at any time: the worker applies, osmatesd
    records. A spec file's machine takes `camera` too. Machines on Virtualization.framework refuse it. Every new
    machine and every clone has it off, and a pushed image carries none. Agents cannot change it: their gate takes
    only the network access (ADR-0086 decision 13). A snapshot keeps no camera setting; a revert keeps today's.
12. **Status.** `vm info` and `vm_info` say the setting, the state, what the guest streams, the frames sent and
    macOS's answer; `vm info` also names the Mac's camera, which osmatesd's gate leaves out of every agent's machine
    info and listing, in the status and in the settings. The window's Camera item shows a camera, filled and green
    while live, slashed while the guest sees black. `vm events` shows each settled state, and the audit trail records
    the changes and the settled states.
13. **Saved states.** The camera saves its standard requests, probe, commit, error code and frame ID; the xHCI saves
    port 11 with or without it. A restore takes the camera on its port as the save had it, then the machine follows
    today's setting, which plugs it in or takes it out.
14. **Tests' pattern.** A Debug worker shows a pattern, white on the left half and black on the right, to a machine
    the `TestCamera` default names, and macOS is not asked; `vm info` names its device `TestCamera pattern`. A
    Release build never reads it.

## Consequences

- Windows and Linux guests have a camera with their own drivers when the person turns it on, and none otherwise.
- The guest's apps see MJPEG up to 1080p30 and YUY2 up to 480p30; the Mac's camera is scaled and letterboxed to the
  size they choose.
- A guest that streams makes the worker convert each frame of the Mac's camera: VideoToolbox's scale and, for MJPEG,
  its JPEG encoder.
- The camera light stays on up to 2 seconds after the guest stops reading.
- One camera grant covers every worker. A guest that escapes into a worker's process inherits it; the per-machine
  setting, off by default and on no clone, and the hold while an agent drives are the worker's code.
- The Mac's devices on the engine now have ports 13 to 28; a device a Windows guest knew on its old port is found
  again as at a new port.
- A new fuzz target, `usb-video`, drives the device with every request a guest can send, between the person's
  changes, macOS's answers and the Mac's frames ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)).
- `1209:0007` is a test ID of pid.codes, unregistered, as ADR-0057's table records.

## Alternatives

- Isochronous streaming: a bandwidth alternate setting per rate, and a scheduler wake at each microframe of a stream,
  for a bus whose bandwidth the guest only imagines.
- Uncompressed frames only: 1080p would need 124 MB/s at 30 frames a second, past USB 2.0's bulk.
- UVC 1.5's frame-based H.264: not every guest application decodes it, and MJPEG and YUY2 are what cameras offer.
- NV12: YUY2 is what both drivers and their applications take from every webcam.
- A camera that stays plugged in and sends black frames while off: the guest would list a camera the person did not
  give it.
- Time stamps and source clock references in the headers: both drivers take frames without them and stamp them on
  arrival.
- Brightness and the Camera Terminal's other controls: the Mac's camera exposes none of them through AVFoundation.
- Capturing in osmatesd and handing frames to workers: a frame path across processes, and a grant to a process that
  never shows the person a machine.
- An MCP tool for the camera: settings stay the person's (ADR-0079).

## Amendments

- [ADR-0020](0020-hypervisor-devices.md) point 5: the root hub has 28 ports: port 11 the camera's, port 12 the security
  key's, 13 to 28 the Mac's devices.
- [ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) point 1: the Mac's devices take ports 13 to 20 and 21 to 28.
- [ADR-0057](0057-device-ids.md)'s table: `1209:0007` is the camera.
- [ADR-0079](0079-snapshots-and-machine-settings.md): `camera` and `cameraDevice` join the setting changes, the
  Devices pane and `vm set`'s flags.
- [ADR-0187](0187-linux-on-the-engine.md)'s table: the engine gives Windows and Linux a camera, a setting.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) point 9: the camera's state and port 11 in the xHCI's.
- [ADR-0048](0048-the-machine-window.md): the window's Camera item and I/O > Camera.
- [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) point 2: settled camera states are recorded events.
- [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md) point 7: `usb-video` joins the hypervisor's targets.
- [ADR-0186](0186-templates-through-oci-registries.md) point 2: an image carries no camera setting.

Tests: `USBVideoDeviceTests`, `MachineCameraTests`, `CameraSettingsTests`, `CameraPolicyTests`,
`CameraFrameConverterTests`, `XHCIHotPlugTests`, `HypervisorFuzzTests` (`usb-video`),
`VirtualMachineRunnerTests.appliesTheCameraThroughTheMachine`,
`VirtualMachineRunnerTests.publishesTheCameraAndRecordsItsStates`, `AgentGateTests.anAgentCannotTurnTheCameraOn`,
`AgentGateTests.anAgentLearnsNoMacCamera`, `MachineSettingsModelTests.picksTheCameraTheSettingNamesByItsName`,
`MachineImageLayoutTests.theImageCarriesNoCameraOrSecurityKey`, `IntegrationTests.HypervisorEngine.streamsTheCamera`.
