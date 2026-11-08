# SwiftASN1

The DER encoder swift-certificates writes the device certificate with, which `osmates-remoted` alone links
([ADR-0151](../../docs/adr/0151-mac-pairing-and-remote-machine-control.md)).
The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`.

When the package's version changes in the project, compare both files and replace them and their digests if they
changed.
