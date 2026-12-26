---
status: accepted
date: 2026-10-26
---

# ADR-0087: The build writes the open-source notices and an SPDX SBOM, and each release puts its SBOM and WinFsp's source beside the disk image

## Context

OSMates carries other projects' work in five ways:

| How | What |
| --- | --- |
| Linked into OSMates | OpenSSL 3.5.10's libcrypto and libtpms 0.10.3 in the worker ([ADR-0022](0022-hypervisor-tpm.md)); swift-argument-parser in the CLI; Sparkle 2.11.1, loaded by the app ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md)) |
| In the app, written into each Windows machine | Microsoft's Secure Boot certificates and arm64 dbx ([ADR-0025](0025-secure-boot-keys.md), [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md)) |
| Linked into the guest agents | Rust 1.98.1's standard library and 25 crates; musl 1.2.5, LLVM's libunwind and compiler-rt in the Linux agent; compiler-rt in the macOS agent; mingw-w64's runtime, libunwind and compiler-rt from llvm-mingw 20260922 in the Windows agent |
| On a Windows machine's answer disc | virtio-win 0.1.302's drivers ([ADR-0030](0030-virtio-gpu.md), [ADR-0042](0042-virtio-net.md), [ADR-0043](0043-shared-folders.md)); WinFsp 2.2's installer (ADR-0043) |
| Downloaded on first use | EDK2, Debian trixie's current `qemu-efi-aarch64` ([ADR-0018](0018-hypervisor-engine.md)) |

What their licenses ask of a binary:

- virtio-win and libtpms (BSD-3-Clause, and the Trusted Computing Group's terms for libtpms' TPM 2 code), Sparkle (MIT,
  with bsdiff's BSD-2-Clause, sais' MIT and ed25519's zlib), musl (MIT), Microsoft's objects (BSD-2-Clause-Patent) and
  mingw-w64's runtime, whose `COPYING.MinGW-w64-runtime.txt` is written for a program linked statically against it:
  their notices.
- OpenSSL (Apache-2.0): a copy of the license; its 3.5.10 tag has no NOTICE file.
- LLVM's libunwind and compiler-rt: Apache-2.0 WITH LLVM-exception, which waives attribution for what a compiler
  embeds, and legacy code under NCSA or MIT, which asks for the notice.
- swift-argument-parser: Apache-2.0 with a runtime library exception for what a binary embeds.
- mingw-w64's headers and IDLs taken from Wine: LGPL-2.1-or-later for what is built from them. The agent compiles no
  C and imports Windows through `windows-link`'s `raw-dylib`, so none of them reaches it.
- Rust: every toolchain's rustc component ships `COPYRIGHT-library.html`, the standard library's notices, MIT OR
  Apache-2.0 with Unicode tables under Unicode-3.0. It lists the standard library's dependencies for every target.
- WinFsp: GPLv3 with an exception for free software. Software may hand on the unmodified installer if it is under a
  license that meets the FSD or OSD 1.9, shows "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos"
  and a link to WinFsp's repository in its UI and documentation, and is not linked or distributed with proprietary
  software. Under GPLv3 6(d), object code offered for download needs its source offered from the same place.

The licensing decision is: official builds are MIT like the source, and companies pay per user
for the official builds' service under service terms, so WinFsp stays in the disk image. The notices open from the
Help menu, with one line in About; each release's SBOM is `OSMates-<version>.spdx.json` beside the disk image and each
enclosure, linked in the release notes; `winfsp-2.2-source.tar.gz` sits beside the disk image of every release that
carries WinFsp.

SPDX 2.3 is what GitHub exports and what SPDX's Python tools validate; they write SPDX 3.0 but cannot read it.
SwiftPM's `generate-sbom` writes SPDX 3.0.1 for package dependencies only, and Xcode has no SBOM. In SPDX 2.3, `WITH`
takes only an exception from SPDX's list, other terms are one `LicenseRef-` with its text, and a document's namespace
is unique to the document and its version. GitHub stores artifact attestations for public repositories on every plan
and for private ones only on Enterprise Cloud; this repository is private until publication.

AppKit's standard About panel shows `NSHumanReadableCopyright` and the main bundle's `Credits.rtf`. The HIG lets
"YourAppName Help" open the documentation and puts other Help items after a separator. A SwiftUI `Window` puts its
title in the Window menu through its scene command, which `commandsRemoved()` removes.

## Decision

1. **Components.** A component is code or data from another project that OSMates links, carries, puts on a guest's
   disc or into its firmware, or downloads to run a machine. Test-only tools, the guest systems people install, the
   vendors' OpenPGP keys and toolchains that add nothing of their own are not; what a toolchain links in is.
2. **Manifests.** `ThirdParty/<id>/` holds the component's license and notice files as upstream ships them, a README
   of where it comes from and how to update it, and `component.json`, the one place for its facts: name, supplier,
   version, source and digests, every file of the folder with its SHA-256, what the code carries of it, package URL,
   SPDX license expression, copyright, notices, how OSMates carries it and the toolchain releases its facts were
   checked with (`ThirdParty/README.md`).
   - A version pinned elsewhere is read from there at build time: `Package.resolved` for Swift packages, `rustc -vV`
     for the standard library and Rust's LLVM, llvm-mingw's clang for its LLVM; the build stops when one is not a
     version. mingw-w64's runtime is the untagged commit llvm-mingw builds, which its manifest names; the headers'
     version numbers are a release that does not exist yet. EDK2 has none.
   - `scripts/build/build-libtpms.sh` reads OpenSSL's and libtpms' version, URL and SHA-256 from their manifests with
     `plutil`; `make` and CI build `CLibTPMS` again when a manifest changes.
   - Tests compare `WindowsDriver`, `WindowsInstaller.winFsp`, the Secure Boot certificates, the dbx and EDK2's
     Debian suite and package with the manifests, fail when a binary target or a `Package.resolved` pin has no
     component, fail when the Rust or llvm-mingw pin moves until the toolchain components are checked again, and fail
     when the agent's `Cargo.lock` gains `cc` or `cmake`, which would compile C against mingw-w64's headers.
3. **Modules.** `OSMatesSBOM` (Foundation, Domain) is the SPDX 2.3 model and the reader of a bundle's acknowledgments,
   with typed usages and sections from standard relationships only. `OSMatesThirdParty` (Foundation, CryptoKit,
   Domain, SBOM) holds the manifests, `cargo metadata`, `Package.resolved`, license expressions, the policy and the
   builder; only the build tool `osmates-sbom`, its tests and the integration tests link it.
4. **Crates.** The agent's crates come from `cargo metadata --filter-platform` for each of its three targets: the
   normal dependencies reachable from `osmates-agent`, not through proc-macro crates, with the license files beside
   each crate's `Cargo.toml` (LICENSE, LICENCE, UNLICENSE, COPYING, COPYRIGHT and NOTICE, in any case). A crate without
   one fails the build. Cargo's legacy `A/B` is `A OR B`. `IntegrationTests.Acknowledgments` checks the document's
   crates against `cargo tree`, which shares no code with the reader.
5. **License policy.** Code linked into anything OSMates ships is under MIT, Apache-2.0, BSD-2-Clause, BSD-3-Clause,
   BSD-2-Clause-Patent, ISC, Zlib, Unicode-3.0, NCSA, BSL-1.0, Apache-2.0 WITH LLVM-exception, Apache-2.0 WITH
   Swift-exception, GPL-3.0-or-later WITH Bison-exception-2.2 (a parser Bison generates, which may ship under any
   terms), or the reviewed `LicenseRef-libtpms-TCG`, `LicenseRef-mingw-w64-runtime` and
   `LicenseRef-Unicode-ConvertUTF`. OR passes when one side does, AND when both do. Two copyleft licenses pass only for
   what OSMates keeps apart from its own code:
   - `LGPL-2.1-or-later` only for a dynamic library that OSMates loads at run time and links into nothing of its own
     (`DYNAMIC_LINK`), in Debug and official Release builds, with its license notice and, as its source, the pinned
     commit of its fork in the `osmates` organization, which its manifest and the window link: DXMT, which the render
     server's Direct3D contexts open by name. It keeps its own install name and interface, so a build of the same
     source can take its place, with the bundle signed again. It also keeps the Metal selectors its fork calls that
     the SDK's headers lack: `setLogicOperationEnabled:` and `setLogicOperation:` for logic operations, which feature
     level 11_1 needs; `createMachPort`, `eventPort` and `newSharedEventWithMachPort:` for shared fences and keyed
     mutexes; and `addLabel:after:`, `insertMetric:` and `updateLabel:value:` for its HUD. That is the one exception
     to [ADR-0002](0002-public-apis-only.md), for a third-party library OSMates carries and does not change for it;
     OSMates' own code calls public API alone.
   - `GPL-3.0-only` only for what OSMates carries unlinked and unmodified (`CONTAINS`), with its source beside each
     release: WinFsp's installer.

   A downloaded component is not checked. Every `LicenseRef-` needs its text, which is the component's notices.
   Anything else fails the build and CI. Identifiers match in any case, as SPDX 2.3 annex D.2 says, and the document
   spells a term the policy names as the policy does.
6. **The app's document.** The build phase "Write Acknowledgments", after "Build Guest Agent", runs
   `scripts/build/write-acknowledgments.sh`, which reads `cargo metadata` offline for the three targets, the toolchains'
   versions, Rust's `COPYRIGHT-library` as text from `textutil` and the commit, and runs `osmates-sbom bundle`. That
   tool target has `SKIP_INSTALL`, so no bundle or archive carries it. It writes
   `Contents/Resources/Acknowledgments/OSMates.spdx.json` and the notice files beside it:
   - packages: OSMates at its version and commit, MIT; the guest agent for Linux, macOS and Windows, each with the
     SHA-256 of its executable, its build ([ADR-0040](0040-guest-agent-updates-itself.md)), and the file's name only
     where the file is the executable, which the macOS agent's package is not; the Windows answer disc,
     which OSMates `GENERATES`; every component and crate, `filesAnalyzed` false, with its package URL; a component
     linked at two versions, as libunwind and compiler-rt from Rust's LLVM and llvm-mingw's, is a package per version;
   - each notice as an SPDX File with SHA-1 and SHA-256, `DOCUMENTATION_OF` its packages;
   - `DESCRIBES` OSMates; `STATIC_LINK`, `DYNAMIC_LINK` and `CONTAINS` from OSMates, the agents and the disc;
     EDK2 `RUNTIME_DEPENDENCY_OF` OSMates.

   The namespace is `https://osmates.com/spdx/OSMates-<version>-<UUID>` and `created` the time of writing, so every
   build writes a new document. Sparkle's `LICENSE` is one of the notices, and the app no longer copies it on its own.
7. **The window.** The Help menu has "OSMates Help", which opens `https://osmates.com/docs`, a separator and
   "Acknowledgments", which opens one `Window`; the Window menu lists it as it lists Agents and opens it or brings it
   forward. `AcknowledgmentsUITests.testWindowMenuListsItAndBringsItForward` checks that. The sidebar groups the
   components into OSMates, Guest Agents, Windows Answer Disc and Downloaded on First Use, each in the first that
   applies in the order disc, agents, OSMates, downloaded, with a search over name, version, license and copyright. The
   detail shows the license, the copyright, where OSMates uses the component, the website and source as links, and the
   notices in a read-only, selectable `NSTextView` that never touches its layout manager, so it stays on TextKit 2.
   WinFsp's entry shows the notice and the repository link its exception asks for. `AcknowledgmentsModel` in
   `OSMatesPresentation` holds the search, the selection and the notices with the component they were read for, read off
   the main actor and dropped when the selection changes; the app target words the sections and usages.
8. **The build's license and About.** Official builds are MIT, like the source, and carry nothing proprietary, which
   meets WinFsp's conditions and binds the service terms. `NSHumanReadableCopyright` is "Copyright © 2026 TablePro.
   Released under the MIT License.", and `Credits.rtf` says that OSMates includes open-source software and to choose
   Help > Acknowledgments.
9. **`osmates --version`** prints `CFBundleShortVersionString` of the CLI's embedded Info.plist, which is
   `CFBundleVersion` too; ArgumentParser answers it before any command reaches `osmatesd`.
10. **Each release.** `scripts/build/sbom.sh`, which `make release` runs and `make sbom DMG=<image>` runs by hand:
    - before anything is notarized, builds `osmates-sbom`, fetches every source archive a manifest names, checked by
      its SHA-256 and the commit in its tar header, and installs `pyspdxtools` 0.8.5 and its dependencies in a
      virtual environment from `scripts/build/spdx-tools-requirements.txt`, wheels only, each checked by its SHA-256, since
      the release job holds the signing keychain and the notary key, and checks that it starts;
    - after stapling, writes `OSMates-<version>.spdx.json` for the app inside the mounted disk image: the document
      `DESCRIBES` a package for the disk image, with its SHA-1 and SHA-256, which `CONTAINS` OSMates; the notices'
      paths are inside the image, the namespace is new and `created` is the time; WinFsp `DISTRIBUTION_ARTIFACT`
      `winfsp-2.2-source.tar.gz`, GitHub's archive of commit `ada6de15` that the tag `v2.2` names;
    - validates it with `pyspdxtools`.

    The release stages both beside the disk image only after `generate_appcast`, which would take a `.tar.gz` in its
    folder for an update, and its notes end with links to both. The release job uploads them as assets of the release
    with the disk image and deltas: each release has its own copy of every source archive its SBOM names, under its
    tag, and never replaces a file. Before it publishes them, the release job attests the SBOM for the disk image and
    its deltas, and the build's provenance of every asset
    ([ADR-0230](0230-releases-built-and-hosted-on-github.md) point 15). GitHub attests the release when it is
    published immutable, with each asset's digest.

## Consequences

- A dependency update changes the window and the SBOM with no edit. A crate under a license outside the policy fails
  the build and CI; one without a license file too.
- A new vendored or downloaded component is a folder with a manifest; the tests say what is missing.
- The app grows by about 2 MB of notices, 1.4 MB of them Rust's. Every build writes a new document and takes a few
  seconds more for `cargo metadata` and `textutil`.
- EDK2's notice is Debian's copyright file of 2025.02-8+deb13u1, and the window calls it Debian's current build.
- While the app carries WinFsp, official builds stay MIT with nothing proprietary in them, every release keeps
  WinFsp's source beside it for as long as it is offered, through the appcast too, and a Mac App Store edition
  cannot carry it.
- `OSMates Help` opens a page that must be published before release.
- Until the repository is public, releases have their SBOM and source but no attestation. Amended by
  [ADR-0154](0154-beta-updates-and-release-announcements.md)
  on 2026-11-05: the private beta gives testers in the OSMates Discord
  gated DMGs before the repository is public; anyone else still waits for it.
- The window's words are in the app's String Catalog; notices are never translated. `AcknowledgmentsUITests` needs a
  signed app and Automation Mode, so it runs with `make uitest` on a Mac.

## Alternatives

- SPDX 3.0.1, which SwiftPM writes: SPDX's validator cannot read it, GitHub exports 2.3, and SwiftPM sees only
  package dependencies.
- Every license in the About panel's credits: a 1.5 MB scroll in a small panel, with no search.
- A notices file, an SPDX document or a component table kept by hand, or versions copied from the scripts into
  Swift: each drifts from `Cargo.lock`, the build scripts and `WindowsDriver`.
- cargo-about or cargo-deny: a tool and a configuration outside the toolchain, for what reading `cargo metadata` does.
- GitHub's dependency graph SBOM: it describes the manifests of the default branch, not a build, and misses what is
  vendored or fetched by scripts.
- One document per commit with the same bytes: the macOS agent's signature carries a time, and so does the app's.
- `git archive` of a WinFsp clone for its source: GitHub's archive of the tag is the same tree, named by the commit in
  its header, and its pinned SHA-256 stops a release if GitHub ever serves other bytes.
- A fake or skipped attestation while the repository is private: the step is written and runs once it is public.

## Amendments

- Publication is decided by [ADR-0229](0229-public-repository-under-mit.md) on 2026-12-05: the repository is public
  under the MIT License. The context's line on a private repository, point 10's attestation, the consequence and the
  alternative that wait for publication, and the amendment of ADR-0083 point 8 that attests once the repository is
  public no longer apply: point 10's amendment of 2026-12-01 stands, and no release is attested.
- [ADR-0006](0006-project-structure-and-tooling.md): a build tool target, `OSMatesSBOMTool`, which no bundle carries, and `make sbom`;
- Amends point 5 of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): Sparkle's `LICENSE` is in the app's acknowledgments, not in `Resources/Licenses/Sparkle`;
  point 6: every release has notes, `docs/releases` ' text if there is any, then links to its SBOM and WinFsp's
  source; point 7: the bucket holds both beside the disk image, and `make publish` uploads them; point 8:
  `make release` writes the SPDX document and puts it and the source beside the disk image, and the automation
  keeps the SBOM with its artifacts and attests it once the repository is public;
- Amends the consequence of [ADR-0043](0043-shared-folders.md) on WinFsp: the app's notices are Help > Acknowledgments, and the
  source is GitHub's archive of the release's tag.
- Point 7 is amended by [ADR-0092](0092-publishing-docs-with-each-release.md): Known Issues, which opens `https://osmates.com/docs/known-issues`, follows the separator, before
  Acknowledgments.
- Point 7 is amended by [ADR-0100](0100-shared-diagnostics-archive-for-all-clients.md): Collect Diagnostics… follows Known Issues, and a separator comes before
  Acknowledgments.
- [ADR-0087](0087-open-source-notices-and-sbom.md): Point 7 is amended on 2026-11-03: on macOS 27 a `Window` scene whose commands are removed
  is in no Window menu list, so Acknowledgments keeps its scene's command: the Window menu lists it as it
  lists Agents and opens it or brings it forward, and Help > Acknowledgments stays. `AcknowledgmentsUITests.testWindowMenuListsItAndBringsItForward` checks that.
- Amended by [ADR-0150](0150-local-mcp-over-authenticated-http.md) on 2026-11-04: swift-nio (with llhttp, MIT), swift-nio-transport-services,
  swift-atomics, swift-collections and swift-system are components, linked only into `osmates-remoted`, which
  `make release` checks.
- Amended by [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) on 2026-11-04: swift-certificates, swift-asn1, swift-crypto and the BoringSSL it
  vendors are components, linked into `osmates-remoted` alone.
- Amended by [ADR-0154](0154-beta-updates-and-release-announcements.md) on 2026-11-05: the first DMG outside goes to the private beta's testers before the
  repository is public, and the SBOM's download locations are under `OSMATES_DOWNLOADS`.
- Point 7 is amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07): the window's views, `AcknowledgmentsView` and `NoticeTextView`, live in
  `OSMatesInterface/Acknowledgments`. The search matches each word of the query, in any order, in `AcknowledgmentsModel`, and the SBOM's
  `groups()` no longer searches; Edit > Find (⌘F) goes to the search field. The detail is a `Form` of
  the component's facts above its notice, in a split the person resizes; the Window menu still lists the
  window as it lists the library.
- Amended on 2026-11-09: BSL-1.0 is an allowed license, because virglrenderer compiles Mesa's C11 threads emulation (`src/mesa/compat/c11/threads_posix.h`) under it.
  BSL-1.0 asks for no notice in object code.
- Amended by [ADR-0156](0156-omarchy-installs-from-its-signed-iso.md) on 2026-11-09: musl 1.2.5 is linked into OSMates
  too, for the SHA-512-crypt of `src/crypt/crypt_sha512.c`, which the package carries unchanged; `carried` in its
  manifest holds the file's SHA-256.
- Point 8 is amended by [ADR-0164](0164-free-pro-and-team-editions.md) point 17 on 2026-11-10: the official app is
  MIT code plus a private package under the OSMates License Agreement (`docs/legal/eula.md`), and builds from source
  stay MIT. WinFsp ships as its unmodified installer under plain GPLv3 (`GPL-3.0-only`), an aggregate with its source
  beside each release, since its FLOSS exception doesn't cover an app with proprietary parts; the license policy
  allows `GPL-3.0-only` only for a component carried unlinked, and viofs' source goes beside each release of the
  default channel too. The official app's package is `MIT AND LicenseRef-OSMates-License-Agreement`, with the
  agreement's text, and the policy no longer judges the app's own license, which only its disk image contains.
- Points 2 and 6 are amended by [ADR-0183](0183-third-party-changes-in-forks.md) on 2026-11-12: a component whose
  code OSMates changes is built from the commit of its fork in the `osmates` organization, and its manifest's `fork`
  names the fork's repository and branch and the upstream commit the branch is on. Its package in the document has
  upstream's supplier as its originator and descends from a package of that upstream commit, which the window does not
  list. No component carries patches, and no script applies any.
- Point 2 is amended by [ADR-0212](0212-account-sign-in-and-entitlements.md) on 2026-11-28: a manifest's
  `officialAppOnly` marks a component that only the official app's private package links. The document names it only
  in a build that carries the license agreement, so a build from source lists only what it links.
- Point 10 is amended on 2026-12-01: no GitHub Actions job makes releases, so nothing attests the SBOM. A release
  keeps its SBOM and WinFsp's source beside the disk image; an attestation waits for a release job on GitHub Actions.
- Amended by [ADR-0216](0216-one-public-appcast-for-both-channels.md) on 2026-12-03: the consequence's gated DMGs are public at `https://downloads.osmates.com/`,
  with their SBOMs and source archives; osmates.com's beta page gates where testers find them, not the files.
- Point 10's closing paragraph is rewritten in place by [ADR-0230](0230-releases-built-and-hosted-on-github.md) on
  2026-12-05: each release's GitHub assets carry its SBOM and its own copy of each source archive, and GitHub's
  attestation of the immutable release covers them. The amendment of 2026-12-01 and ADR-0229's on point 10 no longer
  apply.
- Point 10's closing paragraph is rewritten in place by [ADR-0230](0230-releases-built-and-hosted-on-github.md) on
  2026-12-07: the release job attests the SBOM for the disk image and its deltas with `actions/attest` before it
  publishes them.
- Point 5 is rewritten in place on 2026-12-07: the worker carries DXMT, under LGPL-2.1-or-later, as a dynamic library
  the render server loads and nothing of OSMates links, in Debug and official Release builds, with its notice and a link
  to its source at the pinned commit of `osmates/dxmt`. LLVM 15's libraries linked into DXMT bring NCSA and Unicode,
  Inc.'s terms of `ConvertUTF.cpp`, `LicenseRef-Unicode-ConvertUTF`. The point now also names BSL-1.0 and
  `GPL-3.0-only`, which the amendment of 2026-11-09 and ADR-0164 point 17 allowed.
- Point 5 is rewritten in place on 2026-12-07: DXMT keeps the Metal selectors its fork calls outside the SDK's
  headers, the one exception to [ADR-0002](0002-public-apis-only.md), as it ships to every Windows machine with 3D
  ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)'s Windows amendment).
- Point 5 is rewritten in place on 2026-12-22: GPL-3.0-or-later WITH Bison-exception-2.2 is allowed, because
  KosmicKrisp carries the SPIR-V inline-assembly parser Bison generates for Mesa, whose exception lets it ship under
  Mesa's own terms.
- Amended by [ADR-0263](0263-the-remote-apis-server.md) on 2026-12-23: a package that `Package.resolved` pins and no
  program links has no component. `ComponentManifestTests` lists each, and `make release` checks that `osmates-remoted`
  carries none.
