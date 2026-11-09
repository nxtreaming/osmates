# virglrenderer

The renderer of accelerated Linux guests: it runs the VirGL command streams a guest's Mesa sends over virtio-gpu on
OpenGL ES, which ANGLE provides on Metal, through an EGL display the app owns. `scripts/build/build-virgl.sh` downloads
the commit `component.json` names, checks its SHA-256, applies `patches/` in name order and builds it with Meson as a
static library with libepoxy into `CVirgl.xcframework`: the vrend renderer on EGL, with Venus, the DRM native-context
renderers, video, tests and tracing off.

- Revision: a commit on `main` after 1.3.0, for the bounds checks on guest commands, transfers and shaders that landed
  since. It builds on macOS as it is.
- License: `COPYING`, the commit's own, unchanged: MIT, for virglrenderer and the Mesa code in it. Two files the
  library builds carry other terms in their header comments, which upstream ships in no separate file:
  `LICENSE-virgl-iov` is lines 7 to 38 of `src/virgl_iov.c`, BSD-3-Clause, and `LICENSE-xxhash` lines 1 to 33 of
  `src/mesa/util/xxhash.h`, BSD-2-Clause, both unchanged.
- Patches:
  - `0001-vrend-blitter-build-GLSL-ES-3.00-shaders-on-ES-3.0-hosts.patch`: the blitter's shaders ask for GLSL ES 3.10,
    which an OpenGL ES 3.0 host such as ANGLE on Metal does not compile, so blits that need a shader fail. Written for
    OSMates; to be sent as a merge request to virgl/virglrenderer.
  - `0002-vrend-type-integer-vertex-attributes-on-OpenGL-ES-hosts.patch`: an OpenGL ES 3.0 host declared every vertex
    shader input a float, so a draw with an integer attribute failed on ANGLE and ended the guest's context; a constant
    integer attribute is now also read in its own format and width. Written for OSMates; to be sent as a merge request
    to virgl/virglrenderer.
  - `0003-vrend-use-GL_ANGLE_texture_multisample-on-ES-3.0-hosts.patch`: an OpenGL ES 3.0 host has multisample
    textures only through `GL_ANGLE_texture_multisample`, whose entry points libepoxy does not know, so the guest got
    `GL_MAX_SAMPLES` 1. vrend now loads them from EGL for its multisample textures, format and sample count checks and
    sample mask, refuses multisample 2D arrays there, and enables the extension in shaders that read multisample
    textures. On a host with `glGetInternalformativ` it also refuses a multisample texture with more samples than its
    format allows, which the host's GL refused without vrend noticing. Written for OSMates; to be sent as a merge
    request to virgl/virglrenderer after the one for 0001, whose lines it changes.

To take a newer commit or release, change `version`, `source.url` and `source.sha256`, compare the three license files
with the source and their digests, drop each patch that has landed upstream, and check that the others still apply.
