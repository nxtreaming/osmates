# directx-native

The interface between virglrenderer's Direct3D renderer and its Direct3D backend: the descriptors of resources shared
between processes, and the functions a backend exports for events, shared memory and its executable's name.
`scripts/build/build-virgl.sh` downloads the commit `component.json` names, checks its SHA-256 and unpacks it where
virglrenderer's `subprojects/directx-native.wrap` expects it. The renderer takes its headers alone, with their inline
functions, into `CVirgl` and the render server; none of its library is built, as the renderer must not carry its own
copy of the backend's state.

- Commit: `942bd55dc51c`, the one the fork's wrap file names.
- License: Apache-2.0. `LICENSE` is its own, unchanged.
- Changes: none; the build takes its code as it is. A change goes into a fork of it in the `osmates` organization
  ([Forks](../README.md#forks)).

To take a newer commit, change `version`, `source.url` and `source.sha256` to the commit virglrenderer's wrap file
names, and compare `LICENSE` and the SPDX lines of the headers.
