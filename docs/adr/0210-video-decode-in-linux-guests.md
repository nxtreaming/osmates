---
status: proposed
date: 2026-11-19
---

# ADR-0210: A Linux guest decodes video in software until a kernel it runs has virtio-media's driver; then the device is a VideoToolbox decoder on both engines

## Context

A Linux guest's player decodes video on the guest's processors. The Mac has hardware decoders, which a program reaches
through VideoToolbox. The question is which standard path could carry a guest's video to them, what each costs, and
whether to build one now. Upstream states are as of 2026-11-19.

What the host offers:

- `VTDecompressionSession` (macOS 10.8) decodes compressed frames in `CMSampleBuffer`s, with the parameter sets in a
  `CMVideoFormatDescription`, keeps its own reference frames, and returns IOSurface-backed `CVPixelBuffer`s.
  `kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder` (macOS 10.9) refuses a software decoder.
  `VTIsHardwareDecodeSupported` (macOS 10.13) says which codecs the Mac decodes in hardware. The decoder runs in
  `VTDecoderXPCService`, a process macOS starts for the client, which spends most of the decode's CPU time.
- On this M4 Pro: H.264, HEVC, AV1, ProRes and JPEG in hardware; VP9, MPEG-2 and MPEG-4 Part 2 not. AV1 decode came
  with the M3 family (Apple, 2023-10-30), so an M1 or M2 has none, and VideoToolbox has no software AV1 decoder: with
  hardware off, `VTDecompressionSessionCreate` fails with -12906. VP9 is only through
  `VTRegisterSupplementalVideoDecoderIfAvailable` (macOS 11), which the probe did not try.

What a new device can be on each engine:

- Virtualization.framework: `VZCustomVirtioDevice` (macOS 27) is how the 3D GPU is built
  ([ADR-0157](0157-accelerated-linux-graphics.md)): a device ID, queues, features, a configuration space and shared
  memory regions. The framework does not tell the device of the driver's configuration writes
  ([ADR-0175](0175-accelerated-linux-input-through-the-agent.md)), and saves the device's state only when it supports
  save and restore. `maximumAllowedSharedMemoryRegionCount` is 1 on this Mac and limits each device: a device with
  two regions fails `validate()`, and a configuration with the GPU's 4 GiB region and a second custom device with a
  512 MiB region of its own passes (`vz-config`). No machine ran with it.
- The engine: a `VirtioPCIFunction` subclass ([ADR-0020](0020-hypervisor-devices.md)), whose shared memory regions are
  announced by the shared memory capability (VIRTIO 1.4, 4.1.4.7) and placed behind 64-bit BARs, as the GPU's
  host-visible region is ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)).

The candidates were virtio-media, virtio-video, Vulkan Video through Venus, virglrenderer's video path and software
decode in the guest; point 1 and the alternatives give where each stands.

Measured with `scripts/probes/video-decode` on an M4 Pro, 60 fps clips: VideoToolbox's hardware decoders took 4 to 7%
of a core for H.264, HEVC and AV1 at 1080p and 2160p, each frame copied out; ffmpeg's software decode took a fifth to
a third of a core at 1080p and two thirds of a core to more than one at 2160p.

## Decision

1. **Not now.** Linux guests keep decoding video in software, because:
   - no standard path reaches a guest OSMates creates. The one standard, virtio-media, needs a driver no released
     kernel has; Vulkan Video through Venus is missing at every layer, host driver included; virglrenderer's video is
     VA-API on a Linux host; virtio-video is a draft;
   - the browsers, where most video is played, would not use virtio-media: Chromium not at all, Firefox for H.264
     only and behind a preference;
   - software decode costs about a fifth to a third of a core for 1080p at 60 fps and two thirds of a core to more
     than one for 2160p, on the Mac's cores, where the hardware path would cost 4 to 7% of a core;
   - building it now means OSMates putting a GPL kernel module into guests and signing it for Secure Boot, where every
     other device works with the guest's own kernel.
2. **The path, when it is built.** virtio-media (VIRTIO 1.4, 5.22) with a stateful decoder over
   `VTDecompressionSession`: one device model behind the engine's PCI function and a `VZCustomVirtioDevice`, CAPTURE
   buffers in region 0, NV12 out, H.264 and HEVC, and AV1 where `VTIsHardwareDecodeSupported` says so. Not Vulkan
   Video, virglrenderer's video or virtio-video.
3. **When to look again.** When the driver is in a mainline release and in the kernel of a system OSMates creates
   (Debian, Ubuntu, Fedora or Omarchy), or when a browser on Linux decodes through V4L2's stateful interface by
   default; or when accelerating FFmpeg, GStreamer and mpv before that is worth an out-of-tree module.
4. **The guest's cost.** A guest run measures software decode in an Ubuntu 26.04 guest with
   `scripts/probes/video-decode/software-decode.sh`. If the guest cannot play the 1080p clips at 60 fps with its 4
   processors, this decision is reviewed; if it cannot play the 2160p ones, the known issues page says so.

## Consequences

- A video in a Linux guest takes guest processors: on this Mac about a third of a core for 1080p at 60 fps, and most
  of a core or more for 2160p. A 4K stream on a machine with 2 processors may drop frames.
- No new device, no kernel module in guests, and no parser of guest bitstreams in the worker.
- The probe can be run again on another Mac; an M1 or M2 has no AV1 row.
- The decision rests on upstream states that will change: the driver's series and the distributions' kernels are what
  point 3 watches.

## Alternatives

- **virtio-media now, with the out-of-tree driver.** It works for FFmpeg, GStreamer and mpv in guests that take an
  unsigned or locally signed module, not for Chromium, and makes OSMates ship and rebuild a kernel module for each
  guest kernel.
- **A VideoToolbox backend for virglrenderer's video.** The widest guest reach, through VA-API, but it rebuilds
  bitstream headers from what the guest parsed, cannot do AV1, works only with 3D acceleration on, and would be
  OSMates' alone to carry.
- **Vulkan Video through Venus.** Nothing exists in the protocol, the guest driver, the renderer or any Mac Vulkan
  driver; Chromium would not use it, and Firefox only behind a preference.
- **virtio-video.** Not a standard, no driver.
- **A device of OSMates' own design.** A custom protocol where a standard one exists, with a guest driver to write.

## Amendments

- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): video decode rides on the accelerated GPU's
  custom virtio device, so it needs macOS 27 on the Mac.
