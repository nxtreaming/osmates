# WinFsp

WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos, <https://github.com/winfsp/winfsp>.

virtio-win's `virtiofs.exe`, which shows a Windows machine's shares as a drive, runs on WinFsp
([ADR-0043](../../docs/adr/0043-shared-folders.md)). OSMates carries WinFsp's installer from its release 2.1,
unchanged, puts it on a Windows machine's answer disc, and the first logon installs it with `msiexec /qn`.

- Taken from: <https://github.com/winfsp/winfsp/releases/download/v2.1/winfsp-2.1.25156.msi>; the release lists the
  SHA-256 `component.json` has under `source`. The repository keeps only the license:
  `scripts/build/build-guest-agent.sh` downloads the installer into `.build/winfsp` and stops when its SHA-256 differs.
- Source of this release: the tag `v2.1`, whose commit `component.json` names under `sourceArchive`. Every release of
  OSMates puts GitHub's archive of it, checked by the SHA-256 and the commit there, beside its disk image as
  `winfsp-2.1-source.tar.gz`, as GPLv3 section 6(d) asks for the installer it hands on
  ([ADR-0087](../../docs/adr/0087-open-source-notices-and-sbom.md))
- License: GPLv3 with WinFsp's exception for free and open source software, in `License.txt`. The exception doesn't
  cover a program distributed with proprietary software, which the official app is once it carries its private part,
  so OSMates hands on the unmodified installer under plain GPLv3 (`GPL-3.0-only`) as an aggregate: it never links
  WinFsp, and the source of the release goes beside each disk image ([ADR-0164](../../docs/adr/0164-free-pro-and-team-editions.md)
  point 17). The license policy allows `GPL-3.0-only` only for a component OSMates carries unlinked. Help >
  Acknowledgments still shows the notice and the link.
- viofs' `virtiofs.exe` runs on WinFsp's DLL, so its exact source goes beside each release too, from
  [virtio-win](../virtio-win/README.md)'s `sourceArchive`.
- Signature: the MSI is signed by Navimatics LLC, the project's company, with a DigiCert code signing certificate; its
  Arm64 driver carries Microsoft's attestation signature, as virtio-win's drivers do
  ([ADR-0043](../../docs/adr/0043-shared-folders.md)).

To take a newer release, update `source`, `sourceArchive` and the license in `component.json`, `License.txt`, and
`WindowsInstaller.winFsp`.
