#!/usr/bin/env bash
set -euo pipefail

# Builds the Linux test guest that the integration tests boot: an ARM64 kernel image and an initramfs whose
# /init brings up the network with DHCP, prints its address on the console, answers TCP connections on port
# 8080, reports input events with evtest, draws a test pattern on the display, and can put a disk and memory
# under load and check the disk afterwards (see scripts/test-guest/init).
#
# Everything comes from official Alpine Linux files. The minirootfs is verified against its published SHA-256
# checksum, and the kernel and evtest packages against the repository index signed with the keys in that
# minirootfs (scripts/fetch-alpine-packages.swift). Output: .cache/guest-images/test-guest/{Image,initramfs.cpio.gz}
#
# Usage: make-test-guest.sh

ALPINE_VERSION="3.24.2"
ALPINE_BRANCH="v${ALPINE_VERSION%.*}"
ALPINE_MIRROR="https://dl-cdn.alpinelinux.org/alpine/$ALPINE_BRANCH"
ROOTFS="alpine-minirootfs-$ALPINE_VERSION-aarch64.tar.gz"
# The kernel package comes first; the others are installed into the root file system.
PACKAGES=(linux-virt evtest e2fsprogs e2fsprogs-libs libblkid libcom_err libeconf libuuid)
# Kernel modules the guest loads, with their dependencies resolved from modules.dep:
# the network for DHCP over virtio, USB input devices with evdev, virtio-gpu for the display, and ext4 on a
# virtio disk.
MODULES=(af_packet virtio_net evdev xhci-pci usbhid hid-generic virtio-gpu virtio_blk ext4)

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DOWNLOADS="$REPO_ROOT/.cache/guest-images/alpine-$ALPINE_VERSION"
OUTPUT="$REPO_ROOT/.cache/guest-images/test-guest"

download_release() {
    local file="$1" url="$ALPINE_MIRROR/releases/aarch64/$1"
    if [ ! -f "$DOWNLOADS/$file" ]; then
        curl --fail --silent --show-error --location --output "$DOWNLOADS/$file" "$url"
    fi
    curl --fail --silent --show-error --location --output "$DOWNLOADS/$file.sha256" "$url.sha256"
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

# Appends a module and, first, everything it depends on to $load_order (paths relative to $module_root).
resolved=" "
load_order=()
add_module() {
    local path="$1" dependency
    case "$resolved" in *" $path "*) return ;; esac
    resolved="$resolved$path "
    for dependency in $(grep "^$path:" "$module_root/modules.dep" | cut -d: -f2-); do
        add_module "$dependency"
    done
    load_order+=("$path")
}

mkdir -p "$DOWNLOADS"
download_release "$ROOTFS"

rm -rf "$OUTPUT"
mkdir -p "$OUTPUT/build/root" "$OUTPUT/build/kernel"
build="$OUTPUT/build"
tar -xzf "$DOWNLOADS/$ROOTFS" -C "$build/root"

packages=()
while IFS= read -r package; do packages+=("$package"); done < <(
    xcrun swift "$REPO_ROOT/scripts/fetch-alpine-packages.swift" \
        --keys "$build/root/etc/apk/keys" --output "$DOWNLOADS" \
        --repository "$ALPINE_MIRROR/main/aarch64" --repository "$ALPINE_MIRROR/community/aarch64" \
        "${PACKAGES[@]}"
)
[ "${#packages[@]}" -eq "${#PACKAGES[@]}" ] || { echo "ERROR: could not fetch ${PACKAGES[*]}" >&2; exit 1; }
kernel_package="${packages[0]}"
for package in "${packages[@]:1}"; do
    tar -xzf "$package" -C "$build/root" --exclude '.*'
done

tar -xzf "$kernel_package" -C "$build/kernel" boot/vmlinuz-virt lib/modules
extract_kernel "$build/kernel/boot/vmlinuz-virt" "$OUTPUT/Image"

module_root=$(find "$build/kernel/lib/modules" -mindepth 1 -maxdepth 1 -type d | head -n 1)
for module in "${MODULES[@]}"; do
    path=$(grep -E "/$module\.ko(\.gz)?:" "$module_root/modules.dep" | cut -d: -f1)
    [ -n "$path" ] || { echo "ERROR: module $module not found in $kernel_package" >&2; exit 1; }
    add_module "$path"
done
mkdir -p "$build/root/lib/osmates-modules"
for path in "${load_order[@]}"; do
    name=$(basename "$path"); name="${name%.gz}"; name="${name%.ko}"
    gzip -dc "$module_root/$path" > "$build/root/lib/osmates-modules/$name.ko"
    echo "$name" >> "$build/root/lib/osmates-modules/load-order"
done
install -m 0755 "$REPO_ROOT/scripts/test-guest/init" "$build/root/init"

(cd "$build/root" && find . | cpio -o -H newc -R 0:0 --quiet | gzip -9 > "$OUTPUT/initramfs.cpio.gz")
rm -rf "$build"

echo "$OUTPUT/Image"
echo "$OUTPUT/initramfs.cpio.gz"
