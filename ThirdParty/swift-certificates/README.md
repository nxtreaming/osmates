# swift-certificates

The X.509 library `osmates-remoted` makes its self-signed device certificate with: a P-256 key in the login keychain,
subject `OSMates device` and a random serial, which This Network's listener and its dials present
([ADR-0151](../../docs/adr/0151-mac-pairing-and-remote-machine-control.md)).
`osmatesd` links it too, for its credential authority's certificates and revocation list
([ADR-0160](../../docs/adr/0160-proxy-credentials.md)) and a boot loader's Authenticode signatures
([ADR-0167](../../docs/adr/0167-secure-boot-for-signed-linux-loaders.md)); nothing else of OSMates does. Its `X509`
takes in swift-asn1 and swift-crypto's `Crypto` and `_CryptoExtras`, which builds BoringSSL. The build reads its
version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`; `X509`'s time calculations are derived
  from musl, MIT, in `LICENSE-musl.txt`, lines 25 to 44 of `Sources/X509/X509BaseTypes/TimeCalculations.swift`,
  unchanged.

When the package's version changes in the project, compare the three files and replace them and their digests if they
changed, and check that `X509` still takes in `_CryptoExtras`: BoringSSL is a component only while it does.
