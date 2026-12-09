---
status: accepted
date: 2026-11-12
---

# ADR-0183: A change to another project's code is a commit on OSMates' fork of it, and the build takes that commit

## Context

- OSMates carried its changes to virglrenderer as eight patch files in `ThirdParty/virglrenderer/patches`, each with
  a DEP-3 header, which `scripts/build/build-virgl.sh` applied in name order to upstream's archive with `patch -F 0`
  ([ADR-0157](0157-accelerated-linux-graphics.md), [ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md)). The
  script offered the same folder to ANGLE, libepoxy, Mesa, venus-protocol and the Vulkan loader, which had none.
- Seven of the patches were also merge requests upstream, !1713 to !1719, and the eighth was osy's !1685. Each change
  lived twice, as a patch and as a request's branch, and a fix to one had to be copied to the other by hand: the
  second version of !1716, which stopped typing integer fragment outputs on OpenGL ES hosts, was not yet in the patch
  OSMates built. A patch's context ties it to one upstream commit, so each update regenerated them.
- !1685 landed upstream as ec7b7cd9, so its patch was upstream's own code, carried again.
- [ADR-0087](0087-open-source-notices-and-sbom.md) point 2 makes `component.json` the one place for a component's
  facts, which the build scripts and the SBOM read. It had a source and its SHA-256, and no place for where the code
  comes from when that is not its supplier.
- SPDX 2.3 has a package's `originator`, for when the package came from someone other than its supplier, and the
  relationship `DESCENDANT_OF`, "same lineage but postdates". The package URL type `github` names a repository and a
  commit.
- GitHub serves `https://github.com/<owner>/<repository>/archive/<commit>.tar.gz` for any commit of a public
  repository, and its tar header names the commit.
- Every change to another project's code is to live in a fork in the `osmates` GitHub organization instead of in
  patch files.

## Decision

1. **The fork.** A change to another project's code is a commit on its fork in the `osmates` GitHub organization,
   named as upstream names the project. The fork's `main` mirrors upstream's default branch. Its `osmates` branch is
   upstream at one commit plus OSMates' commits: one for each merge request sent upstream, signed, with its test in
   upstream's suite, in the order they apply. A change taken from someone else's open request keeps its author.
2. **The pin.** The component's `version` is the commit at the head of `osmates`, `source.url` GitHub's archive of
   that commit and `source.sha256` the archive's digest. The build downloads it, checks the digest and builds it as
   it is.
3. **The manifest.** `component.json` has `fork`: the fork's `repository` and `branch`, and its `upstream`: the
   `supplier`, `repository`, `branch`, the `commit` the branch is on, and the package URL without a version. A
   forked component's `supplier` is OSMates' own, `Organization: TablePro` as for the app, its `purl` the fork's
   `pkg:github/osmates/<repository>` and its `homepage` upstream's. Loading a manifest fails when it has a fork
   without a commit as its version or without the archive's SHA-256.
4. **The SBOM.** A forked component's package has upstream's supplier as its `originator` and a comment that names
   the branch and the upstream commit. A package `SPDXRef-Upstream-<id>` is upstream's commit, with upstream's
   supplier, `git+<repository>@<commit>` as its download location and its package URL, and the component is
   `DESCENDANT_OF` it. Nothing of OSMates relates to that package, so Help > Acknowledgments lists the fork alone, and
   the license policy judges what OSMates carries, the fork.
5. **No patch files.** No component carries a `patches` folder and no script applies one; `make` and CI no longer
   hash one into their virgl inputs. The mechanism goes rather than stay unused: a folder of patches the build
   ignored would be worse than none. `ComponentManifestTests` fails when a folder has one.
6. **An update.** To take a newer upstream, an agent moves the fork's `main` to upstream's head and rebases `osmates`
   onto it. It drops each commit upstream took, which `git rebase` drops by itself when upstream has the same change
   and the agent drops when the request landed in another form, and fixes each commit that no longer applies. Before
   it pushes the rewritten branch, it tags the head that branch replaces `pinned/<commit>`, so GitHub keeps serving the
   archive that releases built. Then it updates `version`, `source`, `fork.upstream.commit` and the component's README,
   builds the component (`make virgl` for virglrenderer) and runs the host tests. A new change is a new commit on top,
   sent upstream as its own request.

## Consequences

- An update is a rebase. Git drops what upstream took and stops where a change needs work, where `patch -F 0` refused
  any hunk whose context moved.
- A change and its merge request are one commit on two branches of the same history: the fork's `osmates` and the
  request's. A fix to a request reaches OSMates by moving the branch and the pin.
- The SBOM says OSMates supplies virglrenderer and that it comes from freedesktop.org, at an upstream commit it names;
  a scanner that matches by package URL finds both the fork and upstream.
- The fork stays public, as the build and anyone rebuilding a release download its archive. A rebase rewrites
  `osmates`, so every commit a release built keeps a tag.
- The build needs github.com for virglrenderer, where it needed gitlab.freedesktop.org.
- Only virglrenderer has a fork. ANGLE, libepoxy, Mesa, venus-protocol and the Vulkan loader build as upstream ships
  them; a change to one starts its fork the same way.

## Alternatives

- **Patch files with DEP-3 headers.** What OSMates had: every change twice, regenerated at each update, with no
  history to rebase.
- **The merge requests' own branches as pins.** Each holds one change and is rewritten as review asks; the build
  needs one tree with all of them.
- **A submodule or subtree of the fork in this repository.** Every other component is an archive pinned by digest; a
  submodule brings the project's history into every clone, and a subtree copies upstream's code into this
  repository.
- **Applying the requests' diffs from GitLab at build time.** A diff changes as its request is updated, so a build
  would not be repeatable, and it would depend on GitLab's API.
- **Keeping `patches` for the components without a fork.** Nothing uses it.

## Amendments

- 2026-11-14: Mesa has a fork too, <https://github.com/osmates/mesa>, whose `osmates` branch carries KosmicKrisp's
  transform feedback from someone else's open request, !44928, with its author kept
  ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s amendment). Decision 1's one commit for each request is for
  the requests OSMates sends. A request taken from someone else keeps its commits as the request has them, seven for
  !44928, rebased with their author kept, so that `git rebase` drops them when the request lands as it is; one that
  lands in another form is dropped as decision 6 says. Mesa keeps no tests of KosmicKrisp in its tree, so a commit's
  test is Khronos' conformance tests run against the driver on a Mac, which `ThirdParty/mesa/README.md` names. The last
  consequence's list of components without a fork loses Mesa.
- 2026-11-14: A request OSMates sends to Mesa may be a series of commits, as Mesa reviews a request commit by commit,
  each signed. Decision 1's one commit for each request, and the consequence that a change and its request are one
  commit on two branches, read as the request's commits. Each request has its own branch on the fork, at its last
  commit. A request built on another open request sits on that request's branch, so its branch carries both. Until a
  request is sent, the branch of a request built on it may carry it instead of a branch of its own. Mesa's `osmates`
  now carries OSMates' polygon modes, two requests not yet sent: `2639a63c` alone, on `kk-bresenham-topology`, and four commits that build on it
  and on !44928, on the branch `polygon-mode`, which carries both requests over !44928's commits. It also carries the
  texel buffer offset request, not yet sent, `aed4a132` and `fa3c7b57`, on `texel-offset`.
- 2026-11-14: A request OSMates sends to virglrenderer may be a series of commits too, each signed, read as the
  amendment above reads Mesa's. virglrenderer's `tests/` has no tests of Venus, so a commit to `src/venus` is tested
  by OSMates' host test that drives the render server, `VirglRendererTests.importsVenusMemoryAnotherContextShares`,
  which `ThirdParty/virglrenderer/README.md` names. virglrenderer's `osmates` carries the request for Venus memory
  shared between contexts, five commits not yet sent (the fifth from 2026-11-18), on the branch `venus-shm-import`.
- 2026-11-15: Mesa's `osmates` carries five more requests not yet sent, for Direct3D's tiled resources and min/max
  filtering ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s fourth renderer amendment). Four build on each other
  over the texel buffer offset request, one commit each: sparse binding, `58592b14` on `kk-sparse-binding`; sparse
  residency, `067879ae` on `kk-sparse-residency`; sparse images of every type, `7bc9eca1` on `kk-sparse-image-types`;
  texel buffer views of sparse buffers, `a3e7b265` on `kk-sparse-texel-buffers`. The fifth, min/max reduction, is two
  commits that apply to Mesa's `main` alone: `7614d19d` and `81f3ba31` on `osmates`, and the same on `main` on
  `kk-minmax`.
- 2026-11-16: Mesa's `osmates` carries a sixth request not yet sent, for tiled resources tier 2 (ADR-0193's fifth
  renderer amendment): one commit over the five above, `50fedb44` on `kk-tier2`.
- 2026-11-19: Mesa's `osmates` carries a seventh request not yet sent, for the Windows 3D driver (ADR-0193's sixth
  renderer amendment): two commits over the sixth, `a47fa0ab` and `2b0fd564`, on `kk-linear-color-attachment`. They
  apply to Mesa's `main` alone. `osmates` moved to them without a rebase, so `50fedb44` stays on the branch and needs
  no `pinned/` tag.
- 2026-12-07: virglrenderer's `osmates` carries a series that is not for upstream: the Direct3D renderer behind
  capability set 7 ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s Windows amendment), four commits from
  `b93c6a42` to `c226ce71`, last on the branch. The first takes the renderer and its generated protocol unchanged from
  another fork of virglrenderer, under its MIT and Apache-2.0 terms, with its copyright lines; the other three are
  OSMates' own. Decision 1's one commit for each request does not apply to it, and it has no request branch. Its tests
  are the two programs it adds to `tests/` and OSMates' host test of the render server that
  `ThirdParty/virglrenderer/README.md` names. A rebase keeps it last, as upstream takes none of it.
- 2026-12-09: Mesa's `osmates` carries two more requests not yet sent
  ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s seventh renderer amendment), over the Windows 3D driver's
  linear modifier: custom border colours for depth comparisons and for DXVK, vkd3d-proton and Zink, `31650af1` and
  `c7496836` on `kk-custom-border`, and `VK_EXT_dynamic_rendering_unused_attachments`, `d9238e6f` on
  `kk-unused-attachments`, which carries the first.
