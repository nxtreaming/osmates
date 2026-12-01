# virtio-win

Drivers for the virtio devices of OSMates' engine in Windows 11 on Arm, from the virtio-win project's release
0.1.302, unchanged. OSMates puts them on a Windows machine's answer disc, and its first logon installs them with
`pnputil`, and `virtiofs.exe` as the service `VirtioFsSvc`.

| Folder | Driver | Device | ADR |
| --- | --- | --- | --- |
| `viogpudo` | the display driver | virtio GPU | [ADR-0030](../../docs/adr/0030-virtio-gpu.md) |
| `netkvm` | NetKVM, with `netkvmp.exe`, which its setup file copies | virtio-net | [ADR-0042](../../docs/adr/0042-virtio-net.md) |
| `viofs` | viofs, with `virtiofs.exe`, the service that mounts the shares through [WinFsp](../winfsp) | virtio-fs | [ADR-0043](../../docs/adr/0043-shared-folders.md) |

- Source: <https://github.com/virtio-win/kvm-guest-drivers-windows>, `viogpu/viogpudo`, `NetKVM` and `viofs`
- Taken from: `viogpudo/w11/ARM64/`, `NetKVM/w11/ARM64/` and `viofs/w11/ARM64/` in the release's image, whose URL and
  SHA-256 are in `component.json` with every file's
- License: BSD 3-Clause, in `LICENSE` (the image's `virtio-win_license.txt`). Three source files the drivers build
  in carry notices of their own, unchanged from the commit `sourceArchive` names: `LICENSE-netkvm-protocol.txt`,
  lines 1 to 31 of `NetKVM/Common/ParaNdis_Protocol.cpp` (BSD-3-Clause, in `netkvm.sys`); `LICENSE-viofs-utils.txt`,
  lines 1 to 26 of `viofs/svc/utils.h` (BSD-3-Clause, in `virtiofs.exe`); and `LICENSE-fuse.txt`, lines 1 to 34 of
  `viofs/shared/fuse.h` (GPL-2.0 with the syscall note or BSD-2-Clause, taken under BSD-2-Clause, in `viofs.sys` and
  `virtiofs.exe`). On an update, read the new commit's headers of these files and of any new one with its own notice.
- Source beside each release: `virtiofs.exe` runs on WinFsp's DLL, which the official app hands on under plain GPLv3
  ([WinFsp](../winfsp/README.md)), so its exact source goes with it. `sourceArchive` in `component.json` names the
  commit of `kvm-guest-drivers-windows` that built this release's viofs, with GitHub's archive of it; a release of the
  official app (the default channel, a beta from 1.0.0, or any release with the private package) stops until it
  does. Find the commit from the release's build record, then check that the archive's `viofs/svc` builds the
  `virtiofs.exe` this folder carries, or carries the same sources.
- Commit: tag `mm322` of `kvm-guest-drivers-windows`. The release's inputs on fedorapeople.org
  (`virtio-win-pkg-scripts-input/virtio-win-0.1.302-1/`) hold `virtio-win-prewhql-0.1.zip`, whose
  `Win11/ARM64/virtiofs.exe` has the SHA-256 in `component.json`, and `virtio-win-prewhql-0.1-302-sources.zip`, whose
  `status.txt` ends at `mm322` and whose files equal the tag's archive apart from line endings.
- Signature: Microsoft's attestation. Each catalog, and the files' embedded signatures, are signed by Microsoft
  Windows Hardware Compatibility Publisher with the key usage Windows Hardware Driver Attested Verification
  (`1.3.6.1.4.1.311.10.3.5.1`), from one dashboard submission. They are not WHQL-signed
  ([ADR-0042](../../docs/adr/0042-virtio-net.md)). Windows checks the signature when it installs a
  driver.

To take a newer release, replace every driver's files together, and the digests in `component.json` and in
`WindowsDriver`, which `WindowsDriverTests` compares.
