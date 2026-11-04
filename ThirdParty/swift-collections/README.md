# Swift Collections

Data structures SwiftNIO takes in, linked only into `osmates-remoted`
([ADR-0150](../../docs/adr/0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md)). The build
reads its version from the project's `Package.resolved`.

- License: Apache-2.0 with the Swift runtime library exception, in `LICENSE.txt`, the package's own, unchanged.

When the package's version changes in the project, compare its `LICENSE.txt` and replace it and its digest if it
changed.
