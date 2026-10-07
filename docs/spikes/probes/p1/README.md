# Probe P1: a vendor cloud image under UEFI

The probe that de-risked phase 1's Linux machines ([ADR-0014](../../../adr/0014-machine-bundles.md),
[ADR-0015](../../../adr/0015-linux-machines-from-cloud-images.md)). It is evidence, not product code; the product's
check is `IntegrationTests.CloudImages`.

| File | Use |
|---|---|
| `efi-cloud-image.swift` | `<disk.img> <seed.iso> <work dir> [seconds]`: boots a RAW cloud image with `VZEFIBootLoader`, a kept machine identifier and EFI variable store, NAT and a virtio console, and prints the console lines that start with `OSMATES-PROBE` |
| `user-data` | the seed's user data: it reports the guest's host name, addresses, root file system, DNS and cloud-init data source on the console |
| `ent.plist` | the virtualization entitlement for ad hoc signing |

To run it with Debian 13:

```sh
curl -fLO https://cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-arm64.tar.xz
curl -fLO https://cloud.debian.org/images/cloud/trixie/latest/SHA512SUMS
grep " debian-13-genericcloud-arm64.tar.xz$" SHA512SUMS | shasum -a 512 -c -
tar -xJf debian-13-genericcloud-arm64.tar.xz            # disk.raw
cp -c disk.raw disk.img && truncate -s 16g disk.img
mkdir seed && cp user-data seed/ && printf 'instance-id: probe-1\nlocal-hostname: osmates-probe\n' > seed/meta-data
hdiutil makehybrid -iso -joliet -default-volume-name cidata -o seed.iso seed
swiftc -O -o probe efi-cloud-image.swift && codesign --force --sign - --entitlements ent.plist probe
./probe disk.img seed.iso .
```

Results on macOS 27.0 with an M4 Pro: cloud-init found the seed (`datasource nocloud`), grew the root file system to
16 GB, and the guest was ready 4 seconds after it started. DNS through the NAT gateway failed on a host where
dnsmasq holds port 53 (ADR-0015).
