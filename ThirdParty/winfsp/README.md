# WinFsp

WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos, <https://github.com/winfsp/winfsp>.

virtio-win's `virtiofs.exe`, which shows a Windows machine's shares as a drive, runs on WinFsp
([ADR-0043](../../docs/adr/0043-shared-folders.md)). OSMates carries WinFsp's installer from its release 2.1,
unchanged, puts it on a Windows machine's answer disc, and the first logon installs it with `msiexec /qn`.

- Taken from: <https://github.com/winfsp/winfsp/releases/download/v2.1/winfsp-2.1.25156.msi>; the release lists the
  SHA-256 `component.json` has
- Source of this release: the tag `v2.1`, whose commit `component.json` names under `sourceArchive`. Every release of
  OSMates puts GitHub's archive of it, checked by the SHA-256 and the commit there, beside its disk image as
  `winfsp-2.1-source.tar.gz`, as GPLv3 section 6(d) asks for the installer it hands on
  ([ADR-0087](../../docs/adr/0087-open-source-notices-and-sbom.md))
- License: GPLv3 with WinFsp's exception for free and open source software, in `License.txt`. The exception lets
  OSMates, which is MIT in source and in its official builds, hand on the unmodified installer, as long as OSMates
  names WinFsp with a link to its repository in its user interface and documentation, and is not linked or distributed
  with proprietary software. Help > Acknowledgments shows the notice and the link. SPDX's list has no such exception,
  so the expression is `LicenseRef-WinFsp`, whose text is `License.txt`, and the license policy allows it only for a
  component OSMates carries unlinked.
- Signature: the MSI is signed by Navimatics LLC, the project's company, with a DigiCert code signing certificate; its
  Arm64 driver carries Microsoft's attestation signature, as virtio-win's drivers do
  ([spike S8](../../docs/spikes/2026-10-09-s8-virtio-win-arm64.md)).

To take a newer release, replace both files, and the digests and the source archive in `component.json` and in
`WindowsInstaller.winFsp`.
