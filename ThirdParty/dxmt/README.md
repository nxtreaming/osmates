# DXMT

Direct3D 11 and 12 on Metal: the library a Direct3D context's process of the render server opens to replay a Windows
guest's Direct3D calls, which virglrenderer's Direct3D renderer decodes ([virglrenderer](../virglrenderer/README.md)).
OSMates builds it from its fork, <https://github.com/osmates/dxmt>
([ADR-0183](../../docs/adr/0183-third-party-changes-in-forks.md)). `scripts/build/build-dxmt.sh` downloads GitHub's
archive of the commit `component.json` names and checks its SHA-256, puts the DirectX headers of the fork's
`include/native/directx` submodule and [directx-native](../directx-native/README.md) at the commit the fork's wrap file
names where Meson expects them, builds [LLVM](../llvm/README.md)'s libraries the shader converter links, and builds
`libdxmt-native.dylib` with Meson, Direct3D 12 included. The script signs it ad hoc into `libdxmt-native.xcframework`;
the worker's bundle embeds it in `Contents/Frameworks`, signed as its other libraries are, where the render server's
rpath finds it by name. It links nothing but macOS.

Every build carries DXMT's Direct3D 12, but a guest reaches it only on a machine a Debug build's switch names, until
DXMT releases Direct3D 12 itself ([ADR-0193](../../docs/adr/0193-accelerated-gpu-on-the-engine.md)'s Windows
amendment).

- Upstream: <https://github.com/3Shain/dxmt>, `main` at `ca4f7fb1865e`, the v0.81 release (2026-12-08). Upstream builds
  DXMT for Wine; its native build has no single library, no interface for an embedder such as the render server, and
  no Direct3D 12. Upstream's Direct3D 12 is in `main` but not released: the v0.81 notes call it a super alpha with
  no plan to ship it soon. As built here it reports feature level 11_1 at most, shader model 6.0, resource binding
  tier 2, no tiled resources and no wave operations, and it takes DXBC and DXIL shaders, DXIL through airconv's DXIL
  converter.
- Fork: `main` mirrors upstream's `main`. `osmates` is upstream's `main` at `ca4f7fb1865e` plus, in this order, each
  commit signed. None is for upstream, whose contribution rules refuse code an agent wrote.
  - Another fork of DXMT's native build, taken under DXMT's license with their authors kept, rebased onto
    `ca4f7fb1865e`: `77ae344` builds every Direct3D module into one `libdxmt-native.dylib`, `58e1a7a` shared
    textures and events between processes, `950dc1d` skips draws with no pipeline, `e84be5a` retries a failed
    pipeline without integer attachment writes, `f0ff3c4` retains errors that cross into the Metal layer, `60f3268`
    typed shader outputs for integer render targets, `9ddd373` names shared memory for the App Sandbox, `752b66e` and
    `35dc2e0` build changes, `b41025c` and `2a591c0` the Metal language versions the shader converter targets,
    `fbf2ad1` headless Apple platforms, `8ac05ee` the native test suite, `71c1b9c` BC textures emulated where the GPU
    has none, `7f26d7b` version 2 of the shared texture handle, `2f86db4`, `25ecc5c` and `0e6ef65` the build's private
    Metal symbols and logic operations, `17b7a51` an occlusion query ending in a chunk without draws, `0849ab1` an
    embedder's shared memory behind a dynamic buffer's renames, `21e2119` UpdateSubresource into staging resources,
    `9ff84c1` the embedder interface, events and shared memory from directx-native, `d6f21c6` the x86-64 calling
    convention, `88b71d7` all 32 vertex buffer slots. Where upstream had changed the same code, a commit says how it
    was rebased in a bracketed line; one commit of the series, the R32Sint capabilities, upstream already has.
  - `60485b3` takes directx-native `942bd55dc51c`, the commit virglrenderer's Direct3D renderer compiles, so the
    renderer and DXMT share one interface.
  - `8624288` compiles Direct3D 12 against mingw-w64's `d3d12.h` and `d3d12sdklayers.h` at `57b59503`, unchanged in
    `include/native/mingw-w64`, which the native build searches before the 2022 headers of `include/native/directx`
    that lack the newer `ID3D12Device` revisions. The same commit has a struct-returning method take its return slot
    after `this`, as the Microsoft ABI and the renderer's C tables do, and makes the flag operators `constexpr`.
  - `7c26eac` builds Direct3D 12 into the one image: `DllMain` only on Windows, the Win32 shims the native build
    already has, file-local swapchain helpers whose names Direct3D 11 and DXGI also define, and `SetEvent` signalling
    the embedder's directx-native event.
  - `c93d9b7` exports `dxmt_open_existing_heap_from_fd`, directx-native's heap import, from an image built with
    Direct3D 12: it maps a window of the embedder's shared memory as an `ID3D12Heap` of type upload, readback or
    custom, and a buffer placed on it is a no-copy Metal buffer over those pages, which keep the mapping alive after
    the heap goes; a texture can't be placed on it.

  The series' own test is `tests/native`, an offscreen Direct3D 11 suite that runs on the Mac: 181 checks pass on
  `c93d9b7`, with the same results and image checksums as on the previous head `50db4cc`, from device creation and
  feature levels to draws, compute, queries, fences with the embedder's events, BC uploads and the embedder's shared
  memory behind dynamic buffers. It has no Direct3D 12 checks.
- What the library does without a guest: `RenderServerTests` checks that the built library answers the interface
  version virglrenderer's Direct3D renderer checks and makes a Direct3D 11 device on the Mac's GPU, and that its
  Direct3D 12 makes a device, serializes a root signature through its own calling convention and imports a heap whose
  placed buffer reads and writes the same pages as the memory it came from.
  `VirglRendererTests.offersDXMTsDirect3D12OnlyWithTheSwitch` checks that the capability set offers Direct3D 12 and
  DXIL, 0xF7, with the Debug switch and this library, and 0xB6 without the switch. `D3D11On12CreateDevice` answers
  `E_NOTIMPL`, as upstream's does.
- License: `LICENSE` and `COPYING.LIB`, the commit's own, unchanged: LGPL-2.1-or-later. `LICENSE.OLD`, unchanged, is
  the MIT license of DXMT's releases before it. `LICENSE-dxvk` is `src/util/dxvk.LICENSE`, unchanged, Zlib, for the
  files based on DXVK. Two parts came from other projects under MIT with only a line naming the license in their
  files: `LICENSE-dxbc-spirv` is dxbc-spirv's `LICENSE` at `4d57904509a0`, for `src/util/util_md5` and
  `util_svector`, and `LICENSE-DXBCParser` Microsoft's D3D12TranslationLayer's `LICENSE` at `81f92db74cfc`, for
  `libs/DXBCParser`. `LICENSE-bcdec` is lines 1434 to 1489 of `src/util/bcdec/bcdec.h`, unchanged, MIT or the
  Unlicense. The Direct3D 12 headers in `include/native/mingw-w64` are generated from Wine's IDL under the
  LGPL-2.1-or-later, `COPYING.LIB`'s license. The library is a separate dynamic library that OSMates loads and never
  links, with its own install name, so it can be replaced by a build of the same source, GitHub's archive of the
  commit `component.json` names, which Help > Acknowledgments links
  ([License policy](../README.md#license-policy)). The fork keeps every commit a release built under a
  `pinned/<commit>` tag, so that link keeps working; the tag of `50db4cc` keeps 0.5.0's.

## Updating

To take a newer upstream, in a clone of the fork with upstream as the remote `upstream`:

```sh
git fetch --all
git push origin upstream/main:main
old=$(git rev-parse origin/osmates)
git tag -s "pinned/$old" "$old" -m "osmates before the rebase onto upstream"
git push origin "pinned/$old"
git switch -C osmates origin/osmates
git rebase upstream/main
git push --force-with-lease origin osmates
```

- `git rebase` drops a commit whose change upstream already has; drop one that upstream took in another form with
  `git rebase --skip`, and remove it above. Once upstream's native build compiles Direct3D 12 with its own headers,
  `8624288` and `7c26eac` may go.
- Build the library with `-Denable_d3d12=true` and `tests/native` as its README says and run the suite, then, in
  OSMates, set `version` to the new head, `source.url` to `https://github.com/osmates/dxmt/archive/<head>.tar.gz`,
  `source.sha256` to the archive's digest (`curl -fsSL <url> | shasum -a 256`) and `fork.upstream.commit` to
  upstream's commit. Set `DIRECTX_HEADERS_REVISION` and `DIRECTX_HEADERS_SHA256` in `scripts/build/build-dxmt.sh` to
  the commit the fork's `include/native/directx` submodule names and its archive's digest. Compare the notice files
  with the source, then run `make dxmt` and
  `swift test --filter "RenderServerTests|VirglRendererTests"`.
