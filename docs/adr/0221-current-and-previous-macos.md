---
status: accepted
date: 2026-12-03
---

# ADR-0221: Support the current and the previous macOS from 26.4, with macOS 27 features behind availability gates

## Context

- [ADR-0003](0003-macos-27-minimum.md) required macOS 27 and said that too many users left on macOS 26 would bring a
  new ADR. On 2026-11-23, 27 was 31.9% of TelemetryDeck's top macOS versions and about 46% of Homebrew's events
  outside CI. 26.4 and later reached about 91% and 75 to 94%. Every Mac that runs 27 runs 26, so the floor decides
  which installed systems are served, not which hardware. Apple patched 27, 26 and 15 on the same day, 2026-11-09.
- A type-check of every shipped module at a 26.0 target found 99 errors in 20 files, all public API. Four features
  have no macOS 26 equivalent:
  - USB devices of the Mac in a machine: AccessoryAccess and `VZUSBPassthroughDevice`
    ([ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md),
    [ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md));
  - 3D and video decode for Linux on Apple Virtualization: `VZCustomVirtioDevice`
    ([ADR-0157](0157-accelerated-linux-graphics.md), [ADR-0210](0210-video-decode-in-linux-guests.md));
  - Secure Boot for Linux on Apple Virtualization: `VZEFIVariableStore`'s Secure Boot calls
    ([ADR-0167](0167-secure-boot-for-signed-linux-loaders.md));
  - unattended setup of a macOS guest: `VZMacGuestProvisioningOptions`
    ([ADR-0080](0080-macos-creation-installs-guest-agent.md)).
- The rest have an older public API that macOS 27 keeps: App Intents' execution targets, MetricKit's `MetricManager`,
  Foundation Models' context options, AVAudioEngine's unit accessors and realtime-safe nodes, ImageIO's per-call
  allow list, the render synchronizer's receiver, the configuration's `label`, DiskImageKit for a Debug measurement,
  and four Hypervisor calls: the time at WFI, a pending SError and four ID registers.
- Floors inside 26:
  - 26.1: SwiftUI's `visibilityPriority`, which the library's toolbar uses.
  - 26.4: the hardened-process entitlements `platform-restrictions-string` and `enhanced-security-version-string`,
    which Apple's entitlement pages list from macOS 26.4 and Xcode 26.4's release notes (168185600) introduced in place
    of the integer ones ([ADR-0181](0181-enhanced-security-for-mac-programs.md)); and
    `MTLDevice.supportsPlacementSparse`, `API_AVAILABLE(macos(26.4))`, which Windows 3D's tiled resources take
    ([ADR-0193](0193-accelerated-gpu-on-the-engine.md)).
  - 26.6: a macOS 27 guest "should run on a macOS 26.6 host" (Apple, forum thread 830118); installing one fails on
    26.5.1 and earlier once Xcode 27's MobileDevice package is installed (macOS 27 release notes, 179068335).
- AccessoryAccess and DiskImageKit do not exist on 26. `ld` links a framework weakly (`LC_LOAD_WEAK_DYLIB`) when every
  use of it is behind `@available`, measured with a program linked at 26.4.
- A lower macOS can't be tested in a machine: neither Virtualization nor Hypervisor runs inside a macOS guest
  ([ADR-0205](0205-nested-virtualization-at-el2.md), forum thread 827663). Each supported macOS needs a real Mac.
- Third-party `arm64e` programs on 26, which decide whether the helpers launch at all, as
  [ADR-0220](0220-shared-framework-and-arm64e-helpers.md) ships them `arm64e` alone:
  [ADR-0181](0181-enhanced-security-for-mac-programs.md)'s context reads from XNU's and dyld's source that macOS 26
  runs one with pointer authentication. Apple DTS, "Resolving Trusted Execution Problems" (forum thread 706442, revised
  2025-08-06): "macOS 26 beta supports arm64e apps directly. Prior to that, third-party products (except kernel
  extensions) were limited to arm64". Xcode 26's Enhanced Security capability builds an app "with pointer
  authentication enabled" (143278278, and "Enabling enhanced security for your app"), and Xcode 26.4's release notes
  say such apps "no longer crash on OS versions prior to 26.0" (168185600). So macOS 26.4 runs them; it is measured on
  27.0.1 only.

## Decision

1. **The floor is macOS 26.4.** `MACOSX_DEPLOYMENT_TARGET = 26.4` in `Configs/Shared.xcconfig` is the one source:
   both packages and the private package (`platforms: [.macOS("26.4")]`), the xcframeworks `build-virgl.sh` and
   `build-libtpms.sh` make, and `scripts/test/metal-probe`. `LSMinimumSystemVersion` comes from the target, so
   LaunchServices refuses the app on 26.0 to 26.3 with Apple's message. The macOS guest agent and its capture tool stay
   at 27.0: they run in a guest. macOS 26 also runs on Intel Macs, and at a 26.4 target Xcode's standard
   architectures add `x86_64`: `EXCLUDED_ARCHS = x86_64` in the xcconfig keeps the project's targets on Apple silicon,
   and `make`, the release's archive and `sbom.sh` pass `EXCLUDED_ARCHS="x86_64 arm64e.x1"`, as a setting on
   `xcodebuild`'s command line replaces the xcconfig's and is the one that reaches the packages
   ([ADR-0220](0220-shared-framework-and-arm64e-helpers.md)). The Homebrew cask depends on `:tahoe`, as the cask DSL
   names no minor version, and keeps `arch: :arm64`.
2. **The policy is the current macOS and the previous one.** When a new major ships, the floor stays where it is until
   OSMates' own numbers are reviewed each September; raising it is a new ADR, and Sparkle's `minimumSystemVersion`
   keeps an older Mac on its last build. Contributors develop on the current macOS, where every suite runs.
3. **One seam decides each gate.** `MacOSFeature` in `OSMatesDomain` lists what the floor lacks, each case with the
   version it needs and, for the four visible features, the words a person reads. `HostMacOS` is the Mac's version
   with `has(_:)`.
   - osmatesd makes it once from `ProcessInfo` (`SystemHostFacts.macOS`) and hands it on: to the app, the command line
     and MCP in `HostCapacity.macOS` and `ResourceLimits.macOS`, to each worker in `MachineAssignment.macOS`, and to an
     engine in `makeMachine(for:sharedNetwork:networkPath:discs:macOS:)`.
   - A Debug osmatesd reads the default `TestMacOSVersion`, which lowers the version and never raises it past the
     Mac's own, so that a suite runs the older paths on a Mac on the current macOS. `make release` stops when osmatesd
     reads it, as it does for `TestEdition`.
   - A gate reads `host.has(feature)` together with `#available`: the first lets a test take the older branch, the
     second keeps the compiler's check. Where a swap has no visible difference and runs before osmatesd answers, the
     adapter takes the process's own version with the same test seam.
   - No macOS 27 type sits in a stored property. Its code is in an `@available(macOS 27.0, *)` adapter held as an
     existential of a protocol without availability (`AcceleratedDisplay`, `FrameworkUSBPassthrough`,
     `HangReports`, `ShownFrames`), or the whole type is `@available` and only made under the gate
     (`AccessoryAccessDevices`, `MetricKitHangs`).
   - C and Objective-C build with `-Werror=unguarded-availability-new`, as Swift checks availability.
   - Once the floor reaches a feature's version, deleting its case lists every gate to remove.
4. **What a person sees.** A setting this Mac's macOS lacks follows nested virtualization's pattern
   ([ADR-0205](0205-nested-virtualization-at-el2.md)): "This Mac doesn't offer {feature}, which needs macOS 27 or
   later." under the setting, with a warning symbol. New Machine and Machine Settings say it in the interface's own
   words, the domain's sentence with its typographic apostrophe; `osmatesd`, the command line and MCP say the domain's.
   - USB: the machine window's USB menu and Machine Settings > USB show the sentence, and remembered devices stay.
     `vm usb list`, `vm usb attach`, `vm_usb_devices` and `vm_usb_attach` give the availability `needsMacOS` with its
     `minimum`, for a running machine and a stopped one. No listener registers, so macOS shows no Virtual Machine
     Accessories menu.
   - 3D on Apple Virtualization: New Machine keeps the switch off and disabled, with the sentence and, for an image
     that takes either engine, "The OSMates engine has it." A template with 3D on by default makes the machine without
     it. A machine made with it on a Mac on 27 keeps the switch, so that it can go off, and starts on the 2D display;
     Machine Settings, `vm info` and `vm_info` say so. `--3d` for Apple Virtualization is refused with the sentence.
   - Secure Boot on Apple Virtualization: a new Linux machine gets none, and New Machine leaves out what Automatic would
     do. A machine with it on keeps the switch, and its start fails with the sentence and "Turn it off in the
     machine's settings to start it." Off, nothing is written: the variable store keeps what it had, so the firmware of
     a machine made with it on still checks signatures until the machine starts on a Mac on 27. `--secure-boot` is
     refused.
   - Unattended macOS setup: New Machine for macOS asks for no password, the language and region section says Setup
     Assistant asks, and every creation takes the path an IPSW older than 27 takes. `macos-xcode` is refused.
   - macOS 27 guests on 26.4 and 26.5: `RestoreImageProblem.needsMacOS(26.6)` refuses the creation before the
     download, a handed IPSW once Virtualization has read its version, with the software update suggestion; the
     creator shows it under Apple's newest image. OSMates doesn't refuse the start of a macOS 27 machine made
     elsewhere: Virtualization decides, and the release checklist records what it says.
   - Activity on the engine: Mac CPU and power as on 27, and Guest CPU reads "Needs macOS 27 or later";
     `MachineActivity.guestBusy` is absent.
   - Words that can't know the Mac (command-line help, MCP schemas, the agent's install hint) name both conditions:
     an IPSW or a Mac older than macOS 27.
5. **Swaps nobody sees.** App Intents' `allowedExecutionTargets` is `@available(macOS 27.0, *)`. Hang reports come from
   `MXMetricManager`'s payloads, their call stack tree's documented JSON read into the same `HangReading`. The setup
   assistant calls `respond(generating:includeSchemaInPrompt:options:)` and maps
   `LanguageModelSession.GenerationError`. AVAudioEngine takes `connect(_:to:format:)`, `audioUnit` and
   `auAudioUnit`, and the realtime nodes `initWithFormat:renderBlock:` and `initWithReceiverBlock:` with the same
   realtime-checked blocks. ImageIO reads a guest's or a recording's PNG after its 8-byte signature. A remote view
   decodes through `AVSampleBufferVideoRenderer.enqueue`, its readiness and its notifications. The configuration's
   `label` and the Debug ASIF root disk are left out. The engine leaves out the time at WFI, records a pending SError
   as unknown, and leaves out the four ID registers; a saved state that holds a pending SError or a nonzero value in
   one of them is refused on a Mac without them, so the machine starts from its disk.
6. **The release checks.** The release reads the floor from the xcconfig and checks both plists, that no Mach-O of the
   app but the macOS guest's tools needs a later macOS (`vtool -show-build`), that none but Sparkle's universal
   framework has an x86_64 slice (`lipo`), and that every Mach-O that loads AccessoryAccess or DiskImageKit loads it
   weakly (`otool -l`). The appcast item's `minimumSystemVersion` is the floor. Each release passes the checklist "Check
   on the previous macOS" of `docs/development/releasing.md` on the release Mac. The one soak record a release of the
   default channel needs is made on the macOS whose SDK it builds with, the current one
   ([ADR-0118](0118-windows-overnight-soak-before-release.md) point 17).

## Consequences

- About three times the people the floor served before can install OSMates, with Windows, networks, egress policies,
  Windows 3D, snapshots, remote views and MCP as on 27.
- Two paths for each gate. The older ones ran first in unit tests with an injected 26.4 on a Mac on 27, and on
  hardware only in the release checklist; no Mac on 26 has run them yet.
- Each release needs a Mac on 26, its guest suites run twice, one machine at a time, and its soak runs on both majors.
- Linux desktops and Omarchy on 26 have no 3D: Linux desktops run on Apple Virtualization only.
- A machine moved between Macs on 26 and 27 sees another processor model in four ID registers, which Windows may count
  as a hardware change. A suspended machine moved to 26 with those registers or a pending SError starts from its disk.
- The guest fix of macOS 27.2 ([ADR-0177](0177-macos-guests-short-of-memory-after-an-update.md)) stays out of
  reach on 26: the known issue's workaround is the only way there.
- Behaviour the ADRs measured on 27.0 to 27.2 only (virtio-fs save and restore, vmnet start and stop, disk punch and
  flock, loopback isolation, the network sharing service, Rosetta for Linux's install state) is checked on 26 in the
  checklist, not by the compiler.
- The private package moves with the floor: SwiftPM refuses a 26.4 package that depends on a 27.0 one.

## Alternatives

- **Stay on 27.** About a third of Macs on TelemetryDeck's count.
- **26.0.** About 1.5 points more, for gates on Windows 3D's sparse placement and on the two hardened-process
  entitlements, which below 26.4 would run without those protections.
- **26.6.** No gate on macOS 27 guests, but 26.5's 7.4% lost.
- **15.** vmnet's network API is 26: the engine would have no network and egress policies nothing to filter without a
  root helper or a network stack of OSMates' own.
- **14.** The engine's in-kernel GIC is 15: Windows would need a GICv3 in user space.
- **A reduced second build, as ADR-0003 suggested.** Two releases to ship and test; Apple's way is one binary with
  availability checks.

## Amendments

- 2026-12-04: Point 6's last sentence and the consequences "Each release needs a Mac on 26" and "on hardware only in
  the release checklist". No Mac on macOS 26 is kept for releases, and none will be added:
  - The checklist "Check on the previous macOS" runs on the release Mac, on macOS 27, through a Debug build that reads
    `TestMacOSVersion`, beside the unit tests' injected `HostMacOS` and `make release`'s checks of the built app. The
    default reaches what osmatesd hands on; a swap that a process picks by its own version takes macOS 27's call
    there, and only unit tests take its older one.
  - The release soak runs on the macOS the release Mac runs alone: `make release` needs one record, of that major
    ([ADR-0118](0118-windows-overnight-soak-before-release.md)).
  - What only macOS 26's own frameworks can show is listed in the checklist as unverified, and beta testers on 26.x
    report it in the feedback forum with their macOS version. A report that an item works on 26 takes it off the list.
- Point 4's bullet on 3D and the consequence "Linux desktops and Omarchy on 26 have no 3D" are amended by
  [ADR-0223](0223-linux-desktops-on-the-engine.md) on 2026-12-04: desktops run on the OSMates engine, which has 3D on
  26.4. A desktop someone puts on Apple Virtualization is made without 3D on 26, and one made there on 27 starts on the
  2D display on 26 with "Desktops made on the OSMates engine have it." after the sentence.
- Point 6 is rewritten in place by [ADR-0230](0230-releases-built-and-hosted-on-github.md) on 2026-12-05: it says what
  the amendment of 2026-12-04 decided, the checklist on the release Mac and one soak record, and that record's macOS is
  the major of the SDK the release builds with, since GitHub's runner builds it.
- The amendment of 2026-12-04 is amended by [ADR-0247](0247-host-tests-on-macos-26-in-ci.md) on 2026-12-09: CI runs
  the host-side tests on GitHub's `macos-26` runner, macOS 26.7.2, for every pull request and push to `main`, and opens
  the Debug app there to its library window. Disk images through `diskutil` and `hdiutil`, ISO, UDF and WIM files, the
  import readers, seed images and the private mount folder are checked on macOS 26 itself, not only by testers.
