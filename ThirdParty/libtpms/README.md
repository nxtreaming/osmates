# libtpms

The TPM 2.0 of the Hypervisor.framework engine, linked statically with OpenSSL's libcrypto into
`CLibTPMS.xcframework` ([ADR-0022](../../docs/adr/0022-hypervisor-tpm.md)). `scripts/build/build-libtpms.sh` downloads the
tag `component.json` names, checks its SHA-256 and builds it.

- Signature: the tag's OpenPGP signature by Stefan Berger, B818 B9CA DF90 89C2 D5CE C66B 75AD 6580 2A0B 4211, was
  checked when the version was taken.
- License: `LICENSE`, the release's own, unchanged: BSD-3-Clause for the library code, and the Trusted Computing
  Group's terms for the TPM 2 code, which SPDX's list does not have, so the expression names them
  `LicenseRef-libtpms-TCG` with the whole file as their text.

To take a newer release, check its signature, then change the version, the URL and the SHA-256 in `component.json`
and replace `LICENSE` and its digest with the release's.
