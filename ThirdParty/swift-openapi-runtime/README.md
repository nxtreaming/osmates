# Swift OpenAPI Generator Runtime

The runtime of the `/v2` client that swift-openapi-generator makes for the official app's account client
([ADR-0212](../../docs/adr/0212-account-sign-in-and-entitlements.md)). Only `osmatesd` of the official app links it,
through the private package `Packages/OSMatesEdition/Pro`, whose manifest names it. With `officialAppOnly`, the SBOM
and Help > Acknowledgments of a build without that package leave it out. The generator itself is a development tool
that no program links, so it is no component. The build reads the runtime's version from the project's
`Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`.

When the package's version changes in the project, compare both files and replace them and their digests if they
changed.
