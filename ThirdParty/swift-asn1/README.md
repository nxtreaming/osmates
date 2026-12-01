# SwiftASN1

The DER encoder and decoder swift-certificates works with, which `osmates-remoted` links for its device certificate
([ADR-0151](../../docs/adr/0151-mac-pairing-and-remote-machine-control.md)) and `osmatesd` for its credential
authority ([ADR-0160](../../docs/adr/0160-proxy-credentials.md)) and a boot loader's Authenticode signatures
([ADR-0167](../../docs/adr/0167-secure-boot-for-signed-linux-loaders.md)); nothing else of OSMates links it.
The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`.

When the package's version changes in the project, compare both files and replace them and their digests if they
changed.
