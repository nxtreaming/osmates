# Spike S8 probes

The vmnet probe and the signature checks of [spike S8](../../2026-10-09-s8-virtio-win-arm64.md). They are
evidence, not product code.

| File | Arguments | Use |
|---|---|---|
| `vmnet-offloads.swift` | `<port>` | Starts a vmnet interface with each mix of the virtio header, checksum offload and TSO keys and prints its parameters. Then, in five of those modes, takes an address by DHCP, sends UDP and TCP to `echo-server.py` and logs each frame it reads: size, checksums and, with the virtio header, the header |
| `echo-server.py` | `<port>` | TCP on `<port>`: sends 200,000 bytes and counts what it gets. UDP echo on `<port>` + 1 |
| `ent.plist` | | The virtualization entitlement for ad hoc signing |
| `pe-signature.py` | `<PE file> <out prefix>` | Writes each signature in a PE file's certificate table to `<out prefix>.N.p7` |
| `catalog-attributes.py` | `<catalog> ...` | Prints a catalog's dashboard submission ID and OS list |

## vmnet

```sh
python3 echo-server.py 47310 &
swiftc -O -o vmnet-offloads vmnet-offloads.swift
codesign --force --sign - --entitlements ent.plist vmnet-offloads
./vmnet-offloads 47310
```

It needs no root. Every mode starts its own interface on one shared-mode network from `vmnet_network_create`.

## Signatures

```sh
curl -fLO https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso
shasum -a 256 virtio-win-0.1.302.iso
mkdir iso && bsdtar -xf virtio-win-0.1.302.iso -C iso

openssl pkcs7 -inform DER -print_certs -text -noout -in iso/NetKVM/w11/ARM64/netkvm.cat \
  | grep -E 'Subject:|Not After|Extended Key Usage' -A1
python3 -I catalog-attributes.py iso/*/w11/ARM64/*.cat

python3 -I pe-signature.py iso/viofs/w11/ARM64/virtiofs.exe virtiofs
openssl pkcs7 -inform DER -print_certs -text -noout -in virtiofs.0.p7 | grep -A1 'Extended Key Usage'
```

WinFsp's driver is `winfsp_a64.sys` in the cabinet `files.cab` inside
`https://github.com/winfsp/winfsp/releases/download/v2.1/winfsp-2.1.25156.msi`. The spike took it out with a
throwaway MSI and cabinet reader, not kept here, then ran `pe-signature.py` on it as above.
