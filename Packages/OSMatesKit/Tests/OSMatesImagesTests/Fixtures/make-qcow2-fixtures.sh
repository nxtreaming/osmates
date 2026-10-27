#!/bin/sh
# Makes the qcow2 fixtures for QCOW2ReaderTests with QEMU's tools (brew install qemu). The fixtures are committed,
# so the tests need no QEMU. The disk they hold: 2 MiB of zeros, with 4 KiB of 0x41 at 0, 8 KiB where byte i is
# (i * 7 + 3) mod 256 at 1 MiB + 512, and 4 KiB of 0x5A at the end. extended-l2 adds 4 KiB of 0x33 at 1536 KiB in
# subclusters; snapshot keeps the disk in a snapshot and adds 4 KiB of 0x44 at 64 KiB; resized is v3-4k-compressed
# grown to 4 MiB, which moves its L1 table to the file's end. Encryption and the corrupt bit are header fields the
# tests set in a copy.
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
qemu-img convert -f raw -O qcow2 -o compat=1.1,cluster_size=16384,extended_l2=on disk.raw extended-l2.qcow2
qemu-io -c "write -P 0x33 1536k 4k" extended-l2.qcow2 > /dev/null
qemu-img convert -f raw -O qcow2 -o compat=1.1,cluster_size=65536,compression_type=zstd -c disk.raw zstd.qcow2
qemu-img create -q -f qcow2 -o cluster_size=4096,data_file=external-data.raw,data_file_raw=on external-data.qcow2 2M
rm external-data.raw
qemu-img convert -f raw -O qcow2 -o compat=1.1,cluster_size=4096 disk.raw snapshot.qcow2
qemu-img snapshot -c before snapshot.qcow2
qemu-io -c "write -P 0x44 64k 4k" snapshot.qcow2 > /dev/null
qemu-img convert -f raw -O qcow2 -o compat=1.1,cluster_size=4096 -c disk.raw v3-4k-compressed.qcow2
cp v3-4k-compressed.qcow2 resized.qcow2
qemu-img resize -q resized.qcow2 4M
rm disk.raw
