# libepoxy

The OpenGL ES and EGL dispatch virglrenderer calls through. It opens ANGLE's `libEGL.dylib` and `libGLESv2.dylib` by
name when it first resolves a function, which dyld looks up as `@rpath/libEGL.dylib` and `@rpath/libGLESv2.dylib`.
`scripts/build/build-virgl.sh` downloads the commit `component.json` names, checks its SHA-256 and builds it with Meson
as a static library, EGL on and GLX, X11, tests and docs off, into `CVirgl.xcframework`.

- Revision: a commit on `master` after 1.5.10, the first with EGL on macOS (pull request 239, "Support ANGLE on macOS").
  No release has it yet.
- License: `COPYING`, the commit's own, unchanged. The library is MIT. Its dispatch code is generated from the Khronos
  registry files `gl.xml` and `egl.xml` in `registry/`, whose SPDX line at this commit is Apache-2.0; `COPYING` still
  quotes their earlier terms. `LICENSE-registry` is the Apache License 2.0 as the Apache Software Foundation publishes
  it at <https://www.apache.org/licenses/LICENSE-2.0.txt>, since upstream ships no copy. The registry has no NOTICE
  file.
- Patches: none. A patch goes in `patches/`, applied in name order, with a header that says what it fixes, where it
  came from and the upstream issue or merge request it was sent as.

To take a release or a newer commit, change `version`, `source.url` and `source.sha256`, compare `COPYING` and its
digest, check the registry files' license lines, and check that each patch still applies or has landed upstream.
