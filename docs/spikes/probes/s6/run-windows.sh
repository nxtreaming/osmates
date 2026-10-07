#!/bin/bash
# Starts the S6 Windows machine headless: swtpm for TPM 2.0, QEMU with HVF, and a QMP socket for control.
# Usage: WINDOWS_ISO=<Windows 11 Arm64 ISO> run-windows.sh <work dir> [install]
#   install also attaches the ISO and unattend.iso (autounattend.xml). <work dir> holds disk.qcow2, tpm/,
#   code-secure.fd and vars.fd: AAVMF_CODE.ms.fd and AAVMF_VARS.ms.fd from Debian's qemu-efi-aarch64 2024.08-4
#   (newer edk2 builds stall under HVF; see README.md). Set NO_TPM=1 to leave the TPM out.
set -euo pipefail
WORK="$1"
ISO="${WINDOWS_ISO:-}"
tpm=()
if [ "${NO_TPM:-}" != 1 ]; then
    swtpm socket --tpm2 --tpmstate dir="$WORK/tpm" --ctrl type=unixio,path="$WORK/tpm.sock" --log file="$WORK/swtpm.log" &
    sleep 1
    tpm=(-chardev socket,id=chrtpm,path="$WORK/tpm.sock" -tpmdev emulator,id=tpm0,chardev=chrtpm -device tpm-tis-device,tpmdev=tpm0,ppi=off)
fi
media=()
if [ "${2:-}" = install ]; then
    [ -f "$ISO" ] || { echo "Set WINDOWS_ISO to a Windows 11 Arm64 ISO." >&2; exit 64; }
    media=(-device usb-storage,drive=install,bus=xhci.0,removable=on -drive if=none,id=install,media=cdrom,readonly=on,file="$ISO"
           -device usb-storage,drive=unattend,bus=xhci.0,removable=on -drive if=none,id=unattend,media=cdrom,readonly=on,file="$WORK/unattend.iso")
fi
exec qemu-system-aarch64 \
    -machine virt,highmem=on -accel hvf -cpu host -smp 4 -m 8G \
    -drive if=pflash,format=raw,readonly=on,file="$WORK/code-secure.fd" \
    -drive if=pflash,format=raw,file="$WORK/vars.fd" \
    -nic none -device virtio-rng-pci -device ramfb \
    -device qemu-xhci,id=xhci -device usb-kbd,bus=xhci.0 -device usb-tablet,bus=xhci.0 \
    -device nvme,drive=disk0,serial=osmates0 -drive if=none,id=disk0,file="$WORK/disk.qcow2",format=qcow2 \
    ${media[@]+"${media[@]}"} \
    ${tpm[@]+"${tpm[@]}"} \
    -qmp unix:"$WORK/qmp.sock",server,wait=off -display none -monitor none -serial file:"$WORK/serial.log"
