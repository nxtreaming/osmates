#!/bin/sh
# Makes the qcow2 fixtures for QCOW2ReaderTests with QEMU's tools (brew install qemu). The fixtures are committed,
# so the tests need no QEMU. The disk they hold: 2 MiB of zeros, with 4 KiB of 0x41 at 0, 8 KiB where byte i is
# (i * 7 + 3) mod 256 at 1 MiB + 512, and 4 KiB of 0x5A at the end.
set -eu
cd "$(dirname "$0")"
python3 - <<'PY'
disk = bytearray(2 << 20)
disk[0:4096] = b"A" * 4096
start = (1 << 20) + 512
disk[start:start + 8192] = bytes((i * 7 + 3) % 256 for i in range(8192))
disk[-4096:] = b"Z" * 4096
open("disk.raw", "wb").write(disk)
PY
rm -f *.qcow2
qemu-img convert -f raw -O qcow2 -o compat=1.1,cluster_size=65536 -c disk.raw v3-compressed.qcow2
qemu-img convert -f raw -O qcow2 -o compat=0.10,cluster_size=4096 disk.raw v2-4k.qcow2
qemu-img convert -f raw -O qcow2 -o compat=1.1,cluster_size=65536 disk.raw v3-zero.qcow2
qemu-io -c "write -z 0 64k" v3-zero.qcow2 > /dev/null
qemu-img create -q -f qcow2 -b v3-compressed.qcow2 -F qcow2 with-backing-file.qcow2
rm disk.raw
