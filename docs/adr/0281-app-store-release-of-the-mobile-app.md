---
status: proposed
date: 2026-12-24
---

# ADR-0281: The iPhone and iPad app goes to App Store Connect by hand from GitHub Actions, and a release signs CloudKit

## Context

- The Mac's release starts with a `v*` tag, signs with Developer ID and never touches App Store Connect
  ([ADR-0230](0230-releases-built-and-hosted-on-github.md)). The iPhone and iPad app
  ([ADR-0264](0264-iphone-and-ipad-app-in-this-repository.md)) is in the same project and has no way out of it.
- Its notifications need the container `iCloud.com.osmates.OSMates` in the signature of `osmatesd`, the app and the
  notification extension ([ADR-0273](0273-questions-on-a-persons-devices.md),
  [ADR-0274](0274-questions-and-notifications-on-the-phone.md)). ADR-0260 kept iCloud out of `osmatesd`'s, and the
  release refused a build that claimed it.
- App Review takes a day or more, and a person submits each version. A build number counts once for each version.
- Apple's roles let an App Store Connect key of the Developer role upload a build. Making a distribution certificate, a
  profile, an App ID or a cloud-managed certificate takes App Manager or Admin, and a key's role can't be limited to one
  app.
- CloudKit's tool imports a schema into Development alone. Apple documents one way into Production, Deploy Schema
  Changes in CloudKit Console. A query subscription goes there too, only when a build saved one like it in Development.

## Decision

1. **A workflow of its own, started by hand.** `mobile-release.yml` archives the app unsigned, or signs it and has App
   Store Connect validate it, or uploads it too. A push starts nothing. It ends at App Store Connect: a person picks the
   build, writes what is new and submits it.
2. **`scripts/release/mobile.sh` holds the steps,** which run the same on a Mac. xcodebuild archives and exports,
   altool validates and uploads. The version is `MARKETING_VERSION`, and the build number the workflow's run number.
   Xcode wants the Mac's frameworks to open the project. The app links none of them, so they come from the caches of
   `main`'s CI, and the Mac's release alone builds them from source.
3. **The signing is manual.** The environment `app-store`, which only `main` and `v*` tags reach, has the Apple
   Distribution certificate, a profile for each program and a key of the Developer role. Whoever takes the key can
   upload a build, and can't sign one, make a certificate or change an App ID.
4. **A profile is named by its bundle ID,** `OSMates App Store <bundle ID>`. There are five: the app, its notification
   extension, its widgets, the Apple Watch app and its complications. The archive's setting and the export's options
   follow from the programs in the app, so another one needs its profile, its secret and
   `PROVISIONING_PROFILE_SPECIFIER = $(OSMATES_MOBILE_PROFILE)`, and no change of the script.
5. **`OSMATES_MOBILE_ICLOUD=YES` is this archive's alone.** It signs all five with the app group, which is also the
   keychain group of the sealing key, and the app and the notification extension with the container. Every other build
   leaves it `NO`, claims nothing and needs no profile, since iOS ends an app that asks for a container its profile
   lacks.
6. **`osmatesd` claims CloudKit for that one container in Production, on every release.** Its profile must allow it, and
   `release.sh` refuses a build with another container, service or environment, or without them.
7. **The schema is `Configs/OSMates.ckdb`.** `cloudkit.sh develop` imports it into Development, a person presses Deploy
   Schema Changes, and `cloudkit.sh check` compares Production with the file. The token is a person's and is no secret
   of the repository.
8. **Our own checks hold what Apple can't know:** the container, the app group, the production environments, one version
   and build in every program, a privacy manifest in each, and `arm64_32` beside `arm64` in the Apple Watch programs.
   `Configs/MobileDevice.xcconfig` brings that slice to the packages, which the Mac's workspace setting for `arm64e`
   ([ADR-0181](0181-enhanced-security-for-mac-programs.md)) takes from them. Whether a manifest names every API that
   needs a reason is App Store Connect's validation ([ADR-0270](0270-standard-checks-in-place-of-home-made-ones.md)).
9. **The app declares no encryption that needs documents,** since all of it is the system's: TLS is `URLSession`'s, and
   SwiftNIO SSH uses CryptoKit, which Swift Crypto is on Apple's systems. Apple counts every library the app links, so
   the app links no other cryptography. It writes its one self-signed certificate with swift-asn1 and has Security sign
   it, and `mobile.sh` refuses a program with BoringSSL in it.

## Consequences

- No Mac release can be signed until `osmatesd`'s App ID has the iCloud capability with the container, and its profile
  is made again.
- A release with notifications waits for the schema in Production. Without it the subscription fails, and the app says
  that iCloud can't be reached.
- The profiles and the certificate last a year. The upload stops when one expires.
- The unsigned archive needs no secret, so a fork can run it. The signature, the validation and the upload can only be
  tried with the environment's secrets.
- A library that brings cryptography of its own needs another look at point 9, and a French declaration if it stays.

## Alternatives

- **Automatic signing with cloud-managed certificates.** It needs no certificate or profile in the environment, but a
  key with the Admin role, which can do everything in the account.
- **The Mac's tag releases both.** App Review can refuse or hold the app, and the Mac's release would wait or come out
  without it.
- **Xcode Cloud.** It signs by itself, but builds in an account no pull request sees, beside the CI the repository has.
- **fastlane.** xcodebuild and altool do the four steps it would.
- **swift-certificates for the one certificate.** It links Swift Crypto's BoringSSL, a standard algorithm that isn't the
  system's, for which Apple asks for a French declaration.
- **A workspace of its own without the setting for `arm64e`.** Xcode would build for a device from it too, but it needs a
  second `Package.resolved` that has to match the project's.
- **A home-made scan for APIs that need a reason.** Apple changes the list and checks each upload against it.
