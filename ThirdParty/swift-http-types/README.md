# Swift HTTP Types

The HTTP request, response and field types the official app's account client sends and reads through its generated
`/v2` client ([ADR-0212](../../docs/adr/0212-account-sign-in-and-entitlements.md)). Only `osmatesd` of the official
app links it, through the private package `Packages/OSMatesEdition/Pro`, whose manifest names it. With
`officialAppOnly`, the SBOM and Help > Acknowledgments of a build without that package leave it out. The build reads
its version from the project's `Package.resolved`.

- License: Apache-2.0, in `LICENSE.txt`, with the project's `NOTICE.txt`.

When the package's version changes in the project, compare both files and replace them and their digests if they
changed.
