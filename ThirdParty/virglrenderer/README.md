# virglrenderer

The renderer of accelerated Linux guests: it runs the VirGL command streams a guest's Mesa sends over virtio-gpu on
OpenGL ES, which ANGLE provides on Metal, through an EGL display the app owns, and Venus' Vulkan commands on
KosmicKrisp, in its render server. `scripts/build/build-virgl.sh` downloads the commit `component.json` names, checks
its SHA-256, applies `patches/` in name order and builds it with Meson, with venus-protocol as its subproject: the
library with libepoxy into `CVirgl.xcframework`, the vrend renderer on EGL and Venus' proxy, and the render server,
`RenderServer/virgl_render_server`, which the worker's bundle carries in `Contents/Helpers` and starts itself. The DRM
native-context renderers, video, tests and tracing are off. The library's prefix is `/var/empty`, so the render server
path it would fork and exec when the worker handed it none names nothing.

- Revision: a commit on `main` after 1.3.0, for the bounds checks on guest commands, transfers and shaders that landed
  since, and Venus on macOS: the build (merge request !1600), each context's process started with `posix_spawn`
  (!1601), shared memory for host-visible memory (!1602), a driver behind the Khronos loader (!1621), the guest's
  device-local memory type (!1692) and ring priorities (!1705). It builds on macOS as it is.
- License: `COPYING`, the commit's own, unchanged: MIT, for virglrenderer and the Mesa code in it. Two files the
  library builds carry other terms in their header comments, which upstream ships in no separate file:
  `LICENSE-virgl-iov` is lines 7 to 38 of `src/virgl_iov.c`, BSD-3-Clause, and `LICENSE-xxhash` lines 1 to 33 of
  `src/mesa/util/xxhash.h`, BSD-2-Clause, both unchanged.
- Patches, each with a DEP-3 header, `Forwarded: no` until it is sent as a merge request to virgl/virglrenderer, and a
  test in virglrenderer's `tests/`. Written for OSMates, in the order to send them:
  - `0001-vrend-blitter-build-GLSL-ES-3.00-shaders-on-ES-3.0-hosts.patch`: the blitter's shaders ask for GLSL ES 3.10,
    which an OpenGL ES 3.0 host such as ANGLE on Metal does not compile, so blits that need a shader fail.
  - `0002-vrend-type-integer-vertex-attributes-on-OpenGL-ES-hosts.patch`: an OpenGL ES 3.0 host declared every vertex
    shader input a float, so a draw with an integer attribute failed on ANGLE and ended the guest's context. The
    integer masks are now set when the vertex elements are made, and every OpenGL ES host uses typed inputs.
  - `0003-vrend-read-zero-stride-integer-vertex-attributes-in-their-format.patch`: a constant integer attribute, of
    zero stride, is read in its own format and width at its element's offset and set on its integer input.
  - `0004-vrend-refuse-multisample-textures-with-more-samples-than-the-format-has.patch`: a host's GL refuses a
    multisample texture with more samples than its format allows, which vrend did not notice, so the resource had no
    storage. Where `glGetInternalformativ` is available, such a resource is now refused.
  - `0005-vrend-use-GL_ANGLE_texture_multisample-on-ES-3.0-hosts.patch`: an OpenGL ES 3.0 host has multisample
    textures only through `GL_ANGLE_texture_multisample`, whose entry points libepoxy does not know, so the guest got
    `GL_MAX_SAMPLES` 1. vrend now loads them from EGL for its multisample textures, format and sample count checks and
    sample mask, refuses multisample 2D arrays there, and enables the extension in shaders that read multisample
    textures. It builds on 0001 and 0004, whose lines it changes.
  - `0006-vrend-limit-what-contexts-can-make-vrend-hold.patch`: `virgl_renderer_set_limits` sets limits on the GL
    contexts, objects and shader text a context's streams make vrend hold, for each context and for all together,
    and on the text and tokens one shader declares; a command past one fails its context.
    `OSMatesVirgl/VirglRenderer.swift` sets them when the renderer starts.
  - `0008-vrend-take-the-closest-wrap-mode-an-OpenGL-ES-host-has.patch`: an OpenGL ES host without texture border
    clamp, such as ANGLE on Metal, refused a sampler state with `CLAMP_TO_BORDER`, which ended the guest's context,
    Xorg's and Chromium's as they started. There it now samples as `CLAMP_TO_EDGE`, and the mirror clamp modes as
    `GL_EXT_texture_mirror_clamp_to_edge` or mirrored repeat, as GLES warnings.
- Patches taken from open merge requests, unchanged, with their authors in the DEP-3 header, until they land:
  - `0007-vkr-import-shared-memory-as-host-memory-instead-of-an-MTLBuffer.patch`, osy's merge request !1685: Venus'
    host-visible memory is shared memory imported with `VK_EXT_external_memory_host`, where it was wrapped in an
    `MTLBuffer` on the device `VK_EXT_metal_objects` names, which KosmicKrisp does not have, so every host-visible
    allocation failed on it.
- Merge requests not carried: !1688 (fences through a pipe where there is no eventfd) changes only a renderer without
  vrend; with vrend, virglrenderer keeps no fence thread on macOS, and the worker's polling retires Venus' fences from
  the shared memory the render server writes them to. !1696 (memory export through import) would give the guest
  dma-bufs that vrend, on macOS, cannot import, so the guest presents Vulkan windows through Mesa's software path.

To take a newer commit or release, change `version`, `source.url` and `source.sha256`, compare the three license files
with the source and their digests, drop each patch that has landed upstream, and check that the others still apply.
