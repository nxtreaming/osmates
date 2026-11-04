# SwiftNIO

The event loops, channels and HTTP/1.1 codec under `osmates-remoted`'s listeners
([ADR-0150](../../docs/adr/0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md)), a Swift
package only the helper links: NIOCore, NIOPosix, NIOHTTP1 with its copy of llhttp, and what they take in. The build
reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`; NIOHTTP1's llhttp is MIT, in
  `LICENSE-llhttp.txt`, the file `Sources/CNIOLLHTTP/LICENSE` of the package, unchanged.

When the package's version changes in the project, compare the three files and replace them and their digests if they
changed, and read `NOTICE.txt` for a component osmates-remoted now links.
