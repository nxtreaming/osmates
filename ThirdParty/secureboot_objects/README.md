# Microsoft's Secure Boot objects

The dbx that OSMates writes into a new Windows machine's variable store is the one Microsoft's templates give arm64
firmware, from <https://github.com/microsoft/secureboot_objects>
([ADR-0051](../../docs/adr/0051-firmware-trust-setup-and-tpm-state.md)). `SecureBoot.revokedImages` holds its 26
SHA-256 digests in source, in the file's order.

- Taken from: the `aarch64` images of `PreSignedObjects/DBX/dbx_info_msft_latest.json` at the commit of
  `component.json`'s source (2026-10-06), the file every template under `Templates` names for its dbx,
  `LegacyFirmwareDefaults.toml` among them. As one SHA-256 list owned by Microsoft's GUID it is 1276 bytes, with the
  SHA-256 `component.json` lists as `dbx (aarch64)`, which `FirmwareVariableStoreTests` and
  `SecureBootCertificateTests` check, the same bytes as each template's firmware dbx (`Firmware/DefaultDbx.bin` or
  `Firmware/DBX.bin`) in `edk2-aarch64-secureboot-binaries` of release v1.7.0.
- The first 22 are the list of `PostSignedObjects/SignedByKEK2023/dbx_aarch64.efiauth2`, which Windows applies. The
  last four are marked `isOptional`: boot managers of Windows 10 1507 that PCA 2011 signed.
- License: BSD-2-Clause-Patent, in `License.txt`, the repository's own, unchanged.
- The platform key and the certificates come from the links of Microsoft's PKI that its Secure Boot key guidance
  names, with the digests in `SecureBootCertificate`; the repository holds the same files. `component.json` lists the
  certificates' and the dbx's digests under `carried`, which `SecureBootCertificateTests` compares with the code.

To take a newer dbx, read the `aarch64` images of the newest `dbx_info_msft_latest.json`, check their list against
the firmware dbx of a release built from it, and replace the digests in `SecureBoot.revokedImages`, the commit and the
dbx's digest in `component.json`, and the list's size and digest in `FirmwareVariableStoreTests`.
