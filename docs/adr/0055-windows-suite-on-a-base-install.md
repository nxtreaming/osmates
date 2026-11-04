# ADR-0055: The Windows suite runs on a clone of a base install

- Status: accepted. Roadmap QA-08. [ADR-0053](0053-disk-image-copies-take-the-clone-work.md) adds FX-21's eight disk
  steps, their bounds and the fragmented disk they need to point 1, has the revert delete its snapshot, and updates the
  reasons that named FX-21 in point 8 and the consequences. [ADR-0058](0058-windows-accessibility-tree.md) adds the
  `elements` step after `clipboard`. [ADR-0059](0059-usb-remote-wakeup.md) has `keyboard-bugcheck` judge by the boot
  after the keys and its Kernel-Power 41, as the misses on a kept clone were the previous run's WER 1001 lost from
  Windows' event log and not lost keys, and adds `keyboard-wake` to point 1. [ADR-0056](0056-ssh.md) adds the step
  `ssh` after `network` to point 1, and has `stops` start the display's minute from a key.
  [ADR-0057](0057-device-ids.md) adds the `device-ids` step after `smbios` to point 1, 41 steps in all. Roadmap FX-31
  adds to point 1, in place, that the first start's restart can cut the agent's update short, which the worker sends
  again. [ADR-0062](0062-share-reads-that-viofs-fails.md) adds `shares-reads` after `shares` to point 1, 42 steps in
  all, and names FX-25 in `shares`' known issue. [ADR-0060](0060-stops-wait-for-windows-servicing.md) adds
  `restart-loop` before `bitlocker` and `servicing-stop` last, which runs from the ISO or when named, 44 steps in all,
  and replaces the consequence that update work cannot hold the shutdowns the suite times: the runner still turns
  automatic updates off, and `servicing-stop` stages an update on purpose.
  [ADR-0065](0065-windows-clock-keeps-local-time.md) adds `clock` after `smbios` to point 1, 45 steps in all.
  [ADR-0066](0066-keys-at-a-measured-pace.md) adds `typing` after `keyboard-wake` to point 1, 46 steps in all.
  [ADR-0018](0018-hypervisor-engine.md) (roadmap FX-10) adds `restarts` after `stops` to point 1, which runs from
  the ISO or when named, 47 steps in all.
  Roadmap FX-16 and FX-02 add to point 10, in place, that one run at a time registers `osmatesd`, and that the
  integration tests end their machines with a forced stop and fail a test whose machine it does not end stopped;
  evidence: on 2026-10-22, while a `make integration` ran, a second one printed the first's checkout, pid and start and
  waited, `lockf -t 0` answered 75, and a `swift test` started by hand took the lock in the second a hold by hand let it
  go; `IntegrationTests` `HypervisorEngine.carriesItsOwnDeviceIDs`, `GuestAgent`, `MultiInstanceWorker` and
  `DaemonRestart` passed with every machine their teardown stopped ending stopped, and again `AgentCore`,
  `AgentUpdate` and `DaemonRestart` at host load 40 to 80; with the cache made before the lock, `make -n` with
  main-verify's three `-o` flags plans no fetch of the test tools.
  Roadmap FX-40 adds point 11, one guest at a time: `desktop-run`, `clone`, `restart-loop` and `servicing-stop` stop the
  machine before another of the run's machines starts, and only `disk-clone-boot` and `disk-desktop-run` run a second,
  with their reason in the table. It amends point 11 and the last consequence of
  [ADR-0060](0060-stops-wait-for-windows-servicing.md).
  Part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) adds `memory-snapshot` after `snapshot-revert` to point
  1, 48 steps in all, and to point 11 that a revert waits as a start does and its new worker runs the run's own
  machine.
  [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) adds `agent-silence` and `agent-down` after
  `agent-update` to point 1, 50 steps in all. [ADR-0075](0075-disks-give-freed-blocks-back.md) adds `trim` after
  `disk` to point 1, 51 steps in all. [ADR-0076](0076-processors-caches-and-activity.md) adds `processors` after
  `smbios` and `activity` after `pause` to point 1, 53 steps in all.
  [ADR-0079](0079-snapshots-and-machine-settings.md) adds `settings-and-session` after `memory-snapshot` to point 1,
  54 steps in all, and amends point 11: `vm set` now changes a stopped machine's memory.
  [ADR-0084](0084-port-forwards-through-the-guest-agent.md) adds `forwards` after `ssh` to point 1, 55 steps in all,
  and has `ssh` reach Windows through the guest agent while its firewall drops port 22.
  [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) adds `workspace` after `file-copy` and `share-events`
  after `shares-reads` to point 1, 57 steps in all.
  [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md) adds `disk-grow` after `bitlocker` to
  point 1, 58 steps in all. Part 3 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) adds `suspend` after
  `memory-snapshot` to point 1, 59 steps in all.
  [ADR-0089](0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md) adds `agent-file` after `agent`
  to point 1, 60 steps in all. Part 4 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) adds `memory-snapshot-loop`
  after `memory-snapshot` to point 1, 61 steps in all, which a run takes only when `OSMATES_WINDOWS_STEPS` names it. It
  takes 35 to 50 minutes on a calm host and longer under load, and ISO runs of every step took up to 186 minutes before
  it, so `checksWindows` has 390 minutes.
  After group run 2, roadmap FX-40 has the suites outside Windows follow point 11: a test stops a machine before its
  clone or throwaway run starts, and ends when the machine does not stop; a test whose check needs two guests running
  at once, such as two machines on one network `osmatesd` owns, runs only with `OSMATES_TWO_GUESTS=1` and is skipped
  otherwise with its reason; the machines `OSMATES_KEEP_FAILED_MACHINES=1` keeps for a failed test are stopped. The
  step of `IntegrationTests.CloudImages.holdsADebianMachineOnAFragmentedDisk` that boots a clone beside the writing
  machine also runs only with `OSMATES_TWO_GUESTS=1`; it is the Debian counterpart of `disk-clone-boot`, which stays
  this point's exception in the Windows suite ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md) point 10).
  Checked by `IntegrationTests.AgentCore` (`clonesRunningMachines`, `runsInAThrowawayClone`),
  `IntegrationTests.CloudImages` (`reachesAMachineMadeWithoutAKey`, `holdsADebianMachineOnAFragmentedDisk`),
  `IntegrationTests.DaemonRestart.aMachineOnASharedNetworkReconnectsAfterTheDaemonRestarts` and
  `IntegrationTests.MultiInstanceWorker` (`aMachinesNameIsOnItsServiceAndOSMatesOnItsWorker`,
  `killingAWorkerFailsItsMachine`).
  [ADR-0096](0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md) adds the standard processor to the
  inputs' machine in points 3 and 4: a base whose `config.json` or manifest has none, or another, is stale.
  Point 1 is amended by [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md): the `sound` step
  comes after `display`, one more step.
  [ADR-0112](0112-the-macos-suite-runs-on-a-clone-of-a-base-install.md) amends point 8 (each system's retention sees
  only its own bases), point 9 (the choice of a base, retention and file stamps move to `IntegrationBase`, which the
  macOS base shares) and point 10 (`MacOS` runs on a base's clone unless its change touches the install). It also drops
  the manifest's `usedAt`, which no point named and nothing read.
  Point 1 is amended by [ADR-0109](0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md): the
  `host-sleep` step comes after `activity`, 67 steps.
  Point 1 is amended by
  [ADR-0113](0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md): the `wheel`
  step comes after `click`, 68 steps.
  Point 10 is amended by [ADR-0118](0118-every-release-passes-a-nights-soak-of-windows-on-the-engine.md):
  `IntegrationTests.ReleaseSoak`, which `make soak` runs, is another suite, on a base's clone of its own with 6 GiB,
  outside the step table; the update helpers `servicing-stop` uses move into `WindowsServicing` and `vm exec --detach`
  into `IntegrationEnvironment.detach`; and `IntegrationEnvironment.eventually`, `WindowsRun.showsTheDesktop` and
  `WindowsLibrary.devices` count the suspending clock.
  Points 1 and 3 are amended by
  [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md):
  the steps `typing-layouts` and `install-choices`, 70 in all, and a base that pins Pro, the ISO's language, en-US, the
  US keyboard and UTC.
  Point 1 is amended by
  [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md): the steps
  `windows-drivers` after `device-ids`, and `graphics`, `display-fallback` and `basic-display` after `display`, 74 in
  all; `keyboard-bugcheck` and `servicing-stop` check that no fall back is reported, and `snapshot-revert`, `clone` and
  `moved-bundle` read Windows' license row.
  Point 1 is amended by
  [ADR-0145](0145-a-windows-sign-in-types-once-the-login-screens-password-box-has-the-keyboard.md):
  the runner signs in once, and a sign-in that is not verified fails the step; `stops` keeps a wrong password with
  `vm password` at the login screen, checks that the next sign-in types nothing while LogonUI's OK has the keyboard,
  and restores the password; the consequence on FX-14 goes.
  Point 1 is amended by [ADR-0152](0152-a-disc-goes-in-and-out-while-the-machine-runs.md) (2026-11-04): the `disc`
  step after `sound`, 77 in all, which inserts, changes and ejects discs while Windows runs; a base made before it has
  one drive fewer and is stale.
- Date: 2026-10-14
- Evidence: `WindowsSuitePlanTests` (`selectsSteps`, `leavesTheInstallToTheISO`, `skipsForASetting`,
  `listsTheSuitesSteps`, `namesWhatMakesABaseStale`, `choosesABase`, `comparesDevicesWithoutSerials`,
  `namesABaseAfterItsInputs`, `fingerprintsTheAnswerDisc`, `fingerprintsTheVariableStore`, `endsTheRunAtAThrow`,
  `restartsAnOldWorker`, `writesTheStepLines`, `listsTheDiskSteps`,
  `runsOneGuestAtATime`); `IntegrationBaseTests` (`choosesABase`, `keepsOneBase`, moved there by ADR-0112);
  `IntegrationTests.Windows` (`makesABase`, `checksWindows`).
  On 2026-10-14 with Windows 11 build 26300's ISO:
  - `make windows-base` installed `winbase-409f8a5` in 27 min 12 s by its own clock, `install` taking 25 min 6 s. The
    base takes 18.0 GB (16.8 GiB) and its clone listed 26 devices. Run again, it named the base in 6 s and started no
    machine.
  - On a kept clone, made in 0.03 s, `first-desktop` passed in 1 min 23 s and the clone listed the same 26 devices.
    `keyboard-bugcheck` set CrashOnCtrlScroll, restarted Windows and passed in 1 min 11 s.
  - Run again on that clone, `first-desktop` was refused by its need, with the issue naming its step. In five more
    runs `keyboard-bugcheck` passed 3 times without a restart and missed twice: `input_actions` took the keys and
    the step counted no new WER 1001 0xE2 event in 300 s. The worker's log shows Windows' crash dump writer opening
    the disk 26 to 33 s into each of those runs, the misses too, so Windows bugchecked every time and the step's
    check missed it (FX-23). The engine's USB keyboard declares no remote wakeup, which FX-23 also adds.
  - An unknown step, `OSMATES_WINDOWS_BASE=auto` without the ISO or with no base, and windev as a base and as a
    machine were refused before any machine started; windev's `disk.img` and `nvram.bin` stayed as they were.
  - The base's `disk.img` and `nvram.bin` stayed as they were through every run on its clones.
  - With a copy of the manifest changed one field at a time, the base was refused before any machine started for its
    ISO, firmware code and version, variable store, answer disc, machine defaults, age, a changed `disk.img`, a
    snapshot, an unreadable manifest and a bundle the tree cannot list, each naming its reason.
  - With one device line of the manifest changed, a base run stopped in `agent`, printed the `+` and `-` lines and
    marked the base; the next base runs were refused before any machine started.
  On 2026-10-15, on the same tree, whose table had 28 steps before `keyboard-layouts` came with WG-04
  ([ADR-0054](0054-keyboard-shortcuts-and-layouts.md)):
  - The ISO run passed 28/28 in 41 min: `install` 22 min 1 s at a host load of 3 to 7, `first-desktop` 19 s,
    `keyboard-bugcheck` 21 s.
  - A base run passed 27/28 with `install` skipped and its reason in the output and `windows-run-*.json`, in 21 min 34
    s. Clone plus `first-desktop` took 159 s, 19.7 min less than the ISO run's 1,340 s, at a host load of 26 to 45.
    Another base run on that tree took 78 s, 21.0 min less, and then hit the viofs read failure in `shares`. The
    clone's `disk.img` held 26.4 GB, 20.4 GB of it shared with no other file.
  - On a kept clone every step but `install`, `first-desktop` and `keyboard-bugcheck` passed in one run, and passed
    again in a second, which three invocations covered. In the second, `stops` signed in once, 17 s after a cold
    start and 4 s after the login screen showed: the guest's Security log has no 4625 for it, so no password reached
    LogonUI, and a sign-in 45 s later logged on. `shares` hit the viofs read failure there too.
  - `display...pause` ran in the table's order, `first-desktop` on a kept clone was refused by its need, a worker
    older than the build was restarted, and an issue or a throw in `clipboard` named its step.
  Later on 2026-10-15, on a tree with WG-04 and the 29 steps:
  - `OSMATES_WINDOWS_BASE=auto` still took `winbase-409f8a5`, and its clone listed the same 26 devices.
  - On a kept clone `stops`, `shares`, `keyboard-layouts` and `snapshot-revert` passed in two runs in a row,
    `keyboard-layouts` in 1 min 49 s and 1 min 17 s. In the second run the first sign-in after the revert's boot was
    lost, and the runner's second was verified.
  - A base run then failed in `stops`: its first stop was cut at the grace while Windows Update downloaded, and the
    step's next start found the machine still stopping, so 20 steps did not run. On two fresh clones of windev with
    `NoAutoUpdate` set 16 and 41 s after the start, Windows Update found 0 updates at each of its scans and downloaded
    nothing, and a stop 4 and 6 minutes after the start, and another after a restart, took 3 to 5 seconds.
  On 2026-10-15 and 16, on the final tree, with automatic updates off:
  - `make windows-base` named `winbase-409f8a5` in 7 s and started no machine. With one device line of the manifest
    changed, a base run stopped in `agent` and marked the base, and the next base runs were refused.
  - A base run passed 28 steps with `install` skipped, in 26 min. Clone plus `first-desktop` took 86 s at a host load
    of 4 to 5. Two base runs before it failed only `disk`'s 60,000 IOPS, at a load of 10 to 14.
  - The ISO run passed 29/29 in 62 min: `install` 36 min 17 s at a load of 5 to 26 with up to 17.8 GB of swap,
    `first-desktop` 41 s. The base run's clone plus `first-desktop` came 35.5 min under it, and 20.9 min under the
    ISO run of 2026-10-15.
  - On a kept clone every step but `install`, `first-desktop` and `keyboard-bugcheck` passed in two runs in a row,
    one invocation each. `keyboard-layouts` alone took 1 min 46 s.
  - `keyboard-bugcheck` passed in the three base runs and the ISO run, in 20 to 23 s.
  - Every timed stop came in under 28 s; the first on a fresh clone took 12 and 13 s.
  On 2026-10-22 (roadmap FX-40), base runs on clones of `winbase-dd8add0`, with the Mac's `OSMatesWorker` processes
  sampled about every second and the library's machines about every 2 s:
  - `clock`, `device-ids`, `restart-loop`, `bitlocker`, `keyboard-layouts`, `snapshot-revert`, `clone` and
    `moved-bundle` passed in one run, and `servicing-stop` in a run of its own. One worker and one machine ran at any
    moment: `restart-loop`'s two clones and `clone`'s clone with the machine stopped, `servicing-stop`'s clone once the
    machine had stopped for the last time.
  - `stops`, `desktop-run`, `disk-clone`, `disk-clone-boot`, `disk-clone-delete`, `disk-desktop-run` and
    `power-button` passed at a host load of 3 to 7. A second worker ran only while `disk-clone-boot` booted its copy,
    38 s, and while `disk-desktop-run` ran `osmates run`, 2 min 7 s, each step printing its reason; a second machine
    was up for 38 s and 2 min 3 s of those.
  - Main's test code and app, in the same hold of the VM lane, had two machines up for 63 s in `desktop-run`, 6 min 40 s
    in `restart-loop` and 82 s in `clone`.
  - A start of the machine to its agent took under 20 s. Step times are not compared with main's: the runs selected
    other steps, so a step began with the machine in another state, at host loads from 3 to 54.
  - In both `servicing-stop` runs the clone's agent lost its connection about 20 s into the clone's first start, which
    ended the update's copy into it at 34% and at 19%. With the copy made again the step passed in 24 min 57 s, 10 min
    25 s of it from the clone's start to its stop over the update, after the machine's part, where the clone's DISM
    used to run beside the machine's.
  - Swap in use, 2.7 to 5.5 GB, and free memory, 31 to 38%, followed the rest of the host's work in every run.
  On 2026-10-23, on clones of the same base, with the check at each step's end:
  - `desktop-run` passed in 2 min 48 s, `osmates run`'s clone up alone.
  - In `servicing-stop` a wait for the clone's login screen or a signed-in user did not keep the copy whole: it ended
    at 7%, 25 s into the start. Windows restarted once at each clone's first start (point 1), after the agent had
    first answered: the run's machine, a clone of the base, 19 and 20 s after, and a clone of a running clone, started
    alone, 15 s after, before its login screen showed. The step now waits for that restart.
  - The copy after the restart is not checked on a guest yet. At host loads up to 110, with 32 to 60 GB free and the
    disk images in 147,000 to 160,000 pieces, the machine's own DISM never ended in one run, and copies into the
    machine and into such a clone after its restart stopped at 15% and 21%, with no restart, when the agent did not
    answer in time.
  On 2026-10-24, on the tree rebased onto d4e4916 and a base `make windows-base` made from it, 26 devices:
  - Every step that starts another machine passed but `servicing-stop`. `disk-clone-delete` passed on its second run;
    in the first, at a host load of 26 falling to 7, the trash emptied in 305 s, over the 300 s it allows.
  - One worker ran a machine at any moment, but in `disk-clone-boot` for 43 s and `disk-desktop-run` for 100 s.
  - In `servicing-stop` the machine's part passed, the next stop in 17 s. The clone's first start then did not load
    Windows' disk driver within the minute `--wait agent` gives, so the copy after the restart is still not checked.
  - In six rounds on fresh clones of the base, one machine up at a time, five clones taken while their source ran
    answered 13 to 16 s after their first start. The sixth spent 58 s in Windows Boot Manager first, the TianoCore logo
    on its screen and one vCPU busy, and its agent answered 67 s after the start. Six clones of the same sources,
    stopped, answered in 14 and 15 s. Main's code failed the same way in `servicing-stop` on 2026-10-23, and in the
    copies of the running machine that `desktop-run` and `disk-clone-boot` booted in earlier runs; one log kept from
    those had Windows' disk driver 116 s after the worker started. `servicing-stop` now clones the machine stopped.
  - With that change `servicing-stop` passed alone in a base run in 30 min 41 s, at a host load of 5 to 17. The clone
    started once the machine had stopped for the last time, its agent answered 11 s after the start, and the update's
    copy into it after its first restart completed. One worker ran at any moment; swap peaked at 7.8 GB and free
    memory fell to 26%.

## Context

`IntegrationTests.Windows` was one test that installed Windows from the ISO and then ran every check on that machine
in a fixed order. Several checks leaned on what an earlier one left: the revert looked for the file the copy check
wrote, the moved bundle needed BitLocker from its own check, the keyboard's bugcheck needed a setting the power
button's restart loaded, the click landed on the window the paste opened. Setup took 26 minutes in WE-13's run. The
whole suite passed in 43 and 47 minutes, and a failing run took 79 on a busy host. A fix to a check after the install
could be tried only by a whole run, and 19 reruns after a fix were full installs. Most Windows failures were in those
checks, such as PowerShell that read the clipboard wrong, found after 100-minute runs.

`vm clone` of a stopped machine clones its files with `copyfile(COPYFILE_CLONE)`, so the clone shares their blocks and
is ready in seconds ([ADR-0033](0033-clones-and-runs.md)). It keeps the firmware the source was installed with, its
variable store and its TPM state. It gets a new identifier, MAC address, SMBIOS UUID and serial, new serials for its
USB serial port, battery and optical drives, and a new NVMe namespace UUID ([ADR-0039](0039-hypervisor-smbios.md)).
The keyboard, the tablet and the NVMe controller keep their serials.

A machine that `vm create` left and nobody started holds what Setup and the first logon did: the drivers, the
services, the account and its scale, the agent, the Secure Boot store, and the servicing that the first boots finish.
Its first start signs in by itself, as a fresh install's does, since Setup's one automatic logon ended in the first
logon's shutdown. Only the creation is missing from it: the bundle's files, the answer disc that booted Setup, the ISO
left as it was, and the CLI's defaults.

No clone shows some things:

- events Setup stamped with its own clock, which are in the past for a clone started days later;
- the agent's first install from the answer disc, where a clone of an older base gets an update instead
  ([ADR-0040](0040-guest-agent-updates-itself.md));
- how `vm create` drives Setup.

What a clone is depends on what its base was installed with. The firmware comes from Debian's archive when a machine
is created ([ADR-0018](0018-hypervisor-engine.md)), so it can change without a commit. The variable store, the answer
disc and the machine's defaults come from the tree. The devices Windows lists come from the engine, and only a boot
shows them.

APFS makes a new clone's first write wait 5 to 11 seconds, and deleting a file that shares blocks with a running disk
held that machine's I/O for up to 29 seconds (roadmap FX-21).

From the ISO, the machine's first start comes seconds after Setup. A clone's comes days after its base's install, and
Windows catches up on the servicing it missed. In one, a day after the install, Windows Update scanned a minute after
the sign-in, installed two updates and was downloading a third when `stops` asked the agent to shut down three minutes
later. Its preshutdown held the shutdown for 18 seconds (SCM 7043), and the worker cut the machine at 30 seconds. The
first of these stops on nine fresh clones took 5 to 30 seconds, two of them cut; from the ISO it took 10 and 11. On a
clone of windev started a day after windev last ran, a stop took 4 seconds, 11 during a search for updates, and was cut
at 30 while Windows Update downloaded with the Windows Modules Installer running. Waiting for the work to end does not
bound the stop: on a fresh clone of windev, and on that one after its search, the Windows Update and Modules Installer
services ran for all of the 8 and 10 minutes watched, and with the Modules Installer running a stop was cut once and
took 9 seconds once. `WindowsUpdateManager`'s `IsWorking` stayed true, or turned true and false, while the Windows
Update service was stopped.

Some steps started another Windows machine beside the run's: `desktop-run` and `disk-desktop-run` booted
`osmates run`'s throwaway clone, `clone` and `disk-clone-boot` a clone, `restart-loop` each of its two clones, and
`servicing-stop` staged its update on the machine and a clone at once. Each clone of a base has the base's 8 GiB and 4
vCPUs. On 2026-10-22 four of the suite's Windows machines were up at once on the Mac with 24 GiB and 12 cores it runs
on, swap reached 10.4 of 11.2 GB, and the person's own work on that Mac lagged. A check that needs two machines running
at once is the running machine's writes while a copy of it boots, which FX-21 measures in `disk-clone-boot` and
`disk-desktop-run` ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)).

## Decision

1. **Named steps.** `checksWindows` runs the 60 steps of `WindowsSuitePlan.steps` in order, each with an id, a kind,
   what it needs and the setting it needs, if any; the integration tests give each its body.
   - `install` is the only step a clone cannot run: `vm create` from the ISO, the bundle's files, Setup's discs gone,
     the firmware's first boot from the answer disc, the ISO unchanged, the CLI's clipboard default.
   - The runner starts the machine, waits for the agent, signs in and wakes the display for the steps that need it.
     A machine's first start restarts Windows once, which ends the agent's first connection, and signs in by itself,
     so the runner waits for that desktop, as `first-desktop` does, before it asks the agent. A clone's agent, older
     than the build, is being updated when that restart comes in some runs; the worker sends the update again after
     the boot ([ADR-0040](0040-guest-agent-updates-itself.md) point 10, roadmap FX-31). It signs in up to
     three times, as `osmates run` does ([ADR-0041](0041-programs-on-the-users-desktop.md)), and the step's line
     names each sign-in that failed. Each failed sign-in it tries again is a known issue that names FX-14. It
     refuses a step whose need it cannot meet, such as BitLocker for `moved-bundle` or a first start on a machine the
     run did not make, and the run goes on.
   - `stops`, `secure-boot`, `keyboard-layouts` and `snapshot-revert` restart Windows and sign in again through the
     runner too. What they check of the stop and the restart stays the same.
   - The runner turns automatic updates off on the run's machine as soon as its agent first answers: "Configure
     Automatic Updates" disabled, through the registry value Microsoft documents for it, `NoAutoUpdate`. Windows'
     shutdown waits for the update work it has started, which can outlast the grace
     ([ADR-0049](0049-shut-down-through-the-guest-agent.md)) that `stops` and `power-button` check against 28 s, and a
     clone's first start catches up on the days since its base was made. A stop that misses 28 s waits for the
     worker's cut at the grace, so the step's other checks and the steps after it still run.
   - A step sets up the cheap state it checks and compares with what it read at its start, so it runs alone and again on
     the same machine. The revert writes its own file, names its snapshot after the run and deletes it once its checks
     are done, the agent's update counts from the step's start and its replacement from the run's start, the keyboard's
     bugcheck compares the boot with the guest's clock before its keys, `stops` presses a key and waits for Windows to
     report the display on before it shortens the display's timeout, the clipboard removes the file it makes over the
     limit before making it again, the bugcheck's setting is armed with a file that says when, the display reads the
     worker's log from its sign-in on and the newest GPU driver's start, the paste adds a number of its own, since
     Notepad restores earlier text, and closes Start's search and Notepad, the click opens its own window, the
     keyboard's layouts put the US hardware layout back and restart first when an earlier run stopped between its two
     restarts, and end a recorder such a run left, and fio is installed once.
   - `shares` hashes the share's 1 GiB file in 1 MiB reads. A read of the share that viofs fails with "Error
     performing inpage operation" is read again, up to three reads in all, and each failure is a known issue
     ([ADR-0043](0043-shared-folders.md)). `shares-reads` shares a folder `reads` of its own with a 1 GiB file, reads
     it with two readers and an agent copy at once, checks every hash, and records FX-25's in-page error as an
     intermittent known issue ([ADR-0062](0062-share-reads-that-viofs-fails.md)). `share-events` checks that a Mac
     edit reaches a `FileSystemWatcher` in the guest within a second and leaves the Mac file's time as it was.
     `workspace`, after `file-copy`, pushes a small repository with a link, checks that the account owns every item
     and that `git status` as the account at its desktop is clean, and applies the guest's changes on the Mac
     ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md)).
   - `agent-file`, after `agent`, reads the installed agent's version resource and signature status, scans it with
     Defender and looks for Code Integrity's blocks of it, and notes Smart App Control's state
     ([ADR-0089](0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md)).
   - `ssh`, after `network`, adds OpenSSH Server with Microsoft's line from `osmates ssh`'s error and checks the
     machine's key and the firewall rule ([ADR-0056](0056-ssh.md)). On a machine that has the server from an earlier
     run it stops it and sets it to Manual first, and checks the stopped server's line.
   - `trim`, after `disk`, writes 5 GiB on C:, so it needs that room in the guest and on the Mac, and checks that
     what Windows deletes and retrims leaves `disk.img`. It turns delete notifications off for one delete and puts
     `DisableDeleteNotify` back to 0 also when it fails ([ADR-0075](0075-disks-give-freed-blocks-back.md)).
   - FX-21's eight steps, `disk-fragment` to `disk-compact`, run between `trim` and `bitlocker`
     ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)). `disk-fragment` fragments the disk on the host
     with the machine stopped. The others need a disk in more than 400,000 extents, which the runner fragments the
     same way first when it is not. Each starts its own load and waits for a quiet host. `disk-snapshot` deletes the
     disk steps' earlier snapshots first and leaves its own, `disk-clone` leaves its copy, and `disk-clone-boot`,
     `disk-clone-delete` and `disk-snapshot-delete` take a copy or a snapshot first when there is none. The run
     deletes the copy at its end. The table gives each step's bounds on the guest's writes: a second from a mark to
     the step's return and the load's next pass for `disk-snapshot`, `disk-clone` and the two deletions, 10 seconds
     for `disk-clone-boot` and `disk-desktop-run`, and 10 seconds while the trash removes what a deletion or the run
     left.
   - `clock`, after `smbios`, checks Setup's clock from the ISO and on a base's clone, then with W32Time disabled a
     cold start, a change of zone, a restart and a start in that zone, and puts the zone and W32Time back; it leaves
     the machine stopped ([ADR-0065](0065-windows-clock-keeps-local-time.md)).
   - `processors`, after `smbios`, compares WMI, `GetLogicalProcessorInformationEx` and `EnumSystemFirmwareTables`
     with the vCPU configuration's caches ([ADR-0076](0076-processors-caches-and-activity.md)).
   - `device-ids`, after `clock`, stops the machine, starts it once with the worker's `TestSerialPortIDs` for its
     clone, then stops it ([ADR-0057](0057-device-ids.md)).
   - `activity`, after `pause`, spins every vCPU for 40 s and reads `vm info` every 5 s, then takes and deletes a
     snapshot with memory, so it needs `memory-snapshot`'s room ([ADR-0076](0076-processors-caches-and-activity.md)).
   - `suspend`, after `memory-snapshot`, suspends the machine while Notepad holds typed text, checks that `vm stop`
     refuses it, restarts osmatesd and finds it suspended, resumes it with `vm start` and checks the text, its uptime,
     its generation and its clock, then suspends it again through the worker's Quit
     ([ADR-0064](0064-hypervisor-memory-and-suspend.md)).
   - `settings-and-session`, after `memory-snapshot`, takes a snapshot and checks its screen, has an MCP session
     write a file, undoes the session with `vm undo-session` and checks the file is gone, reverts to the snapshot the
     undo saved and checks the file is back. It then stops the machine, changes its CPUs and memory with `vm set`,
     starts it and checks what Windows sees, stops it, puts both back and starts it again. It prints how long the
     agent's first and second `vm_exec`, a full-size `vm screenshot` and the undo took. It deletes the snapshots it
     took and leaves the clone running with its own hardware ([ADR-0079](0079-snapshots-and-machine-settings.md)).
   - `restarts`, after `stops`, has Windows restart itself 20 times, about 7 minutes. Each restart must start
     Windows Boot Manager on the console within 120 seconds, and the agent must answer again. When Boot Manager
     does not start, the step forces the machine off, so the steps after it start it again
     ([ADR-0018](0018-hypervisor-engine.md)). It runs from the ISO, and from a base or on a kept clone only when
     `OSMATES_WINDOWS_STEPS` names it.
   - A step whose setting is unset is skipped and names it. `make integration` sets them all. The power adapter's
     check stays inside `power-supply`, behind `OSMATES_PULL_ADAPTER`.
   - `keyboard-bugcheck` stays strict: it sends the keys once and never again. It must pass in the base run and the
     ISO run, and twice in a row on a kept clone. It judges by the boot that follows the keys and that boot's
     Kernel-Power 41 ([ADR-0059](0059-usb-remote-wakeup.md)).
   - `keyboard-wake`, after `click`, sends keys and a move after 10 minutes without input, on Windows' defaults and
     with HID selective suspend on ([ADR-0059](0059-usb-remote-wakeup.md)).
   - `typing`, after `keyboard-wake`, turns Notepad's Spell check off on the clone and leaves it off, then types 1000
     characters into Notepad four times through `vm type` and four through `type_text`, each exact and within 30 s
     ([ADR-0066](0066-keys-at-a-measured-pace.md)).
   - `agent-silence`, after `agent-update`, holds the agent's service in a debugger for 45 seconds while a job runs
     `ping -n 61`: the job succeeds with 61 replies, the agent's PID stays the same, and the machine's events say the
     agent stopped answering and connected again. `agent-down` stops the agent's service for two minutes: `vm exec`
     exits 125 within 75 seconds with the reason, and answers again once the service is back
     ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)).
2. **Three modes.**
   - `OSMATES_WINDOWS_ISO` alone installs, as before.
   - `OSMATES_WINDOWS_BASE=<base>` or `auto` needs the ISO too. It clones the base with `vm clone --clipboard off`,
     skips `install`, runs the rest and deletes the clone.
   - `OSMATES_WINDOWS_MACHINE=<name>` runs on a kept clone of a listed base, cloned first when a base is named too. A
     running one whose worker is older than the build is restarted; the identifier of a stopped one's last worker
     counts for nothing. By default it runs every step but `install`, and `first-desktop` only when the run made the
     clone.
   - `OSMATES_WINDOWS_STEPS` takes ids, `a...b`, `a...` and `...b`, comma separated; an unknown id fails the run
     before any machine starts.
3. **The base.** `make windows-base` installs Windows from the ISO as `winbase-` and 7 hex digits of the fingerprint
   of its inputs, which fits Windows' 15-character name, and runs `install` and `secure-boot-store` on it.
   - It never starts the base. It boots a throwaway clone once, to the desktop and the agent, to list the devices
     Windows sees, and deletes it.
   - It writes `integration-base.json` into the base's bundle, with the inputs, the size and modification date of
     `disk.img` and `nvram.bin`, and the devices. `vm clone` does not copy that file and `vm delete` removes it.
   - When a base already matches, it names it and installs nothing.
   - A base has that name, the manifest, a Windows configuration, no origin and the suite's account. windev has none
     of these, so it is never a base, and never a machine for the steps, which turn BitLocker on, bugcheck Windows
     and move the bundle.
4. **Stale.** The suite refuses a base before any machine starts, naming every reason, when:
   - the ISO's SHA-256 differs;
   - the firmware a new machine gets now differs, or its `firmware.fd` changed;
   - the initial variable store differs: the template with the Secure Boot store and Setup's `BootNext`, rebuilt
     with a fixed date;
   - the answer disc differs: the answer file for the suite's account, password and scale, the drivers' and WinFsp's
     pinned files, the Setup files and the boot option;
   - its CPU count, memory, disk or display differ from the Windows template;
   - the tree cannot list it;
   - its `disk.img` or `nvram.bin` changed since it was made, or it has a snapshot. A compacted base counts as
     changed;
   - it is older than 30 days, since the account's password expires after 42 by default (roadmap FX-15);
   - a run marked it for other devices.
5. **Devices.** Once per run, when its machine first answers, the runner reads the PCI, USB, ACPI, HID, SCSI and
   display devices Windows lists, by class, first hardware ID and location, once two reads 15 seconds apart agree.
   There is no instance ID or serial in it, so a clone's new serials do not count.
   - A clone, or a fresh install with a base's inputs, that lists other devices marks that base. A base run then
     stops before its first step that needs the agent; `make windows-base` makes the base again.
   - On a kept clone the difference is only printed.
   - This is how a change to the engine's hardware shows.
6. **Not inputs.**
   - The agent's build: the app replaces it at the clone's first connect and installs it as a first install does.
   - The engine's behaviour behind the same hardware, since the clone runs the tree's engine.
   - How `vm create` drives Setup, the agent's first-logon `display`, and Setup's own clock.
   A change to these runs from the ISO. So does the last run of every change; no base run counts as one.
7. **Output.** A header names the mode, the machine, and the base with its ISO, date and tree, and says a base run is
   not a fresh install. Each step prints one line: passed, failed with its number of issues, skipped and why, not
   selected, or, for a step that would run, not run after a step that threw. An issue recorded in a step names the
   step, through a trait whose issue handler holds the test's ledger. `windows-run-<machine>.json` lists the mode,
   the base, the devices' result, the disk's size and every step's result and time.
8. **Retention.** One base stays, the one that matches the tree. A base that runs, or whose clone runs, is never
   deleted, since APFS would free its blocks under that machine's writes
   ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md)). The suite never stops a base or its running
   clone: `make windows-base` asks for it to be stopped, and a running base is never cloned. Unfinished bases go, and
   so do bundles with a manifest that the tree cannot list.
9. **Where the code is.** What decides is pure and lives in `OSMatesTesting`, beside `PrivacyLog`:
   `WindowsSuitePlan` (the table of steps, the selection, the plan, the worker's restart, the sign-ins, the report's
   lines, which of the run's machines are up beside another) and `WindowsBaseManifest` (the fingerprint, staleness,
   the devices' difference, the choice of a base and retention). Its tests run with the other unit tests in
   `make test` and the Xcode plan ([ADR-0038](0038-xcode-test-plan.md)). The steps' bodies and everything that touches
   a machine stay in `OSMatesIntegrationTests`.
10. **Other suites.** `INTEGRATION_FILTER` picks the suites or tests `make integration` runs. `HypervisorEngine`
    installs nothing and needs no base. `MacOS` keeps its install, which takes minutes.
    - Runs share the user's `osmatesd`, its LaunchAgent and the library, and register, restart and kill the daemon. So
      `make integration`, `make windows-base`, `make contract` and `make uitest` run under `lockf -k` on
      `com.osmates.OSMates.integration.lock` in the user's temporary directory, build included. What a run reads from
      `.cache`, the test guest and the Windows tools, is made before the lock by the make the caller started, as a
      caller's `make -o` reaches no make that one starts. A second run says which checkout and process hold the lock
      and waits for it. A test process started without make takes the same lock with `flock(2)` before it registers
      the daemon, and keeps it until it exits. After each daemon kill the tests check that the daemon runs from their
      build (roadmap FX-16).
    - A test's teardown leaves a machine the test ended as it is, and stops any other with `vm stop --force`, which ends
      it stopped at once, also when its worker does not answer ([ADR-0060](0060-stops-wait-for-windows-servicing.md)
      point 3). A machine it does not end stopped, or whose worker still runs 30 seconds later, fails the test; only
      then is the worker killed. Library machines are deleted after that stop, and a delete that fails fails the test
      (roadmap FX-02).
11. **One guest at a time** (roadmap FX-40). Before the runner or a step starts one of the run's machines, its own or
    one named after it, and again when a step returns, the runner waits up to 30 seconds for the run's other machines
    to stop. One still up, in any state but stopped or failed, fails the step and ends the run: a step that leaves a
    second guest running is a defect of the step, and the check at its end names it.
    - `desktop-run` stops the machine, and `osmates run --desktop` boots its throwaway clone alone. The step needs the
      agent only, which has the runner turn automatic updates off before the clone is taken.
    - `clone` clones the machine while it writes and checks it, stops it, starts the clone alone for its identity and
      stops it, then starts the machine again and deletes the clone while it writes.
    - `restart-loop` stops the machine and runs its two clones one after the other.
    - `servicing-stop` stops the machine, clones it before the update and starts it again. It starts that clone,
      stages the update on it and forces its stop only once the machine has stopped for the last time. A clone taken
      while Windows runs has waited up to 2 minutes in Windows Boot Manager at its first start, past the minute
      `--wait agent` gives. The clone's first start restarts Windows once for its new devices (point 1), after the
      agent first answers and at times after the login screen shows, which ended copies into it, so the step waits for
      that restart and the agent's answer after it before it copies.
    - `disk-clone-boot` and `disk-desktop-run` boot a copy beside the running machine, since their check is the
      machine's writes while the copy boots. The table gives each its reason, which the run prints when it starts the
      copy. The copy has its source's memory, 8 GiB for a clone of a base, which `settings-and-session` changes with
      `vm set` and puts back ([ADR-0079](0079-snapshots-and-machine-settings.md)).
    - So `osmates run --desktop` while the machine writes, which `desktop-run` also checked, and a clone's start
      while it writes, which `clone` also checked, are left to those two steps, on a fragmented disk and within
      FX-21's bounds.
    - `snapshot-revert` and `memory-snapshot` start no other machine. A revert of the running machine stops its worker
      and starts another for the same machine, from the reverted disk or the saved memory: the run's own machine, not
      a second guest. The runner waits before each revert as before a start.

## Consequences

- A rerun after a fix skips the install, about 20 minutes, and a changed step can be tried on a kept clone in
  minutes.
- A failure that only a fresh install shows comes up only in an ISO run, the first or the last of a change.
- A base run's clone pays APFS's split of its disk at its first start, before Windows runs
  ([ADR-0053](0053-disk-image-copies-take-the-clone-work.md) point 2).
- A base takes about the space of a Windows install. A clone's `disk.img` counts the blocks it shares with its base,
  so `bitlocker` and the report give apart the blocks it shares with no other file (`ATTR_CMNEXT_PRIVATESIZE`), which
  deleting the clone frees. Until `disk-compact`, that is what the clone wrote; the compaction writes the disk's whole
  data into a file of its own, about the space of an install, and needs that room and 20 GiB more while it runs. While
  a snapshot lasts, the blocks it shares are not counted.
- A base started, written or compacted by hand is refused and made again, one install.
- A change to the hardware Windows sees costs one new base, at the first run that sees it.
- A kept clone keeps no snapshot of a run, unless the run takes `disk-snapshot` without `disk-snapshot-delete`.
- A new Windows check is a step in `WindowsSuitePlan.steps`, with its kind, needs and setting, and a body in the
  integration tests.
- A sign-in at a login screen that has just started can lose its keys, as on the kept clone of the Evidence. The
  runner's sign-ins try again, so the suite passes; FX-14 owns the case.
- The suite's machines get no automatic updates, so a run checks the Windows its ISO or base installed. How Windows
  shuts down while it services, which can outlast the grace, is not checked. A kept clone keeps the setting.
- A run has one Windows guest at a time, but for the copy's boot in `disk-clone-boot` and `disk-desktop-run`, under 3
  minutes in all: two workers for 2 min 45 s in the Evidence's run. `desktop-run` and `restart-loop` leave the machine
  stopped, so the step after each starts it once more, under 20 s to the agent, with a sign-in for a step that needs
  the desktop. `clone` starts the machine again within the step. `servicing-stop` stages the update on its clone after
  the machine's, which adds the clone's DISM, 7 minutes in ADR-0060, to the step, and stops and starts the machine
  once more to clone it stopped, under a minute.
- `clone`, `disk-clone-boot` and `disk-desktop-run` still start clones taken while the machine runs, so the boot
  manager's wait at such a clone's first start can fail them, as it failed `desktop-run` before.
