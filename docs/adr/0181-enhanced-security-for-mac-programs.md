---
status: accepted
date: 2026-11-11
---

# ADR-0181: The app's Mac programs run with Enhanced Security, memory tagging in soft mode, and pointer authentication where every library has an arm64e slice

## Context

- Apple's Enhanced Security capability (Xcode's documentation, "Enabling enhanced security for your app") is a build
  setting and a family of entitlements:
  - `ENABLE_ENHANCED_SECURITY` turns on `ENABLE_POINTER_AUTHENTICATION`, which adds an `arm64e` slice to
    `ARCHS_STANDARD`, and for C and C++ the typed allocator, zeroed stack variables, the hardened C++ library and
    security warnings.
  - `com.apple.security.hardened-process` with `enhanced-security-version-string` "2", which turns on guard objects:
    freed memory becomes inaccessible guard regions. `hardened-heap` isolates allocations by type. `dyld-ro` keeps
    the loader's state read-only. `platform-restrictions-string` "2" checks the libraries a process loads and the
    Mach messages it receives, and stops a process that misuses Mach traps; XPC is unaffected.
  - Memory Integrity Enforcement is `checked-allocations`: each allocation and its pointers carry a tag the hardware
    checks on every access, on Macs with an M5 or later, and nothing on earlier chips. `soft-mode` turns a mismatch
    into a simulated crash report instead of ending the process; Apple's path is soft mode first, then enforcement
    once the reports show no fault. `enable-pure-data` tags pure data at a cost in memory, and `no-tagged-receive` is
    for processes that run generated code. Checked pointer arithmetic, `enforce-checked-pointer-arithmetic-overflow`
    on top of it, is the `arm64e.x1` slice, from macOS 27 on Macs with an M6 or later (Apple's "Preparing your app to
    work with pointer authentication").
- Measured on an M4 Pro with macOS 27.0.1 and Xcode 27.1:
  - A program signed ad hoc with the entitlements starts without a provisioning profile, the kernel reports them for
    the running process, and its heap has more guard pages, split regions and an untagged region. macOS takes them
    unprovisioned, so Developer ID signing needs no profile.
  - macOS runs a third-party `arm64e` program, and a universal `arm64` and `arm64e` program runs its `arm64e` slice.
    An `arm64e` process refuses an `arm64` library: "incompatible architecture (have 'arm64', need 'arm64e')".
  - Hypervisor.framework creates a VM, maps memory from `hv_vm_allocate`, runs a vCPU to an HVC exit and reads its
    registers, in `arm64` and `arm64e` programs with the entitlements.
  - The M4 Pro has no memory tagging (`hw.optional.arm.FEAT_MTE` is 0).
  - Xcode builds Swift packages as `arm64` alone, whatever the target that links them builds. With the workspace
    setting `iOSPackagesShouldBuildARM64e`, which Apple documents for packages and Xcode 27.1 also applies to macOS,
    it builds every package for `arm64`, `arm64e` and `arm64e.x1`, one set of architectures for all of them.
    `EXCLUDED_ARCHS=arm64e.x1` on `xcodebuild`'s command line leaves the last out. `ld` leaves an `arm64e` object out of
    an `arm64` link ("found architecture 'arm64e', required architecture 'arm64'"), so the `arm64` slice of a package
    is what the app and the worker link.
  - dyld loads a universal `arm64` and `arm64e` library's `arm64e` slice into `arm64` processes and into `arm64e`
    ones alike; dyld's source ranks `arm64e` first for a process with pointer authentication off
    (`mach_o/GradedArchitectures.cpp`).
- Xcode 27.1's linker writes an `arm64e` executable with pointer authentication ABI version 1 (`otool -hv`: `E USR01`,
  CPU subtype `0x81000002`) and an `arm64e` library or framework with version 0 (`USR00`, `0x80000002`), at deployment
  targets 14, 15, 26 and 27 alike. Which macOS runs such a program, from Apple's open source of XNU
  (`bsd/kern/kern_exec.c`, `bsd/dev/arm/kern_machdep.c`, `osfmk/mach/machine.h`) and dyld (`mach_o/GradedArchitectures.cpp`,
  `dyld/DyldProcessConfig.cpp`, `common/MachOFile.cpp`), and from Apple's statements:

  | macOS (XNU) | A third-party `arm64e` executable, ABI v1 | Pointer authentication | Its `arm64e` libraries |
  |---|---|---|---|
  | 27 (xnu-13432) | runs (measured on 27.0.1) | on | load (measured) |
  | 26 (xnu-12377) | runs: `CPU_SUBTYPE_ARM64_PTR_AUTH_MAX_PREFERRED_VERSION` is 1 on macOS, and the slice grades 12, above `arm64` | on: `arm64_cpusubtype_uses_ptrauth` takes versions 0 and 1 | load: dyld 1340 to 1378 take an ABI v0 library into a process with pointer authentication |
  | 11 to 15 (xnu-7195 to xnu-11417) | the kernel still picks it: a version other than the current 0 is a "future ABI", graded 11, above `arm64`'s 9 or 10 | off: `IMGPF_NOJOP`, and dyld gets `ptrauth_disabled=1` | load with pointer authentication off (dyld 1284) |

  - Apple: "arm64e is first supported in iOS 17.4, and generally supported starting with iOS 26 and macOS 26.
    Universal binaries can be built for arm64e + arm64, and arm64 will be used when arm64e isn't supported." (Apple's
    "Q&A Summary - Fortify your app: Essential strategies to strengthen security", Apple Developer Forums thread
    820703, from the Meet with Apple session of that name).
  - Xcode 26's release notes introduce the Enhanced Security capability, which builds with pointer authentication.
    Xcode 26.4's: an app with the capability "no longer crash[es] on OS versions prior to 26.0" once it uses the
    string entitlements.
  - Before macOS 26, Apple's only route to a third-party `arm64e` program is the `-arm64e_preview_abi` boot argument
    (DriverKit's "Debugging and testing system extensions"). XNU 7195 to 12377.1.9 refuse an ABI v0 executable
    without it, and 12377.121.6 drops that check; neither applies to Xcode 27's ABI v1 executables.
  - macOS 26 and 11 to 15 are read from that source, not run: no Mac here runs them.
- The app loads Sparkle.framework, `arm64` and `x86_64` only. The worker links libtpms and libcrypto (CLibTPMS) and
  virglrenderer and libepoxy (CVirgl), and opens ANGLE, the Vulkan loader and KosmicKrisp, all `arm64` from the build
  scripts. osmatesd, osmates and osmates-remoted load OSMatesCore.framework and link Swift packages alone
  ([ADR-0220](0220-shared-framework-and-arm64e-helpers.md)). None of the programs calls a Mach trap or runs generated
  code; they talk over XPC. Guest RAM on the engine comes from `hv_vm_allocate`, and a Virtualization.framework
  machine runs in Apple's service.
- `virgl_render_server` is built and signed ad hoc by `scripts/build/build-virgl.sh`, and Xcode copies it into the
  worker with its signature's metadata. `make build` rebuilds the renderer whenever that script changes; ANGLE alone
  takes up to 30 GB.
- The macOS guest agent, `osmates-agent` in Rust and `osmates-capture` in Swift, runs in the guest, which the host
  treats as untrusted ([threat model](../threat-model.md)). Rust's `arm64e-apple-darwin` target is tier 3, with no
  standard library in the stable toolchain. A macOS machine's creation runs the agent from its share.

## Decision

1. **The runtime protections.** OSMates.app, osmatesd, OSMatesWorker, osmates and osmates-remoted carry
   `hardened-process`, `enhanced-security-version-string` "2", `hardened-heap`, `dyld-ro`,
   `platform-restrictions-string` "2", `checked-allocations` and `checked-allocations.soft-mode`, in their targets'
   entitlements files, so in Debug and Release alike. The app gets `OSMates/OSMates.entitlements`, the command line
   `OSMatesCLI/OSMatesCLI.entitlements` and the remote helper `OSMatesRemoteHelper/OSMatesRemoteHelper.entitlements`.
   `enable-pure-data` and `no-tagged-receive` stay off.
2. **Memory tagging in soft mode.** On an M5 a tag fault leaves a simulated crash report and the machine goes on.
   libtpms, libcrypto, virglrenderer, libepoxy and ANGLE have not run with tags. Once a release build has run the group
   run's machines on both engines and the Windows soak on an M5 with no tag fault in its reports, an amendment drops
   `soft-mode`.
3. **Pointer authentication.** The five targets set `ENABLE_ENHANCED_SECURITY = YES`, the capability's setting, and the
   project's workspace settings set `iOSPackagesShouldBuildARM64e`.
   - osmatesd, osmates and osmates-remoted keep pointer authentication. Their Release configurations set
     `ARCHS = arm64e`, so they ship that slice alone: every macOS OSMates runs on, 27 and later
     ([ADR-0003](0003-macos-27-minimum.md)), runs it with pointer authentication, and an `arm64` slice beside it
     would never run.
   - The app and the worker set `ENABLE_POINTER_AUTHENTICATION = NO` and ship `arm64`, as Sparkle's framework and the
     worker's libraries have no `arm64e` slice.
   - OSMatesCore.framework, which all five load, ships `arm64` and `arm64e`, as every package builds both and the app's
     and the worker's own package modules must be `arm64`; `make` and the release leave out `arm64e.x1`
     ([ADR-0220](0220-shared-framework-and-arm64e-helpers.md)). Every process loads its `arm64e` slice: with pointer
     authentication in the helpers, without it in the app and the worker, as the system's `arm64e` libraries run
     there.
   - Debug builds the active architecture alone, `arm64`, so `arm64e` runs in Release builds: a release's, the soak's
     and the benchmark's.
   - The C settings the capability turns on reach no code: the targets are Swift, and packages and the build
     scripts' libraries keep their own settings.
4. **The release check.** `check_enhanced_security` in `scripts/release/release.sh` checks that every slice of the five
   programs carries the family exactly as `ENHANCED_SECURITY` has it, so a key added, dropped or changed in one fails
   the release until the check changes with it, and that each program has exactly its slices: `arm64e` for osmatesd,
   osmates and osmates-remoted, `arm64` for the app and the worker. `check_shared_framework` checks the framework's
   `arm64` and `arm64e`. `scripts/test/test-release.sh` checks the committed entitlements files and the project's
   references to them against the same list.
5. **Not now.**
   - `virgl_render_server`: it takes the family with the renderer's next rebuild, signed by `build-virgl.sh`, which
     Xcode's copy keeps, and checked with Vulkan on a Linux machine with 3D acceleration.
   - The macOS agent: hardening it protects only the guest, and checking it needs a macOS guest, its creation
     included.
   - Pointer authentication in the app waits on an `arm64e` Sparkle, and in the worker on `arm64e` builds of libtpms,
     OpenSSL, virglrenderer, libepoxy, ANGLE, the Vulkan loader and KosmicKrisp. Once both are `arm64e`, the framework
     drops its `arm64` slice, which no process loads.
   - Programs that do not ship: `osmates-sbom`, the UI tests, the state probe.
   - A minimum below macOS 26 brings back the helpers' `arm64` slice, the configuration Apple supports there, and
     needs a launch of the helpers on that version first: by the table above, a Mac on 11 to 15 would still pick the
     `arm64e` slice and run it without pointer authentication. A minimum of 26 or later keeps them `arm64e` alone.
     The framework's slices do not depend on the minimum.

## Consequences

- A use-after-free or a heap overflow in the five programs meets guard regions and type-isolated buckets on every Mac,
  and on an M5 a tag mismatch is at least reported. The worker, where a guest's device traffic and 3D commands land,
  gets them, and so do the helpers that parse HTTP, JSON-RPC, DER and a guest's relayed requests.
- osmatesd, osmates and osmates-remoted catch a corrupted code pointer or return address in a release, in their own
  code and in the framework's. Their link warns that some packages' objects lack the signed Objective-C class data
  (`class_ro_t` pointer signing) that OSMates' own carry. The app and the worker have no pointer authentication.
- A Release build compiles every package twice; Debug builds are unchanged.
- Guard objects and the hardened heap cost memory and time. The worker's memory budget
  ([ADR-0149](0149-worker-memory-budget-and-notifications.md)) and the benchmark measure the worker with them.
- A misuse of Mach messages in a framework a program loads now stops the program, with an `EXC_GUARD` crash report
  of type `GUARD_TYPE_MACH_PORT`.
- The render server, which runs a guest's Vulkan commands in C and C++, stays as before until its rebuild.

## Alternatives

- **Enforced memory tagging now.** Untested on an M5 with the worker's C libraries, a latent fault would end a
  running machine.
- **Pointer authentication from the command line.** `ENABLE_POINTER_AUTHENTICATION=YES` on `xcodebuild` reaches the
  packages, but also the app and the worker, which would need `ARCHS` pinned, and builds from Xcode would differ from
  `make`'s and the release's.
- **Signing the render server in a build phase of the worker.** A second signing path beside the script that builds
  and signs it, for one program.
- **The macOS agent too.** Its value is the guest's, and a fault would stop the agent that every macOS creation and
  check depends on before any guest run had seen it.

## Amendments

- On 2026-11-29, [ADR-0212](0212-account-sign-in-and-entitlements.md) amends point 1 and the context. The official
  app's release signs the app with `OSMates/OSMatesOfficial.entitlements`, which has the same Enhanced Security
  entitlements plus the associated domains. A target that embeds a provisioning profile needs Enhanced Security on its
  App ID, because Xcode refuses a profile without those entitlements.
- On 2026-12-03, [ADR-0220](0220-shared-framework-and-arm64e-helpers.md) amends the context and points 3 to 5. The
  helpers ship `arm64e` alone, the shared framework `arm64` and `arm64e`, and the release check wants each program's
  slices exactly; the context records which macOS versions run a third-party `arm64e` program, for a later minimum
  below 27.
- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): the floor is macOS 26.4, so point 3's
  "every macOS OSMates runs on" is 26.4 and later. The context's row for macOS 26 and Apple DTS (forum thread 706442)
  say macOS 26 runs a third-party `arm64e` program, so the helpers keep `arm64e` alone; the release checklist runs them
  on a Mac on 26.4. The string forms of point 1's entitlements are 26.4's.
- Amended by [ADR-0221](0221-current-and-previous-macos.md)'s amendment of 2026-12-04: no Mac on 26 is kept, so the
  helpers' launch as `arm64e` and the entitlements as 26.4 applies them stay on the release's unverified list until
  testers on 26.4 report them.
