---
status: accepted
date: 2026-12-09
---

# ADR-0247: CI runs the host-side tests on GitHub's macOS 26 runner, from the build on macOS 27

- Amends the amendment of 2026-12-04 to [ADR-0221](0221-current-and-previous-macos.md): part of what only macOS 26
  itself could show is now checked on it.

## Context

- OSMates runs on macOS 26.4 and later, and no Mac on 26 is kept for releases (ADR-0221). Unit tests inject a
  `HostMacOS` of 26.4 and the release checklist runs a Debug `osmatesd` that takes the Mac for one on 26.4, both on
  macOS 27. Neither runs macOS 26's own tools and frameworks.
- 0.2.0 failed to make a Windows 11 machine on macOS 26.6.2 with "it has no UDF volume" (#417). `diskutil image attach
  --mountPoint` on 26 refuses a folder that doesn't exist, which 27 makes, so every test passed on 27. #418 fixed it in
  0.3.0.
- GitHub's `macos-26` arm64 image is macOS 26.7.2 (25G332) with Xcode 26.0.1 to 26.6, 3 cores and 7 GB, free for a
  public repository. None of its Xcodes has the macOS 27 SDK or Swift 6.4, which the package builds with
  ([ADR-0230](0230-releases-built-and-hosted-on-github.md)). A hosted runner starts no virtual machine.
- A probe on that runner on 2026-12-09:
  - `diskutil image attach --mountPoint` on a folder that doesn't exist fails with "Mount point ... doesn't exist" and
    status 64, as on 26.6.2.
  - A test bundle built with Xcode 27.1 doesn't load with Xcode 26.6's Swift Testing. Of the 140 symbols the package's
    bundles take from Testing, 8 are missing there: `__SourceBounds` and the `Test.__function` and `Test.__type` that
    take it.
  - Window names and System Events' accessibility attributes of an app's windows can be read in the runner's session.
- With Xcode 27.1, `swift build --build-tests` makes one `.xctest` bundle per test target, and `swift test` runs each
  with `swiftpm-testing-helper`, which finds Swift Testing's entry point in the bundle and links no Testing of its own.
  Xcode 27.1's Testing.framework runs from macOS 14.

## Decision

1. **A job of its own.** CI's job "macOS 26" runs on `macos-26` for every pull request and push to `main` that runs
   the Unit tests job, and builds nothing.
2. **What runs.** `scripts/test/previous-macos.sh` lists the suites: all of `OSMatesStorageTests`,
   `OSMatesImagesTests` and `OSMatesDomainTests`, and `HostDiscImagesTests`, `DiscCommandLineTests` and
   `LaunchAgentRegistrationTests` of `OSMatesPlatformTests`. They cover disk images through `diskutil` and `hdiutil`,
   ISO, UDF and WIM files, the import readers, seed images and the private mount folder. The guest suites stay on the
   Mac.
3. **From the Unit tests build.** After `make test-build`, the Unit tests job packs those bundles with
   `libOSMatesCore.dylib`, the resource bundles and the helper programs beside them, as the artifact
   `previous-macos-tests`, kept a day. Xcode 27.1's Swift Testing, `Testing.framework` with its `_Testing_` overlays
   and `lib_TestingInterop.dylib`, goes through GitHub's cache, keyed by Xcode's build and the script: it is Xcode's,
   and the cache, unlike an artifact, only the repository's runs read. Xcode 26.6's overlays don't load with it.
4. **How it runs.** The job checks out the same commit at the same path, so `#filePath` and the bundles' resource
   paths hold. Each bundle runs with the runner's `swiftpm-testing-helper`, Xcode 27.1's Swift Testing first on
   `DYLD_FRAMEWORK_PATH` and the runner's XCTest after it, under `with-deadline.sh` for 600 seconds, with its events in
   `.build/test-results/previous-macos-<bundle>.jsonl`. A failed job uploads them as `previous-macos-test-results`.
5. **The Debug app.** The App job's unsigned Debug build goes as the artifact `previous-macos-app`. The job opens it
   with `WelcomeFinished` set and no `osmatesd` registered, waits up to 60 seconds for the window whose accessibility
   identifier is `library`, and fails if it doesn't show or the app quits within 5 seconds after.
6. **#417.** `MountedImageTests.copiesFromTheVolumeMacOSMountsAndDetachesIt` mounts a UDF image with the real
   `diskutil` and copies from it, as a Windows creation does. With #418's fix reverted, it fails in this job and passes
   in the Unit tests job.

## Consequences

- A change that breaks a disk image, ISO, import or mount path on macOS 26 fails its pull request, before a tester on
  26 finds it.
- The runner is 26.7.2, not the floor: what only 26.4 to 26.6 do still slips. The gates by version stay with the
  injected `HostMacOS` and `TestMacOSVersion`.
- Still unverified on 26: Virtualization, Hypervisor, vmnet and Metal, the signed Release build's launch, Gatekeeper and
  `SMAppService`, and the helpers as `arm64e`, as a Debug build is `arm64`.
- The job starts after the App job, the longest before it, and takes a few minutes. The Unit tests and App jobs spend
  about a minute each packing and uploading.
- Each Xcode on the `xcode-27` image makes a new cache key, saved by the first Unit tests job that lacks it. The
  runner's helper has to keep finding the entry point of a newer Swift Testing.
- When macOS 28 ships, the previous macOS is 27: the job moves to that runner, whose Xcode may build the package
  itself.

## Alternatives

- **Build on `macos-26`.** No macOS 27 SDK and no Swift 6.4 there.
- **Xcode 26.6's Swift Testing.** The bundles don't load: 8 symbols missing.
- **Swift Testing from its sources as a package dependency.** Every test target would change for one job.
- **Swift Testing in the artifact.** Xcode's file in a download anyone can take.
- **Every test bundle.** Most of the rest test the package's logic against fakes, which macOS 27 runs the same; the
  Unit tests job runs them.
- **The UI tests.** Their runner is built by Xcode 27.1 and needs Automation Mode; the library window is what the job
  checks.
- **A Mac on 26.** Not kept, and none will be added (ADR-0221).
