---
status: proposed
date: 2026-11-19
---

# ADR-0210: A Linux guest decodes video in software until a kernel it runs has virtio-media's driver; then the device is a VideoToolbox decoder on both engines

## Context

A Linux guest's player decodes video on the guest's processors. The Mac has hardware decoders, which a program reaches
through VideoToolbox. This spike asks which standard path could carry a guest's video to them, what each costs, and
whether to build one now. Upstream states are as of 2026-11-19.

What the host offers:

- `VTDecompressionSession` (macOS 10.8) decodes compressed frames in `CMSampleBuffer`s, with the parameter sets in a
  `CMVideoFormatDescription`, keeps its own reference frames, and returns IOSurface-backed `CVPixelBuffer`s.
  `kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder` (macOS 10.9) refuses a software decoder.
  `VTIsHardwareDecodeSupported` (macOS 10.13) says which codecs the Mac decodes in hardware. The decoder runs in
  `VTDecoderXPCService`, a process macOS starts for the client: most of the CPU time measured below is there.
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

## Candidates

### virtio-media

- Upstream: VIRTIO 1.4 (Committee Specification 01, 2026-04-08), 5.22 Media Device, device ID 48. V4L2 is the
  transport: the device plays the kernel, the driver user space. Two queues (commands, events), no feature bits, a
  configuration space the driver only reads (`device_caps`, `device_type`, `card`), and shared memory region 0 for
  MMAP buffers. Buffers are MMAP (the device's), SHARED_PAGES (guest pages in a scatter list) or VIRTIO_OBJECT (another
  virtio device's object, the DMABUF case).
- Linux: `VIRTIO_ID_MEDIA` is in `include/uapi/linux/virtio_ids.h` from 7.3 (commit 2187be212179). The driver,
  "media: add virtio-media driver" (Alexandre Courbot from 2025, Brian Daniels from v4 in 2026-06, v8 on 2026-08-28 and
  later versions), is under review on linux-media; `drivers/media/virtio` is not in mainline at v7.4-rc3 (2026-11-15)
  or on master as of 2026-11-18. v8 supports MMAP buffers, with DMABUF pending. Out of tree it is
  `github.com/chromeos/virtio-media`, used by ChromeOS and AOSP on crosvm; its README lists media requests, which
  stateless decoders need, as not yet supported. QEMU 11.2 (at rc1) adds `vhost-user-media`, and rust-vmm's
  `vhost-device-media` (merged 2026-07-15) serves a null device, a test capture and a host V4L2 device. The reference
  crate's FFmpeg device is a stateful decoder (H.264, VP8, VP9, HEVC to NV12) that the guest's FFmpeg drives through
  its `v4l2m2m` decoders.
- Guest: a kernel with the driver, today an out-of-tree module built for each guest kernel and signed for Secure Boot;
  then V4L2's stateful decoder interface (`dev-decoder.rst`). FFmpeg has `h264_v4l2m2m`, `hevc_v4l2m2m` and
  `vp9_v4l2m2m`, no AV1 one (FFmpeg 9.0.2 and master 01ca75d3 of 2026-11-19, `libavcodec/allcodecs.c`); GStreamer's
  `v4l2` plugin makes a decoder for each format the device lists, AV1 among them (gst-plugins-good 1.28.9,
  `sys/v4l2/gstv4l2videodec.c` and `gstv4l2object.c`). Firefox 116 and later decode H.264 alone through FFmpeg's V4L2
  wrappers when VA-API is absent; where its graphics blocklist turns hardware decoding off,
  `media.hardware-video-decoding.force-enabled` turns it on (Mozilla bug 1833354). Chromium's Linux builds have
  `use_v4l2_codec = false` (`media/gpu/args.gni` at main 165574d3 of 2026-11-19; ChromeOS sets it), so Chromium does
  not use it.
- Host: a stateful decoder over `VTDecompressionSession` for each session. The OUTPUT queue takes the byte stream
  (`V4L2_PIX_FMT_H264`, `HEVC`, `AV1`); the device splits it into access units, builds the format description from
  the parameter sets (`CMVideoFormatDescriptionCreateFromH264ParameterSets`, its HEVC twin, an `av1C` extension from
  the sequence header), raises `V4L2_EVENT_SOURCE_CHANGE` on a new format, drains on `V4L2_DEC_CMD_STOP`, and copies
  each frame, in display order, into a CAPTURE buffer (`V4L2_PIX_FMT_NV12`) in region 0.
- Work for OSMates: one device model and its two transports, the engine's PCI function and a `VZCustomVirtioDevice`.
  The V4L2 ioctl payloads (64-bit little-endian structures) and the byte stream are the guest's, so both parsers are
  bounded and get fuzz targets ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)); VideoToolbox's own parser
  runs in Apple's service, outside the worker. A decoding session does not survive a save: either
  `supportsSaveRestore` stays false as for the GPU, or a restore ends each session with `VIRTIO_MEDIA_EVT_ERROR`
  (5.22.6.2.2). Until distributions ship the driver, OSMates would also build and sign a kernel module in each guest.
- Maintenance: V4L2's stateful decoder rules (resolution changes, drain, seek, flush), checked with
  `v4l2-compliance` in a guest; the driver's changes until it lands, such as DMABUF through virtio objects.
- Licensing: the specification is OASIS'; the driver is GPL-2.0 and runs in the guest's kernel, and a module OSMates
  put into guests would carry GPL source obligations; the reference device crate is BSD-3-Clause; OSMates' device
  would be its own code. The decoders are macOS's, so H.264 and HEVC licensing stays Apple's; AV1 is royalty free.

### virtio-video

- Upstream: VIRTIO 1.4 reserves IDs 30 (video encoder) and 31 (video decoder) and has no section for them. The draft,
  first posted by Keiichi Watanabe on virtio-dev in 2019 and by Alexander Gordeev on virtio-comment up to v10 on
  2026-02-13, is not merged; in the v10 thread Parav Pandit asked why the media device (ID 48) is not enough, and
  nothing was posted after a review on 2026-03-03. Linux has the two IDs and no driver.
- Guest, host, work: no guest can use it, and a device would follow a draft that may change or end. Not a candidate.
- Licensing: not applicable, as nothing would be built.

### Vulkan Video through Venus

- Upstream: venus-protocol 1.1.3, the version OSMates builds, encodes 200 Vulkan extensions and none of
  `VK_KHR_video_*`; Mesa's Venus driver (main at 5dc8f58f, 2026-11-14) exposes no video extension, and virglrenderer's
  Venus renderer has no video code. KosmicKrisp in the same Mesa exposes no video extension
  (`unifiedImageLayoutsVideo = false`); MoltenVK has none; Metal has no decode API.
- Guest: Linux 7.2 and Mesa's Venus as [ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md) has them, then FFmpeg's
  `vulkan` hwaccel (H.264, HEVC, AV1, VP9; `libavcodec/hwaccels.h` in 9.0.2), GStreamer's `vulkanh264dec`,
  `vulkanh265dec`, `vulkanav1dec` and `vulkanvp9dec` (gst-plugins-bad 1.28.9, `ext/vulkan`), and mpv through FFmpeg.
  Firefox 153 and later can, behind `media.hardware-video-decoding-vulkan.enabled` (Mozilla bug 2021722; turning it on
  by default is bug 2053144, still open). Chromium's `media/gpu` at 165574d3 has VA-API and V4L2 paths on Linux and
  no Vulkan one.
- Host: a Vulkan driver with `VK_KHR_video_queue`, `VK_KHR_video_decode_queue` and the H.264, H.265 and AV1 decode
  extensions. On a Mac it would sit on VideoToolbox, whose model differs: Vulkan Video hands the driver parsed
  parameter sets (`StdVideo*` structures), slice or tile data, and the reference pictures as slots in the application's
  images; VideoToolbox wants the bitstream with its parameter sets and keeps its own references and output buffers.
  The driver would write the parameter sets and AV1's frame headers back into bitstream form, copy each output into the
  application's image, and could not honour the application's reference choices.
- Work for OSMates: changes in venus-protocol, Mesa's Venus, virglrenderer and a new layer in KosmicKrisp, none of it
  OSMates' code, and nothing of it started upstream.
- Maintenance: until upstream takes them, OSMates would carry the KosmicKrisp layer and the venus-protocol, Venus and
  virglrenderer changes in its forks ([ADR-0183](0183-third-party-changes-in-forks.md)) and rebase them on each
  update; each codec Khronos adds as a `VK_KHR_video_decode_*` extension means work in all four layers.
- Licensing: MIT throughout.

### virglrenderer's video path

- Upstream: vrend's video (`src/vrend/virgl_video.c`, from 2022; main at 0efecfd7 of 2026-11-11) builds with the
  `video` option, which needs libva and libva-drm: it opens VA-API on the host's DRM render node (`vaGetDisplayDRM`)
  and imports each surface into EGL as a dma-buf. OSMates builds virglrenderer without it. In the guest, Mesa's virgl
  driver offers MPEG-2, VC-1, JPEG, H.264, HEVC, VP9 and AV1 decode through its VA-API driver when the host lists
  video capabilities. Debian 13 ships it (`virtio_gpu_drv_video.so` in `mesa-va-drivers`) and builds Mesa with every
  codec (mesa 25.0.7-2+deb13u1, `debian/rules`: `-Dvideo-codecs="all"`); Mesa's default, `all_free`, leaves out
  H.264, HEVC and VC-1.
- Guest: VA-API is what Firefox, Chromium (`use_vaapi` on Linux arm64), FFmpeg, GStreamer's `va` plugin and mpv can
  use, the widest reach of the candidates. It needs 3D acceleration on.
- Host: macOS has neither VA-API nor DRM. A VideoToolbox backend would get what Mesa's VA-API frontend sends, parsed
  picture parameters and slice data, and rebuild the bitstream VideoToolbox wants: an H.264 SPS from
  `virgl_h264_sps`, which has the profile only as Mesa's enum in the picture description (`src/virgl_video_hw.h`),
  and no constraint flags, cropping or VUI; for AV1 the guest sends tile data and parsed frame headers, which
  VideoToolbox cannot take until the frame headers are written again. The decoded IOSurface would reach vrend's
  textures through ANGLE.
- Work for OSMates: a backend in its virglrenderer fork ([ADR-0183](0183-third-party-changes-in-forks.md)) that
  upstream has no reason to take, guessing at headers the guest parsed away, for H.264 and perhaps HEVC, never AV1.
- Maintenance: OSMates alone would carry the backend, rebase it on each virglrenderer update, and follow
  `virgl_video_hw.h` and Mesa's VA-API frontend as they change.
- Licensing: MIT.

### Software decode in the guest

- Today's path: FFmpeg's decoders and dav1d, with NEON, in the guest's players; Firefox and Chromium decode with
  FFmpeg and dav1d too. OSMates adds nothing.
- Licensing: not applicable to OSMates: the decoders (FFmpeg, LGPL-2.1 or later or GPL depending on its build; dav1d,
  BSD-2-Clause) and the codecs' patent terms are the distribution's.

## Measurements

On 2026-11-19, macOS 27.0.1 (26A434), a Mac mini with an M4 Pro (8 performance and 4 efficiency cores), load 11 to 67
from other builds, by `scripts/probes/video-decode`. The clips are the probe's own frames: 600 at 60 frames a second,
a key frame every 2 s, B-frames; H.264 High and HEVC Main from the Mac's encoder, AV1 Main from SVT-AV1 4.2.0. CPU is
the probe's process plus its `VTDecoderXPCService`, or ffmpeg's user and system time. The service's time comes from
libproc (`proc_listallpids`, `proc_name`, `proc_pid_rusage`), which its header calls private and DTS does not support
([ADR-0149](0149-worker-memory-budget-and-notifications.md)): a host-only diagnostic in a probe, not product code.
"Of a core" is CPU per frame times 60, in percent of one core.

| Clip | Bit rate | VideoToolbox, hardware | + copy out | Played at 60 fps, copied out | VideoToolbox, software | ffmpeg 9.0.2, 1 thread | ffmpeg, 4 threads, played at 60 fps |
|---|---|---|---|---|---|---|---|
| H.264 1080p | 8.1 Mbit/s | 2270 fps, 0.22 ms (1.3%) | 0.26 ms (1.6%) | 3.5% | 3.3 ms (20%) | 3.7 ms (22%) | 33% |
| HEVC 1080p | 5.2 Mbit/s | 2468 fps, 0.19 ms (1.1%) | 0.24 ms (1.5%) | 3.9% | 2.9 ms (17%) | 3.6 ms (21%) | 31% |
| AV1 1080p | 4.4 Mbit/s | 2261 fps, 0.24 ms (1.4%) | 0.29 ms (1.8%) | 5.9% | none | 5.7 ms (34%) | 35% |
| H.264 2160p | 35.1 Mbit/s | 593 fps, 0.34 ms (2.0%) | 0.84 ms (5.1%) | 6.5% | 14.3 ms (86%) | 11.9 ms (71%) | 79% |
| HEVC 2160p | 23.7 Mbit/s | 647 fps, 0.32 ms (1.9%) | 0.72 ms (4.3%) | 6.4% | 13.0 ms (78%) | 13.0 ms (78%) | 64% |
| AV1 2160p | 17.5 Mbit/s | 600 fps, 0.39 ms (2.3%) | 0.70 ms (4.2%) | 7.1% | none | 11.1 ms (67%) | 120% |

- Hardware rows are medians of 5 runs, played rows of 3, software rows of 3. Every hardware run decoded 600 of 600
  frames with no error, and the session said it used the hardware decoder. Copying out is each NV12 frame into
  ordinary memory, as a device would copy it into the guest's buffer: 0.3 to 0.5 ms a 2160p frame.
- Load moved the software rows by up to a third: an earlier ffmpeg pass at load 22 to 25 took 2.9, 3.4, 5.5, 14.2,
  9.9 and 11.0 ms a frame on one thread. With 4 threads ffmpeg decoded 1080p at 251 to 568 fps and 2160p at 88 to
  270 fps.
- ffmpeg on the Mac stands in for a guest's ffmpeg on the same cores. A guest's numbers come from a guest run.

Not measured: a guest, a virtio-media device, and the copy a guest player makes to show a frame, which software and
hardware decode both pay.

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

Tests: `scripts/probes/video-decode` (`video-decode support`, `streams`, `measure`; `vz-config`; `software-decode.sh`,
which the guest run takes into an Ubuntu 26.04 guest).
