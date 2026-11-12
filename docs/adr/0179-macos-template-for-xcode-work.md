---
status: proposed
date: 2026-11-11
---

# ADR-0179: macos-xcode copies the Mac's Xcode into a macOS machine, sets it up for unattended tests and ends as a template

## Context

- Agents that work on iOS and macOS apps need `xcodebuild test` and Simulator in a machine they can throw away.
  `osmates run` already clones a machine, copies files in and out, runs a program on the signed-in user's desktop with
  `--desktop` and returns its exit status ([ADR-0033](0033-clones-and-runs.md)). A template never changes and its
  clones share its disk through APFS ([ADR-0161](0161-templates-for-new-machines.md)).
- A macOS creation from macOS 27 or later boots once more to make the account with automatic login and install the
  guest agent, then shuts down through the agent ([ADR-0080](0080-macos-creation-installs-guest-agent.md)). A
  change to its set-up code makes the suites' macOS base stale
  ([ADR-0112](0112-macos-tests-use-base-install-clones.md)).
- Xcode is downloaded from the App Store or from developer.apple.com, both behind an Apple Account. A guest that signs
  in to one gets a device of its own in that account, and a clone of it asks again
  ([ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md)).
- Xcode's license, the Xcode and Apple SDKs Agreement, as Xcode 27.1 ships it (`License.rtf`, EA2002, dated
  2026-06-08):
  - 2.2 A grants a personal, internal use license to "install a reasonable number of copies of the Apple Software on
    Apple-branded computers that are owned or controlled by You", to test and develop software.
  - 2.5: "You may copy only the entire package or piece of the Apple Software and Services in its entirety", unaltered,
    keeping Apple's notices.
  - 2.7 forbids running it on non-Apple hardware, making it "available over a network where they could be run or used
    by multiple computers at the same time", and to "rent, lease, lend, upload to or host on any website or server,
    sell, redistribute, or sublicense" it. The header limits use to "an Apple-branded product running macOS".
  - A macOS guest on Virtualization.framework runs on the Mac that runs it; macOS's own license allows the guests
    ([ADR-0017](0017-macos-machines.md)).
- `xcodebuild -runFirstLaunch` "install[s] additional system components and agree[s] to the license" and needs root
  (`man xcodebuild`); `-checkFirstLaunchStatus` exits 0 once nothing is left. Since Xcode 15 the Simulator's runtimes
  come apart from Xcode: `xcodebuild -downloadPlatform iOS` downloads the one that matches it from Apple, without an
  Apple Account, and `-importPlatform` installs one exported before. Xcode 27.1 takes 3.8 GB of the Mac's disk,
  compressed, and its iOS 27.1 runtime 7.3 GB.
- `DevToolsSecurity -enable` lets the admin group use Apple's debugger and test tools without a password prompt
  (`man DevToolsSecurity`). An agent sandbox already keeps a macOS guest's display and screen saver off with `pmset`
  and the account's `com.apple.screensaver` (`SandboxScreen`).
- [ADR-0164](0164-free-pro-and-team-editions.md) puts making templates in Pro and using one in every edition.

## Decision

1. **The catalog's macos-xcode.** "macOS for Xcode": the macOS template's restore image, defaults of 4 CPUs, 8 GiB and
   96 GiB, at least 8 GiB and 64 GiB, and 53 GiB counted for the installation's room. `vm images` lists it, the
   creator leaves it out, and `osmates vm create <name> --image macos-xcode --password-stdin
   --agree-to-xcode-license [--xcode <app>]` makes it. It installs macOS and runs ADR-0080's set-up unchanged, then
   runs the Xcode boot of point 4, and joins the library as a template (`templateSince`). Its `source` names
   `macos-xcode` and the Xcode it copied (`source.xcode`: path, version, build), which every clone keeps.
2. **The request.** `MachineRequest.xcode` holds the app, `/Applications/Xcode.app` by default, and the person's
   agreement to Xcode's license. Without the agreement it is refused with `xcodeLicenseNotAgreed`, a path that is not
   an absolute `.app` with `xcodeNotAnApp`, `xcode` on another template with `xcodeNotForTemplate`, and an IPSW older
   than macOS 27 with `xcodeNeedsSetUp`: its Setup Assistant makes the account, and nothing would install the agent.
3. **The Mac's Xcode.** The `HostXcode` port reads it; `SystemHostXcode` checks its designated requirement,
   `identifier "com.apple.dt.Xcode" and anchor apple`, without hashing its resources, and reads `version.plist`. No app
   there is `xcodeMissing`, another one `xcodeNotApple`. osmatesd reads it when the creation begins, before anything is
   recorded, and again before the Xcode boot, which copies Xcode as it is then. Nothing runs from it on the Mac.
4. **The Xcode boot.** Phase `xcode`. osmatesd boots the staged machine once more, without a window and without
   provisioning, with the Mac's Xcode as one read-only share without events, `Xcode`
   ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md)), for this boot alone. It waits up to 10 minutes for
   the share's path in the guest and for the account at its desktop, signed in by automatic login, then runs each step
   through the agent as root, in order:
   - Copying Xcode: `ditto --hfsCompression` from the share into `/Applications/Xcode.app.partial`, which takes the
     app's place once whole; an app whose `version.plist` matches the share's is not copied again.
   - Setting up Xcode: `xcode-select --switch`, `xcodebuild -runFirstLaunch`, `xcodebuild -checkFirstLaunchStatus`,
     `DevToolsSecurity -enable`, a check that `sysadminctl -autologin status` names the account, and the agent
     sandbox's screen commands.
   - Downloading the iOS Simulator: `xcodebuild -downloadPlatform iOS` and `xcrun simctl list devices available`, as
     the account in its login session (`launchctl asuser`, `sudo -H -u`).

   The account and paths are the scripts' arguments. Each step has its own limit, at most an hour; one that fails
   fails the creation with its name, its exit and the guest's words. Then osmatesd stops the machine as `vm stop`
   does, which the boot counts as its own end; any other stop fails it with "macOS was stopped before Xcode was set
   up." Its steps are osmatesd's: Resume, and a restarted osmatesd that finds its worker, run the boot again from its
   start, never the installation or the set-up.
5. **No Apple Account.** Nothing signs in to one in the guest: Xcode comes from the Mac, the runtime from Apple's
   download without an account, and Simulator builds sign to run locally.
6. **Its license.** The person agrees in the request, as they agree in Xcode on the Mac; the guest's first launch then
   records it. The copy is the whole app, unaltered, into a machine of the Mac the person controls, within 2.2 A and
   2.5. OSMates never uploads, hosts or hands it on. A later feature that pushes templates or images refuses a machine
   whose `source.xcode` is set, and its export stays the person's own copy, for 2.7.
7. **Editions and agents.** `EditionFeature.templates`, "Making templates": `template make` and a macos-xcode creation
   need it (`add`), and are refused with `editionRequired` before anything is recorded. The app's Make Template is off
   while the edition leaves it out, and the library's context menu leaves it out. A clone, `osmates run` and the
   creator's New Machine from Template use one in every edition. agent-linux stays OSMates' own, in every edition
   ([ADR-0162](0162-template-for-agents.md)); making it a template again after Turn Back into Machine is `template
   make`, which needs the edition, while the next command that needs one makes a new agent-linux in any. An agent's
   creation of macos-xcode is refused with `notPermitted`, as agent-linux's is.
8. **Tests on it.** `osmates run <template> --desktop --copy-in <project>:<guest> --copy-out <bundle>:<local> --
   <xcodebuild test ... -resultBundlePath <bundle>>` runs on a throwaway clone and exits with `xcodebuild`'s status;
   the result bundle comes back where `--copy-out` says. `IntegrationTests.XcodeTemplate` runs the repository's sample,
   an iOS app with a UI test, once to pass and once to fail.

## Consequences

- A template for Xcode work takes one install of macOS, one copy of Xcode and one download of the runtime; each run
  then clones it in seconds.
- Each clone has the template's Xcode and runtime. Updating Xcode means turning the template back into a machine,
  updating it there or making the template again from the Mac's new Xcode.
- The creation needs the network for the runtime, about 8 GB from Apple, and fails with xcodebuild's words without it.
- A Mac without Xcode, or with one not as Apple signed it, cannot make it.
- macOS UI tests, unlike iOS ones, need Accessibility for Xcode's test runner in the guest, which only the person can
  allow; their clones keep what was allowed in the template.
- The steps' paths, xcodebuild's options and `sysadminctl`'s words are Apple's; a change there fails the boot at its
  step, which the guest check shows.
- The macOS set-up's code and the suites' macOS base do not change.

## Alternatives

- Signing in to an Apple Account in the guest to download Xcode: the task forbids it, and every clone would ask again.
- Copying Xcode through the agent's file transfer: tens of thousands of files over vsock, where a read-only share and
  `ditto` keep the bundle whole and are what the guest's own tools copy.
- A disk image of Xcode made on the Mac: another 4 to 12 GB of the Mac's disk and minutes of `hdiutil` before each
  creation, for the same copy.
- The steps in the set-up boot: its 15 minutes, its keyboard steps and the macOS base hang on that code, and a download
  of 8 GB does not fit there.
- Copying the Mac's installed runtime: Apple documents `-downloadPlatform` and `-importPlatform`, not the runtime's
  folders; `-exportPath` on the Mac downloads it again too.
- Running the host's `xcodebuild -license check` instead of asking: it is not in `man xcodebuild`, and it says nothing
  of whether the person agrees to copies in machines.
- `osmates template create macos-xcode`: `vm create --image agent-linux` already makes OSMates' other template, with its
  progress, Resume and Delete.

Tests: `XcodeTemplateTests`, `XcodeCopyScriptTests`, `SystemHostXcodeTests`,
`VirtualMachineSupervisorTests.theXcodeBootSharesXcodeReadOnlyWithoutAWindowOrProvisioning`,
`VirtualMachineSupervisorTests.runsEachStepInOrderThenJoinsTheLibraryAsATemplate`,
`VirtualMachineSupervisorTests.aFailedStepFailsTheCreationWithItsNameAndTheGuestsWords`,
`VirtualMachineSupervisorTests.resumeRunsOnlyTheXcodeBootAgain`,
`VirtualMachineSupervisorTests.aStopOfTheXcodeBootByAnyoneElseFailsIt`,
`VirtualMachineSupervisorTests.waitsForTheAccountToSignInByItself`,
`VirtualMachineSupervisorTests.refusesAMissingXcodeBeforeAnythingIsRecorded`,
`VirtualMachineSupervisorTests.refusesARequestThatDoesNotAgreeToXcodesLicense`,
`VirtualMachineSupervisorTests.makingTemplatesNeedsTheEditionAndCloningOneDoesNot`,
`AgentTemplateTests.theCatalogsAgentLinuxIsASmallDebianThatBecomesATemplate`,
`MachineTemplateTests.listsTheCloudImagesADiskImageMacOSAndWindows`,
`MachineRequestProblemTests.linuxTakesALocaleWhereCloudInitSetsItUp`, `EditionTests.proAddsTheDecidedFeaturesOnly`,
`MachineActionsParityTests.makeTemplateWaitsForTheEdition`, `AccountModelTests`,
`EditionCommandLineTests.accountPrintsTheEditionWhyAndHowABuildGetsAnAccount`,
`RequirementsDocumentTests.listsEveryTemplatesDefaultsAndMinimums`, `IntegrationTests.XcodeTemplate`.
