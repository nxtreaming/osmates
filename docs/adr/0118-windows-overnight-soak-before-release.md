---
status: accepted
date: 2026-10-30
---

# ADR-0118: A night's soak of Windows on the engine comes before each release of the default channel

## Context

A Windows machine on the engine restarts, starts cold and takes updates all its life. The Windows suite checks each of
these once: `restarts` restarts Windows 20 times as fast as the agent answers, from the ISO only, and checks the boot
manager and the agent; `servicing-stop` stages a cumulative update to time a stop over it. Nothing checks a hundred
boots in a row, the clock, the network, the disk's data and the event log after each, nor a feature update. Nothing
ties a release to such a run: `make release` checks notes, version, a clean tree and credentials.

What Windows gives a test to work with:

- Windows 11 26H2 (26300) is the newest version for existing devices. 24H2 and 25H2 reach it through a one-restart
  enablement package that only Windows Update and WSUS carry (KB5121794). 26H1 is for new devices only.
- A full feature update is Windows Setup's in-place upgrade: Downlevel, SafeOS in Windows PE, First boot and Second
  boot, a reboot between each. `setup.exe /auto upgrade` runs it from media and keeps apps and data; `/compat scanonly`
  says first whether it would run (0xC1900210) or why not. Microsoft documents `/Auto` as an upgrade to a newer
  version, and documents reinstalling the same Windows from its media while keeping files and apps. With several
  images and `/Quiet`, Setup needs `/ImageIndex`.
- Cumulative updates are in the Microsoft Update Catalog; DISM stages one offline, as `servicing-stop` does.
- Windows RE starts by itself after two reboots in a row within two minutes of boot completion. On the engine, with
  Windows RE on, two restarts and two forced stops within 2 minutes of boot completion each booted Windows
  ([ADR-0060](0060-stops-wait-for-windows-servicing.md)'s evidence), and `restarts` runs 20 back to back.
- Kernel-Power 41 marks a start after an unclean stop, with the stop code when a bugcheck caused it. stornvme 129,
  disk 51 and 153, Display 4101 and WHEA-Logger's corrected errors are warnings, not errors.
- The agent's `power/off` asks for a full shutdown (no `SHUTDOWN_HYBRID`), so every `vm stop` and `vm start` is a cold
  boot of Windows.
- Setup's exit codes are 32-bit values above 0x7FFFFFFF, which an Int32 exit code shows negative.

The soak runs on one Mac with 24 GiB, which runs one guest at a time and is in use by day.
Hypervisor.framework's limits, the processor features and the caches Windows sees follow the chip
([ADR-0096](0096-machines-keep-their-processor-model.md)). No CI runner can start the
engine's guests.

A run takes that Mac for 4 to 6 hours, and a run that fails on errors of Windows' own runs again once point 7 lists
them, as the 0.2.0 soak's second and third runs of one commit did. Every release before 1.0.0 is a beta, and betas go
to testers, who report what fails in Discord ([ADR-0230](0230-releases-built-and-hosted-on-github.md) point 13). The
decision of 2026-12-07: betas are not soaked, and every release of the default channel, 1.0.0 first, is soaked before
its tag.

## Decision

1. **What soaks.** Windows on the engine, through every phase. The displays phase also checks a Linux desktop on the
   engine and one on Apple Virtualization, each made for it and deleted after
   ([ADR-0245](0245-display-sizes-checked-by-numbers.md)); no other machine joins.
2. **The build and the machine.** `make soak` builds the tree's Release configuration; `SOAK_APP` names an installed
   release instead, whose version must be the tree's. The machine is a throwaway clone `it-soak-<run>` of the Windows
   base ([ADR-0055](0055-windows-suite-on-a-base-install.md) base mode) with 6 GiB, which leaves a 24 GiB Mac in use by
   day room beside its one guest, the base's processors and 64 GiB disk, clipboard off and automatic updates off as in
   the suite. Every start is `--no-window` but the displays phase's, which needs the window. `vm set --keep-awake` is on
   ([ADR-0109](0109-machine-sleep-and-wake-behavior.md)), and the test process holds its own
   activity that keeps the Mac from idle sleep, since the worker's lapses between a stop and the next start. No other
   machine runs. The Mac needs 16 GiB and 60 GB free beside the base, the ISO and the update, and the update's pin must
   be newer than the clone's Windows before the first cycle.
3. **Phases.** 50 restarts, 10 cold boots, the feature update, 50 restarts, the cumulative update, 10 cold boots, the
   displays ([ADR-0245](0245-display-sizes-checked-by-numbers.md)), end checks. Each update is followed by boots of the
   updated system.
4. **A restart** is `shutdown.exe /r /t 0` through the agent once the previous boot's checks are done. A new Boot
   Manager line shows on the worker's console within 120 s, the agent answers within 300 s, the login screen shows
   within 300 s, the worker is the same and a `restarted` event follows. A Windows RE screen fails the cycle. Every
   10th restart signs in to the desktop first; a sign-in whose three attempts all fail fails the cycle, and a failed
   attempt a retry fixes is noted as a recovered sign-in failure.
5. **A cold boot** is `vm stop`, stopped within 28 s unless Windows reports servicing, the worker gone within 30 s, and
   `vm start --no-window --wait agent` on a new worker, whose new console shows Boot Manager, with the same bounds.
   Every 5th signs in.
6. **After every boot** one check through the agent and the host's reads check: a new LastBootUpTime; the
   `PCI\VEN_1AF4&DEV_1050` controller bound and a screenshot, after a Shift key, of the guest's mode that is not one
   colour; the `PCI\VEN_1AF4&DEV_1041` adapter up with the machine's MAC, a DHCP IPv4 lease, a default route and 16 MiB
   fetched from a server the soak opens for that check on the gateway's address; a 64 MiB file written with
   write-through before the boot still at its SHA-256, the next one written beside it and moved into its place once
   the checkpoint names it; the clock within 2 s of the Mac, half the exec's round trip
   allowed; no present device with a problem code; the same SMBIOS UUID; the event log (point 7); bugchecks (point 8);
   osmatesd not restarted on its own; no crash report of OSMates' processes; the worker's keep-awake assertion.
7. **Events,** read by EventRecordID per log, from the oldest record when a log was cleared; a check that read from
   elsewhere fails. At any level: Kernel-Power
   41, EventLog 6008, BugCheck 1001, any WHEA-Logger event, disk 7, 51, 153, stornvme 11, 129, Ntfs 55, 137, volmgr 46,
   161, Display 4101, Service Control Manager 7031 and 7034 for OSMates Agent, VirtioFsSvc and WinFsp.Launcher, and
   Application Error 1000, Application Hang 1002 and Windows Error Reporting 1001 naming osmates-agent.exe or
   virtiofs.exe. These fail at any count. Any other Error or Critical event of the System log fails unless
   `ReleaseSoakPlan.knownErrors` lists its provider, id and, for a service, its name, with the reason it is Windows'
   own; the list starts empty and each entry is a reviewed change. During an update only the first list fails. Of
   System warnings, the check reads the first list's only, and it puts that list's kinds first. Outside an update,
   more than 50 kinds of events since the last check fail the cycle, since the rest went unread; during one they are
   noted.
8. **Bugchecks.** A `stopCodeShown` event, a Kernel-Power 41 with a stop code, a BugCheck 1001 or a new dump fails the
   cycle with the code; the minidumps are copied out. A machine OSMates turned off as a restart loop ends the run.
9. **Feature update.** The base's ISO is copied into the guest and mounted; the image of the EditionID the clone runs,
   read before the upgrade, is passed as `/imageindex`. `/compat scanonly` must answer 0xC1900210. `setup.exe /auto
   upgrade /quiet /eula accept /dynamicupdate disable` then runs with `/PostOOBE` and `/PostRollback` scripts that leave
   a marker each, within 180 minutes. A detached PowerShell writes Setup's exit code as 8 hex digits, which the soak
   reads unsigned. After it: the upgrade's marker and no rollback's, a new InstallDate, `Windows.old`, the same build,
   edition and devices, the file of point 6 intact, Secure Boot on, the TPM ready, the agent at the build's version. A
   rollback or a timeout copies Setup's logs out. A scan that answers 0xC1900200 (not eligible) or 0xC1900204 (the
   upgrade that keeps apps is not offered) is recorded as refused with Windows' compat data, and the phase ends; the
   other phases still gate.
10. **Cumulative update.** The pinned update is staged with DISM, as `servicing-stop` stages it, then Windows
    restarts; within 60 minutes the build is the pin's and no restart is pending.
11. **End.** `chkdsk C: /scan` and `DISM /Online /Cleanup-Image /CheckHealth` find nothing; the devices are those of
    the first read; `osmates audit verify` finds nothing it did not find at the run's start, and the clone's trail has
    a `restarted` record per restart counted
    ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md)); `osmates diagnostics` of the
    clone ([ADR-0100](0100-shared-diagnostics-archive-for-all-clients.md)) is kept with
    the run. The clone is deleted, or kept stopped after a failure with `OSMATES_KEEP_FAILED_MACHINES=1`.
12. **osmatesd** is restarted on purpose at restart 25 of each restart phase and cold boot 5 of each cold phase; the
    machine keeps its worker and its agent answers within 60 s.
13. **Sleep and load.** `IntegrationEnvironment.eventually`, through `Waiting`, and the deadlines of
    `WindowsRun.showsTheDesktop` and `WindowsLibrary.devices` count the suspending clock, as do the soak's own pauses,
    so a sleep of the Mac holds the soak's deadlines as it holds the machine. Each cycle
    records the time the Mac slept, the load, swap, free space and thermal state. Times are reported per phase and do
    not gate. Free space under 10 GB, or the machine held for the volume's room
    ([ADR-0046](0046-hypervisor-disk-io.md)), interrupts the run as the host's, not as a failure.
14. **Checkpoints.** At each cycle's start and end, and after every step of an update, the run writes its checkpoint
    in `.build/soak/<run>`, with the Mac's boot session (`kern.bootsessionuuid`). The next `make soak` of the same
    commit, phases, build, app and ISO in the same boot of the Mac takes the clone back and redoes the cycle that was
    cut, by a killed process or by the test's time limit, which cancels the run without finishing it; an update in
    flight is waited for again with its full bound, the machine started without a wait for its agent. A run of another
    commit or request, one the Mac restarted under, or one whose clone or its base is gone, is abandoned: its report
    names any panic report since its last checkpoint, its clone is deleted and a new run starts. A record so always
    comes from one boot of the Mac, and a tree with uncommitted changes in its code inputs at any start makes it no
    clean one.
15. **Failures.** A failed check is recorded and the soak goes on while the agent answers; a boot whose agent does not
    answer after one forced stop and start ends the run, and the cycles left are counted as not run. Diagnostics, dumps
    and logs of the first 5 failing cycles are kept in the run folder. A failed run never becomes a release record.
16. **Output.** `report.json` with every cycle, and `record.json`: version, commit, build, result, partial, clean tree,
    chip and its file name, model, memory, macOS, Hypervisor.framework's limits, base, ISO, Windows builds, times,
    counts, peak load, each resume with its cause and each display size beside its window's, and no account, Mac or
    path name.
17. **Release gate.** `scripts/release/release-soak.sh record` puts a passed, full record of a clean tree in
    `docs/soak/<version>/<chip>-macos-<major>.json`. A record vouches for a release when it is committed, passed, was
    a Release build of a clean tree, was made on the major of the macOS SDK the release builds with, and names an
    ancestor of the release whose code inputs are the release's. The code inputs are `OSMates`, `OSMatesWorker`,
    `OSMatesDaemon`, `OSMatesCLI`, `OSMatesRemoteHelper`, `OSMatesSBOMTool`, `Icon`, `OSMates.xcodeproj`, `Packages`,
    `osmates-agent`, `Configs`, `scripts` and `ThirdParty`, less `scripts/release`, which the soak never runs. Notes,
    known issues, records and the release scripts may change after the soak. `scripts/release/release.sh` checks the
    records of the release's version in `make tag`, in the release job on GitHub Actions and in `make release` alike,
    and the release job checks out the tag with its whole history for the comparison.
    - **A release of the default channel**, `v<version>` from 1.0.0, fix releases included, is soaked before it is
      tagged. The release stops unless a record vouches for it. The record goes into the release's pull request, and
      from the soak's start until that pull request merges, nothing that changes code merges into `main`.
    - **A beta**, `v<version>-beta.<n>` and so every release before 1.0.0, is not soaked, before or after it ships.
      With no committed record for its version, `release.sh` goes on and says nothing about the soak. A committed
      record of a beta's version must still vouch for it, or the release stops: a record of other code is worse than
      none.
    - **Why betas are not soaked.** A beta reaches testers, who report what fails. The soak costs 4 to 6 hours a run on
      the only Mac that runs it, more when a run fails on Windows' own errors, and that Mac runs no other guest
      meanwhile. Before a beta it holds the testers' reports as long; after one it finds what testers meet anyway. A
      release of the default channel reaches everyone, so it waits for the soak.
    - A dry run lists a record the release would refuse among its other refusals; a beta with none is no refusal.
18. **Other chips.** `scripts/release/release-soak.sh --app <OSMates.app>` runs the same soak on a published release on any
    Apple silicon Mac with macOS 27, Xcode 27.1, autoconf, automake, libtool, 16 GB of memory and 60 GB free beside a
    base, about 110 GB with the base's install, from the repository at that release's tag. Its record says `installed`,
    documents the chip and never gates. A chip without a record for a version is not said to be soaked for it.
19. **Selection.** `OSMATES_SOAK_ONLY`, or `scripts/release/release-soak.sh --only`, runs some phases or fewer cycles, such as
    `restarts-1:3,cold-boots-1:2`; such a run is partial and never a record.

## Consequences

- A release of the default channel needs about 4 to 6 hours with one guest on the Mac and no code merges before
  tagging. A beta is tagged once its pull request merges, and the soak never takes the Mac for it.
- A failed soak blocks a release of the default channel until a fix is soaked in full.
- Betas from 0.3.1 on have no record, and none is said to be soaked. What the soak would find in one reaches testers
  first, or the soak of the next release of the default channel finds it.
- The feature update runs every phase a version change runs, without changing the version, until a newer Windows
  exists for the base.
- If Windows Setup refuses the upgrade on OSMates, the soak says so in every record and no release claims a feature
  update.
- Releases are soaked on one Mac's chip. Other chips are claimed only through their records, which need the
  repository to be public.
- The pin of the cumulative update is refreshed before a soak when Microsoft has a newer one for the base's version.
- The run needs 60 GB free for the night and leaves nothing behind but its folder.
- Records are public: chip, model, macOS build, counts and times.
- `eventually`, `showsTheDesktop`, the Windows device read and every wait built on them count the suspending clock;
  on an awake Mac both clocks agree. Other deadline loops of the integration tests still count the continuous one.

## Alternatives

- Steps in the Windows suite's table: no checkpoint, a thrown step ends the run, and a night outlasts the regular integration checks.
- Restarts spaced 2 minutes after boot completion: the engine's own evidence shows quick restarts boot Windows, and
  the spacing would cost about 2 hours a night.
- Windows Update for either update: what it offers depends on the date, the rollout and the network.
- The 26H2 enablement package or an older base: no 24H2 or 25H2 Arm64 media is offered, and the package comes only
  through Windows Update or WSUS.
- Anything that lets Setup past its checks or gives the guest another processor: a bypass
  ([ADR-0002](0002-public-apis-only.md)).
- A real sleep of the Mac inside the run: no scheduled wake without root, and only one Mac is available.
- Resuming across a restart of the Mac: the guest lost power and the Mac's state is unknown.
- CI: no runner starts the engine's guests. The Debug build: not what ships.
- A JUnit report: left to separate reporting support.
- Gating on times: one Mac at varying load.

## Amendments

- Adds `IntegrationTests.ReleaseSoak` to the other suites of point 10 of
  [ADR-0055](0055-windows-suite-on-a-base-install.md), on a base's clone of its own with 6 GiB, outside the
  step table; moves the update helpers its `servicing-stop` uses into `WindowsServicing` and its `vm exec
  --detach` into `IntegrationEnvironment.detach`; and has `IntegrationEnvironment.eventually`,
  `WindowsRun.showsTheDesktop` and `WindowsLibrary.devices` count the suspending clock.

- Uses the cumulative update [ADR-0060](0060-stops-wait-for-windows-servicing.md) pins, which a release
  refreshes before its soak when Microsoft has a newer one for the base's version.

- Adds a check to the preflight of [ADR-0083](0083-notarized-releases-and-sparkle-updates.md): `make release`
  refuses a release of the default channel without a committed record that vouches for its code, and any release
  whose committed record doesn't (point 17).

- Point 4 is amended by
  [ADR-0145](0145-windows-login-waits-for-password-focus.md): a sign-in
  that is not verified fails the cycle; a failed attempt is not merely noted.

- Points 6 and 16 are amended on 2026-11-03 by
  [ADR-0149](0149-worker-memory-budget-and-notifications.md):
  after every boot the soak reads the clone's `vm info --json` memory, and a worker whose peak passes its
  budget fails that cycle's `memory` check once. The report carries each cycle's footprint and peak; the
  report and the record carry each phase's largest peak, a restart phase's worker growth and the budget.

- Point 16 is amended on 2026-11-12 by
  [ADR-0185](0185-test-matrix-with-junit-reports.md): the run also writes `junit.xml` beside `report.json`
  through the test matrix's JUnit writer, a testsuite per phase and a testcase per cycle, with the cycles not
  reached skipped and the run's own findings in a last suite.

- On 2026-11-21 [ADR-0211](0211-week-long-soak-of-one-machine.md) reuses this harness for the week's soak: the
  preflight's needs of the Mac, the clone's set-up, the clone check, the checkpoint lookup, the Mac's reads, the
  findings and the JUnit result are shared. `Resume` gains the cause `hostRestarted`, which only the week's soak
  records; this soak still abandons a run the Mac restarted under.

- Points 14 and 16 are amended on 2026-11-29 by point 19 of
  [ADR-0212](0212-account-sign-in-and-entitlements.md): a run of the official app imports `OSMATES_SOAK_OFFLINE_FILE`
  with `osmates account import` before the clone's first start and checks that `osmates account show` says Pro from
  it. Every run of an app with an account refuses a Mac signed in to it. The file is part of the request a cut run goes
  on with. The report and the record name its path and its SHA-256; in the record the path starts at `~` and the
  machine ID in the file's name reads `<machine>`.

- Point 7 is amended on 2026-11-29. The first night's run failed only on three errors of the System log at its
  restarts and cold boots. Each is Windows' own, and `ReleaseSoakPlan.knownErrors` lists them.
  - BitLocker-Driver 24641, twice at every start, with ErrorCode 0x2000000 and then 0, on a base made before its
    answer file kept device encryption off ([ADR-0024](0024-windows-machines.md) point 3). There OOBE started device
    encryption of C: with its clear key, so C: has no protector and protection is off. An idle clone of such a base logs
    the pair at its first start, at each restart from Windows and at each cold boot, while the encryption runs and once
    it ends. A base made since has C: fully decrypted and logs none, and the entry stays for the older ones. With a TPM
    protector the pair reads 0x2000880 (PCRs 7 and 11) and 0, Windows logs 24711, "A V2 TPM protector was used to start
    Windows", and C: unlocks by itself; a recovery password beside it changes nothing. Only the clear key's two codes
    are known.
  - TPM-WMI 1040 at every start. TPM-WMI 1041 of the same start names one failed check, `EkCertIsAvailable`: the TPM
    has no endorsement key certificate ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md) point 9).
    `PcrsMatchTcgLog`, `TcgLogFound` and the TPM's own checks pass at the first start, after restarts and after cold
    boots, so the engine's TPM and firmware measure each boot as the TCG log says. The entry holds only while every
    1041 of the read names that check alone. The probe reads TPM-WMI 1041 at any level and gives it, as its first
    property, the names of the checks of its JSON whose value is not the desired one.
  - DistributedCOM 10010, "did not register with DCOM within the required timeout", for servers of Windows: Sync
    Center, SmartScreen, the per-app runtime broker, the user OOBE broker, the thumbnail cache's server and a class of
    `MicrosoftWindows.Client.CBS`, by `HKCR\CLSID` and `HKCR\PackagedCom` on the clone, and apps of Windows' and
    Microsoft's packages. It showed in 7 of the 14 cycles that signed in, for 15 servers at the first sign-in after
    the feature update, and in none of the 106 that did not. Microsoft's page for the event puts the cause in the
    server. A packaged server is known by its package family, `<name>_<publisher ID>`, at any version.
  - A known error matches its provider, its id and, where the entry names them, the event's first property (a
    service's name, an error code, a CLSID or a package family) and another event of the same read that says the
    cause. `KnownError.service` becomes `subjects`.
  - With BitLocker on with a TPM, Windows also logs BitLocker-Driver 24629, "The system firmware failed to enable
    overwriting of system memory on restart". Debian's EDK2 runs no SMM, so its variable driver refuses
    `MemoryOverwriteRequestControl`: Windows' write fails with `ERROR_WRITE_PROTECT`. The soak's clone has no TPM
    protector and does not log it.

- Point 7 is amended on 2026-12-02. The second night's run, on a clone of `winbase-0178177` two days after the base
  was made, with other work on the Mac at a load of 14 to 131, failed its first 50 restarts and 10 cold boots only on
  errors of the System log that are Windows' own, and `ReleaseSoakPlan.knownErrors` lists them. Their times stayed
  inside every bound; the slowest stop the logs cover, asked 18 s after a sign-in at a load of 54, took 25 s
  of point 5's 28.
  - Service Control Manager 7043 for Windows Update at the first restart, 2.5 minutes after the clone's first start
    signed in. That shutdown took 28 s, the 44 other restarts the logs cover 2 to 10 s: Windows waited out the
    service's preshutdown time-out, then restarted with no Kernel-Power 41 or EventLog 6008. A service with nothing
    in flight stops at once, so the event says Windows Update still worked; no event the probe reads says on what.
  - WindowsUpdateClient 20 at restart 20 with 0x8024001E, `WU_E_SERVICE_STOP`, "the service or system was being
    shut down": the restart stopped Windows Update's install of Defender's security intelligence, which it installs
    with automatic updates off.
  - A base some days old is behind on that intelligence, so its clone's Windows Update works after each start. The
    first night's run, 8 minutes after its base was made, logged neither event. The entries name only Windows
    Update's service and that code; another service's 7043 or another install error stays a finding.
  - DistributedCOM 10010 at 4 of the 8 cycles whose restart or stop ended a signed-in session, the first start's
    included, and at none of the others, for OneDrive's `FileCoAuth.exe` (`{544C4C52-DE0B-4D14-9510-21745381D5CA}`,
    which OneDrive registers per user), the WinINet cache's surrogate (AppID
    `{3EB3C877-1F16-487C-9050-104DBCD66683}`, `WinInetCacheServer`), Delivery Optimization's user class
    (`{338B40F9-9D68-4B53-A793-6B9AA0C5F63B}`) and Outlook (`Microsoft.OutlookForWindows_8wekyb3d8bbwe`). The first
    night's quiet Mac showed it at 7 of 14 sign-ins, `FileCoAuth.exe` among them, so it does not follow the load.

- Point 7 is amended again on 2026-12-02, after the whole second night: 12 findings in 123 cycles, the two of Windows
  Update and DistributedCOM 10010 for 7 servers no list held. Five were by GUID: OneDrive's `FileCoAuth.exe`, the
  surrogates of WinINet's cache and of its broker (AppIDs `{3EB3C877-1F16-487C-9050-104DBCD66683}` and
  `{F9717507-6651-4EDB-BFF7-AE615179BCCF}`), Delivery Optimization's user class and
  `{FD06603A-2BDF-4BB1-B7DF-5DC68F353601}`, which no public source attributes; two were the Outlook and Store
  packages. A list of servers grows with each night's Windows and apps, so DistributedCOM 10010 is known by when it
  comes and from what kind of server.
  - When: only at the boot after a restart or stop that ended a signed-in session, that is, the cycle signed in, or
    it is the run's first, whose restart ends the session the clone's first start signed in to. That held for 15 of
    the night's 120 restarts and cold boots; 10010 showed at 8 of them and at none of the other 105, at loads from 6
    to 131. A 10010 at any other boot fails, and its finding says the cycle ended no signed-in session.
  - From what: a packaged server of Microsoft's two publishers, `cw5n1h2txyewy` (Microsoft Windows) and
    `8wekyb3d8bbwe` (Microsoft Corporation), at any package and version, or a CLSID or AppID. The event names no
    file, and the probe, which runs at the login screen, cannot read the per-user classes OneDrive registers. On the
    base's clone only Windows and Microsoft's apps register COM servers; OSMates' drivers, agent, virtiofs and WinFsp
    register none, so a CLSID there is Windows' or Microsoft's. A package of another publisher, or a server named
    another way, such as a Windows Runtime class, stays a finding. A COM server OSMates puts in the guest one day
    fails as its services do.
  - `KnownError.Subject.package` becomes `publisher`, beside `guid`; `KnownError.atASessionsEnd` and
    `Expectation.endedASession` carry the condition.

- Points 7, 9 and 10 are amended on 2026-12-02, a third time for point 7. The third run, on a clone of a base of
  Windows build 26300.9457, passed 58 of its first 60 cycles; the two it failed were the first two restarts after the
  clone's first start, each on one error of the System log.
  - DistributedCOM 10005 at the first restart, "DCOM got error 1115 attempting to start the service wuauserv": DCOM
    asked for Windows Update's service to run its COM server while the restart shut Windows down. Microsoft's system
    error codes give 1115 as `ERROR_SHUTDOWN_IN_PROGRESS`, "A system shutdown is in progress", and the service control
    manager answers with it as the system shuts down (`ControlService`). The code says the cause whatever the service,
    and every restart or stop is a shutdown, signed in or not, so the entry names the code alone, at any boot. A
    10005 with another code, such as a disabled service's 1058, stays a finding.
  - Service Control Manager 7023, `EVENT_SERVICE_EXIT_FAILED`, at the second restart, which ended no signed-in
    session: SysMain ended with `ERROR_INVALID_HANDLE`, which the event's second property gives as `%%6`. No
    Microsoft page says why SysMain ends with that code, the base's clone has not logged it with the engine idle, and
    the runs of earlier clones, about 200 restarts and cold boots, never logged it. The entry rests on that evidence
    alone and names SysMain and that code only; `KnownError.second` carries the code, and another service's 7023 or
    SysMain's with another code stays a finding.
  - An update's wait ends at once when the machine is off, stopped as when its worker was force-quit on the Mac, and
    not only failed; the run then ends as for a machine OSMates turned off. The third run's feature update waited
    its whole 180 minutes for a stopped machine's guest.

- Point 7 is amended on 2026-12-02, a fourth time. The fourth run, on a fresh clone of a base of Windows build
  26300.9457, failed restart 7 on one error of the System log.
  - Service Control Manager 7043 for Delivery Optimization, which Windows Update downloads with. The entry for 7043
    now names, by the display names Windows 11 gives them, the services Microsoft's pages tie to Windows Update's
    downloads or installs: Windows Update, Update Orchestrator Service, Delivery Optimization, Background Intelligent
    Transfer Service and Windows Modules Installer; its reason cites the pages. No Microsoft page documents the Windows
    Update Medic Service, so it is left out; a 7043 for it, for OSMates' services or for any other service stays a
    finding.

- Points 4 and 7 are amended on 2026-12-02, a fifth time for point 7. The fifth run, on a clone of a base of Windows
  build 26300.9457, failed cold boot 5 of the first cold phase on two errors of the System log, and restarts 46, 47
  and 48 of the second restart phase on their `restarted` check.
  - Service Control Manager 7024, `EVENT_SERVICE_EXIT_FAILED_SPECIFIC`, and Bits-Client 16392,
    `BITS_EV_FAILED_TO_START`, at the stop of cold boot 5, which came seconds after the cycle signed in: BITS ended
    with the service-specific error 1115, which the message spells out as "A system shutdown is in progress", and
    failed to start with 0x8007045B, `HRESULT_FROM_WIN32` of 1115. Microsoft's system error codes give 1115 as
    `ERROR_SHUTDOWN_IN_PROGRESS`, the cause DistributedCOM 10005's entry names. The 7024 entry names BITS and `%%1115`
    as its second property only, the 16392 entry that error only; another service's 7024, BITS's with another code,
    and a 16392 with another error, such as a disabled service's 0x80070422, stay findings.
  - The `restarted` event of point 4 comes once OSMates' read of the guest's last frame before the restart lands, or
    30 s after the restart unread. On a quiet Mac it comes within a second of the restart, before the agent stops
    answering. At restarts 46 to 48, at a load of 26 to 30, the read took 19 to 30 s, so the event came 5 to 15 s
    after the login screen, and the check, which read the events once at the login screen, found none. After a
    restart the check now reads them every 2 s for up to 60 s (`ReleaseSoakPlan.Bounds.restartedEvent`), twice the
    read's wait, before it fails.
  - The feature update's stornvme 129, a reset of the disk after host transfers of 5 to 10 s at a load of 74 with
    9.5 GB of swap, stays a finding, as the first list of point 7 has it: the Mac was overloaded.
- Point 7 is amended a sixth time on 2026-12-02. The sixth run passed every cycle but cold boot 10 of the second cold
  phase, on BITS's 7024 with the same message: its second property was not `%%1115`, and the report did not show it.
  The entry now takes the code as 1115 or as its HRESULT 0x8007045B, which the log may write signed or unsigned
  (`%%-2147023781`, `%%2147943515`), and a finding's line adds a second property that starts with `%%`, so a code no
  entry knows shows in the report. Any other code stays a finding.
- Point 7 is amended a seventh time on 2026-12-05, after the 0.2.0 soak's second and third runs of the same commit.
  Each failed on errors of the System log that are Windows' own; the first run logged none of them.
  - Cold boot 5 of the second cold phase is the first sign-in after the cumulative update to build 26300.9711, and its
    stop comes seconds after the sign-in. The second run failed it on Service Control Manager 7023 for
    `User Data Access_7cbe8` with `%%2147746132`, `REGDB_E_CLASSNOTREG`, "Class not registered"; the third on 7009,
    "A timeout was reached (30000 milliseconds) while waiting for the User Data Storage_69905 service to connect".
    Both are per-user services: Windows creates one from each template at a sign-in, names it with `_` and an LUID of
    the user's context, and stops and deletes it at the sign-out (Microsoft's Per-user services in Windows). OSMates
    puts no per-user service and no COM class in the guest. The entries name any per-user service
    (`KnownError.Subject.perUser`), 7023 only with that code, unsigned or signed (`%%-2147221164`), and 7009 only
    with the 30000 ms wait, each only at a boot after a restart or stop that ended a signed-in session. Another code
    or wait, a service without an LUID, or the event at any other boot stays a finding. `KnownError.seconds` takes
    subjects, and two entries may share a provider and an id when their subjects differ.
  - Restart 2 of the second restart phase, the second after the feature update, failed in the third run on Service
    Control Manager 7030: "The Printer Extensions and Notifications service is marked as an interactive service.
    However, the system is configured to not allow interactive services." Windows ships that service marked so, and
    NoInteractiveServices defaults to 1, so no service runs interactively; services cannot interact with a user as of
    Windows Vista (Microsoft's Interactive Services). The entry names that service only, at any boot; another
    service's 7030 stays a finding.
- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): a release needs a passing soak record of each
  supported macOS major, a Mac on 26 and one on 27.
- Amended by [ADR-0221](0221-current-and-previous-macos.md)'s amendment of 2026-12-04: no Mac on 26 is kept, so a
  release needs one passing soak record, made on the macOS the release Mac runs.
- Point 17 is rewritten in place by [ADR-0230](0230-releases-built-and-hosted-on-github.md) on 2026-12-05: the release
  job on GitHub Actions runs the gate, the record's macOS is the major of the SDK the release builds with rather than
  the major of the machine that builds, and `scripts/release` is no code input.
