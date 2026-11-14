# Mesa (KosmicKrisp)

KosmicKrisp, Mesa's Vulkan driver on Metal, which Venus runs the Vulkan commands of accelerated Linux guests on. Vulkan
1.4 conformant on Apple silicon; it needs macOS 26 or later and Metal 4. OSMates builds it from its fork,
<https://github.com/osmates/mesa> ([ADR-0183](../../docs/adr/0183-third-party-changes-in-forks.md)).
`scripts/build/build-virgl.sh` downloads GitHub's archive of the commit `component.json` names, checks its SHA-256 and
builds it with Meson in two stages, as Mesa builds for another system: first `mesa_clc`, `vtn_bindgen2` and `kk_clc`,
which compile the driver's own OpenCL C shaders with LLVM, SPIRV-LLVM-Translator and SPIRV-Tools, then
`libvulkan_kosmickrisp.dylib` with those three and without LLVM, SPIRV-Tools or the on-disk shader cache, so it links
nothing but macOS. The script signs it ad hoc into `libvulkan_kosmickrisp.xcframework` and writes its manifest,
`RenderServer/kosmickrisp_icd.json`, which names the library by file name: the loader opens it as dyld looks a name
up, in the render server's rpath, the bundle's Frameworks.

- Upstream: <https://gitlab.freedesktop.org/mesa/mesa>, `main` at `5dc8f58febcb`, after 26.3.0, for KosmicKrisp's
  geometry shaders, which 26.3.0 lacks and DXVK needs. It has KosmicKrisp's fix of host pointer imports at an offset,
  which Venus' host visible memory is, as 26.3.0 does, and no fix of Venus' own: the pinned virglrenderer gives a
  guest a device-local memory type of its own (merge request !1692), so tiled images never land in imported host
  memory, which Mesa's merge requests !44221 (open) and !44929 (closed) would have fixed in the driver. It builds on
  macOS as it is.
- Fork: `main` mirrors upstream's `main`. `osmates` is upstream's `main` at `5dc8f58febcb` plus, in this order:
  - Willie Abrams' seven commits of
    [!44928](https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/44928), kk: Implement
    VK_EXT_transform_feedback, rebased with their author kept, each saying where it comes from: `2659cb80` kk: Keep GS
    metadata with the pipeline's VS, `d083dcb4` kk: Support transform feedback in GS emulation, `eb0d4ded` kk: Add a
    passthrough GS for transform feedback, `05d4ba90` kk: Rasterize the selected GS stream, `462cd327` kk: Support
    transform feedback stream queries, `2f666e13` kk: Implement vkCmdDrawIndirectByteCount2EXT and `a08142c3` kk:
    Advertise VK_EXT_transform_feedback. Transform feedback with four streams, its queries and byte count draws,
    through the geometry shader emulation KosmicKrisp shares with Honeykrisp; Direct3D 11's stream output needs it
    through DXVK. Two of them say how they meet KosmicKrisp's compute dispatch workaround for M1 and M2, which
    landed after the request's base.
  - OSMates' five commits for polygon modes, Vulkan's `fillModeNonSolid`, which DXVK requires of every device, in two
    merge requests, neither sent yet:
    - `2639a63c` kk: Reduce the Vulkan topology before checking for bresenham lines, a request of its own. It applies
      to upstream's `main` without !44928. On the fork's branch `kk-bresenham-topology`.
    - kk: Advertise fillModeNonSolid, on the fork's branch `polygon-mode`: `19e37c68` kk: Rasterize
      VK_POLYGON_MODE_LINE with Metal's lines fill mode, `b984d204` poly: Rasterize a geometry shader's triangles as
      points, `e43d0c13` kk: Emulate VK_POLYGON_MODE_POINT in the geometry stage and `db10c617` kk: Advertise
      fillModeNonSolid. It builds on `2639a63c`, which changes the same lines, and on !44928's passthrough GS
      (`eb0d4ded`), so it goes upstream after both. Metal draws a triangle's edges as lines but has no fill mode for
      points, so a geometry shader, the application's or a passthrough one, draws the vertices of each triangle left
      after culling and clipping as points, with the polygon's facing, flat values and depth bias. Transform feedback
      still captures the triangles.
  - OSMates' two commits for texel buffer offsets, which vkd3d-proton requires of every device for Direct3D 12, in one
    merge request not sent yet, on the fork's branch `texel-offset`: `aed4a132` kk: Allow texel buffer views at any
    texel offset and `fa3c7b57` kk: Report single texel alignment for texel buffers. Metal starts a texture buffer
    only at a multiple of 16 bytes, so the driver creates a view's texture at the multiple below the view's offset,
    keeps the texels in between in the descriptor and adds them to every coordinate in the shader. They apply to
    upstream's `main` without the commits above.
- Tests: Khronos' conformance tests run against the driver on a Mac, as Mesa keeps no tests of its own for
  KosmicKrisp. [Conformance](#conformance) compares the fork with 26.3.0, with `a08142c3`, the pin before polygon
  modes, and with `db10c617`, the pin before texel buffer offsets, and names what no run reached.
- License: the files `licenses/MIT`, `licenses/Apache-2.0` and `licenses/BSL-1.0` are the tree's own, unchanged.
  `LICENSE-softfloat` is lines 1 to 44 of `src/util/softfloat.c` and `LICENSE-xxhash` lines 1 to 34 of
  `src/util/xxhash.h`, unchanged, the notices of the BSD code the driver builds in. BLAKE3 in `src/util/blake3`, which
  its authors offer under CC0-1.0 or Apache-2.0, ships no license file in Mesa; `licenses/Apache-2.0` is its text.
  `licenseComments` says which file is under which.

## Conformance

VK-GL-CTS 1.4.7.1 on an M4 Pro with macOS 27, through the Vulkan loader OSMates bundles with one driver: 26.3.0, the
fork at `a08142c3`, before polygon modes, and the fork at `db10c617`, release builds.

| Group | Cases | 26.3.0 | `a08142c3` | `db10c617` |
| --- | --- | --- | --- | --- |
| `dEQP-VK.transform_feedback.*` | 133,719 | 133,719 not supported | 5,828 pass, 127,891 not supported | 5,828 pass, 0 fail, 127,891 not supported |
| `dEQP-VK.api.smoke.*` | 8 | 8 pass | 8 pass | 8 pass, 0 fail |
| `dEQP-VK.geometry.*` | 200 | not run: no `geometryShader` | 182 pass, 18 not supported | 182 pass, 0 fail, 18 not supported |
| `dEQP-VK.query_pool.*` | 19,276 | 456 pass, 18,820 not supported | 456 pass, 18,820 not supported | 456 pass, 0 fail, 18,820 not supported |
| `dEQP-VK.rasterization.culling.*` | 43 | not run | 19 pass, 24 not supported | 43 pass, 0 fail |
| `dEQP-VK.rasterization.primitive_size.*` | 26 | not run | 16 pass, 10 not supported | 20 pass, 0 fail, 6 not supported |
| `dEQP-VK.draw.*depth_bias*` | 90 | not run | 18 pass, 72 not supported | 22 pass, 0 fail, 68 not supported |
| Polygon mode cases | 215 | 14 pass, 201 not supported | 32 pass, 183 not supported | 77 pass, 0 fail, 138 not supported |

No case failed or crashed on any driver, and none that passes on `a08142c3` stopped passing.

- The fork's transform feedback cases that are not supported need `VK_EXT_primitives_generated_query`, graphics
  pipeline libraries, more than four streams or buffers, `shaderFloat64`, shader objects or larger limits.
- The polygon mode cases are those of `dEQP-VK.rasterization.culling.*`, `dEQP-VK.draw.renderpass.*`,
  `dEQP-VK.tessellation.misc_draw.*` and a few other groups that draw with a polygon mode, 26 of the fork's passes
  with points. Those not supported need rectangular or smooth lines, mesh shaders, graphics pipeline libraries,
  shader objects, a dynamic polygon mode, more than one physical device or `polygonModePointSize`, which is false:
  points of polygons are 1 pixel.
- Untested:
  - The paths of the count shader and the passthrough GS, which points use too, that take KosmicKrisp's compute
    dispatch workaround for M1 and M2, `KK_WORKAROUND_19`. An M4 Pro does not take it.
  - Points drawn to a viewport other than 0. The driver has `multiViewport` and 16 viewports, and takes a polygon's
    viewport from its provoking vertex, but no case draws points to another viewport.
  - Points with a negative viewport height.
  - The depth bias of points on a float depth format, whose minimum resolvable difference comes from the polygon's
    largest depth, against a reference: only `D16_UNORM`, and a slope on `D32_SFLOAT`, ran.

Texel buffer offsets, the same way: the fork at `db10c617` and at `fa3c7b57`, release builds.

| Group | Cases | `db10c617` | `fa3c7b57` |
| --- | --- | --- | --- |
| `dEQP-VK.texture.*buffer*` | 23 | 13 pass, 10 not supported | 13 pass, 0 fail, 10 not supported |
| `dEQP-VK.image.*buffer*` | 2,545 | 1,686 pass, 859 not supported | 1,686 pass, 0 fail, 859 not supported |
| `dEQP-VK.binding_model.*texel*` | 9,969 | 7,800 pass, 2,169 not supported | 7,800 pass, 0 fail, 2,169 not supported |
| `dEQP-VK.robustness.*texel*` | 12,078 | 4,635 pass, 7,443 not supported | 4,635 pass, 0 fail, 7,443 not supported |
| `dEQP-VK.api.smoke.*` | 8 | 8 pass | 8 pass, 0 fail |
| Buffer view, limit and format cases | 3,587 | 993 pass, 2,594 not supported | 993 pass, 0 fail, 2,594 not supported |

No case failed or crashed on either driver, and none changed its result.

- With single texel alignment, the CTS starts the views of the 648 `image.*.minalign*` cases and the 2,400
  `binding_model.shader_access.*offset_nonzero` cases that run at one texel, 4 bytes for RGBA8, where it started them
  at 16 bytes before. All of them pass.
- The buffer view, limit and format cases are `api.buffer_view.*`, `memory.requirements.*`, the properties, format
  properties and limits of `api.info`, and the buffer view cases of `api.object_management`, `api.device_init` and
  `api.null_handle`.
- Those not supported need acceleration structures, ray tracing pipelines, descriptor buffers or heaps, 64-bit image
  atomics, a compute queue of its own, sparse binding, DRM format modifiers or a format the driver takes no texel
  buffer of.
- No CTS case reads out of a view that starts past 0: the robustness cases view a buffer from its start. A compute
  shader outside the CTS reads, fetches, writes, adds atomically and asks the size through storage and uniform views of
  `R32_UINT` at every offset from 0 to 36 bytes, at negative, in-range and out-of-range coordinates, with
  `robustBufferAccess2`: every read past the view gives 0, every write past it is dropped, the sizes are the view's,
  and Metal's validation layer finds nothing.
- Untested:
  - The 3-component formats, which the driver takes texel buffers of on Apple11 GPUs only, where Metal decides
    whether they keep them: a view of one can start at any component, and the driver keeps them only if Metal takes
    their texture buffers at any component.
  - A view of `maxTexelBufferElements` texels, which the driver lowered by 15 so its texture stays within Metal's
    256M texels.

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

- `git rebase` drops a commit whose change upstream already has. Drop one whose merge request landed in another form
  with `git rebase --skip`, and remove its line above. When !44928 lands, its seven commits go, and the polygon mode
  and texel buffer offset commits stay, rebased onto what landed.
- The tag keeps the commit that releases built reachable, so GitHub still serves its archive.
- Build the driver and run the conformance tests above against it, then, in OSMates, set `version` to the new head,
  `source.url` to `https://github.com/osmates/mesa/archive/<head>.tar.gz`, `source.sha256` to the archive's digest
  (`curl -fsSL <url> | shasum -a 256`) and `fork.upstream.commit` to upstream's commit. List the files the driver's
  objects compile (`ninja -t inputs` on the library, then `ninja -t deps` on each object), check their SPDX lines and
  license headers against `license`, compare the license files and their digests, update the lists above, and run
  `make virgl` and the GPU tests.

A new change is a signed commit, or a series of them, on top of `osmates`, and the same commits on a branch of their
own for their merge request. A request built on another open request sits on that request's branch
([ADR-0183](../../docs/adr/0183-third-party-changes-in-forks.md)'s amendments).
