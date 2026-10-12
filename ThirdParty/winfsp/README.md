# WinFsp

WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos, <https://github.com/winfsp/winfsp>.

virtio-win's `virtiofs.exe`, which shows a Windows machine's shares as a drive, runs on WinFsp
([ADR-0043](../../docs/adr/0043-shared-folders.md)). OSMates carries WinFsp's installer from its release 2.1,
unchanged, puts it on a Windows machine's answer disc, and the first logon installs it with `msiexec /qn`.

- Taken from: <https://github.com/winfsp/winfsp/releases/download/v2.1/winfsp-2.1.25156.msi>; the release lists the
  same SHA-256
- Source of this release: <https://github.com/winfsp/winfsp/tree/v2.1>, and as one archive
  <https://github.com/winfsp/winfsp/archive/refs/tags/v2.1.tar.gz>
- License: GPLv3 with WinFsp's exception for free and open source software, in `License.txt`. The exception lets
  OSMates, which is MIT, hand on the unmodified installer, as long as OSMates names WinFsp with a link to its
  repository in its user interface and documentation, and is not linked or distributed with proprietary software.
- Signature: the MSI is signed by Navimatics LLC, the project's company, with a DigiCert code signing certificate; its
  Arm64 driver carries Microsoft's attestation signature, as virtio-win's drivers do
  ([spike S8](../../docs/spikes/2026-10-09-s8-virtio-win-arm64.md)).

| File | SHA-256 |
| --- | --- |
| `winfsp-2.1.25156.msi` | `073a70e00f77423e34bed98b86e600def93393ba5822204fac57a29324db9f7a` |
| `License.txt` | `68ae2fa9d8e6110ebdc9a236beecf118e279f8a26530daf09c9e682c231f7879` |

To take a newer release, replace both files, and the digests here and in `WindowsInstaller.winFsp`.
