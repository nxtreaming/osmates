# ANGLE

OpenGL ES 3.0 and EGL on Metal, which virglrenderer draws accelerated Linux guests' commands with.
`scripts/build/build-virgl.sh` fetches the revision `component.json` names with Chromium's depot_tools, as
`fetch angle` does but pinned, and gclient checks each dependency against the commit or digest ANGLE's `DEPS` pins. GN
and Ninja build libEGL and libGLESv2 for Metal alone, in release, without the other back ends or Perfetto tracing, and
the script signs each ad hoc into its own xcframework, `libEGL.xcframework` and `libGLESv2.xcframework`, beside
`CVirgl.xcframework`.

- Revision: the one Chrome 157.0.8103.39 ships on the Mac, on ANGLE's `chromium/8103` branch. The script takes
  depot_tools at the commit this revision's `DEPS` pins as `third_party/depot_tools`.
- Checksum: the commit ID, a hash that covers every file in the commit. The script checks depot_tools' commit, and
  that none of its files changed, before running it, and ANGLE's commit before any of ANGLE's hooks or build steps run.
  chromium.googlesource.com builds its archives on request, with no fixed SHA-256.
- Loading: a bundle that links the two libraries embeds both in one folder on its rpath, such as `Contents/Frameworks`,
  and signs them. libepoxy opens `libEGL.dylib` and `libGLESv2.dylib` by name, which dyld looks up as
  `@rpath/libEGL.dylib` and `@rpath/libGLESv2.dylib`, and libEGL opens libGLESv2 from its own folder.
- License: `LICENSE`, ANGLE's own, unchanged, which also covers its copy of Chromium's base helpers. The libraries build
  in xxHash, under BSD-2-Clause in `LICENSE-xxhash`, the tree's `src/common/third_party/xxhash/LICENSE`, and Chromium's
  zlib, under Zlib in `LICENSE-zlib`, the `LICENSE` of the zlib commit `DEPS` pins. Its compression helpers are under
  Chromium's license, `LICENSE-chromium`, from Chromium's tag `157.0.8103.39`. libGLESv2 builds in Arm's astc-encoder,
  which decodes ASTC textures the GPU cannot sample, under Apache-2.0 in `LICENSE-astc-encoder`, the `LICENSE.txt` of
  the astc-encoder commit `DEPS` pins, unchanged. The Khronos API headers ANGLE compiles
  against carry no code into the libraries.
- Changes: none; the build takes upstream's code as it is. A change goes into a fork of it in the `osmates`
  organization ([Forks](../README.md#forks)).

To take a newer revision, use the one a stable Chrome ships on the Mac, change `version` and `source.url`, set
`DEPOT_TOOLS_REVISION` in the script to the depot_tools commit its `DEPS` pins, and compare the four license files and
their digests.
