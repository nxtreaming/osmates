# Sparkle

Sparkle, <https://sparkle-project.org>, updates a release of OSMates
([ADR-0083](../../docs/adr/0083-notarized-releases-and-sparkle-updates.md)). The app links the `Sparkle` product of
the Swift package <https://github.com/sparkle-project/Sparkle> at exactly 2.10.0, whose binary framework the app
embeds in `Contents/Frameworks`.

- License: MIT, with the licenses of the code Sparkle carries: bsdiff's and `SUSignatureVerifier.m`'s BSD licenses,
  which ask a binary to reproduce their notice, sais-lite's MIT and the zlib license of orlp's Ed25519. All are in
  `LICENSE`, Sparkle 2.10.0's own, unchanged, which the app carries as `Contents/Resources/Licenses/Sparkle/LICENSE`.

| File | SHA-256 |
| --- | --- |
| `LICENSE` | `389a4e4e9a32f059775b13a06e25a591445ba229d2838d26dd3e7c0c45127cfe` |

To take a newer Sparkle, change the package's version in the project, and replace `LICENSE` and its digest here with
the release's.
