# Sparkle

Sparkle, <https://sparkle-project.org>, updates a release of OSMates
([ADR-0083](../../docs/adr/0083-notarized-releases-and-sparkle-updates.md)). The app links the `Sparkle` product of
the Swift package <https://github.com/sparkle-project/Sparkle> at exactly 2.10.1, whose binary framework the app
embeds in `Contents/Frameworks`.

- License: MIT, with the licenses of the code Sparkle carries: bsdiff's and `SUSignatureVerifier.m`'s BSD licenses,
  which ask a binary to reproduce their notice, sais-lite's MIT and the zlib license of orlp's Ed25519. All are in
  `LICENSE`, Sparkle 2.10.1's own, unchanged, which Help > Acknowledgments shows
  ([ADR-0087](../../docs/adr/0087-open-source-notices-and-sbom.md)).

To take a newer Sparkle, change the package's version in the project, run `xcodebuild -resolvePackageDependencies` so
`Package.resolved` pins the new tag, replace `LICENSE` and its digest in `component.json` with the release's, and update
the Sparkle purl in `SBOMBuilderTests`. The build reads the version from `Package.resolved`.
