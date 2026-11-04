# SwiftNIO Transport Services

SwiftNIO's channels on Network.framework, which `osmates-remoted`'s listeners use
([ADR-0150](../../docs/adr/0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md)), a Swift
package only the helper links. The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, the package's own, unchanged.

When the package's version changes in the project, compare its `LICENSE.txt` and replace it and its digest if it
changed.
