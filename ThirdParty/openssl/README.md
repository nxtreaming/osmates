# OpenSSL

OpenSSL's libcrypto, which libtpms needs, linked statically with it into `CLibTPMS.xcframework`, which only the
worker links ([ADR-0022](../../docs/adr/0022-hypervisor-tpm.md)). `scripts/build/build-libtpms.sh` downloads the release
`component.json` names, checks its SHA-256 and builds it.

- Signature: the release's OpenPGP signature by OpenSSL, C46E D3F2 CBEF DA1F DAAD A442 64ED 7B1D CCE7 1CB2, was
  checked when the version was taken.
- License: Apache-2.0, in `LICENSE.txt`, the release's own, unchanged. The release has no NOTICE file.

To take a newer release, check its signature, then change the version, the URL and the SHA-256 in `component.json`
and replace `LICENSE.txt` and its digest with the release's. CI and `make` build `CLibTPMS` again when the manifest
changes.
