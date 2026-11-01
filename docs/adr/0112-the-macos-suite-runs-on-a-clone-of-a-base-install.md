# ADR-0112: The macOS suite runs on a clone of a base install, and Linux tests keep a machine each

- Status: proposed. Roadmap FX-45. Accepted once the group run after the merge has made the base and run the suite in
  both modes. Amends [ADR-0055](0055-windows-suite-on-a-base-install.md):
  - point 10's "`MacOS` keeps its install": the suite runs on a base's clone unless its change touches the install;
  - point 9: the choice of a base, retention and file stamps move to `IntegrationBase`, which both bases share;
  - point 8: each system's retention sees only its own bases.
  The manifest also drops `usedAt`, which no point named and nothing read. A Windows run still writes into its base's
  manifest to mark it for other devices (ADR-0055 point 5); a macOS run never writes into a base.
  Point 3 is amended by
  [ADR-0125](0125-a-new-macos-machine-takes-its-language-region-time-zone-and-keyboard-in-its-set-up.md):
  the set-up's inputs gain the locale, which the base pins as en-US and en-GB, GB, Europe/London and Dvorak, and
  `MacOSLocale.swift`, `locale.rs`, `locale/macos.rs` and the macOS session helper join the install code.
- Date: 2026-10-29
- Evidence: `MacOSBaseManifestTests` (`namesABaseAfterItsInputs`, `fingerprintsTheSetUp`, `readsTheRestorePlist`,
  `matchesAcrossSources`, `namesWhatMakesABaseStale`, `choosesWithoutTheLookup`, `listsInstallCodeThatExists`),
  `IntegrationBaseTests` (`choosesABase`, `keepsOneBase`, `keepsEachSystemsBasesApart`,
  `keepsAMacOSMachineWithoutAManifest`), `WindowsSuitePlanTests`; and, in the group run after the merge,
  `IntegrationTests.MacOS` (`makesABase`, `checksMacOS` in both modes),
  `IntegrationTests.Update.suspendsAMacOSMachineAcrossABuild` on the base, and the Windows suite in machine mode on a
  clone of `winbase-dd8add0`. That run adds here the base's creation time, the time to name it again from `latest`
  and from the cached image file, both modes' create or clone time and first-desktop time, the base's size and a
  clone's unshared bytes. Point 10 comes from group run 6's audit trail (2026-10-29).

## Context

`IntegrationTests.MacOS` created its machine from the restore image in every run, then ran every check on it.
`vm create` from the cached image took 273 seconds on a quiet host and 798 and 1250 seconds in group run 4. A missing
image adds its download: 25.6 GB for 27.2 (26B123), about 7 minutes at the 65 MB/s measured for 27.0.1 (26A434). Group
run 6's plan had four macOS installs, each waiting for 75 GB free.

A macOS machine that `vm create` left, and that nobody started since, holds what the creation did:
- the account from Virtualization's provisioning;
- the agent that the set-up's boot installed from OSMates Agent.pkg;
- a Finder that saved its windows before the set-up's shutdown
  ([ADR-0080](0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md)).

Its first start logs in by itself, as a new machine's does. `vm clone` of a stopped machine clones its files
([ADR-0033](0033-clones-and-runs.md)) under a new machine identifier. A clone keeps the accessibility grant on its
disk ([ADR-0081](0081-macos-accessibility-tree.md)) and its source's `lastBuild`
([ADR-0094](0094-a-machines-first-start-on-another-version-saves-it-first.md)). An agent of another build is replaced at
the first connection through the package ([ADR-0040](0040-guest-agent-updates-itself.md)), in about 20 seconds.

`latest` is the newest image this Mac runs, which `osmatesd --latest-restore-image` looks up in a process of its own
([ADR-0068](0068-the-newest-restore-image-is-looked-up-in-a-process-of-its-own.md)). It moved from 27.0.1 (26A434) to
27.2 (26B123) in October 2026. Loading an IPSW file through Virtualization needs an entitlement a test does not have.
The file is a ZIP archive whose `Restore.plist` names its build and version.

Linux tests each make the library machine they use. In group run 6, the first runs of the Linux suites made 69 library
machines and 17 clones. The audit trail gives medians (p90 in brackets) of 0.2 s (1.7 s) for a creation, 6.7 s
(11.3 s) for a first start to the agent, and 0.8 s (3.5 s) for a forced stop. That is about 11 of the run's 203
minutes of lane.

## Decision

1. **The base.** `make macos-base`, with `OSMATES_MACOS_IPSW` set to `latest` or a file, runs
   `IntegrationTests/MacOS/makesABase` under the integration lock.
   - It creates `macbase-` plus 7 hex digits of its inputs' fingerprint with the suite's own `vm create`.
   - It runs the creation's checks, checks that the installed build is the one the run named, writes
     `integration-base.json` into the bundle, and never starts the base.
   - When a base matches, it names it and creates nothing.
2. **Two modes.** `checksMacOS` replaces `installsProvisionsAndRunsMacOS`.
   - `OSMATES_MACOS_IPSW` alone creates the machine, runs the creation's checks, then the rest, as before.
   - `OSMATES_MACOS_BASE=<base>` or `auto`, with `OSMATES_MACOS_IPSW`, clones the base and runs every check after the
     creation's on the clone. It then deletes the clone, or keeps it stopped after a failure with
     `OSMATES_KEEP_FAILED_MACHINES=1`. `OSMATES_MACOS_BASE` without `OSMATES_MACOS_IPSW` fails before any machine
     starts.
   - Both print the creation's or the clone's time and the time to the first desktop.
   - The creation's checks are what only a creation shows: its time, the account and Remote Login it chose, the
     set-up's worker gone, the bundle's files with the seed gone, the restore image's minimums, the creation's events
     and the set-up's log.
   - On a clone, the package's postinstall has run at least once more for each agent update in the clone's events.
   - There is no kept-clone mode: the checks grant accessibility, grow the disk and install another agent, so they
     run once per machine. A machine for other work is a `vm clone` of the base.
3. **Inputs.** All of them are compared and fingerprinted into the name.
   - The restore image's build. For `latest`, the one `osmatesd --latest-restore-image` prints. For a file, the
     one its `Restore.plist` names, read with `unzip` before any machine starts; a file without one is refused. The
     version, and whether the image came from `latest` or a file, are recorded and not compared.
   - The set-up: the account's user and a digest of its password, Remote Login off, and `MacGuestTools`' set-up
     command, installer arguments and package path.
   - The install code: a digest of each file that decides what the set-up's boot leaves on the disk. That is the
     set-up's steps and screen reading, the agent's `setup` and `install`, and its macOS package files. The list lives
     beside the manifest.
   - The host's macOS build, whose Virtualization installs and provisions the guest.
   - The machine: the macOS template's processors, memory, disk and display.
4. **Stale.** The suite refuses a base before any machine starts, naming every reason, when:
   - an input differs;
   - its `config.json` changed since it was made, or the tree cannot list it;
   - its `disk.img` or `auxiliary-storage.bin` changed since it was made, or it has a snapshot.
   If `latest` cannot be looked up, the newest build's base among those that match every other input stays in use,
   with the reason printed, and `make macos-base` deletes no base. Without one, nothing is made. There is no age
   limit: a macOS account's password does not expire by default, and a new image already replaces the base.
5. **Not inputs.**
   - The agent's build, replaced at the clone's first connection.
   - The worker's Virtualization configuration, which the tree builds at every start.
   - The rest of how `vm create` drives the creation: the supervisor's creation flow, the engine's macOS install and
     the restore image's handling. A change there runs the suite in install mode. Every `make macos-base` that makes a
     base is a creation run too.
6. **What a base is.** A base has that name, a manifest, a macOS configuration and no origin. A person's macOS machine
   never is one, nor is a clone of a base. The suite never starts, stops, snapshots or writes into a base, its
   manifest included, and never clones a running one.
7. **Retention.** `make macos-base` keeps one macOS base, the current one; base mode only reads. One that runs, or
   whose clone runs, stays too ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)). Bundles with a macOS
   manifest that the tree cannot list go. A machine with a base's name and no manifest is printed and kept, since its
   account is the Mac user's, as a person's machine's is. When it has the name the next base takes, `make macos-base`
   refuses and says to delete it by hand. Each system's retention keeps and deletes only its own bases: it reads a
   listed machine's manifest only when the machine is named like one of them, and an unlisted bundle counts only when
   its manifest decodes as one of its own.
8. **Other suites.**
   - `OSMATES_UPDATE_MACOS_SOURCE`, `OSMATES_MACOS_QUEUE_MACHINE` and `OSMATES_UITEST_MACOS_MACHINE` take the base's
     name: each clones it. `make uitest` passes the last one to the UI tests.
   - The forwards that `MacOSForwards` checks on a named machine are also checked in the suite's chain, once sshd
     runs.
   - `Unattended` clones the base when `OSMATES_MACOS_BASE` is set and `OSMATES_MACOS_MACHINE` is not, then deletes
     the clone, as it does with the Windows base.
   - `ReleaseInstall` and the creator's UI test keep their own installs.
9. **Where the code is.** `OSMatesTesting` has `IntegrationBase` (file stamps, the machine defaults and their
   differences, the choice of a base, retention, what a library machine of a base's kind is, and the manifest
   protocol), moved out of `WindowsBaseManifest`, and the times, sizes and dates both suites print, moved out of
   `WindowsSuitePlan`. It also has `MacOSBaseManifest` (inputs, fingerprint, the install code's list,
   `Restore.plist`'s reading, staleness, the choice without a lookup). Their tests run in `make test` and the Xcode
   plan. What touches the library stays in `OSMatesIntegrationTests`: `BaseLibrary`, shared by both systems,
   `WindowsBase` and `MacOSBase`.
10. **Linux machines.** Each Linux test keeps making its own machine. A suite trait with `TestScoping` could hold one
    machine per suite. But only about 8 of the 96 tests in the suites that make library Linux machines leave nothing a
    later test sees. The others snapshot, revert, clone, change settings, stop the agent or osmatesd, or read records
    kept per machine: leases, recordings, audit lines, events and guest logs. Sharing would save under a minute a run
    and make a failure depend on the test before it.

## Consequences

- A macOS run on a base skips `vm create`, 4.5 to 21 minutes, and the image's download.
- A failure that only a creation shows comes up only in install mode or in `make macos-base`.
- A new restore image, a set-up value, an install code file or a host update costs one base, 5 to 21 minutes plus a
  new image's download, at the first run that sees it. A one-line change to an install code file counts too.
- The base takes about the space of an install. The image cache's copy is not needed once the base is made: deleting
  it frees 23.8 GiB for 27.2, and an install run or a new base downloads it again, about 7 minutes. A clone takes what
  it writes.
- A clone of a base made by another build of the agent updates it at its first connection, in about 20 seconds.
- A clone of a base made by another OSMates version takes a "Before OSMates <version>" snapshot at its first start.
  A rebuild of one version takes none.
- MG-11's language, region, time zone and layout join `MacOSBaseManifest.SetUp` when they come.
- Linux suites keep paying about 8 seconds a machine.
