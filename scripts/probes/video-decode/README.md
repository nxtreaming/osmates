# Video decode probe

What the Mac's hardware decoders cost, against software decode, for
[ADR-0210](../../../docs/adr/0210-video-decode-in-linux-guests.md). It is evidence, not product code. Its results are
in the ADR.

| File | Use |
|---|---|
| `main.swift` | `video-decode`: the commands below |
| `Streams.swift` | the test frames, H.264 and HEVC clips from the Mac's hardware encoder, YUV4MPEG2 frames for an AV1 encoder |
| `Decode.swift` | a clip read whole, then decoded by `VTDecompressionSession` while CPU time is counted |
| `vz-config.swift`, `vz-config.entitlements` | `vz-config`: whether Virtualization.framework takes a second custom device with a shared memory region beside the GPU |
| `build.sh` | `build.sh [output folder]` builds `video-decode` and `vz-config`, by default in `.build/video-decode-probe` |
| `av1-streams.sh` | `av1-streams.sh <video-decode> <folder>`: the AV1 clips, through SVT-AV1's encoder and ffmpeg |
| `software-decode.sh` | `software-decode.sh <folder>`: ffmpeg's software decoders on each clip, on the Mac or in a guest |

The clips come from the probe's own frames, a scrolling ramp with moving checkered blocks and moving fine noise: 600
frames at 60 a second, a key frame every 2 s, B-frames. H.264 High is 8 Mbit/s at 1080p and 35 at 2160p, HEVC Main 5
and 20, AV1 Main 4 and 16. Nothing is downloaded.

```sh
sh scripts/probes/video-decode/build.sh
P=.build/video-decode-probe
VD=$P/video-decode
$VD support                                  # which codecs this Mac decodes in hardware
$P/vz-config                                 # validates configurations, starts no machine
$VD streams $P/streams
sh scripts/probes/video-decode/av1-streams.sh $VD $P/streams   # needs svt-av1 and ffmpeg
S=$P/streams
C="$S/h264-1080p.mp4 $S/hevc-1080p.mp4 $S/av1-1080p.mp4 $S/h264-2160p.mp4 $S/hevc-2160p.mp4 $S/av1-2160p.mp4"
$VD measure --runs 5 $C
$VD measure --runs 5 --copy $C
$VD measure --runs 3 --paced --copy $C
$VD measure --runs 3 --software $C
FFMPEG=ffmpeg sh scripts/probes/video-decode/software-decode.sh $S
```

`measure` reads a clip whole, then decodes it into NV12 with the hardware decoder required, or with hardware off
(`--software`). `--copy` copies each frame into ordinary memory, as a device would into a guest's buffer. `--paced`
sends frames at the clip's rate, as a player does. CPU is the probe's own and that of the `VTDecoderXPCService`
processes started for it, where macOS runs the decoder. Each run prints its frames, errors, whether the session used
the hardware, the pixel format, the time and the CPU; the summary gives the median fps, CPU a frame and the share of
one core at the clip's rate.

The service's CPU time comes from libproc (`proc_listallpids`, `proc_name`, `proc_pid_rusage`). `libproc.h` calls
these private interfaces, subject to change, and DTS does not support them
([ADR-0149](../../../docs/adr/0149-worker-memory-budget-and-notifications.md)). Here they are a host-only diagnostic,
not product code.

`vz-config` prints `maximumAllowedSharedMemoryRegionCount` and validates five configurations: the GPU as OSMates
configures it (device 16, region 1 of 4 GiB), a virtio-media device (device 48, region 0 of 512 MiB), both together,
both with the region on the GPU only, and the media device with two regions.

On macOS 27.0.1 (26A434) on 2026-11-19, an M4 Pro at load 11 to 67 from other builds:

| Clip | Hardware | + copy | Paced, + copy | VideoToolbox software | ffmpeg 9.0.2, 1 thread |
|---|---|---|---|---|---|
| H.264 1080p, 8.1 Mbit/s | 0.22 ms a frame, 2270 fps | 0.26 ms | 3.5% of a core | 3.3 ms | 3.7 ms |
| HEVC 1080p, 5.2 Mbit/s | 0.19 ms, 2468 fps | 0.24 ms | 3.9% | 2.9 ms | 3.6 ms |
| AV1 1080p, 4.4 Mbit/s | 0.24 ms, 2261 fps | 0.29 ms | 5.9% | no decoder (-12906) | 5.7 ms |
| H.264 2160p, 35.1 Mbit/s | 0.34 ms, 593 fps | 0.84 ms | 6.5% | 14.3 ms | 11.9 ms |
| HEVC 2160p, 23.7 Mbit/s | 0.32 ms, 647 fps | 0.72 ms | 6.4% | 13.0 ms | 13.0 ms |
| AV1 2160p, 17.5 Mbit/s | 0.39 ms, 600 fps | 0.70 ms | 7.1% | no decoder (-12906) | 11.1 ms |

`support` there: H.264, HEVC, AV1, ProRes 422 and JPEG in hardware; VP9, MPEG-4 Part 2 and MPEG-2 not. `vz-config`:
the region count is 1, the media device with two regions is invalid, and the other four configurations are valid.
