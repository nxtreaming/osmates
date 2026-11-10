# Mesa (KosmicKrisp)

KosmicKrisp, Mesa's Vulkan driver on Metal, which Venus runs the Vulkan commands of accelerated Linux guests on. Vulkan
1.4 conformant on Apple silicon; it needs macOS 26 or later and Metal 4. `scripts/build/build-virgl.sh` downloads the
release `component.json` names, checks its SHA-256, applies `patches/` in name order and builds it with Meson in two
stages, as Mesa builds for another system: first `mesa_clc`, `vtn_bindgen2` and `kk_clc`, which compile the driver's
own OpenCL C shaders with LLVM, SPIRV-LLVM-Translator and SPIRV-Tools, then `libvulkan_kosmickrisp.dylib` with those
three and without LLVM, SPIRV-Tools or the on-disk shader cache, so it links nothing but macOS. The script signs it ad
hoc into `libvulkan_kosmickrisp.xcframework` and writes its manifest, `RenderServer/kosmickrisp_icd.json`, which names
the library by file name: the loader opens it as dyld looks a name up, in the render server's rpath, the bundle's
Frameworks.

- Release: 26.3.0, of 2026-11-09, with KosmicKrisp's fix of host pointer imports at an offset, which Venus' host
  visible memory is. It carries no fix of Venus' own: the pinned virglrenderer gives a guest a device-local memory
  type of its own (merge request !1692), so tiled images never land in imported host memory, which Mesa's merge
  requests !44221 (open) and !44929 (closed) would have fixed in the driver.
- License: the files `licenses/MIT`, `licenses/Apache-2.0` and `licenses/BSL-1.0` are the release's own, unchanged.
  `LICENSE-softfloat` is lines 1 to 44 of `src/util/softfloat.c` and `LICENSE-xxhash` lines 1 to 34 of
  `src/util/xxhash.h`, unchanged, the notices of the BSD code the driver builds in. BLAKE3 in `src/util/blake3`, which
  its authors offer under CC0-1.0 or Apache-2.0, ships no license file in Mesa; `licenses/Apache-2.0` is its text.
  `licenseComments` says which file is under which.
- Patches: none. A patch goes in `patches/`, applied in name order, with a DEP-3 header that says what it fixes, where
  it came from and the upstream merge request it was sent as.

To take a newer release, change `version`, `source.url` and `source.sha256`, list the files the driver's objects
compile (`ninja -t inputs` on the library, then `ninja -t deps` on each object) and check their SPDX lines and license
headers against `license`, compare the license files and their digests, and check that each patch still applies or has
landed upstream.
