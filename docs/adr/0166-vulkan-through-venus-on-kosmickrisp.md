---
status: accepted
date: 2026-11-10
---

# ADR-0166: A Linux machine with 3D acceleration runs Vulkan through Venus on KosmicKrisp, in a render server of its own

## Context

- [ADR-0157](0157-accelerated-linux-graphics.md)'s device draws OpenGL through virglrenderer's vrend on ANGLE, which
  stops at OpenGL ES 3.0 and desktop OpenGL 2.1. Vulkan programs, GTK 4's renderer on Wayland and Mesa's Zink need a
  Vulkan device.
- Venus is virglrenderer's Vulkan renderer. A guest's Mesa sends Vulkan commands through it with its Venus driver,
  which Debian and Arch Linux ARM ship. It needs the capability set `VENUS` (4), `RESOURCE_BLOB`, `CONTEXT_INIT` and
  the host-visible region, which the device has since ADR-0157's amendment of 2026-11-10, and on the Mac's 16 KiB pages
  `BLOB_ALIGNMENT`, which Linux negotiates from 7.2 and Mesa honours from 26.2.4. Omarchy 4.5 (Linux 7.3, Mesa 26.2.6)
  has both, and installs no Vulkan driver of Mesa's; its Venus driver is the package `vulkan-virtio`. Debian 13
  (Linux 6.12, Mesa 25.0.7) has neither.
- virglrenderer's `main` runs Venus on macOS. Its render server, a program of its own, gives each Venus context a
  process, started with `posix_spawn`, that loads the Vulkan driver and decodes what the guest sends. A host that
  starts the server itself hands virglrenderer a socket to it through the `get_server_fd` callback; without one,
  virglrenderer forks the host's process and execs a server from the path it was built with.
- The Mac's Vulkan drivers are Mesa's KosmicKrisp (MIT, Vulkan 1.4 conformant on Apple silicon, macOS 26 and Metal 4)
  and MoltenVK (a portability subset that cannot run Zink, Mesa issue 15649). KosmicKrisp has
  `VK_EXT_external_memory_host` and not `VK_EXT_metal_objects`, which the pinned virglrenderer's shared memory path
  needs; osy's open merge request !1685 imports the shared memory as host memory instead.
- On 2026-11-10, on an M4 Pro, the Khronos loader and KosmicKrisp that `make virgl` builds, in a bundle's layout and
  with the manifest's environment alone, gave one device: "Apple M4 Pro", KosmicKrisp Mesa 26.3.0, Vulkan 1.4.363.
- vrend takes another context's resource only as a dma-buf through GBM, which macOS lacks. A guest's Venus offers
  dma-buf memory only when the Mac's driver has `VK_EXT_external_memory_dma_buf`, which KosmicKrisp has not, so the
  guest presents a Vulkan window through Mesa's software path: each frame goes through host-visible memory into a
  shared memory buffer the compositor draws.
- Without eventfd, virglrenderer keeps no fence thread while vrend runs. The device polls every millisecond while
  fences wait (ADR-0157), and polling retires a Venus context's fences from the shared memory its process writes them
  to. Open merge request !1688 gives the server a pipe instead, for a renderer without vrend.
- App Sandbox allows POSIX shared memory only under an application group's prefix, and virglrenderer names its objects
  after the process. A sandboxed process starts another program only if that program has the inherit entitlement,
  which a program the unsandboxed worker starts must not have, and the server starts its contexts' processes from its
  own executable.
- [ADR-0149](0149-worker-memory-budget-and-notifications.md) reads no other process's memory.

## Decision

1. **The renderer.** With 3D acceleration on, the worker starts virglrenderer with Venus and its render server when the
   Mac can run them: the bundle carries the server and the driver, and the Mac's GPU has Metal 4. vrend stays in the
   worker as ADR-0157 has it. The server is virglrenderer's `virgl_render_server`, in the worker's
   `Contents/Helpers`. The worker starts it itself through `get_server_fd` and hands virglrenderer its end of a socket
   pair. A server that does not start leaves the renderer on OpenGL alone, and the worker's log says why.
   virglrenderer's own fork and exec never runs: a failed start hands it a socket whose peer is gone, and the path the
   library was built with is under `/var/empty`.
2. **The process.** The server has no entitlement, the hardened runtime and library validation of the bundle's
   signature, three variables of environment (`VK_DRIVER_FILES`, the bundle's KosmicKrisp manifest;
   `VK_LOADER_LAYERS_DISABLE=~all~`; `RENDER_SERVER_EXEC_PATH`, its own path), no descriptor of the worker's but its
   socket, `/dev/null` as its standard streams, `/` as its folder, default signals and a process group of its own.
   Each Venus context is a process the server starts from the same program, in the same group. When the renderer ends,
   it closes its sockets, and the worker ends the group and reaps the server. A server that ends by itself is reaped
   and logged; its contexts are lost until the machine starts again. The server logs to the system log under its name.
3. **The driver.** KosmicKrisp from Mesa 26.3.0 behind the Khronos loader of `vulkan-sdk-1.4.363.0`, and venus-protocol
   1.1.3 as virglrenderer's subproject, built by `make virgl` from pinned sources, each with its `ThirdParty` folder
   ([ADR-0087](0087-open-source-notices-and-sbom.md)). The driver links nothing but macOS: LLVM, SPIRV-LLVM-Translator
   and SPIRV-Tools compile its own shaders in a first stage and stay out of it, and it has no shader cache on disk. Its
   manifest names the library by file name, which the loader opens in the server's rpath, the bundle's Frameworks.
   !1685 is carried as patch 0007, unchanged, with its author. !1688 and !1696 are not carried, nor any Mesa patch.
4. **What the device offers.** `VENUS` after `VIRGL` and `VIRGL2` when the renderer runs Venus and the device has the
   host-visible region. A Venus context is made only for a driver that took `RESOURCE_BLOB` and `CONTEXT_INIT`, and
   `BLOB_ALIGNMENT` too where the region's pages are the Mac's 16 KiB, as they are on Virtualization.framework; any
   other gets `ERR_INVALID_PARAMETER` before a process starts. The engine's region has 4 KiB pages for a Windows guest
   and for a Linux guest whose machine recorded a driver without `BLOB_ALIGNMENT`
   ([ADR-0193](0193-accelerated-gpu-on-the-engine.md) point 7), so there such a driver gets a Venus context too.
   `GPULimits` allows 32 contexts in the render server among its 64; a Windows guest's limits allow 64 among 256, as
   the render server runs its Direct3D contexts too and counts them with the Venus ones (ADR-0193, amendment of
   2026-11-14).
5. **The server's word.** What the server sends is the guest's. The worker maps a Venus blob only from a descriptor the
   server calls shared memory, of at least the blob's length, never through virglrenderer's own map of a dma-buf or an
   opaque descriptor the server names, which would load Vulkan into the worker, and tells the guest only a cache mode
   Linux knows: cached, uncached or write-combined. Fences retire from the proxy's own list, by the ring indexes it
   bounds.
6. **Presentation.** A guest's Vulkan window reaches its compositor through Mesa's software presentation.
7. **Left out.** Venus' state in saved memory, as ADR-0157 point 6 has it; App Sandbox for the server; a bound on the
   Vulkan memory a context allocates; presentation without a copy, which needs vrend to import shared memory, !1696 and
   a LINEAR modifier in KosmicKrisp (Mesa issue 16518); desktop OpenGL above 2.1 through Zink, which needs
   KosmicKrisp's transform feedback (Mesa merge request !44928).

## Consequences

- On Virtualization.framework, a guest with Linux 7.2, Mesa 26.2.4 or later and Mesa's Venus driver has a Vulkan
  device on the Mac's GPU, and GTK 4 programs draw with it by default; Debian 13 lists the capability set, gets no
  Venus context and stays on OpenGL, and no context's process starts for it. On the engine every Linux guest with
  Mesa's Venus driver has the device, Debian 13 too from the start after its machine saw the driver without blob
  alignment, which for Debian 13 Desktop is the creation's own boot (ADR-0193 point 7), though Debian 13's Mesa 25.0.7
  offers no swapchain on it, so its Vulkan programs with a window take lavapipe. On Omarchy the person installs the
  driver, as the user guide says.
- A machine with 3D acceleration has one more process, and one per Vulkan program in its guest, 32 at most; a Windows
  guest has one per Vulkan or Direct3D program too, 64 at most.
- A fault in KosmicKrisp or in Venus' decoder gives the guest the person's rights in that process, without the worker's
  hypervisor, virtualization and microphone entitlements. The server is not sandboxed: it can read the person's files
  and reach the network.
- A guest's Vulkan memory is the Mac's, and neither the device's limits nor the worker's budget count it.
- Each frame of a Vulkan window is copied on the guest's processors; a full-screen window at a Retina size costs
  memory bandwidth that zero-copy presentation would not.
- The app carries about 15 MB more. `make virgl` needs LLVM, SPIRV-LLVM-Translator, SPIRV-Tools, CMake and CPython
  3.10 to 3.14, and builds Mesa in two stages.
- Patch 0007 is OSMates' to carry until !1685 lands; a newer virglrenderer or Mesa needs both checked.

## Alternatives

- **MoltenVK.** A portability subset that cannot run Zink; KosmicKrisp is conformant and built from Mesa, as the
  guest's side is.
- **The render server in the worker**, virglrenderer's thread mode (!1626). The driver would read the guest's commands
  in the worker, with its entitlements.
- **virglrenderer starting the server.** It forks the worker, a process with Virtualization.framework's threads, execs
  a path outside the bundle and passes the worker's environment.
- **App Sandbox for the server.** It needs a virglrenderer patch that names shared memory under an application group,
  a second copy of the program for the contexts' processes with the inherit entitlement, and an application group in
  the team's signature.
- **gfxstream, DRM native contexts.** No Linux desktop uses gfxstream; native contexts need a Linux DRM driver on the
  host.
- **Zero-copy presentation now.** !1696 is a draft, vrend has no import of shared memory and KosmicKrisp no modifier.
- **A Vulkan setting of its own.** The 3D setting covers both renderers, and only a guest that asks for Venus gets a
  process.

## Amendments

- Point 3 and the consequence on patch 0007 are amended by [ADR-0183](0183-third-party-changes-in-forks.md) on
  2026-11-12: !1685 landed upstream as ec7b7cd9 with the same change, so OSMates' fork of virglrenderer has no commit
  for it, and Venus imports its shared memory as host memory as upstream does.
- Point 2 is amended on 2026-11-13: the server exits once the renderer closes its sockets, so its exit at a stop
  was logged as one by itself at every `vm stop`. Before the renderer closes them, the worker reaps a server that has
  already exited, whose end is its own, then marks it as stopping; it takes no exit after that for the server's own
  and reaps it in the stop. Only an exit while the server is running is logged as "ended by itself". A read of whether
  the server ended reaps it as well, so neither waits for the exit source, whose utility queue a busy Mac holds back
  (2026-12-12).
- Point 3 is amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md) on 2026-11-14: KosmicKrisp comes from
  OSMates' fork of Mesa, upstream's `main` after 26.3.0 with transform feedback, behind the same loader
  ([ADR-0183](0183-third-party-changes-in-forks.md)).
- Points 5 and 7 are amended on 2026-11-14: Venus memory is shared between contexts as host memory, which a Windows
  guest's Direct3D processes need to open the kernel driver's surfaces and each other's shared textures. The render
  server comes from OSMates' fork of virglrenderer at `9a313961`: four commits on the branch `venus-shm-import`, one
  merge request not yet sent, a series as [ADR-0183](0183-third-party-changes-in-forks.md)'s amendment for
  virglrenderer allows.
  - A Venus context imports another context's shared memory resource as Vulkan memory.
    `vkGetMemoryResourcePropertiesMESA` answers for it from `vkGetMemoryHostPointerPropertiesEXT` on the context's
    map, and `vkAllocateMemory` with `VkImportMemoryResourceInfoMESA` imports that map with
    `VkImportMemoryHostPointerInfoEXT`, its size rounded up to the host page and refused past the resource.
  - A shared memory resource and the memory made from it or imported from it share one reference counted map, so a
    detach leaves the pages mapped until `vkFreeMemory`. Memory imported this way is never exported again. In the host
    test, the importing context's GPU writes through such memory after the detach, the resource's own map reads the
    words, and the context goes on after the free. It does not see whether the pages stayed mapped in between: run on
    2026-11-15 against a render server without the import's reference, whose detach unmaps the context's map, it
    still passes, as KosmicKrisp's buffer over that map, made at `vkAllocateMemory`, keeps the GPU on the same pages.
  - An export allocation takes the shared memory path even in the device-local type the memory type spoof shows,
    and a blob of shared memory takes its mappability and cache mode from the driver's own flags. Memory exported as
    a dma-buf or an opaque descriptor keeps the flags of the type the guest sees, as before.
  - The worker changes nothing: it still maps a blob only from a shared memory descriptor of at least the blob's
    length (point 5). vrend still imports no shared memory, so point 7's presentation without a copy stays left out.
  - KosmicKrisp binds host memory to linear images only, so a shared texture is linear in every process that uses
    it, and pads a linear image's rows to Metal's minimum linear texture alignment. On an M4 Pro, measured on
    2026-11-14, that alignment is 16 bytes for B8G8R8A8, R8G8B8A8, R10G10B10A2 and R16G16B16A16 float, the row
    alignment the Windows guest's kernel driver gives its surfaces. `LinearTextureAlignmentTests` checks the Mac it
    runs on; on a Mac that gives any other alignment, those surfaces' rows would skew, so a Windows guest's 3D is
    refused there and runs on the 2D GPU ([ADR-0193](0193-accelerated-gpu-on-the-engine.md), amendment of
    2026-11-15).
  - A Linux guest does not change: its Venus exports no dma-buf on this host.
- Point 5 is amended again on 2026-11-18: an export allocation takes the shared memory path whatever handle types its
  `VkExportMemoryAllocateInfo` names. Mesa's Venus replaces the handle types an application asks for with the
  renderer's, the dma-buf type only where the host has `VK_EXT_external_memory_dma_buf`, so on this host they are 0.
  The memory of a Direct3D 12 swapchain buffer was then a plain KosmicKrisp allocation, and the server refused its
  blob (`mem is not exportable`), which the guest got as `ERR_UNSPEC`. The render server comes from the fork at
  `b6e26840`, a fifth commit on the branch `venus-shm-import`.
