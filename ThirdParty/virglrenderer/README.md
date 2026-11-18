# virglrenderer

The renderer of accelerated Linux guests: it runs the VirGL command streams a guest's Mesa sends over virtio-gpu on
OpenGL ES, which ANGLE provides on Metal, through an EGL display the app owns, and Venus' Vulkan commands on
KosmicKrisp, in its render server. OSMates builds it from its fork, <https://github.com/osmates/virglrenderer>
([ADR-0183](../../docs/adr/0183-third-party-changes-in-forks.md)). `scripts/build/build-virgl.sh` downloads GitHub's
archive of the commit `component.json` names, checks its SHA-256 and builds it with Meson, with venus-protocol as its
subproject: the library with libepoxy into `CVirgl.xcframework`, the vrend renderer on EGL and Venus' proxy, and the
render server, `RenderServer/virgl_render_server`, which the worker's bundle carries in `Contents/Helpers` and starts
itself. The DRM native-context renderers, video, tests and tracing are off. The library's prefix is `/var/empty`, so
the render server path it would fork and exec when the worker handed it none names nothing.

- Upstream: <https://gitlab.freedesktop.org/virgl/virglrenderer>, `main` at `01637fc76f59`, after 1.3.0, for the
  bounds checks on guest commands, transfers and shaders that landed since, and Venus on macOS: the build (merge
  request !1600), each context's process started with `posix_spawn` (!1601), shared memory for host-visible memory
  (!1602), a driver behind the Khronos loader (!1621), the guest's device-local memory type (!1692), ring priorities
  (!1705) and shared memory imported as host memory (!1685, osy's, which OSMates carried as a patch until it landed
  as `ec7b7cd9`). It builds on macOS as it is.
- Fork: `main` mirrors upstream's `main`. `osmates` is upstream's `main` at `01637fc76f59` plus OSMates' commits, one
  or a series for each merge request, in this order, each signed. The seven vrend commits sent upstream each carry
  their test in virglrenderer's `tests/`. `8474628c` and the five vkr commits have none there; OSMates' tests cover
  them, as their entries say:
  - `85adc179` vrend/blitter: build GLSL ES 3.00 shaders on ES 3.0 hosts,
    [!1713](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1713). The blitter's shaders asked
    for GLSL ES 3.10, which an OpenGL ES 3.0 host such as ANGLE on Metal does not compile, so blits that need a shader
    failed.
  - `1c9d783a` vrend: type integer vertex attributes on OpenGL ES hosts,
    [!1716](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1716). An OpenGL ES 3.0 host declared
    every vertex shader input a float, so a draw with an integer attribute failed on ANGLE and ended the guest's
    context. The integer masks are now set when the vertex elements are made, and an OpenGL ES host types its vertex
    shader inputs from them; integer fragment outputs stay as upstream declares them.
  - `af778fa1` vrend: read zero-stride integer vertex attributes in their format,
    [!1717](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1717). A constant integer attribute,
    of zero stride, is read in its own format and width at its element's offset and set on its integer input.
  - `60f0a8d8` vrend: refuse multisample textures with more samples than the format has,
    [!1714](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1714). A host's GL refuses such a
    texture, which vrend did not notice, so the resource had no storage. Where `glGetInternalformativ` is available,
    such a resource is now refused.
  - `2108479a` vrend: use GL_ANGLE_texture_multisample on ES 3.0 hosts,
    [!1718](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1718). An OpenGL ES 3.0 host has
    multisample textures only through `GL_ANGLE_texture_multisample`, whose entry points libepoxy does not know, so
    the guest got `GL_MAX_SAMPLES` 1. vrend now loads them from EGL for its multisample textures, format and sample
    count checks and sample mask, refuses multisample 2D arrays there, and enables the extension in shaders that read
    multisample textures. It changes lines of !1713 and !1714.
  - `64070aeb` vrend: limit what contexts can make vrend hold,
    [!1715](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1715).
    `virgl_renderer_set_limits` sets limits on the GL contexts, objects and shader text a context's streams make vrend
    hold, for each context and for all together, and on the text and tokens one shader declares; a command past one
    fails its context. `OSMatesVirgl/VirglRenderer.swift` sets them when the renderer starts.
  - `06d2a7d2` vrend: take the closest wrap mode an OpenGL ES host has,
    [!1719](https://gitlab.freedesktop.org/virgl/virglrenderer/-/merge_requests/1719). An OpenGL ES host without
    texture border clamp, such as ANGLE on Metal, refused a sampler state with `CLAMP_TO_BORDER`, which ended the
    guest's context, Xorg's and Chromium's as they started. There it now samples as `CLAMP_TO_EDGE`, and the mirror
    clamp modes as `GL_EXT_texture_mirror_clamp_to_edge` or mirrored repeat, as GLES warnings.
  - `8474628c` vrend: render to texture only where ANGLE completes the framebuffer, on top of `2108479a` and not sent
    upstream on its own. ANGLE completes a multisample framebuffer only when every attachment renders to texture with
    one sample count, or none does, and a guest's depth and stencil never do, so Chromium's contexts ended on
    `GL_FRAMEBUFFER_INCOMPLETE_MULTISAMPLE`. Where multisample textures come from `GL_ANGLE_texture_multisample`,
    vrend no longer reports implicit MSAA, and an incomplete framebuffer logs each attachment's format and samples.
    `VirglRendererTests.offersMultisampling` checks that the capability set reports no implicit MSAA.
  - `1339c23f`, `7e1bc962`, `b80101bc`, `9a313961`, `b6e26840` vkr: Venus memory shared between contexts as host
    memory, one merge request of five commits on the branch `venus-shm-import`, not yet sent. A Windows guest's
    Direct3D processes open each other's surfaces as Venus blobs, and on a host that imports host memory every such
    import failed.
    - `1339c23f` vkr: share one reference counted map between shm memory and resources. A resource made from shm
      memory had an fd where its map belonged, which its destroy unmapped as a pointer.
    - `7e1bc962` vkr: report the properties of shm resources as host memory, from
      `vkGetMemoryHostPointerPropertiesEXT`.
    - `b80101bc` vkr: import shm resources as host memory, with `VkImportMemoryHostPointerInfoEXT`; the memory keeps
      the map until `vkFreeMemory`.
    - `9a313961` vkr: allocate export memory as shm on hosts that import host memory, whatever the spoofed type
      says, with the driver's own flags for a shm blob's mappability and cache mode. dma-buf and opaque memory keep
      the guest's flags.
    - `b6e26840` vkr: allocate export memory as shm without a handle type. Mesa's Venus replaces the handle types an
      application asks for with the renderer's, and a host without `VK_EXT_external_memory_dma_buf` has none, so a
      Direct3D 12 swapchain buffer's memory came with handle types 0, took no shm path, and its blob was refused.
      `VkExportMemoryAllocateInfo` now marks an export allocation whatever handle types it carries.

    `tests/` has no test of Venus, and upstream's CI runs dEQP-VK over Venus on lavapipe, which exports dma-bufs and
    never takes these paths; each commit's message says so. OSMates tests them on the Mac:
    - `VirglRendererTests.importsVenusMemoryAnotherContextShares`
      (`Packages/OSMatesKit/Tests/OSMatesGPUTests/VirglRendererVenusMemoryTests.swift`) drives two Venus contexts
      through the render server and KosmicKrisp, with no guest: the properties and import of one context's shm
      resource in the other, the refusal past its size, a GPU write through the imported memory after the detach that
      the resource's own map reads, the free, a Direct3D 12 swapchain buffer as Venus' win32 driver sends it (a linear
      800 x 600 image, its dedicated export memory with no handle type, the bind, a shareable blob, another context's
      import and image on it), export allocations of the device-local type made blobs, imported and mapped as cached,
      and a blob larger than its memory refused. It does not show that `b80101bc`'s memory keeps the map after the
      detach: it passes against a build without that reference too, as KosmicKrisp's buffer over the map keeps the GPU
      on the same pages ([ADR-0166](../../docs/adr/0166-vulkan-through-venus-on-kosmickrisp.md)).
    - `IntegrationTests.LinuxOnTheEngine.runsVulkanThroughVenusOnADesktop` runs a Linux guest's Vulkan desktop on
      them, whose mappable allocations' blobs now share their memory's map.
- Merge requests not carried: !1688 (fences through a pipe where there is no eventfd) changes only a renderer without
  vrend; with vrend, virglrenderer keeps no fence thread on macOS, and the worker's polling retires Venus' fences from
  the shared memory the render server writes them to. !1696 (memory export through import) would give the guest
  dma-bufs that vrend, on macOS, cannot import, so the guest presents Vulkan windows through Mesa's software path.
- License: `COPYING`, the commit's own, unchanged: MIT, for virglrenderer and the Mesa code in it. Two files the
  library builds carry other terms in their header comments, which upstream ships in no separate file:
  `LICENSE-virgl-iov` is lines 7 to 38 of `src/virgl_iov.c`, BSD-3-Clause, and `LICENSE-xxhash` lines 1 to 33 of
  `src/mesa/util/xxhash.h`, BSD-2-Clause, both unchanged.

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
  with `git rebase --skip`, and remove its line above.
- The tag keeps the commit that releases built reachable, so GitHub still serves its archive.
- Run virglrenderer's tests on the Mac where they run, then, in OSMates, set `version` to the new head,
  `source.url` to `https://github.com/osmates/virglrenderer/archive/<head>.tar.gz`, `source.sha256` to the
  archive's digest (`curl -fsSL <url> | shasum -a 256`) and `fork.upstream.commit` to upstream's commit. Compare the
  three license files with the source and their digests, update the lists above, and run `make virgl` and the GPU
  tests.

A new change is a signed commit, or a series of them, on top of `osmates` with its test in `tests/`, and the same
commits on a branch of their own for its merge request. A change to `src/venus`, which `tests/` does not cover, is
tested by an OSMates host test that drives the render server, as the vkr series is (ADR-0183, amendment of
2026-11-14).
