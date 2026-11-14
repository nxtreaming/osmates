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
- Not carried: polygon modes, on the fork's branch `polygon-mode`, `osmates` plus `2639a63c` kk: Reduce the Vulkan
  topology before checking for bresenham lines and `19e37c68` kk: Rasterize VK_POLYGON_MODE_LINE with Metal's lines
  fill mode. Vulkan's `fillModeNonSolid` covers `VK_POLYGON_MODE_POINT` too, which Metal cannot draw: points need an
  emulation that culls, clips and keeps the polygon's facing, flat values and depth bias, which does not exist yet.
  Until it does the feature stays off, and DXVK, which requires it, refuses the device.
- Tests: Khronos' conformance tests run against the driver on a Mac, as Mesa keeps no tests of its own for
  KosmicKrisp. [Conformance](#conformance) compares the fork with 26.3.0 and names what no run reached.
- License: the files `licenses/MIT`, `licenses/Apache-2.0` and `licenses/BSL-1.0` are the tree's own, unchanged.
  `LICENSE-softfloat` is lines 1 to 44 of `src/util/softfloat.c` and `LICENSE-xxhash` lines 1 to 34 of
  `src/util/xxhash.h`, unchanged, the notices of the BSD code the driver builds in. BLAKE3 in `src/util/blake3`, which
  its authors offer under CC0-1.0 or Apache-2.0, ships no license file in Mesa; `licenses/Apache-2.0` is its text.
  `licenseComments` says which file is under which.

## Conformance

VK-GL-CTS 1.4.7.1 on an M4 Pro with macOS 27, through the Vulkan loader OSMates bundles with one driver: 26.3.0, and
the fork at `a08142c3`.

| Group | Cases | 26.3.0 | Fork |
| --- | --- | --- | --- |
| `dEQP-VK.transform_feedback.*` | 133,719 | 0 pass, 0 fail, 133,719 not supported | 5,828 pass, 0 fail, 127,891 not supported |
| `dEQP-VK.api.smoke.*` | 8 | 8 pass, 0 fail | 8 pass, 0 fail |
| `dEQP-VK.geometry.*` | 200 | not run: no `geometryShader` | 182 pass, 0 fail, 18 not supported |
| `dEQP-VK.query_pool.*` | 19,276 | 456 pass, 0 fail, 18,820 not supported | 456 pass, 0 fail, 18,820 not supported |
| Polygon mode cases | 215 | 14 pass, 0 fail, 201 not supported | 32 pass, 0 fail, 183 not supported |

- The fork's transform feedback cases that are not supported need `VK_EXT_primitives_generated_query`, graphics
  pipeline libraries, more than four streams or buffers, `shaderFloat64`, shader objects or larger limits.
- The polygon mode cases are those of `dEQP-VK.rasterization.culling.*`, `dEQP-VK.draw.renderpass.*`,
  `dEQP-VK.tessellation.misc_draw.*` and a few other groups that draw with a polygon mode. The 18 that pass on the
  fork alone fill polygons after a geometry shader; lines and points stay off, as above.
- Untested: the paths of the count shader and the passthrough GS that take KosmicKrisp's compute dispatch workaround
  for M1 and M2, `KK_WORKAROUND_19`. An M4 Pro does not take it.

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
  with `git rebase --skip`, and remove its line above. When !44928 lands, its seven commits go.
- The tag keeps the commit that releases built reachable, so GitHub still serves its archive.
- Build the driver and run the conformance tests above against it, then, in OSMates, set `version` to the new head,
  `source.url` to `https://github.com/osmates/mesa/archive/<head>.tar.gz`, `source.sha256` to the archive's digest
  (`curl -fsSL <url> | shasum -a 256`) and `fork.upstream.commit` to upstream's commit. List the files the driver's
  objects compile (`ninja -t inputs` on the library, then `ninja -t deps` on each object), check their SPDX lines and
  license headers against `license`, compare the license files and their digests, update the lists above, and run
  `make virgl` and the GPU tests.

A new change is a signed commit on top of `osmates`, and the same commit on a branch of its own for its merge request.
