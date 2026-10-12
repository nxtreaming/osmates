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
- Taken from: `viogpudo/w11/ARM64/`, `NetKVM/w11/ARM64/` and `viofs/w11/ARM64/` in
  <https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso>
  (SHA-256 `303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d`)
- License: BSD 3-Clause, in `LICENSE` (the image's `virtio-win_license.txt`)
- Signature: Microsoft's attestation. Each catalog, and the files' embedded signatures, are signed by Microsoft
  Windows Hardware Compatibility Publisher with the key usage Windows Hardware Driver Attested Verification
  (`1.3.6.1.4.1.311.10.3.5.1`), from one dashboard submission. They are not WHQL-signed
  ([spike S8](../../docs/spikes/2026-10-09-s8-virtio-win-arm64.md)). Windows checks the signature when it installs a
  driver.

| File | SHA-256 |
| --- | --- |
| `viogpudo/viogpudo.inf` | `849cfefa9364b4a3e80dd44ce898e3b4766af5c4a475ea0a95ddb4c9f1cb2e4b` |
| `viogpudo/viogpudo.cat` | `15a9b4664470602ab20efe1d665dc98d5fe0337e32038bc51369ecc0ca4826d2` |
| `viogpudo/viogpudo.sys` | `78bf0afc614a19c365a050e96e0d0274def2ac860e842cc0964795bf431a14b7` |
| `netkvm/netkvm.inf` | `4b56c2e399c5b1943a1e8bae5b4907ca06ebc76053df5cfdc628bcf68fa371fd` |
| `netkvm/netkvm.cat` | `c5fa8b6790e9c0dac8fd8848c617292230ecaba29a03cf1ad25bdf243970a722` |
| `netkvm/netkvm.sys` | `118e6c7cad6f09b406f2b58dc9592ccbe1e803e751e5577b66ac180dbeacaabb` |
| `netkvm/netkvmp.exe` | `6abd66a785e0edd00ce91c09b207d3e67f5567d32cadd44c7d3363a9b1381a37` |
| `viofs/viofs.inf` | `9b646634cf37a6b1cd38fc8d8267e9a82a1120878336e3da035440499f1de023` |
| `viofs/viofs.cat` | `92be34e83b6316927f6607a8b4b34318182e4d4bc4c4926a537bb17e4e6034ec` |
| `viofs/viofs.sys` | `41fdaad7f69f2fd62be0fd150ea67d0668a6159c22d13c4878805e486ff01377` |
| `viofs/virtiofs.exe` | `48310721b46bd58a14c91ecb2b4100bebc9ee3ef1cdf4f2b9157a4a37a6443d7` |

To take a newer release, replace every driver's files together, and the digests here and in `WindowsDriver`.
