# ADR-0038: Xcode runs the package's unit tests through a test plan

- Status: accepted. Amends [ADR-0006](0006-project-structure-and-tooling.md): project file, automation, tests and CI.
  Points 2, 4, 5 and 7 are amended by [ADR-0047](0047-library-window-and-machine-creator.md): a second plan,
  `UITests.xctestplan`, has the app's UI tests, which `make uitest` runs; testing with it builds the app; CI builds
  both plans.
- Date: 2026-10-09
- Evidence: `make build-tests`; `GetTestList` and `RunAllTests` on the `OSMates` scheme (445 tests in 11 targets, as
  `make test`); `xcodebuild -list` lists `OSMates` alone

## Context

Product > Test, `xcodebuild test` and the `GetTestList`, `RunSomeTests` and `RunAllTests` tools of Xcode's MCP server
run a scheme's test plan: the active one in Xcode, the default one in `xcodebuild`. The `OSMates` scheme had neither a
plan nor test targets, so they found no tests. The schemes Xcode created for the package's products had none either,
and one of them was often the active scheme.

The project referenced `Packages/OSMatesKit` as a package on a local path (`XCLocalSwiftPackageReference`). Xcode 27.1
builds such a package's products but does not load its test targets: a scheme or plan that names one is "not
configured for testing" (observed; Apple does not document it). Apple makes the local package of an app's own code
part of the project, in a `Packages` group of the project navigator
([Organizing your code with local packages](https://developer.apple.com/documentation/xcode/organizing-your-code-with-local-packages),
[Managing files and folders in your Xcode project](https://developer.apple.com/documentation/xcode/managing-files-and-folders-in-your-xcode-project#Add-existing-files-and-folders-to-a-project)).
As a folder of the project, the package gives Xcode its test targets, in `container:Packages/OSMatesKit`.

In Xcode 27.1 a plan target without `parallelizable` runs as `swift test` 6.4 does: one bundle per target, the bundles
one after another, and the tests of each in parallel, Swift Testing's documented default (observed). `true` also runs
the bundles at once in several processes, and `false` runs Swift Testing tests one at a time. A plan without
`codeCoverage` gathers coverage and instruments every package target (observed). `swift test` does neither.

Building the app runs the guest agent's build phase every time: three Cargo builds, signing and a package. No unit test
needs the app. The integration tests do: they need a signed app at `OSMATES_APP`, the Linux test guest that only
`scripts/make-test-guest.sh` builds, and real VMs.

## Decision

1. **The package is part of the project.** `Packages/OSMatesKit` is a folder in the project's `Packages` group, and
   the `XCLocalSwiftPackageReference` goes. Targets link the package's products by name, as before.
2. **One test plan.** `UnitTests.xctestplan`, at the root and in the project, is the `OSMates` scheme's default and
   only plan. It lists every test target of the package but `OSMatesIntegrationTests`.
3. **The plan picks targets and nothing else.** No target is disabled, no test is skipped or selected, and
   `parallelizable` stays unset. Code Coverage is off. A test is skipped or serialized in code, with a trait, so Xcode
   and `make test` run the same tests the same way.
4. **Testing does not build the app.** The app's entry in the scheme's build action has Test off.
5. **Integration and contract tests stay with Make.** From the plan they would need the app built and signed on every
   test build, against point 4, and a test guest that only `make` builds.
6. **`OSMates` is the only scheme.** Autocreate Schemes is off in Manage Schemes, and the project's shared
   `WorkspaceSettings.xcsettings` carries it. The test tools find the plan without a scheme switch.
7. **CI builds the plan.** `make build-tests` runs `xcodebuild build-for-testing` on the `OSMates` scheme. It fails
   when the project or the scheme no longer gives Xcode the test targets.
8. **Make stays the reference.** `make test` still runs `swift test` and `cargo test`; the plan runs the Swift half.

Not chosen:

- A committed workspace that lists the package folder: a second file to open, and the project alone would still have
  no tests.
- A separate test scheme: Product > Test on `OSMates` would still find nothing.
- Test targets in the scheme itself: they work, but Xcode offers to convert such schemes to test plans.
- A script or test that reads the plan and compares it with `Package.swift`: a check of our own over Xcode's file.

## Consequences

- Product > Test, `xcodebuild test -scheme OSMates` and the MCP test tools run the 445 Swift tests that `make test`
  runs, in under a minute. They build neither the app nor the guest agent, need no Rust and gather no coverage.
- Coverage, if it is ever wanted, is turned on deliberately, with a list of targets.
- Like `make test`, Xcode needs `CLibTPMS.xcframework`. On a fresh clone, run `make libtpms` before testing in Xcode,
  and again after `scripts/build-libtpms.sh` changes.
- The package's sources and tests show in the project navigator.
- Nothing checks that the plan lists every test target. A new one goes into the plan, in Xcode, in the same change;
  until then only `make test` runs it.
- The automatic schemes of `OSMatesCLI`, `OSMatesDaemon`, `OSMatesWorker` and the package's products go. `OSMates`
  builds all of them; running a helper alone from Xcode needs a scheme of one's own. The integration tests build and
  run through `make integration` and `make contract` (point 5).
- CI takes about 20 seconds more.
- The guest agent's tests do not run in Xcode.
- The move to `project.xcproj` (ADR-0006) has to keep the package folder and the plan.
