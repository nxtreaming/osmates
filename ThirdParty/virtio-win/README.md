# virtio-win

Drivers for the virtio devices of OSMates' engine in Windows 11 on Arm, from the virtio-win project's release
0.1.302, unchanged. OSMates puts them on a Windows machine's answer disc, and its first logon installs them with
`pnputil`.

| Folder | Driver | Device | ADR |
| --- | --- | --- | --- |
| `viogpudo` | the display driver | virtio GPU | [ADR-0030](../../docs/adr/0030-virtio-gpu.md) |
| `netkvm` | NetKVM, with `netkvmp.exe`, which its setup file copies | virtio-net | [ADR-0042](../../docs/adr/0042-virtio-net.md) |

- Source: <https://github.com/virtio-win/kvm-guest-drivers-windows>, `viogpu/viogpudo` and `NetKVM`
- Taken from: `viogpudo/w11/ARM64/` and `NetKVM/w11/ARM64/` in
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

To take a newer release, replace every driver's files together, and the digests here and in `WindowsDriver`.
