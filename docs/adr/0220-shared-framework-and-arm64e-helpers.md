---
status: accepted
date: 2026-12-03
---

# ADR-0220: The modules the helpers share with another program are one framework the app embeds, and the helpers ship arm64e alone

## Context

- In 0.1.0 the app, OSMatesWorker, osmatesd, osmates and osmates-remoted each link their own static copy of
  OSMatesKit's modules: 36 to 45 MB of text each, 327.3 MB of the 367.9 MB bundle. osmatesd, osmates and
  osmates-remoted also ship `arm64` beside `arm64e`, a slice macOS 27 never runs
  ([ADR-0181](0181-enhanced-security-for-mac-programs.md)).
- Apple's "Placing content in a bundle" puts frameworks in `Contents/Frameworks` and helper tools and apps in
  `Contents/Helpers`. "Creating distribution-signed code for macOS" shows an app that shares code with its nested code
  through one embedded framework.
- Swift Build links a package target's dependencies statically into whatever links it. A static package target that
  ends up in two images of one process is a diamond: Swift Build stops ("is linked as a static library by A and B")
  or builds the target dynamic. Only a dependency on another package's `.dynamic` product is a dynamic link
  (SwiftPM's `PackagePIFProjectBuilder+Products.swift`, Swift Build's `ProductPlan.swift`). One package with a dynamic
  product would give the worker its static `OSMatesHypervisor` with Domain in it and the product's Domain beside it.
- PackageDescription leaves a product's type to the client when it is unset, and Xcode then links it statically. In
  Xcode, a `.dynamic` product is a versioned macOS framework with the install name
  `@rpath/<name>.framework/Versions/A/<name>`. Swift Build embeds a package framework into an app target only when
  the target reaches it through another product without linking it itself
  (`SwiftPackageCopyFilesTaskProducer.swift`).
- Xcode builds every package for one set of architectures. With `iOSPackagesShouldBuildARM64e` (ADR-0181), its package
  settings list `arm64`, `arm64e` and `arm64e.x1`, checked pointer arithmetic, for macOS. The app's and the worker's own
  package modules must be `arm64`, as Sparkle and the worker's libraries are. A setting on `xcodebuild`'s command line
  is the only one that reaches a package's targets; the project's settings do not.
- `arm64e.x1` is checked pointer arithmetic, which a program takes with the entitlement
  `checked-allocations.enforce-checked-pointer-arithmetic-overflow`, from macOS 27 on Macs with an M6 or later
  (Apple's "Preparing your app to work with pointer authentication"). No program of OSMates takes it, so none is built
  for that slice. On this M4 Pro an `arm64e` helper maps a universal framework's `arm64e` slice (measured with `vmmap`
  on macOS 27.0.1).
- dyld finds `@rpath` libraries through the loading executable's `LC_RPATH` entries, with `@executable_path` taken
  from the executable's real path, so a symbolic link elsewhere changes nothing. It loads a universal `arm64` and
  `arm64e` framework's `arm64e` slice into `arm64` and `arm64e` processes alike; an `arm64e` process refuses an `arm64`
  library.
- The hardened runtime's library validation loads only Apple's code and code signed with the program's Team ID: an
  ad hoc framework is refused ("mapping process and mapped file (non-platform) have different Team IDs"), a Developer
  ID one loads, in `arm64` and `arm64e` programs with Enhanced Security's entitlements and in a nested app.

## Decision

1. **The package.** `Packages/OSMatesCore` holds every module that a helper (osmatesd, osmates, osmates-remoted) and
   at least one other program link, and that no ADR keeps to fewer programs:

   | Module | Linked before by |
   |---|---|
   | `OSMatesDomain`, `CMuslCrypt`, `OSMatesApplication`, `OSMatesProcess`, `OSMatesPlatform`, `OSMatesContracts`, `OSMatesXPC` | all five |
   | `OSMatesAPI` | app, osmatesd, osmates, osmates-remoted |
   | `OSMatesMCP` | app (through ACP), osmates, osmates-remoted |
   | `OSMatesClients` | app, osmatesd, osmates |
   | `OSMatesStorage` | app, worker, osmatesd |
   | `OSMatesVision` | worker, osmates, osmates-remoted |
   | `OSMatesSSH` | app, osmates |
   | `OSMatesVmnet` | worker, osmatesd |

   Its one product, `OSMatesCore`, has `type: .dynamic`. The other modules stay static modules of
   `Packages/OSMatesKit`, in the programs that link them: Reports in the app
   ([ADR-0126](0126-optional-crash-reports-and-usage-statistics.md)), SwiftNIO in osmates-remoted
   ([ADR-0150](0150-local-mcp-over-authenticated-http.md)), swift-certificates and BoringSSL in osmates-remoted and
   osmatesd ([ADR-0151](0151-mac-pairing-and-remote-machine-control.md),
   [ADR-0160](0160-proxy-credentials.md)), the edition in osmatesd
   ([ADR-0164](0164-free-pro-and-team-editions.md)), and the modules only the app and the worker link, which would
   add an `arm64e` slice nothing runs and make osmates load SwiftUI, AVKit and VideoToolbox. The targets of
   OSMatesKit, OSMatesEdition and the private package and the Xcode targets reach the shared modules through the
   product; imports are unchanged. That product would let any of them import any shared module, so
   `SharedModuleImportsTests` holds each OSMatesKit module to the ones its layer used as a target of the same package,
   and each program, the UI tests and the edition to the ones their targets linked
   ([ADR-0004](0004-layered-architecture.md)). The shared modules' tests stay in OSMatesKit and link the library as the
   programs do.
2. **Embedding.** The app embeds `OSMatesCore.framework` once, in `Contents/Frameworks`, through an Embed Frameworks
   phase that signs it on copy and removes its headers. The worker, osmatesd, osmates and osmates-remoted link it and
   embed nothing. The UI tests' bundle, which runs in a runner app of its own with the hardened runtime, embeds its
   own copy the same way: library validation refuses the linker-signed one in `PackageFrameworks`, and the runner has
   no other. No library evolution: the framework and its programs ship and update together.
3. **rpaths.** Each target's `LD_RUNPATH_SEARCH_PATHS`:

   | Program | In the bundle | rpaths |
   |---|---|---|
   | `OSMates` | `Contents/MacOS/OSMates` | `@executable_path/../Frameworks` |
   | `osmatesd`, `osmates`, `osmates-remoted` | `Contents/Helpers/<tool>` | `@executable_path/../Frameworks` |
   | `OSMatesWorker` | `Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker` | `@executable_path/../Frameworks`, its graphics libraries, then `@executable_path/../../../../Frameworks`, the app's |
   | `osmates-sbom`, a build tool | `$(BUILT_PRODUCTS_DIR)` | `@executable_path/PackageFrameworks`, where a build puts package frameworks, then `@executable_path`, where an archive puts them |

   - A Release build's programs have exactly these. Xcode adds `@loader_path` and
     `$(BUILT_PRODUCTS_DIR)/PackageFrameworks` ahead of them in Debug builds alone (SwiftPM's `addLocalRpaths`,
     `.debugOnly` in Xcode). The copy there is signed by the linker alone, so library validation refuses it in a
     program with the hardened runtime, and dyld goes on to the app's signed copy.
   - `osmates-sbom` never ships and runs in the build against that linker-signed copy, so it is built without the
     hardened runtime, as it carries none of Enhanced Security either (ADR-0181 point 5).
   - No `@loader_path` of ours, no absolute path, no `install_name_tool`, no `DYLD_*` variable. The command line works
     through its links (ADR-0127), and osmatesd under launchd from `Contents/Helpers`, as before. A copy of `osmates`
     outside the bundle no longer starts.
4. **Slices.** osmatesd, osmates and osmates-remoted set `ARCHS = arm64e` in their Release configurations and ship
   that slice alone ([ADR-0181](0181-enhanced-security-for-mac-programs.md) point 3 has which macOS runs it). The app
   and the worker ship `arm64`. The framework ships `arm64` and `arm64e`, and every process loads its `arm64e` slice:
   `make` and the release's archive pass `EXCLUDED_ARCHS=arm64e.x1` to `xcodebuild`, which leaves that slice out of
   every package, and the release check refuses a framework with another set. Debug stays on the active architecture,
   `arm64`.
5. **Signing.** Xcode signs the embedded framework with the app's identity; the export signs it again with Developer
   ID, a secure timestamp and the hardened runtime, as it does Sparkle. It carries no entitlements: they stay on the
   five programs. No program carries `com.apple.security.cs.disable-library-validation` or
   `allow-dyld-environment-variables`.
6. **The release check.** `check_shared_framework` in `scripts/release/release.sh`, after `check_enhanced_security`:
   - one `OSMatesCore.framework` in the bundle, in `Contents/Frameworks`, a versioned framework with `Versions/A`,
     `Current` and its links; its install name, its slices exactly `arm64 arm64e`, no entitlements, and a string with
     the name of each of its Swift modules, which the module's context descriptor carries;
   - each program's slices load the framework by its install name, have exactly point 3's rpaths and load nothing else
     outside `/System` and `/usr/lib` but Sparkle in the app;
   - no program defines one of the framework's modules: it has no string with a module's name and no class of one
     (`dyld_info -objc`), so no module runs as two copies, those without a class, such as `OSMatesContracts`, included.

   `scripts/test/test-release.sh` holds the check's list of modules to OSMatesCore's Swift targets.

   `check_code` already covers the framework's signature, as every executable Mach-O in the bundle. A module in the
   framework is in every process, so `check_reports_reach`, `check_remote_reach`, `check_edition_reach` and
   `check_debug_switches` check that the framework carries none of what they keep out of a program.
   `check_enhanced_security` wants each program's slices exactly (ADR-0181 point 4).
7. **Builds outside Xcode.** `swift build` and `swift test` link the product as `libOSMatesCore.dylib`. `make
   integration`'s state probe and `AppSignatureTests`' probe carry it beside them, where their `@loader_path` rpath
   finds it. `swift test` hands its linker flags to every link, the library's too, so `make fuzz` links libFuzzer as
   a dynamic library that the test bundle and the library share, and its coverage counts the shared modules' code;
   amends [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md) point 4.
8. **Crash reports.** `ReportImage.ownNames` names `OSMatesCore`, whose frames keep their image and symbols as the
   programs' do (ADR-0126 point 4). A release's dSYMs include the framework's.

## Consequences

- Sizes, on Developer ID archives of the official app at main's `8303b6d9` and with this change on it, exported as a
  release exports them, the disk image from `make dmg`:

  | | Before | After |
  |---|---|---|
  | `OSMates.app` | 368.0 MB | 175.2 MB |
  | Disk image | 141.4 MB | 66.7 MB |
  | `OSMates` | 44.1 MB, `arm64` | 14.0 MB, `arm64` |
  | `OSMatesWorker` | 49.9 MB, `arm64` | 22.2 MB, `arm64` |
  | `osmatesd` | 80.1 MB, `arm64` `arm64e` | 8.6 MB, `arm64e` |
  | `osmates` | 72.0 MB, `arm64` `arm64e` | 3.6 MB, `arm64e` |
  | `osmates-remoted` | 81.4 MB, `arm64` `arm64e` | 9.0 MB, `arm64e` |
  | `OSMatesCore.framework` | | 77.3 MB: `arm64` 35.4, `arm64e` 42.0 |

- Each program loads one more image and binds to it at launch: `osmates --version` runs about 93 million more
  instructions (459 against 366 million) and about 5 ms more, `osmates status` the same 93 million and about 5 ms more
  (medians of 50 runs, 29.8 against 24.5 ms and 70.7 against 65.9 ms). The framework's text is shared in memory by
  every running program.
- Sparkle replaces the whole bundle: a running osmatesd or worker keeps the framework it mapped, and the next launch
  gets the new executable and framework together. The first delta after this change adds the framework whole and
  rewrites the five programs: 24.2 MB from 0.1.0 to this change. Later ones diff one framework where they diffed five
  programs: 3.0 MB between two builds that change one string of a shared module and the version. Both applied to a
  copy of the old app give the new one, which `codesign --verify --deep --strict` accepts. A program started in the
  instant of the swap can find the new bundle's framework and stop in dyld, as the app and Sparkle can today; running
  it again works.
- The framework's `arm64` slice, 35.4 MB, is loaded by no process until the app and the worker are `arm64e` (ADR-0181
  point 5).
- A module moves into the framework when a helper and another program come to link it, and out when they stop.
- The engine's revision changed once, as it counts the paths of the Domain files it reads (ADR-0093 point 12). A macOS
  base made before this change is stale once too: its manifest keys the set-up's code by path, and five of those files
  moved into OSMatesCore, so the next macOS integration run asks for `make macos-base`.

## Alternatives

- **One package with a dynamic product.** Swift Build links a target twice or splits it into per-module libraries
  when a static target of the package reaches the product's modules.
- **Every module in the framework.** The app's and the worker's own modules would carry an `arm64e` slice no process
  runs, and osmates would load SwiftUI, AVKit and VideoToolbox at every command.
- **A framework per module.** Thirteen images to load, sign and check where one does.
- **`@loader_path` or rewriting install names after the build.** A program's own rpaths say where it finds the
  framework; rewriting after signing breaks the signature.
- **Keeping the `arm64` slice of the helpers.** 115 MB that no supported macOS runs.
- **Library evolution.** For a framework that ships apart from its clients; it costs size and speed here.
