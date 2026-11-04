# BoringSSL

The copy of BoringSSL swift-crypto vendors as `CCryptoBoringSSL`, which `_CryptoExtras` builds and so swift-certificates'
`X509` takes into `osmates-remoted`; nothing else of OSMates links it
([ADR-0151](../../docs/adr/0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md)).
Its version is the swift-crypto pin in the project's `Package.resolved`; `component.json` names the BoringSSL commit
that swift-crypto's `Sources/CCryptoBoringSSL/hash.txt` gives.

- License: Apache-2.0, in `LICENSE.txt`, BoringSSL's `LICENSE` at that commit; its fiat-crypto files are Apache-2.0
  too, in `LICENSE-fiat.txt`, `third_party/fiat/LICENSE` at that commit. Both unchanged.

When swift-crypto's version changes, read `hash.txt` again; when it names another commit, fetch both files at that
commit from boringssl.googlesource.com, replace them and their digests if they changed, and update the commit in
`component.json`.
