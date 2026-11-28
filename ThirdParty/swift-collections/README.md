# Swift Collections

Data structures SwiftNIO takes in, linked into `osmates-remoted`
([ADR-0150](../../docs/adr/0150-local-mcp-over-authenticated-http.md)). In the official app, `osmatesd` also links its
`DequeModule` through swift-openapi-urlsession ([ADR-0212](../../docs/adr/0212-account-sign-in-and-entitlements.md)).
The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0 with the Swift runtime library exception, in `LICENSE.txt`, the package's own, unchanged.

When the package's version changes in the project, compare its `LICENSE.txt` and replace it and its digest if it
changed.
