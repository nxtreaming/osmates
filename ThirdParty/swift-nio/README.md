# SwiftNIO

The event loops, channels and HTTP/1.1 codec under `osmates-remoted`'s listeners
([ADR-0150](../../docs/adr/0150-local-mcp-over-authenticated-http.md)), a Swift
package only the helper links: NIOCore, NIOPosix, NIOHTTP1 with its copy of llhttp, NIOWebSocket with its copy of
FreeBSD's `sha1.c`, and what they take in. The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`; NIOHTTP1's llhttp is MIT, in
  `LICENSE-llhttp.txt`, the file `Sources/CNIOLLHTTP/LICENSE` of the package, unchanged; NIOCore's atomics are built
  with uSHET's `cpp_magic.h`, MIT, in `LICENSE-cpp_magic.txt`, lines 1 to 22 of uSHET's `LICENSE` at the commit
  `Sources/CNIOAtomics/src/cpp_magic.h` names, unchanged; NIOWebSocket's sha1.c is
  BSD-3-Clause, in `LICENSE-sha1.txt`, lines 10 to 38 of `Sources/CNIOSHA1/c_nio_sha1.c`, unchanged.

When the package's version changes in the project, compare the five files and replace them and their digests if they
changed, and read `NOTICE.txt` for a component osmates-remoted now links.
