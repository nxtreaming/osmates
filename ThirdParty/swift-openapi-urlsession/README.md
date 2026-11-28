# Swift OpenAPI URLSession Transport

The transport that sends the official app's generated `/v2` client through `URLSession`, for the account client
([ADR-0212](../../docs/adr/0212-account-sign-in-and-entitlements.md)). Only `osmatesd` of the official app links it,
through the private package `Packages/OSMatesEdition/Pro`, whose manifest names it. With `officialAppOnly`, the SBOM
and Help > Acknowledgments of a build without that package leave it out. It brings in swift-collections'
`DequeModule`. The build reads its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`.

When the package's version changes in the project, compare both files and replace them and their digests if they
changed.
