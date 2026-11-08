#!/bin/sh
# Makes the VMDK and qcow2 fixtures of the import's reader tests with qemu-img 11 (brew install qemu), and the
# SHA-256 of each one's RAW as qemu-img converts it back, in checksums.txt (ADR-0117). The fixtures are committed, so
# the tests need no QEMU. The disk: 2 MiB of zeros with 4 KiB of 0x41 at 0, 8 KiB where byte i is (i * 7 + 3) mod 256
# at 1 MiB + 512, and 4 KiB of 0x5A at the end; the delta writes 64 KiB of 0xAB at 512 KiB over the sparse base.
#
# make-import-fixtures.sh [<folder> [<size in MiB>]]: another folder and size make the host cross-check's set, which
# stays out of the repository.
set -eu
folder=${1:-"$(cd "$(dirname "$0")/../.." && pwd)/Packages/OSMatesKit/Tests/OSMatesImagesTests/Fixtures/import"}
size=${2:-2}
version=$(qemu-img --version | sed -n 's/^qemu-img version \([0-9][0-9]*\)\..*/\1/p')
if [ "$version" != "11" ]; then
    echo "make-import-fixtures.sh: qemu-img 11 made the committed fixtures; this is version ${version:-unknown}" >&2
    exit 1
fi
mkdir -p "$folder"
cd "$folder"
rm -f ./*.vmdk ./*.qcow2 checksums.txt
# Written at its offsets only, so a cross-check disk of several GiB stays sparse.
perl -e '
    my $size = $ARGV[0] * 1024 * 1024;
    open(my $out, ">", "disk.raw") or die; binmode $out;
    print $out "A" x 4096;
    seek($out, 1024 * 1024 + 512, 0) or die;
    print $out join("", map { chr(($_ * 7 + 3) % 256) } 0 .. 8191);
    seek($out, $size - 4096, 0) or die;
    print $out "Z" x 4096;
    close $out or die;
' "$size"
qemu-img convert -q -f raw -O vmdk -o subformat=monolithicSparse disk.raw sparse.vmdk
qemu-img convert -q -f raw -O vmdk -o subformat=monolithicFlat disk.raw flat.vmdk
qemu-img convert -q -f raw -O vmdk -o subformat=twoGbMaxExtentSparse disk.raw split.vmdk
qemu-img convert -q -f raw -O vmdk -o subformat=twoGbMaxExtentFlat disk.raw split-flat.vmdk
qemu-img convert -q -f raw -O vmdk -o subformat=streamOptimized disk.raw stream.vmdk
qemu-img create -q -f vmdk -b sparse.vmdk -F vmdk delta.vmdk
qemu-io -c "write -P 0xab 512k 64k" delta.vmdk > /dev/null
qemu-img convert -q -f raw -O qcow2 -c disk.raw compressed.qcow2
for image in sparse.vmdk flat.vmdk split.vmdk split-flat.vmdk stream.vmdk delta.vmdk compressed.qcow2; do
    qemu-img convert -q -O raw "$image" check.raw
    printf '%s %s\n' "$image" "$(shasum -a 256 check.raw | cut -d' ' -f1)" >> checksums.txt
    rm check.raw
done
rm disk.raw
