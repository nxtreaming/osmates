---
status: accepted
date: 2026-11-09
---

# ADR-0157: A Linux machine with 3D acceleration draws OpenGL ES 3.0 through virglrenderer on ANGLE and Metal

## Context

- Virtualization.framework's `VZVirtioGraphicsDeviceConfiguration` is a 2D virtio GPU. A Linux guest draws with Mesa's
  llvmpipe on its processors: Hyprland in an Omarchy machine composites in software, and a browser's WebGL takes whole
  cores.
- macOS 27 adds `VZCustomVirtioDevice`. The app names a device ID, its features, queues and configuration space, reads
  the guest's requests from the queues and maps guest memory with `guestMemoryMapping(atPhysicalAddress:length:)`. A
  custom device's state is part of saved memory only when `supportsSaveRestore` is true and its delegate hands the
  framework that state.
- A virtio GPU with `VIRTIO_GPU_F_VIRGL` (VIRTIO 1.3, 5.7) is what Linux's `virtio_gpu` driver and Mesa's virgl driver
  draw OpenGL through: Mesa sends Gallium state, TGSI shaders and resources in command streams, and virglrenderer's vrend
  runs them on a host OpenGL or OpenGL ES context. Every Linux distribution ships both drivers, so the guest needs
  nothing of OSMates'.
- The Mac's own OpenGL stops at 4.1 and is deprecated. ANGLE runs EGL and OpenGL ES on Metal; its Metal backend offers
  OpenGL ES 3.0 and some 3.1 extensions. vrend runs on an OpenGL ES host and loads EGL and OpenGL ES through libepoxy.
- No public API puts a custom device's picture into `VZVirtualMachineView`. The view still takes the person's keyboard
  and pointer to the framework's USB devices.
- A probe on 2026-11-09 ran Debian 13 on such a device. `eglinfo` reported virgl on ANGLE, OpenGL ES 3.0 and OpenGL 2.1
  compatibility with GLSL 1.20; kmscube ran; a set of OpenGL ES 3.0 pixel tests passed but two. A draw with an integer
  vertex attribute ended the guest's context with `GL_INVALID_OPERATION`, and `GL_MAX_SAMPLES` was 1 where ANGLE offers
  4.
- virglrenderer's Vulkan path, Venus, needs blob resources mapped into the guest through a shared memory region and a
  Vulkan driver on the Mac. Its native contexts need a Linux DRM driver on the host.

## Decision

1. **The setting.** `config.json` has `acceleratedGraphics`, absent and off, for a Linux machine on
   Virtualization.framework with a display. Machine Settings' Display pane names it 3D Acceleration;
   `osmates vm set --3d` and `--no-3d` change it, and `osmates vm create --3d` or `--no-3d` sets it for a new machine.
   It changes the machine's GPU, so it changes only while the machine is shut down, as its processors do. Any other
   machine refuses it: "3D acceleration is for Linux machines with a display on Virtualization.framework." A template
   says its own default: `debian-13-desktop` has it on, the others off. Clones keep it. Agents cannot change it
   ([ADR-0077](0077-agent-permissions-approvals-and-leases.md)). A change is a `settingsChanged` event and an audit line
   `acceleratedGraphics`; `vm info` and `vm_info` say when it is on. A spec file may say `acceleratedGraphics`.
2. **The device.** A run whose spec has it gets a custom virtio device in place of the framework's graphics device, so
   the guest's compositor has one GPU to choose: device ID 16, PCI class display, a control and a cursor queue, one
   scanout, and the features `VIRGL` and `EDID`. The keyboard and pointer stay the framework's USB devices. A renderer
   that does not start, or a configuration the framework refuses, leaves the run on the framework's display, with the
   reason in the worker's log.
3. **The protocol subset.** The device answers the 2D commands, `GET_EDID`, the capability sets `VIRGL` and `VIRGL2`
   that the renderer fills, contexts, 3D resources, 3D transfers, `SUBMIT_3D`, fences and the cursor queue. It offers no
   `RESOURCE_BLOB`, `CONTEXT_INIT`, `RESOURCE_UUID` or shared memory region, so the guest has no blob resources, no
   host-visible memory and no Venus. The guest is untrusted: each request is decoded and bounded before the renderer sees
   it, by `GPULimits`: live resources and their bytes, each texel row of each mipmap level counted at the length of
   the row the renderer gives the first level, which over-counts block-compressed formats and smaller levels;
   contexts; backing entries; and a request's size. What the command streams make vrend hold, the sub-contexts,
   objects and shader text, vrend counts and bounds itself, for the guest and for each context, which gets half the
   guest's. A stream past a limit, or a host OpenGL error, ends only the guest context that sent it
   ([threat model](../threat-model.md)).
4. **The renderer.** virglrenderer's vrend runs on a thread of its own on ANGLE's EGL on Metal, with OpenGL ES 3.0
   contexts that have robust buffer access and robust resource initialization. ANGLE, libepoxy and virglrenderer are
   built from pinned sources by `make virgl`; ANGLE's libraries are signed with the app, and only a run with the device
   loads them ([ADR-0087](0087-open-source-notices-and-sbom.md)). A patch carries a DEP-3 header, `Forwarded: no` until
   it is sent upstream, and a test in virglrenderer's suite. Six do now: the blitter's shaders build on an OpenGL ES
   3.0 host; an OpenGL ES host types integer vertex attributes, which the second probe failure needed, and reads one of
   zero stride in its own format; a multisample texture with more samples than its format has is refused; an OpenGL ES
   3.0 host has multisampling; and vrend limits what a context's streams make it hold, set through
   `virgl_renderer_set_limits`. Mesa offers sample counts above 1 only on a host with multisample textures, which ANGLE
   on Metal has through
   `GL_ANGLE_texture_multisample`. vrend loads that extension's entry points from EGL, as libepoxy does not know them,
   and uses them for its multisample textures, its format and sample count checks and the sample mask; shaders that
   read a multisample texture enable the extension. The guest gets ANGLE's `GL_MAX_SAMPLES`, at least 4, and
   multisampled EGL configurations. The extension has no multisample 2D arrays, which vrend refuses, as it does a
   multisample texture with more samples than its format allows.
5. **Presentation.** The window keeps the framework's view for input and focus and draws the scanout and the guest's
   cursor over it on a `CAMetalLayer`, in a sibling view that passes every event through; a plain view holds the two.
   ANGLE draws into the drawable's texture and signals a shared event, at most once a screen refresh and only when the
   scanout changed. Screenshots, `wait`, the Dock tile and recordings read the same scanout. A resize sends the guest a
   display event with an EDID whose preferred mode is the new size.
6. **Saved memory.** The renderer holds the GPU's resources and contexts, and a save would not keep them, so
   `supportsSaveRestore` is false. A run with the device does not suspend or take a snapshot with memory, and says why:
   "3D acceleration is on, and the GPU's state is not saved; turn 3D acceleration off to save its memory." Automatic
   snapshots and the snapshot before a revert then go without memory, as for any machine whose memory cannot be saved
   ([ADR-0079](0079-snapshots-and-machine-settings.md)). Memory saved by a run without the device restores on the
   framework's display, which that memory has.
7. **Left out of this version.** Vulkan through Venus; blob resources and host-visible memory; more than one display;
   the GPU's state in saved memory; desktop OpenGL above 2.1, which Mesa's virgl driver offers on an OpenGL ES 3.0 host;
   and multisample 2D array textures.

## Consequences

- A Linux desktop, its compositor, browsers' WebGL 2 and OpenGL ES 3.0 programs draw on the Mac's GPU, multisampled
  when they ask, with the guest's stock drivers, while the machine keeps Virtualization.framework's other devices.
- The worker runs ANGLE, libepoxy and virglrenderer, C and C++ that read what the guest sends. Their upstream fuzzing
  does not cover OSMates' build; the bounds in point 3 and the context's robustness are what OSMates adds.
- A machine with 3D acceleration on loses suspend and memory snapshots until the person turns it off. A desktop made
  from the template has it on, so its person meets that limit first in the Display pane's footer and the refusals.
- The patches are OSMates' to carry until upstream takes them, and a newer virglrenderer or ANGLE needs them checked.
- The window draws on its own layer: input still goes through the framework's view, and the GPU draws the guest's
  cursor into the picture.

## Alternatives

- **Another engine for these machines, with virgl in a QEMU process.** It gives up Virtualization.framework's devices,
  Rosetta and shares for Linux, and adds a second engine for one system.
- **The Mac's OpenGL 4.1 as vrend's host.** Deprecated, and desktop OpenGL above 2.1 in the guest would need it; ANGLE
  is maintained and runs on Metal.
- **Venus on a Vulkan driver for Metal.** It needs blob resources and shared memory the device does not offer yet, and
  OpenGL programs would need Zink in the guest on top. A later version may add it.
- **The GPU's state in saved memory.** vrend has no serialization of its contexts and resources; a device that returned
  empty state would resume a guest whose textures are gone.
- **Keeping llvmpipe.** Software drawing stays the default for machines without the setting.
- **Multisampled renderbuffers for multisampling.** They are core in OpenGL ES 3.0, but Mesa offers sample counts
  above 1 only when the host reports multisample textures, which also lets guest programs read them in shaders, and
  vrend keeps every resource as a texture for attachments, blits, copies and transfers.

## Amendments

- Points 4 and 7 are amended on 2026-11-09: a third patch gives an OpenGL ES 3.0 host multisampling through
  `GL_ANGLE_texture_multisample`, so the guest's `GL_MAX_SAMPLES` is ANGLE's, at least 4, where the first version left
  it at 1. Only multisample 2D array textures stay out.
- Points 3 and 5 are amended on 2026-11-09: a resource's bytes come from the row virglrenderer reports for its first
  level, counted for every texel row of every level, so the device keeps no table of virgl's formats; and the scanout's
  view is a sibling of the framework's view in a plain container, where it was a subview of a `VZVirtualMachineView`
  subclass that kept itself above the views the framework added.
- Point 5 is amended on 2026-11-09: a Linux display has the machine's scale, 1 or 2, on either GPU, as a Windows
  display has ([ADR-0044](0044-display-follows-the-window.md)). Before, both GPUs drew one guest pixel per point of
  the window, soft on a Retina screen: the window asked at scale 1, the framework's GPU gives no EDID, and this
  device's EDID gave no size, so the connector read 0 x 0 mm, which Hyprland 0.57's auto scale divides by, taking 2 at
  any size, while GNOME and KDE took 1. Now the window asks for its points times the scale, so at 2 on a Retina screen
  the scanout has the window's pixels. The EDID gives the display's size at 127 points an inch, a MacBook Pro's 254
  pixels an inch at scale 2, in whole centimetres in the base block and millimetres in the detailed timing, so a
  desktop that picks its scale from the size picks the machine's: Hyprland takes 2 above 200 pixels an inch, and GNOME
  the whole scale nearest the density over 135, or over 110 from 20 inches up. A resize's guest step carries the
  scale: Hyprland takes the mode and the scale through `hyprctl`, so the framework's GPU, which has no size to give,
  ends at the same scale; an X11 desktop takes the mode and keeps its own scale. Xfce does not scale by size, so the
  decision stays the person's, through the machine's scale, as for Windows: Machine Settings > Display offers Retina
  for Linux, `vm resize` and `vm_resize` take a scale, and a template says its own. The Debian 13 Desktop keeps 1280 x
  800 at scale 1, readable and soft; Omarchy, whose configuration is made for two pixels a point, starts at 2880 x
  1800 at scale 2. A Linux display is at most 4088 x 4095, the EDID's 12 bits, on both GPUs, so a window on a 5K
  screen asks for a fitted size, and at scale 2 its height is even, since Hyprland draws at 2 only on whole points.
  The engine's GPU keeps its EDID without a size. Pointer input, agents' clicks, screenshots and recordings stay in
  guest pixels; on the framework's GPU, whose screenshots are of the window, a display at scale 2 on a screen of scale
  1 has them scaled up from the window's pixels. GNOME reads 16 x 9 and 16 x 10 cm as an aspect ratio, which windows
  of about 800 x 450 and 800 x 500 points at either scale have, and keeps 1 there; KDE aims at 96 pixels an inch on a
  display that is not a laptop's, so it picks about 1.3 at scale 1 and 2.25 at scale 2.
- Points 3 and 4 are amended on 2026-11-10: the device no longer walks each command stream to count the sub-contexts,
  objects and shader text vrend keeps, a copy of virglrenderer's decoder that every new version had to be checked
  against. A sixth patch has vrend count them as it allocates and frees them, and refuse a command past the limits
  the worker sets: 256 GL contexts, 2^18 objects and 256 MiB of shader text for the guest, as the device's limits
  were, and half of each for one context, so a runaway program leaves the desktop room. Shader text now also counts
  the tokens of a shader while it is parsed. One shader still declares at most 16 MiB of text and 2^24 tokens, what
  Mesa's driver writes, which also bounds the GLSL vrend writes from it and ANGLE compiles. A stream past a limit gets `ERR_INVALID_PARAMETER` where it got
  `ERR_OUT_OF_MEMORY`, and a context past the GL contexts `ERR_UNSPEC`; either ends that context, as before. The
  patches are split for upstream review: the integer attribute types apart from the zero-stride reader, and the
  sample count per format apart from the ANGLE extension.
- Points 2, 3 and 7 are amended on 2026-11-10: the device has the base Vulkan needs, as QEMU 9.2 has it, and still no
  Venus. It also offers `RESOURCE_BLOB`, `CONTEXT_INIT` and `BLOB_ALIGNMENT` with 16384, the Mac's page, in the
  configuration space's `blob_alignment` (VIRTIO 1.4), and a host-visible region, shared memory region 1, of 4 GiB of
  the guest's addresses, through `VZVirtioSharedMemoryRegion`, when the framework's
  `maximumAllowedSharedMemoryRegionCount` allows one. The capability sets are those the renderer fills: `VIRGL`, and
  `VIRGL2` when vrend has a version of it. A context names one with `context_init`; any other value is refused. A fence
  with a ring index is the context's, made with `virgl_renderer_context_create_fence`, mergeable, and its reply goes
  when that ring signals it; other fences stay on the device's timeline in the guest's order. `CREATE_BLOB` takes guest
  memory, host memory a context made, or both; host memory counts in the resources' bytes. `MAP_BLOB` maps the blob's
  host memory at the guest's offset: a shared memory object the renderer exports, mapped by the worker, or else what
  `virgl_renderer_resource_map` gives. The reply waits for the framework's map, and later control requests wait for it.
  An unmap, an unref of a mapped blob and a reset unmap first; the renderer lets the memory go only once the region no
  longer shows it, and a reset holds the next driver's requests till then. A stop does not wait, as the guest runs no
  more. An offset or size off the Mac's 16 KiB pages is refused with `ERR_INVALID_PARAMETER`: Linux before 7.2 places
  blobs on its own 4 KiB pages, and such a map fails cleanly in the guest. `GPULimits` bounds the bytes
  mapped at once, 2 GiB, half the region, which leaves the guest's allocator room. `SET_SCANOUT_BLOB` is refused with
  `ERR_UNSPEC`, as the display draws a resource's texture. Mesa's virgl driver now makes its context with `VIRGL2`
  through `CONTEXT_INIT`, the same vrend context as before, and ANGLE gives vrend no buffer storage, so the OpenGL path
  maps nothing. Vulkan through Venus stays left out.
- Points 2, 3 and 7 are amended on 2026-11-10 by [ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md): Vulkan is no
  longer left out. When the renderer runs Venus, in virglrenderer's render server, a process of its own that the
  worker starts, and the device has the host-visible region, the device also offers the capability set `VENUS`, after
  `VIRGL` and `VIRGL2`. A Venus context is made only for a driver that took `RESOURCE_BLOB`, `CONTEXT_INIT` and
  `BLOB_ALIGNMENT`, so Debian 13's Linux 6.12 gets none and stays on OpenGL, and `GPULimits` allows 32 of them among
  the 64 contexts, as each is a process on the Mac. A blob's host memory reaches the guest only from a descriptor the
  renderer calls shared memory, of at least the blob's length, and a map's cache mode only as one Linux knows, as the
  render server's word is the guest's. OpenGL through vrend is unchanged.
- Points 3, 4 and 7 are amended on 2026-11-11: a sampler state that wraps with `CLAMP_TO_BORDER` no longer ends its
  context on an OpenGL ES host without texture border clamp, which ANGLE on Metal is. Gallium has no cap for that
  mode, so Mesa's driver sends it to any host; vrend passed `GL_CLAMP_TO_BORDER` on, ANGLE raised `GL_INVALID_ENUM`,
  and vrend ended the context, as point 3 says of a host OpenGL error. Xorg's glamor makes such a sampler state as it
  starts, for pictures that do not repeat, so the Debian 13 Desktop's X server lost its context seven seconds after
  each start and its screen stayed black, and Chromium's GPU process on Omarchy lost its own. Another patch has vrend
  take the closest mode the host has: `CLAMP_TO_EDGE`, which samples the edge texels where the border color would be,
  and, for `MIRROR_CLAMP` and `MIRROR_CLAMP_TO_BORDER`, which ANGLE lacks and which ended the context at its next draw
  or context switch, `GL_EXT_texture_mirror_clamp_to_edge`, which ANGLE has, or else mirrored repeat. Border colors
  are left out on such a host: a scaled or rotated picture that does not repeat shows its edge pixels past its edges,
  where it would fade to transparent. Host tests make and bind every sampler state Mesa's driver encodes, each wrap
  mode, filter, comparison, anisotropy, LOD bias, LOD range and border, and draw with each wrap mode and with views in
  other formats; before the patch only `CLAMP_TO_BORDER`, `MIRROR_CLAMP` and `MIRROR_CLAMP_TO_BORDER` ended their
  context.
- Points 2 and 5 are amended by [ADR-0175](0175-accelerated-linux-input-through-the-agent.md) on 2026-11-11: the
  framework's view hands nothing to the framework's keyboard and pointer without its display, so with the device the
  guest got no input at all. A run with the device has neither, and no framework view: the guest agent makes a
  keyboard and an absolute tablet with uinput, which the worker drives over a connection of its own. The window's view
  under the scanout takes the person's pointer and the focus, and the window's capture the person's keys, both as the
  window's input. A virtio-input device on `VZCustomVirtioDevice` cannot answer the driver's configuration queries,
  as the framework does not tell a custom device of the driver's configuration writes.
- Point 4 and the consequence on patches are amended by [ADR-0183](0183-third-party-changes-in-forks.md) on
  2026-11-12: virglrenderer is built from OSMates' fork, the branch `osmates` of `github.com/osmates/virglrenderer`,
  upstream's `main` at 01637fc7 with one commit for each change point 4 and the amendments name, each sent upstream as
  a merge request, !1713 to !1719. No patch files remain. The commit for integer attributes is the one !1716 now
  holds: an OpenGL ES host types its vertex shader's integer inputs from the vertex elements, and its fragment
  shaders' integer color outputs stay as upstream declares them. The patch before also typed those outputs, so a
  shader that wrote a float result to an integer color buffer through an instruction without a bit cast, a square root
  for one, failed to compile and ended its context, and a dot product or reciprocal wrote a converted value. Upstream's
  commits since 5e54bfe0 change no API or build option the worker uses: they fix cursor readback, which the worker
  does not call, restore the read framebuffer after a readback, and skip formatting the levels the default logger
  drops, while the worker's own callback still gets every level.
- Point 5 is amended on 2026-11-12: the presentation is one for both engines. `OSMatesScanout`, a module both engines
  link, holds `ScanoutPresenter` (the `CAMetalLayer`, the shared event, one present at a time), `ScanoutView` and
  `ScanoutStream` (reads of the scanout at a size, one at a time, only of what is new), over `ScanoutSource`, which
  `VirglGPU` and each of its scanouts are. Virtualization.framework's window, stream, screenshots and recordings work
  as before: its view presents at every refresh of its screen, and its stream feeds the window's frame counter. On
  the engine, the accelerated GPU's scanouts ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)) are the displays'
  GPU framebuffers under the rules of [ADR-0030](0030-virtio-gpu.md) point 4,
  [ADR-0114](0114-windows-driver-updates-and-display-recovery.md) points 9 and 10 and
  [ADR-0188](0188-several-displays-on-the-engine.md): the ramfb until the guest's driver sets a scanout up, the
  scanout once it does, its last frame for a second while the driver replaces it, and the ramfb again when
  the GPU shows nothing, as after its renderer stopped, or when the ramfb changes while the GPU is quiet. A scanout
  counts as drawn from its first flush. The window draws the ramfb and the 2D GPU as images, as before, and an
  accelerated scanout on the shared layer over the frame the image would have, letterboxed, at the window's pixels;
  the window's display link ticks the presenter at [ADR-0189](0189-120-hz-on-the-engine.md)'s pace and runs on while a
  present waits or is on its way. A display after the first does the same in its own window. Screenshots, `wait`,
  thumbnails, recordings and views read the scanout from the renderer at its own size, which is the guest's pixels,
  up to the engine's largest display, 4088 x 4095, as the guest sets the size; a read the renderer fails is no
  screenshot. A Linux display on the engine takes the scale 1 or 2 in whole points, as on Virtualization.framework:
  the accelerated GPU's EDID gives the size at the scale, the 2D GPU's none, so a desktop there takes the scale
  through the guest step.
- Points 2 and 3 are amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md) on 2026-11-12: the device has a
  scanout for each display it is made with, one on Virtualization.framework and the machine's displays on the engine.
  `GET_DISPLAY_INFO` places them side by side, `GET_EDID`, `SET_SCANOUT` and the cursor name theirs and refuse one
  past the count, and the cursor shows only on its own. A flush now reaches a scanout only where its rectangle meets
  the part of the resource the scanout shows, as QEMU's does, where before any flush of the scanout's resource
  counted as a new frame. The transports' copy of a request goes through one `VirglGPU.receive`, which decodes it,
  maps its backing and runs or refuses it.
- Points 1 and 3 and the amendment of 2026-11-10 that refused `SET_SCANOUT_BLOB` are amended by
  [ADR-0193](0193-accelerated-gpu-on-the-engine.md) on 2026-11-12: the setting is also a Linux machine's on the
  engine, and any other machine refuses it with "3D acceleration is for Linux machines with a display." The device
  takes `SET_SCANOUT_BLOB` for a blob in a linear layout of one plane in a 32-bit format, of guest memory or of host
  memory the renderer shares, copies the shown rectangle at the scanout's set-up and at each flush that reaches it, and
  draws the copy as it draws a resource (ADR-0193 point 10). A Linux compositor still scans out vrend's resources.
- Point 4 is amended on 2026-11-13: on ANGLE, vrend reports no implicit MSAA (`VIRGL_CAP_V2_IMPLICIT_MSAA`), so the
  guest's GLES has no `GL_EXT_multisampled_render_to_texture`. ANGLE completes a multisample framebuffer only when all
  its attachments render to texture with one sample count, or none does, and a guest that renders to texture keeps
  its depth and stencil in a multisample resource, which vrend makes a multisample texture, or in a packed
  depth-stencil one, which vrend attaches without samples: Chromium's contexts got
  `GL_FRAMEBUFFER_INCOMPLETE_MULTISAMPLE`, failed their next clear and were lost. The guest renders into multisample
  textures and resolves them instead. An incomplete framebuffer also logs each attachment's format and sample counts.
  The change is the fork's commit `8474628c` on its `osmates` branch, after `06d2a7d2`, which `component.json` pins.
- Point 5 and its amendments of 2026-11-09 and 2026-11-12 are amended by
  [ADR-0206](0206-retina-and-hdr-displays-for-windows.md) (2026-11-13): the layer follows the format of what the
  scanout shows. 8-bit formats stay B8G8R8A8 in sRGB. A 16-bit floating-point scanout is `rgba16Float` in extended
  linear sRGB, in EDR with `edrMetadata` when the machine has HDR; a 10-bit one is in ITU-R 2100 PQ and EDR with HDR,
  and in sRGB without. The accelerated GPU's EDID on Virtualization.framework carries a CTA-861 extension with the HDR
  static metadata and colorimetry blocks when the machine has HDR, and none without. A screenshot of a floating-point
  scanout is read sRGB-encoded and clipped at 1.0.
- Point 5's amendment of 2026-11-12 is amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s amendment of
  2026-11-14: screenshots, `wait`, thumbnails, recordings and views read an accelerated scanout up to
  `DisplaySpec.engineLargest`, 8184 a side and 16,777,216 pixels, every system's largest display on the engine, where
  they stopped at 4088 x 4095. The runner still holds a Linux display to 4088 x 4095.
- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): the GPU rides on `VZCustomVirtioDevice`, which
  is macOS 27's; on an older Mac, Linux on Apple Virtualization runs on the framework's 2D display, a new machine gets
  no 3D, and the setting stays only so that it can go off.
- Points 2, 3 and 5 are amended by [ADR-0226](0226-displays-extend-one-desktop.md) (proposed, 2026-12-04): on
  Virtualization.framework the device has 4 scanouts, ports, in its fixed configuration space, each with its serial in
  its EDID, the machine's display count of them connected. A connection or a port's size raises one display event
  through the configuration update until the driver reads the display information. Displays 2 to 4 show in windows of
  their own, and screenshots, `wait` and display states read each from its own scanout; recordings and views stay on
  display 0.
- Point 4 is amended on 2026-12-08: vrend offers timer queries only where the host counts both.
  `GL_EXT_disjoint_timer_query` lets an OpenGL ES host count a timer query in 0 bits, and ANGLE on Metal counts
  timestamps in none: its `glQueryCounterEXT` does nothing, and the query never becomes available. vrend offered timer
  queries all the same, so Mesa's driver gave the guest `GL_EXT_disjoint_timer_query`, and a guest that read a
  timestamp's result waited for good, as Mesa's driver transfers the query's state again until the host marks it done.
  KWin reads one after each frame it presents, so Plasma's compositor stopped after its first frame and its screen
  stayed black with 3D on, on the engine at either page size and, through the same renderer, on Apple Virtualization.
  Now vrend asks the host for both counters' bits and offers no timer queries where either has none, so on ANGLE the
  guest has none, and KWin times its frames on the processor. The change is the fork's commit `122b36e1` on its
  `osmates` branch, after `b2c72c72`; its test in virglrenderer's suite makes a timestamp query on a host that offers
  timer queries and waits for the result, and `VirglRendererTests.answersTheTimerQueriesItOffers` does the same through
  the worker's renderer.
