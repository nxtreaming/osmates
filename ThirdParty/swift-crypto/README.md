# Swift Crypto

`Crypto` and `_CryptoExtras`, which swift-certificates' `X509` takes in, linked by `osmates-remoted`
([ADR-0151](../../docs/adr/0151-mac-pairing-and-remote-machine-control.md)) and `osmatesd`
([ADR-0160](../../docs/adr/0160-proxy-credentials.md)) alone.
On macOS `Crypto` calls CryptoKit; `_CryptoExtras` builds the BoringSSL the package vendors, which is a component of its
own in `../boringssl`. The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`.

When the package's version changes in the project, compare both files and replace them and their digests if they
changed, and update `../boringssl` to the commit `Sources/CCryptoBoringSSL/hash.txt` names.
