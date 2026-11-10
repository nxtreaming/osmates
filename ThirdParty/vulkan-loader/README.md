# Vulkan Loader

The Khronos Vulkan loader, `libvulkan.1.dylib`, which virglrenderer's render server opens by name to load KosmicKrisp.
`scripts/build/build-virgl.sh` downloads the release `component.json` names, checks its SHA-256, builds it with CMake
against the Vulkan headers of the same release, whose tag and SHA-256 the script names as they put no code into it, and
signs it ad hoc into `libvulkan.xcframework`. The worker starts the render server with `VK_DRIVER_FILES` naming the
bundle's `kosmickrisp_icd.json` alone and `VK_LOADER_LAYERS_DISABLE=~all~`, so the loader loads no other driver and no
layer from the Mac.

- Release: the tag of the Vulkan SDK 1.4.363.0, the API version of the pinned Mesa's headers.
- License: `LICENSE.txt`, the release's own, unchanged: Apache-2.0. The loader builds in cJSON, under MIT;
  `LICENSE-cJSON` is lines 1 to 21 of `loader/cJSON.c`, unchanged. The files under other terms are Windows' and
  Fuchsia's, which a macOS build leaves out.
- Patches: none. A patch goes in `patches/`, applied in name order, with a DEP-3 header that says what it fixes, where
  it came from and the upstream pull request it was sent as.

To take a newer release, change `version`, `source.url` and `source.sha256`, set `VULKAN_HEADERS_SHA256` in the script
to the digest of the Vulkan-Headers archive of the same tag, compare the license files and their digests, and check
that each patch still applies or has landed upstream.
