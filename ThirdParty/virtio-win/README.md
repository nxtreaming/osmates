# virtio-win

The virtio GPU's display driver for Windows 11 on Arm, from the virtio-win project's release 0.1.302, unchanged.
OSMates puts it on a Windows machine's answer disc, and Setup installs it (ADR-0030).

- Source: <https://github.com/virtio-win/kvm-guest-drivers-windows>, `viogpu/viogpudo`
- Taken from: `viogpudo/w11/ARM64/` in
  <https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso>
  (SHA-256 `303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d`)
- License: BSD 3-Clause, in `LICENSE` (the image's `virtio-win_license.txt`)
- Signature: the catalog is signed by Microsoft Windows Hardware Compatibility Publisher, which Windows checks when
  it installs the driver

| File | SHA-256 |
| --- | --- |
| `viogpudo/viogpudo.inf` | `849cfefa9364b4a3e80dd44ce898e3b4766af5c4a475ea0a95ddb4c9f1cb2e4b` |
| `viogpudo/viogpudo.cat` | `15a9b4664470602ab20efe1d665dc98d5fe0337e32038bc51369ecc0ca4826d2` |
| `viogpudo/viogpudo.sys` | `78bf0afc614a19c365a050e96e0d0274def2ac860e842cc0964795bf431a14b7` |

To take a newer release, replace the three files and the digests here and in `WindowsDisplayDriver`.
