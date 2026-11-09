---
status: proposed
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
   it, by `GPULimits`: live resources and their bytes, each mipmap level counted in whole blocks of its format;
   contexts; backing entries; a request's size; and the sub-contexts, objects and shader text that vrend keeps for each
   command stream, which the device walks before the renderer runs it. A stream past a limit, or a host OpenGL error,
   ends only the guest context that sent it ([threat model](../threat-model.md)).
4. **The renderer.** virglrenderer's vrend runs on a thread of its own on ANGLE's EGL on Metal, with OpenGL ES 3.0
   contexts that have robust buffer access and robust resource initialization. ANGLE, libepoxy and virglrenderer are
   built from pinned sources by `make virgl`; ANGLE's libraries are signed with the app, and only a run with the device
   loads them ([ADR-0087](0087-open-source-notices-and-sbom.md)). A patch carries a header that names the merge request
   it is sent upstream as. Three do now: the blitter's shaders build on an OpenGL ES 3.0 host; an OpenGL ES host types
   integer vertex attributes, which the second probe failure needed; and an OpenGL ES 3.0 host has multisampling.
   Mesa offers sample counts above 1 only on a host with multisample textures, which ANGLE on Metal has through
   `GL_ANGLE_texture_multisample`. vrend loads that extension's entry points from EGL, as libepoxy does not know them,
   and uses them for its multisample textures, its format and sample count checks and the sample mask; shaders that
   read a multisample texture enable the extension. The guest gets ANGLE's `GL_MAX_SAMPLES`, at least 4, and
   multisampled EGL configurations. The extension has no multisample 2D arrays, which vrend refuses, as it does a
   multisample texture with more samples than its format allows.
5. **Presentation.** The window keeps the framework's view for input and draws the scanout and the guest's cursor over
   it on a `CAMetalLayer`. ANGLE draws into the drawable's texture and signals a shared event, at most once a screen
   refresh and only when the scanout changed. Screenshots, `wait`, the Dock tile and recordings read the same scanout. A
   resize sends the guest a display event with an EDID whose preferred mode is the new size.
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
