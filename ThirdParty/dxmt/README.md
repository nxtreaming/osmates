# DXMT

Direct3D 11 on Metal: the library a Direct3D context's process of the render server opens to replay a Windows guest's
Direct3D 11 calls, which virglrenderer's Direct3D renderer decodes ([virglrenderer](../virglrenderer/README.md)).
OSMates builds it from its fork, <https://github.com/osmates/dxmt>
([ADR-0183](../../docs/adr/0183-third-party-changes-in-forks.md)). `scripts/build/build-dxmt.sh` downloads GitHub's
archive of the commit `component.json` names and checks its SHA-256, puts the DirectX headers of the fork's
`include/native/directx` submodule and [directx-native](../directx-native/README.md) at the commit the fork's wrap file
names where Meson expects them, builds [LLVM](../llvm/README.md)'s libraries the shader converter links, and builds
`libdxmt-native.dylib` with Meson. The script signs it ad hoc into `libdxmt-native.xcframework`; the worker's bundle
embeds it in `Contents/Frameworks`, signed as its other libraries are, where the render server's rpath finds it by
name. It links nothing but macOS.

- Upstream: <https://github.com/3Shain/dxmt>, `main` at `0060b56d03e8` (2026-12-03). Upstream builds DXMT for Wine;
  its native build has no single library and no interface for an embedder such as the render server.
- Fork: `main` mirrors upstream's `main`. `osmates` is upstream's `main` at `0060b56d03e8` plus, in this order, each
  commit signed. None is for upstream, whose contribution rules refuse code an agent wrote.
  - Another fork of DXMT's native build, taken under DXMT's license with their authors kept, rebased onto
    `0060b56d03e8`: `6ebfef2` builds every Direct3D module into one `libdxmt-native.dylib`, `2c2bfaf` shared
    textures and events between processes, `d688972` skips draws with no pipeline, `244d250` retries a failed
    pipeline without integer attachment writes, `cfa635d` retains errors that cross into the Metal layer, `6c21710`
    typed shader outputs for integer render targets, `ca61773` names shared memory for the App Sandbox, `38ee703` and
    `ce255bf` build changes, `c456c04` and `32cbd22` the Metal language versions the shader converter targets,
    `37a39ae` headless Apple platforms, `e4bdc11` the native test suite, `309db8d` BC textures emulated where the GPU
    has none, `31b2637` version 2 of the shared texture handle, `b0df629`, `71ec442` and `77892f1` the build's private
    Metal symbols and logic operations, `b9e910b` an occlusion query ending in a chunk without draws, `5edbef5` an
    embedder's shared memory behind a dynamic buffer's renames, `d94312d` UpdateSubresource into staging resources,
    `333125a` the embedder interface, events and shared memory from directx-native, `996db26` the x86-64 calling
    convention, `da3d3aa` all 32 vertex buffer slots. Where upstream had changed the same code, a commit says how it
    was rebased in a bracketed line; one commit of the series, the R32Sint capabilities, upstream already has.
  - `50db4cc` takes directx-native `942bd55dc51c`, the commit virglrenderer's Direct3D renderer compiles, so the
    renderer and DXMT share one interface.

  The series' own test is `tests/native`, an offscreen Direct3D 11 suite that runs on the Mac: 181 checks pass on
  `50db4cc`, from device creation and feature levels to draws, compute, queries, fences with the embedder's events,
  BC uploads and the embedder's shared memory behind dynamic buffers.
- What the library does without a guest: `RenderServerTests` checks that the built library answers the interface
  version virglrenderer's Direct3D renderer checks and makes a Direct3D 11 device on the Mac's GPU.
- License: `LICENSE` and `COPYING.LIB`, the commit's own, unchanged: LGPL-2.1-or-later. `LICENSE.OLD`, unchanged, is
  the MIT license of DXMT's releases before it. `LICENSE-dxvk` is `src/util/dxvk.LICENSE`, unchanged, Zlib, for the
  files based on DXVK. Two parts came from other projects under MIT with only a line naming the license in their
  files: `LICENSE-dxbc-spirv` is dxbc-spirv's `LICENSE` at `4d57904509a0`, for `src/util/util_md5` and
  `util_svector`, and `LICENSE-DXBCParser` Microsoft's D3D12TranslationLayer's `LICENSE` at `81f92db74cfc`, for
  `libs/DXBCParser`. `LICENSE-bcdec` is lines 1434 to 1489 of `src/util/bcdec/bcdec.h`, unchanged, MIT or the
  Unlicense. The library is a separate dynamic library that OSMates loads and never links, with its own install
  name, so it can be replaced by a build of the same source, GitHub's archive of the commit `component.json` names,
  which Help > Acknowledgments links ([License policy](../README.md#license-policy)). The fork keeps every commit a
  release built under a `pinned/<commit>` tag, so that link keeps working.

## Updating

To take a newer upstream, in a clone of the fork with upstream as the remote `upstream`:

```sh
git fetch --all
git push origin upstream/main:main
old=$(git rev-parse origin/osmates)
git tag "pinned/$old" "$old"
git push origin "pinned/$old"
git switch -C osmates origin/osmates
git rebase upstream/main
git push --force-with-lease origin osmates
```

- `git rebase` drops a commit whose change upstream already has; drop one that upstream took in another form with
  `git rebase --skip`, and remove it above.
- Build the library and `tests/native` as its README says and run the suite, then, in OSMates, set `version` to the
  new head, `source.url` to `https://github.com/osmates/dxmt/archive/<head>.tar.gz`, `source.sha256` to the archive's
  digest (`curl -fsSL <url> | shasum -a 256`) and `fork.upstream.commit` to upstream's commit. Set `DIRECTX_HEADERS_REVISION` and `DIRECTX_HEADERS_SHA256` in
  `scripts/build/build-dxmt.sh` to the commit the fork's `include/native/directx` submodule names and its archive's
  digest. Compare the notice files with the source, then run `make dxmt` and `swift test --filter RenderServerTests`.
