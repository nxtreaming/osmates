#!/usr/bin/env bash
set -euo pipefail

# Builds the Linux test guest that IntegrationTests boot: an ARM64 kernel image and an initramfs whose /init
# brings up the network with DHCP, prints its address on the console and answers TCP connections on port
# 8080 (see scripts/test-guest/init).
#
# Everything comes from official Alpine Linux release files, verified against their published SHA-256
# checksums. Output: .cache/guest-images/test-guest/{Image,initramfs.cpio.gz}
#
# Usage: make-test-guest.sh

ALPINE_VERSION="3.24.2"
ALPINE_BRANCH="v${ALPINE_VERSION%.*}"
ALPINE_URL="https://dl-cdn.alpinelinux.org/alpine/$ALPINE_BRANCH/releases/aarch64"
NETBOOT="alpine-netboot-$ALPINE_VERSION-aarch64.tar.gz"
ROOTFS="alpine-minirootfs-$ALPINE_VERSION-aarch64.tar.gz"
# Kernel modules the guest needs for DHCP over a virtio network device, in load order.
MODULES=(af_packet failover net_failover virtio_net)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOWNLOADS="$REPO_ROOT/.cache/guest-images/alpine-$ALPINE_VERSION"
OUTPUT="$REPO_ROOT/.cache/guest-images/test-guest"

download() {
    local file="$1"
    if [ ! -f "$DOWNLOADS/$file" ]; then
        curl --fail --silent --show-error --location --output "$DOWNLOADS/$file" "$ALPINE_URL/$file"
    fi
    curl --fail --silent --show-error --location --output "$DOWNLOADS/$file.sha256" "$ALPINE_URL/$file.sha256"
    (cd "$DOWNLOADS" && shasum -a 256 --check --quiet "$file.sha256")
}

read_le32() {
    od -An -tu4 -j "$2" -N 4 "$1" | tr -d ' '
}

# Alpine ships the kernel as an EFI zboot image: a PE stub whose header records the offset, size and
# compression of the real kernel. Virtualization.framework boots the uncompressed ARM64 Image inside it.
extract_kernel() {
    local zboot="$1" image="$2"
    [ "$(dd if="$zboot" bs=1 skip=4 count=4 2> /dev/null)" = "zimg" ] || { echo "ERROR: $zboot is not an EFI zboot image" >&2; exit 1; }
    [ "$(dd if="$zboot" bs=1 skip=24 count=4 2> /dev/null)" = "gzip" ] || { echo "ERROR: $zboot is not gzip-compressed" >&2; exit 1; }
    local offset size
    offset=$(read_le32 "$zboot" 8)
    size=$(read_le32 "$zboot" 12)
    tail -c +"$((offset + 1))" "$zboot" | head -c "$size" | gzip -dc > "$image"
    # An ARM64 Image carries the magic "ARM\x64" at offset 56.
    [ "$(dd if="$image" bs=1 skip=56 count=3 2> /dev/null)" = "ARM" ] || { echo "ERROR: extracted kernel is not an ARM64 Image" >&2; exit 1; }
}

mkdir -p "$DOWNLOADS"
download "$NETBOOT"
download "$ROOTFS"

rm -rf "$OUTPUT"
mkdir -p "$OUTPUT/build/netboot" "$OUTPUT/build/initramfs-virt" "$OUTPUT/build/root"
build="$OUTPUT/build"

tar -xzf "$DOWNLOADS/$NETBOOT" -C "$build/netboot" boot/vmlinuz-virt boot/initramfs-virt
extract_kernel "$build/netboot/boot/vmlinuz-virt" "$OUTPUT/Image"

(cd "$build/initramfs-virt" && gzip -dc "$build/netboot/boot/initramfs-virt" | cpio -idm --quiet)
tar -xzf "$DOWNLOADS/$ROOTFS" -C "$build/root"
mkdir -p "$build/root/lib/osmates-modules"
for module in "${MODULES[@]}"; do
    path=$(find "$build/initramfs-virt/lib/modules" -name "$module.ko" | head -n 1)
    [ -n "$path" ] || { echo "ERROR: module $module not found in initramfs-virt" >&2; exit 1; }
    cp "$path" "$build/root/lib/osmates-modules/"
    echo "$module" >> "$build/root/lib/osmates-modules/load-order"
done
install -m 0755 "$REPO_ROOT/scripts/test-guest/init" "$build/root/init"

(cd "$build/root" && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9 > "$OUTPUT/initramfs.cpio.gz")
rm -rf "$build"

echo "$OUTPUT/Image"
echo "$OUTPUT/initramfs.cpio.gz"
