# Swift Crypto

`Crypto` and `_CryptoExtras`, which swift-certificates' `X509` takes in, linked by `osmates-remoted` alone
([ADR-0151](../../docs/adr/0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md)).
On macOS `Crypto` calls CryptoKit; `_CryptoExtras` builds the BoringSSL the package vendors, which is a component of its
own in `../boringssl`. The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`.

When the package's version changes in the project, compare both files and replace them and their digests if they
changed, and update `../boringssl` to the commit `Sources/CCryptoBoringSSL/hash.txt` names.
