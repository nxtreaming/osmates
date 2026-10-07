# Spike S6 probes

Scripts that installed and drove Windows 11 on QEMU with HVF for [spike S6](../../2026-10-07-s6-windows-on-qemu-hvf.md).
QEMU and swtpm are spike tools, not part of OSMates. These are evidence, not product code.

| File | Purpose |
|---|---|
| `run-windows.sh` | Starts swtpm and QEMU headless with a QMP socket. `install` also attaches the ISO and the answer file |
| `autounattend.xml` | Answer file with documented settings only: disk layout, Windows 11 Pro with its KMS client setup key, a local administrator `osmates` |
| `qmp.py` | Screenshots, keys, typing and absolute clicks over QMP, through the machine's USB keyboard and tablet |
| `ocr.swift` | Prints the text Vision finds in a screenshot, with its position |

## Running it again

1. Install the tools: `brew install qemu swtpm` (QEMU 11.1.2 and swtpm 0.10.2 were used).
2. Fetch `qemu-efi-aarch64_2024.08-4_all.deb` from snapshot.debian.org, check its SHA-1
   (`612ecd786681a81570fffd5fdc53d15984520116`), and copy `usr/share/AAVMF/AAVMF_CODE.ms.fd` and
   `AAVMF_VARS.ms.fd` to `code-secure.fd` and `vars.fd` in a work directory. Newer edk2 builds stall under HVF,
   and QEMU's bundled firmware has no Secure Boot.
3. In the work directory:

   ```sh
   mkdir -p tpm unattend && cp autounattend.xml unattend/
   hdiutil makehybrid -iso -joliet -default-volume-name UNATTEND -o unattend.iso unattend
   qemu-img create -f qcow2 disk.qcow2 64G
   ```

4. Start Setup, and press Return a few times in the first seconds for "Press any key to boot from CD":

   ```sh
   WINDOWS_ISO=<Windows 11 Arm64 ISO> run-windows.sh <work dir> install
   python3 qmp.py <work dir>/qmp.sock keys ret ret ret ret
   ```

   Do not send keys during Setup's restarts after that, or the machine boots the ISO again.
5. Watch with `python3 qmp.py <work dir>/qmp.sock screenshot shot.png` and `ocr shot.png`
   (build it with `swiftc -O -o ocr ocr.swift`). The install takes about half an hour.
6. Later boots need no `install`: `run-windows.sh <work dir>`. The password is `osmates-s6`.

`NO_TPM=1` leaves the TPM out. The TPM uses `ppi=off`, because HVF refuses the PPI region's address.

## Removing the tools

`brew uninstall qemu swtpm`, then `brew autoremove` for their dependencies. Installing swtpm linked `openssl@4`
in place of `openssl@3`; `brew unlink openssl@4 && brew link openssl@3` restores the previous `openssl` command.
