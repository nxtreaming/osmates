# EDK2

The UEFI firmware of the Hypervisor.framework engine. OSMates does not carry it: on first use it downloads Debian
trixie's current `qemu-efi-aarch64` from Debian's signed archive ([ADR-0018](../../docs/adr/0018-hypervisor-engine.md)),
so no version is pinned and the window calls it Debian's current build.

- License: `copyright`, Debian's copyright file of `edk2` 2025.02-8+deb13u1, the trixie build when it was taken,
  unchanged, from <https://metadata.ftp-master.debian.org/changelogs//main/e/edk2/edk2_2025.02-8+deb13u1_copyright>.
  Most of EDK2 is BSD-2-Clause-Patent; the file lists the other licenses of some files, so the expression is
  `LicenseRef-edk2-debian` with the whole file as its text.

When trixie's build changes, replace `copyright` and its digest with that version's file.
