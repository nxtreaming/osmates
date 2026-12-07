# directx-native

The interface between virglrenderer's Direct3D renderer and its Direct3D backend, DXMT: the descriptors of resources
shared between processes, and the functions a backend exports for events, shared memory and its executable's name.
`scripts/build/build-virgl.sh` downloads the commit `component.json` names, checks its SHA-256 and unpacks it where
virglrenderer's `subprojects/directx-native.wrap` expects it; the renderer takes its headers alone, with their inline
functions, into `CVirgl` and the render server, as it must not carry its own copy of the backend's state.
`scripts/build/build-dxmt.sh` unpacks the same commit where DXMT's wrap file expects it and stops when that file names
another; DXMT links its library, the events, shared memory and log behind the interface, statically into
`libdxmt-native.dylib`, and exports them to the renderer.

- Commit: `942bd55dc51c`, the one both forks' wrap files name.
- License: Apache-2.0. `LICENSE` is its own, unchanged.
- Changes: none; both builds take its code as it is. A change goes into a fork of it in the `osmates` organization
  ([Forks](../README.md#forks)).

To take a newer commit, change `version`, `source.url` and `source.sha256` to the commit both forks' wrap files name,
and compare `LICENSE` and the SPDX lines of its headers and sources.
