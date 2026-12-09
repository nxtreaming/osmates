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

- Upstream: <https://gitlab.freedesktop.org/mesa/mesa>, `main` at `aef7195d4f0e` (2026-12-05), after 26.3.0, for
  KosmicKrisp's geometry shaders, which 26.3.0 lacks and DXVK needs. Since the previous base, `5dc8f58febcb`, it
  reworked the driver's barriers, with a visibility argument on each, refuses an allocation past 95% of Metal's
  recommended working set (`KK_WORKAROUND_20`, Metal panics the kernel when device memory runs out), keeps 32-bit
  integer subgroup reductions native, and took OSMates' Bresenham topology fix as `f8069bb2f04`. It has KosmicKrisp's
  fix of host pointer imports at an offset, which Venus' host visible memory is, and no fix of Venus' own: the pinned
  virglrenderer gives a guest a device-local memory type of its own (merge request !1692), so tiled images never land
  in imported host memory, which Mesa's merge requests !44221 (open) and !44929 (closed) would have fixed in the
  driver. That type, when not allocated for export, is also the only memory that can back sparse tiles: the driver
  maps tiles only from memory it allocated itself, and binds imported memory as unbound. A 3D image's tail bound in
  pieces is the one case where tiles map memory the image holds itself. It builds on macOS as it is.
- Fork: `main` mirrors upstream's `main`. `osmates` is upstream's `main` at `aef7195d4f0e` plus, in this order, each
  commit signed. OSMates' own carry `Generated-by: LLM`, the trailer Mesa asks of code an agent wrote. The branches
  named below for merge requests still sit on the previous base, `5dc8f58febcb`, and are rebased when a request is
  sent; the commits on `osmates` differ from them only where upstream's barrier rework, `KK_WORKAROUND_20` and
  feature lists met them.
  - Willie Abrams' seven commits of
    [!44928](https://gitlab.freedesktop.org/mesa/mesa/-/merge_requests/44928), kk: Implement
    VK_EXT_transform_feedback, rebased with their author kept, each saying where it comes from: `a0f56b31` kk: Keep GS
    metadata with the pipeline's VS, `4428fd9c` kk: Support transform feedback in GS emulation, `376d30eb` kk: Add a
    passthrough GS for transform feedback, `4602aa83` kk: Rasterize the selected GS stream, `3459e14c` kk: Support
    transform feedback stream queries, `e6dcd11f` kk: Implement vkCmdDrawIndirectByteCount2EXT and `e5619be9` kk:
    Advertise VK_EXT_transform_feedback. Transform feedback with four streams, its queries and byte count draws,
    through the geometry shader emulation KosmicKrisp shares with Honeykrisp; Direct3D 11's stream output needs it
    through DXVK. Two of them say how they meet KosmicKrisp's compute dispatch workaround for M1 and M2, which
    landed after the request's base. Their dispatch barriers in the GS prerasterization take the alias visibility
    the barrier rework gives the same barriers.
  - `9b361a0e` kk: Barrier transform feedback for the reworked barriers, OSMates', for !44928 on the new base. The
    rework maps each Vulkan stage to the Metal stages that run it and had no entry for transform feedback, so a
    barrier from or to it waited for nothing; the stage now maps to the GS emulation's dispatches. A byte count draw
    makes its draw command in a dispatch, which the rework no longer made visible to the vertex stage, and now
    barriers it. 53 transform feedback cases failed without it.
  - OSMates' four commits for polygon modes, Vulkan's `fillModeNonSolid`, which DXVK requires of every device, one
    merge request on the fork's branch `polygon-mode`, not sent yet: `d06c8d32` kk: Rasterize VK_POLYGON_MODE_LINE
    with Metal's lines fill mode, `bba9bb12` poly: Rasterize a geometry shader's triangles as points, `e8aa0d27` kk:
    Emulate VK_POLYGON_MODE_POINT in the geometry stage and `3dc94410` kk: Advertise fillModeNonSolid. It builds on
    the Bresenham fix upstream took, which changes the same lines, and on !44928's passthrough GS (`376d30eb`), so it
    goes upstream after !44928. Metal draws a triangle's edges as lines but has no fill mode for points, so a geometry
    shader, the application's or a passthrough one, draws the vertices of each triangle left after culling and
    clipping as points, with the polygon's facing, flat values and depth bias. Transform feedback still captures the
    triangles. `bba9bb12` changes `src/poly` and `src/asahi`, whose maintainers take no patch an agent wrote, so it
    cannot be sent as it is.
  - OSMates' two commits for texel buffer offsets, which vkd3d-proton requires of every device for Direct3D 12, in one
    merge request not sent yet, on the fork's branch `texel-offset`: `3bb011ec` kk: Allow texel buffer views at any
    texel offset and `9db3f6fd` kk: Report single texel alignment for texel buffers. Metal starts a texture buffer
    only at a multiple of 16 bytes, so the driver creates a view's texture at the multiple below the view's offset,
    keeps the texels in between in the descriptor and adds them to every coordinate in the shader. They apply to
    upstream's `main` without the commits above.
  - OSMates' seven commits for sparse resources and min/max filtering, which Direct3D's tiled resources need through
    vkd3d-proton and DXVK, in six merge requests not sent yet, each on a fork branch at its last commit. The four
    sparse requests build on each other, in this order:
    - `4a49f774` kk: Implement sparse binding on placement sparse resources, on the branch `kk-sparse-binding`.
      Metal 4 maps 64 KB tiles of a heap into placement sparse buffers and textures as operations on the command
      queue; `vkQueueBindSparse` becomes those operations after the submit's waits. Metal leaves staying inside a
      resource and its heap to the caller, so a bind that does not start on a tile, or reaches past its resource or
      its memory, is dropped. Each resource records which memory its tiles map, and each mapped tile holds a
      reference on that memory: freeing the memory keeps its heap until the last tile that maps it unmaps or its
      resource goes. A batch that unmaps ends by mapping a tile of the driver's own, as work that read through an
      unmapped tile keeps reading its old page until the queue maps something. A sparse heap is allocated after
      `KK_WORKAROUND_20`'s check, as every heap is.
    - `8d90124b` kk: Implement sparse residency for buffers and 2D images, on the branch `kk-sparse-residency`:
      image binds by region of tiles, sparse format properties and mip tails, aliasing and the standard 2D block
      shapes. An image bind of a layer or level the image lacks is dropped. BC, ETC2 and EAC formats get no
      residency: Metal misplaces levels of their placement sparse textures at sizes such as 51 x 65, 1028 x 1028
      and 1920 x 1080. Residency is not strict here: a write to an unbound tile is dropped, but the invocation that
      wrote it reads it back until the next barrier.
    - `6fb6e844` kk: Bind sparse images of every type and sample count Metal takes, on the branch
      `kk-sparse-image-types`, as Vulkan requires sparse binding of every image type once the device has it.
      Residency stays with single sample 2D images. A 2D tail maps tile by tile from the memory bound to it. A 3D
      tail maps in one piece, from the bound memory when it is bound whole to consecutive tiles of one memory
      object, and otherwise from a heap of the image's own, made on the first such bind, so such a tail neither
      lives in nor aliases the memory bound to it: Metal misplaces or faults on a 3D tail whose tiles come from
      several heaps.
    - `10fc1345` kk: Back texel buffer views of sparse buffers with sparse texture buffers, on the branch
      `kk-sparse-texel-buffers`, which holds the texel buffer offset commits it needs, as Metal makes no texture
      buffer over a sparse buffer.
    - `94220a0e` nir: Add a texop for the sampler's reduction state and `4ba932dc` kk: Emulate min/max sampler
      reduction, one request. On the branch `kk-minmax` the same two commits apply to upstream's `main` alone
      (`56313cb4`, `e6166582`). Metal reduces min/max only from Apple10 GPUs and ignores the mode when a filter is
      nearest, so wherever Metal would not, the shader reads each texel of the filter's footprint through a nearest
      sampler and takes their min or max.
    - `159b5d5e` kk: Implement shaderResourceResidency and residencyNonResidentStrict, on the branch `kk-tier2`, after
      all of the above; vkd3d-proton gives tiled resources tier 2 and feature level 12_0 with both. Metal's own
      residency is wrong through a view from a later mip level, so each sparse image the shader can read, write or
      render to gets a shadow texture whose tiles map a heap of ones wherever the image maps memory, and a sparse read
      also reads the shadow; texel buffers get a mirror with one word per tile. Metal keeps a dropped write to an
      unmapped tile in its caches until a resource alias barrier, so stores and atomics to sparse resources check the
      shadow or mirror first, and framebuffer reads check the attachment's shadow. A sparse buffer's device address
      carries the distance to its mirror in bits 43 to 47. Shaders get these branches only when the device enables a
      sparse residency feature.
    - `0b1f3ad5` kk: Keep alias visibility in encoder barriers when sparse binding is on, after the requests above.
      The barrier rework gives a barrier inside a compute encoder device visibility only, but sparse resources alias
      tiles of one heap and Metal keeps a dropped write to an unmapped tile until a resource alias barrier, so on a
      device with `sparseBinding` such a barrier keeps alias visibility, as every barrier had before. 344 sparse
      cases failed without it.
  - OSMates' two commits for the Windows 3D driver's Direct3D runtimes, in one merge request not sent yet, on the
    fork's branch `kk-linear-color-attachment`, after all of the above. Both apply to upstream's `main` alone.
    - `fa3bf191` kk: Allow linear 2D color attachments. The Windows driver makes every shared texture of one level,
      layer and sample linear, as host memory sharing needs, and Direct3D renders to them.
      Linear color formats now report color attachment, blit destination and, but for snorm, blending, as optimal ones
      do, and a linear 2D image takes color attachment usage, as Metal renders to buffer-backed 2D textures. Input
      attachments go through 2D array views, which Metal lacks for linear textures, so linear images stay refused for
      input attachment and depth/stencil usage and for color attachment usage outside 2D.
    - `6805c6de` kk: Emit fcanonicalize. dxil-spirv asks every DXBC shader to flush 32-bit denormals, which the driver
      does not offer, and NIR then keeps `fcanonicalize`, which the driver printed as an op the Metal compiler
      refused, so vkd3d-proton's graphics pipelines failed. It is now a select that flushes a denormal to zero where
      the shader's float controls ask for its bit size, and the value itself otherwise.
  - OSMates' commit for a Windows 3D driver's Direct3D driver that renders through Venus, not sent yet, on the fork's
    branch `kk-drm-format-modifier`, after all of the above.
    - `54c3431d` kk: Implement VK_EXT_image_drm_format_modifier for the linear modifier. The Direct3D driver imports
      its primaries and shared surfaces into Venus at the linear layout of the host's texture of them, which needs the
      extension. `DRM_FORMAT_MOD_LINEAR` is the one modifier, for single-plane formats that linear tiling takes, with
      linear tiling's features: an image of it is a linear Metal texture, a modifier list must name it, and an
      explicit layout gives the plane's offset and row pitch, refused unless both are multiples of the format's
      linear alignment and the pitch holds a row. Host memory imports take such images as they take linear ones.
      Mesa's runtime answers the image's modifier only on Linux, so the driver answers it. Venus passes the
      extension to a guest only with the renderer's shared images
      ([ADR-0193](../../docs/adr/0193-accelerated-gpu-on-the-engine.md) point 11).
  - OSMates' two commits for custom border colours, which DXVK, vkd3d-proton and Zink use, one merge request not sent
    yet, on the fork's branch `kk-custom-border`, after all of the above. Upstream put custom border colours and the
    image view min LOD behind `MESA_KK_EXPERIMENTAL` for the cost of their emulation, a descriptor read and a branch
    in every sample, with conformance clean either way (merge requests !43078 and !43357).
    - `31650af1` kk: Apply custom border colours to depth comparisons. With custom border colours on, the shader
      emulates opaque black and custom borders, but depth comparisons kept Metal's clamp-to-1 border, so a compare
      sampler with an opaque black border compared against depth 1. A compare sampler samples depth alone, which takes
      the border's red component: opaque black and custom depths of 0 and 1 now take Metal's own borders, and the
      shader compares other custom depths itself, from the clamp-to-1 and clamp-to-0 samples and the compare op the
      descriptor carries. That is exact for every ordering comparison with depths and references in [0, 1]; equal and
      not equal against a reference that is the border depth itself still compare as if the border were 0 and 1.
      Honeykrisp skips depth comparisons the same way.
    - `c7496836` kk: Give DXVK, vkd3d and Zink custom borders and view min LOD. The drirc options
      `kk_custom_border_color` and `kk_image_view_min_lod` turn on `VK_EXT_custom_border_color` with
      `customBorderColorWithoutFormat`, `VK_EXT_border_color_swizzle` and, below Apple11 GPUs, where Metal does it
      natively, `VK_EXT_image_view_min_lod`, for the engines `DXVK`, `vkd3d` and `mesa zink`, as Honeykrisp's drirc
      turns its emulated features on for DXVK and vkd3d. Other applications still get them only with
      `MESA_KK_EXPERIMENTAL`. Through Venus a guest's engine name reaches the host's instance, so the guest's DXVK,
      vkd3d-proton and Zink get them too.
  - OSMates' commit for `VK_EXT_dynamic_rendering_unused_attachments`, which vkd3d-proton's baseline profile lists, not
    sent yet, on the fork's branch `kk-unused-attachments`, after all of the above.
    - `d9238e6f` kk: Implement VK_EXT_dynamic_rendering_unused_attachments. Metal wants a render pipeline's color
      formats to be the pass's, and a pass attachment the pipeline has no format for loses its contents. A draw whose
      pass has color attachments other than the bound pipeline's takes a variant of its render pipeline with the
      pass's formats that writes none of the attachments the pipeline lacks, compiled on the first such draw and kept
      with the pipeline. A fragment shader no longer writes an output without an attachment format, so a variant can
      take any format there. Depth and stencil formats are not part of a Metal 4 render pipeline.
- Tests: Khronos' conformance tests run against the driver on a Mac, as Mesa keeps no tests of its own for
  KosmicKrisp. [Conformance](#conformance) compares the fork with 26.3.0, with `a08142c3`, the pin before polygon
  modes, with `db10c617`, the pin before texel buffer offsets, with `fa3c7b57`, the pin before sparse resources, with
  `81f3ba31`, the pin before tiled resources tier 2, with `50fedb44`, the pin before linear color attachments and
  `fcanonicalize`, the 2026-12-06 rebase case by case against the pin before it, and `d9238e6f` with `54c3431d`, the
  pin before custom border colours and unused attachments, and names what no run reached.
  `KosmicKrispFeatureTests` checks the bundled driver's features, and for the linear color attachments and
  `fcanonicalize` renders and blends into a linear image and runs a shader that asks to flush denormals. For the
  modifier it reads the format's modifier lists and the image query with a modifier in host memory, refuses a tiled
  modifier and three layouts Metal cannot take, and clears a 60 x 32 image at an offset of 4 KiB and rows of 256
  bytes in memory of the host's, which leaves every byte outside its rows as it was. No conformance run covers the
  modifier: most of `dEQP-VK.drm_format_modifiers.*` exports dma-buf, which macOS has none of. For the drirc
  entries it reads the features an instance with each engine name gets, and those of one without.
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

Sparse resources and min/max filtering, the same way: the fork at `fa3c7b57` and at `81f3ba31`, release builds.

| Group | Cases | `fa3c7b57` | `81f3ba31` |
| --- | --- | --- | --- |
| `dEQP-VK.sparse_resources.*` | 19,402 | 19,402 not supported | 6,172 pass, 0 fail, 13,230 not supported |
| Sparse variants of other groups | 17,384 | 30 pass, 17,354 not supported | 3,178 pass, 0 fail, 14,206 not supported |
| `dEQP-VK.api.info.*sparse_image_format_properties*` | 2,220 | 1,110 pass, 1,110 not supported | 1,110 pass, 0 fail, 1,110 not supported |
| Memory, buffer and property cases | 8,501 | 4,333 pass, 4,168 not supported | 6,514 pass, 0 fail, 1,987 not supported |
| Texel buffer groups of the table above | 24,615 | 14,134 pass, 10,481 not supported | 14,134 pass, 0 fail, 10,481 not supported |
| `dEQP-VK.pipeline.monolithic.sampler.*_reduce.*` | 25,470 | 25,470 not supported | 4,248 pass, 0 fail, 21,222 not supported |
| `dEQP-VK.texture.filtering.*` | 7,510 | 2,834 pass, 4,676 not supported | 2,834 pass, 0 fail, 4,676 not supported |
| `dEQP-VK.texture.mipmap.*`, `dEQP-VK.texture.explicit_lod.*` | 893 | 415 pass, 478 not supported | 415 pass, 0 fail, 478 not supported |
| The other `dEQP-VK.texture.*` cases | 17,266 | 3,760 pass, 13,506 not supported | 6,284 pass, 0 fail, 10,982 not supported |
| `dEQP-VK.glsl.texture_functions.*` | 7,925 | 4,887 pass, 3,038 not supported | 4,887 pass, 0 fail, 3,038 not supported |
| `dEQP-VK.binding_model.*` sampled image cases | 30,793 | 28,639 pass, 2,154 not supported | 28,639 pass, 0 fail, 2,154 not supported |
| Other sampler cases | 14,000 | 3,472 pass, 10,528 not supported | 3,472 pass, 0 fail, 10,528 not supported |
| `dEQP-VK.api.smoke.*` | 8 | 8 pass | 8 pass, 0 fail |

No case failed, crashed or lost the device, and no case that passes on `fa3c7b57` stops passing.

- Sparse cases not supported need device groups, `shaderResourceResidency`, residency of 3D, multisampled or
  depth/stencil images, residency of BC, ETC2 or EAC images, strict residency, 64-bit image atomics, or a second or
  transfer-only queue.
- BC, ETC2 and EAC get no residency because of Metal: plain Metal blits into a placement sparse texture of those
  formats lose blocks or whole levels at sizes such as 51 x 65, 128 x 129, 1028 x 1028, 1920 x 1080 and 4100 x 4100,
  where a texture that is not sparse keeps them, and ASTC and uncompressed formats keep them at every size tried. The
  CTS requires sparse binding of those formats, which they keep; no case binds one at such a size.
- At `81f3ba31` residency is not strict: Metal drops a write to an unbound tile, but the invocation that wrote it
  reads it back until the next barrier, and
  `dEQP-VK.sparse_resources.buffer.ssbo.read_write.sparse_residency_non_resident_strict` checks exactly that.
- At `81f3ba31` `shaderResourceResidency` stays off: a sparse read through a texture view from a later mip level
  reports the residency of the texture's level of the same index, so the `shader_intrinsics` cases fail at mip level
  1 with it on.
- Binds that reach outside their resource or memory: a probe outside the CTS sends binds past a buffer's end, past
  its memory, off a tile, past 2^64, of a layer or level an image lacks, and opaque binds past an image, and finds
  each dropped with Metal's validation layer on; it frees memory that tiles map, reads it through them, and unmaps
  them.
- The sparse variants are those of `texture`, `glsl`, `image`, `pipeline`, `renderpasses` and `api.copy_and_blit`. The
  memory, buffer and property cases are `memory.requirements.*`, `api.buffer*`, `api.device_init.*` and the
  properties, format properties and image format properties of `api.info`. The other sampler cases are the
  `pipeline.monolithic.sampler` view type cases on the twelve min/max formats and `R8G8B8A8_UNORM`, the exact
  sampling and maximum LOD bias cases, and border swizzle on four formats. The sampled image cases of
  `binding_model` are those named `sampled_image` or `combined_image_sampler`.
- The reduce cases pass for min, max and average, 1,416 each, on all seven view types and every format the driver
  samples. Those not supported have a component mapping whose R is not the identity, which the CTS skips whatever
  `filterMinmaxImageComponentMapping` says, need a compute-only queue, or take ASTC 3D or a format the driver does not
  sample.
- The reduce cases reach only LOD 0.25, nearest mip filtering and clamp to edge. A compute shader outside the CTS
  samples a 37 x 23 `R32_SFLOAT` image of six levels with every filter, mip mode and address mode, four borders, LOD
  bias and clamps, explicit LODs, gradients and unnormalized coordinates, against a CPU reference: 1,499,429 samples
  and none wrong, 1,760,003 with the driver's experimental custom borders on and none wrong, and Metal's validation
  layer finds nothing.
- Untested:
  - Apple10 GPUs (M5): Metal's own min/max on samplers whose filters are all linear, which the driver takes there,
    and whether Metal ignores the mode with a nearest filter, as its header says.
  - Other GPUs and macOS releases than an M4 Pro on macOS 27.0.1: the unmapped tile that keeps its old page, mip
    tails that depend on the image's usage, and the heap tiles a 3D tail takes.
  - Sparse depth images as depth attachments, cube views of sparse images, and min/max at cube corners beyond what
    the reduce cases sample.
  - The cost of the min/max branch on a title: every sample through a sampler that is not immutable takes it once a
    device enables `samplerFilterMinmax`, as vkd3d-proton and DXVK do.

Tiled resources tier 2, the same way: the fork at `81f3ba31` and at `50fedb44`, release builds.

| Group | Cases | `81f3ba31` | `50fedb44` |
| --- | --- | --- | --- |
| `dEQP-VK.sparse_resources.*` | 19,402 | 6,172 pass | 8,049 pass, 0 fail, 11,353 not supported |
| Sparse variants of other groups | 17,384 | 3,178 pass | 5,605 pass, 0 fail, 11,779 not supported |
| `dEQP-VK.glsl.texture_functions.*` | 7,925 | 4,887 pass | 6,050 pass, 0 fail, 1,875 not supported |
| The other rows of the table above | 131,276 | 67,658 pass | 67,658 pass, 0 fail |
| Buffers, device addresses, images, atomics, memory model, robustness, descriptors, blending, input attachments, transform feedback, compute | 151,195 | 99,716 pass | 99,716 pass, 0 fail |

No case failed, crashed or lost the device, and no case that passes on `81f3ba31` stops passing. vkd3d-proton 3.1
reports tiled resources tier 2 and feature level 12_0 on `50fedb44`.

- All 1,800 `shader_intrinsics` cases the driver supports pass, and so does
  `dEQP-VK.sparse_resources.buffer.ssbo.read_write.sparse_residency_non_resident_strict`. The 1,620 others are 3D,
  64-bit, Y'CbCr and packed 10 or 12 bit formats, which have no residency.
- The last row is about 150,000 cases from the mustpass lists that reach every path the change touches: storage and
  uniform buffers, buffer device addresses and pointers, image load, store and atomics, the memory model, buffer and
  image robustness, descriptors, image views, transform feedback, blending, logic ops, write masks, input attachments
  and compute basics.
- Outside the CTS: 905,745 residency codes through sampled views from base levels 0 to 3 and layers 0 to 2 and
  through storage views, on RGBA8, R8, RGBA16F, RGBA32F and D32 arrays with tails, and 56 million texel buffer loads
  after binds, rebinds and unbinds, none wrong. Writes to unbound tiles of storage buffers, device addresses, texel
  buffers and storage images, read by the writing invocation, other invocations and later dispatches, and input
  attachment reads of unbound tiles of color attachments after draws, blending and clears, in layered and multiview
  passes: all read 0, where `81f3ba31` gets 25 and 1,015,808 wrong.
- Cost: a read with residency on a sparse image takes about twice as long. Stores, loads and atomics on plain
  buffers and storage images: within the spread between runs. Sparse buffers +5%, sparse storage images +48%.
- Untested:
  - The cost of a framebuffer read with `sparseResidencyImage2D` enabled: one load and a branch, a shadow read on a
    sparse attachment.
  - M1 and M2 have 1,024 unique samplers, and with `shaderResourceResidency` a sampler can take a second one.

Linear color attachments and `fcanonicalize`, the same way: the fork at `50fedb44` and at `2b0fd564`, as `make virgl`
builds them.

| Group | Cases | `50fedb44` | `2b0fd564` |
| --- | --- | --- | --- |
| `dEQP-VK.api.copy_and_blit.*.blit_image.all_formats.color.*` into a linear image | 6,204 | 6,204 not supported | 880 pass, 0 fail, 5,324 not supported |
| `dEQP-VK.api.image_clearing.core.clear_color_image.*.linear.*` | 5,436 | 624 pass, 4,812 not supported | 390 pass, 0 fail, 5,046 not supported |
| `dEQP-VK.image.extended_usage_bit_compatibility.*` on linear images | 6,624 | 550 pass, 6,074 not supported | 660 pass, 0 fail, 5,964 not supported |
| `dEQP-VK.api.info.unsupported_image_usage.*` | 2,220 | 1,850 pass, 370 not supported | 1,850 pass, 0 fail, 370 not supported |
| `dEQP-VK.api.info.format_properties.*`, `dEQP-VK.api.info.image_format_properties.*` | 1,411 | 1,411 pass | 1,411 pass, 0 fail |
| `dEQP-VK.spirv_assembly.instruction.*.float_controls.fp16.*` and `fp32.*` | 5,767 | 1,538 pass, 4,229 not supported | 1,538 pass, 0 fail, 4,229 not supported |
| `dEQP-VK.api.smoke.*` | 8 | 8 pass | 8 pass, 0 fail |

No case failed, crashed or lost the device.

- Blits into linear images of 45 destination formats pass. Those not supported have a source or destination format
  the driver does not blit or a cubic filter, which needs `VK_EXT_filter_cubic`.
- The 234 clears of 1D linear images that pass on `50fedb44` are not supported on `2b0fd564`: the CTS adds color
  attachment usage to a clear's image whenever the format's linear features have it, and the driver takes that usage
  on linear images in 2D alone.
- No CTS case reaches `fcanonicalize`: the 1,935 flush-to-zero cases of the float controls groups are not supported
  on a device that does not offer the mode. `KosmicKrispFeatureTests.flushesDenormalsWhereAShaderAsks` compiles such a
  shader, which fails on `50fedb44` with the Metal compiler's "use of undeclared identifier 'ALU'", and finds every
  32-bit denormal flushed and every other value kept, and nothing flushed where the shader does not ask.
- A denormal of either sign comes back as +0 on an M4 Pro, where the commit means a zero of the same sign. Vulkan
  leaves the sign of a flushed denormal to the implementation; Direct3D's rules keep it.
- Untested:
  - The 16-bit flush: its 1,284 CTS cases are not supported and no probe asks for it.
  - Other GPUs and macOS releases than an M4 Pro on macOS 27.0.1.

The rebase onto `aef7195d4f0e` (2026-12-06), the same way, case by case: the previous pin `2b0fd564`, the first
rebased head `731628b5`, and `6805c6de` with the two fixes above, release builds, the 222,849 cases of every group in
the tables above but the polygon mode list.

| Group | Cases | `2b0fd564` | `731628b5` | `6805c6de` |
| --- | --- | --- | --- | --- |
| `dEQP-VK.transform_feedback.*` | 133,719 | 5,828 pass | 5,775 pass, 53 fail | 5,828 pass, 0 fail |
| `dEQP-VK.sparse_resources.*` | 19,402 | 8,049 pass | 7,705 pass, 344 fail | 8,049 pass, 0 fail |
| `dEQP-VK.pipeline.monolithic.sampler.*_reduce.*` | 25,470 | 4,248 pass | 4,248 pass | 4,248 pass, 0 fail |
| `dEQP-VK.query_pool.*` | 19,276 | 456 pass | 456 pass | 456 pass, 0 fail |
| Texel buffer groups of the second table | 24,615 | 14,134 pass | 14,134 pass | 14,134 pass, 0 fail |
| `dEQP-VK.geometry.*`, `rasterization.culling.*`, `rasterization.primitive_size.*`, `draw.*depth_bias*` | 359 | 267 pass | 267 pass | 267 pass, 0 fail |
| `dEQP-VK.api.smoke.*` | 8 | 8 pass | 8 pass | 8 pass, 0 fail |

The rest of each group is not supported, the same cases on all three. No case crashed. `6805c6de` gives every case the
result `2b0fd564` gives it.

- The 53 transform feedback failures of `731628b5` were the `simple` cases with a barrier between transform feedback
  and its byte count draw or a resumed capture, and three `primitive_restart` cases; the 344 sparse ones the
  `image_sparse_memory_aliasing` cases and `buffer.misc.null_address_write_descriptors_map_first_storage_texel_buffer`.
  The byte count draws passed alone and failed after another case in the same process.
- Not run again: the polygon mode list, `texture.filtering`, `texture.mipmap`, `glsl.texture_functions` and the other
  sampler and binding model groups of the third table.

Custom border colours, the image view min LOD and unused attachments, the same way: the fork at `54c3431d` and at
`d9238e6f`, release builds. The render pass groups ran on both.

| Group | Cases | `54c3431d` | `d9238e6f` |
| --- | --- | --- | --- |
| `dEQP-VK.renderpasses.dynamic_rendering.*.unused_attachments.*` | 2,400 | 2,400 not supported | 2,294 pass, 0 fail, 106 not supported |
| The other `dEQP-VK.renderpasses.dynamic_rendering.*` cases | 26,809 | 8,768 pass, 18,041 not supported | 8,884 pass, 0 fail, 17,925 not supported |
| The other `dEQP-VK.renderpasses.*` cases | 52,478 | 28,814 pass, 23,664 not supported | 28,814 pass, 0 fail, 23,664 not supported |
| `dEQP-VK.draw.*` | 29,475 | 17,480 pass, 11,995 not supported | 17,480 pass, 0 fail, 11,995 not supported |
| `dEQP-VK.pipeline.monolithic.blend.*`, `misc.*` and `framebuffer_attachment.*` | 12,289 | 7,199 pass, 20 crash | 7,200 pass, 20 crash |
| `dEQP-VK.api.smoke.*`, `api.info.*` and `api.device_init.*` | 10,747 | 7,145 pass, 3,602 not supported | 7,145 pass, 0 fail, 3,602 not supported |

The sampler groups ran on `d9238e6f` with the drirc options off, as other applications see the driver and as every
application saw `54c3431d`, and on, as DXVK, vkd3d-proton and Zink see it. The CTS's default device enables every
feature the driver offers, so with the options on every sample of its shaders takes the emulation.

| Group | Cases | Options off | Options on |
| --- | --- | --- | --- |
| `dEQP-VK.pipeline.monolithic.sampler.border_swizzle.*`, custom and opaque black borders, not compute | 27,840 | not run | 11,130 pass, 0 fail, 16,710 not supported |
| `dEQP-VK.pipeline.monolithic.sampler.view_type.*`, address modes with a border | 22,018 | 4,339 pass, 17,679 not supported | 7,179 pass, 0 fail, 14,839 not supported |
| `dEQP-VK.pipeline.monolithic.sampler.view_type.2d.*`, the other cases | 8,784 | 2,620 pass, 6,164 not supported | 2,620 pass, 0 fail, 6,164 not supported |
| The other `dEQP-VK.pipeline.monolithic.sampler.*` groups | 1,819 | 454 pass, 1,365 not supported | 479 pass, 0 fail, 1,340 not supported |
| `dEQP-VK.texture.mipmap.*min_lod*` | 112 | 12 pass, 100 not supported | 60 pass, 0 fail, 52 not supported |
| `dEQP-VK.texture.shadow.*` | 5,377 | 1,249 pass, 4,128 not supported | 1,249 pass, 0 fail, 4,128 not supported |
| The other `dEQP-VK.texture.*` cases | 20,180 | 8,272 pass, 11,908 not supported | 8,272 pass, 0 fail, 11,908 not supported |
| `dEQP-VK.glsl.texture_functions.*` | 7,925 | 6,050 pass, 1,875 not supported | 6,050 pass, 0 fail, 1,875 not supported |

No case failed, and no case that passes on `54c3431d` or with the options off stops passing. The 20 crashes are
`dEQP-VK.pipeline.monolithic.blend.dual_source.undefined_output.*`, which end without a result on both.

- The 106 unused attachment cases not supported ask for more than 8 color attachments, Metal's limit. The 2,294 that
  pass also pass with Metal's API validation on, which reports nothing. Without the variants Metal reports a mismatched
  pixel format, and an attachment the pipeline has no format for comes out as zeros.
- The border cases not supported have a component mapping without a swizzle hint, which needs
  `borderColorSwizzleFromImage`, or a format the driver does not sample; the min LOD ones need a compute-only queue.
- No CTS case compares depth against a border. A compute shader outside the CTS samples a 4 x 4 `D32_SFLOAT` image
  with every compare op, opaque black, transparent black, opaque white and custom depths of 0, 1, 0.25 and 0.75,
  nearest and linear filters and references from 0 to 1, at a texel centre, a border texel, the edge and by gather:
  5,488 values. `54c3431d` with `MESA_KK_EXPERIMENTAL=custom_border` gets 756 wrong, all of opaque black and custom
  depths; `d9238e6f` 36, all equal and not equal against a reference that is the border depth itself, and Metal's
  validation layer finds nothing.
- Untested:
  - Apple11 GPUs, where Metal has the image view min LOD itself and the driver takes it.
  - M1 and M2, which have 1,024 unique samplers: a sampler with an emulated border takes two.
  - The cost of a variant's compile, made on the first draw of a pass that needs it.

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
  with `git rebase --skip`, and remove its line above. When !44928 lands, its seven commits go, and OSMates' own
  commits stay, rebased onto what landed.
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
