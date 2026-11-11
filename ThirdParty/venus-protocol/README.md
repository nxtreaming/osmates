# venus-protocol

The Venus wire protocol: the encoders and decoders of Vulkan commands that virglrenderer's Venus renderer, in the render
server, and its proxy, in the worker, compile. `scripts/build/build-virgl.sh` downloads the tag `component.json` names,
checks its SHA-256 and unpacks it where virglrenderer's `subprojects/venus-protocol.wrap` expects it, so Meson builds
it as a subproject and downloads nothing; the protocol's generator runs with Mako from the script's Python environment.

- Release: v1.1.3, the version the pinned virglrenderer asks for.
- License: the generator and its templates are MIT, as their SPDX lines say; the Khronos registry files it generates
  from, `xmls/vk.xml` and the protocol's own XML, are Apache-2.0 OR MIT, taken under MIT. Upstream ships no license
  file: `LICENSE` is the MIT License as SPDX publishes it, with the copyright lines of the templates and of `vk.xml`.
- Changes: none; the build takes upstream's code as it is. A change goes into a fork of it in the `osmates`
  organization ([Forks](../README.md#forks)).

To take a newer tag, change `version`, `source.url` and `source.sha256` to the version virglrenderer's `meson.build`
asks for, and check the SPDX lines of the templates and the registry files.
