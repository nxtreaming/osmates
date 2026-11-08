# Contributing to OSMates

This guide covers how to build, where code goes and what a change needs before it is merged. The reasons
behind the rules are in [`docs/architecture.md`](docs/architecture.md) and [`docs/adr`](docs/adr).

## Setup

You need macOS 27 on an Apple silicon Mac, Xcode 27.1 or later, [rustup](https://rustup.rs) for the guest agent, and
autoconf, automake and libtool (`brew install autoconf automake libtool`), with which the first build makes libtpms
for the engine's TPM ([ADR-0022](docs/adr/0022-hypervisor-tpm.md)). The first build downloads llvm-mingw, about
125 MB, into `.build/` to link the agent for Windows; `make lint` fetches it too, since the agent's build script
compiles its version resource with llvm-mingw's `windres` and takes the product version from `MARKETING_VERSION` in
`Configs/Shared.xcconfig`
([ADR-0089](docs/adr/0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md)). Formatting uses
`xcrun swift-format` from the Xcode toolchain and `cargo fmt`. Package dependencies are resolved by Xcode and
SwiftPM, and the agent's by Cargo from `osmates-agent/Cargo.lock`; rustup installs the Rust toolchain that
`osmates-agent/rust-toolchain.toml` pins on first use.

```sh
make build          # build and sign OSMates.app
make test           # unit tests, the fuzz corpus, the agent's cargo test, and scripts/test-appcast.sh, test-cask.sh,
                    # test-release.sh and test-announce.sh
make lint           # swift-format lint, scripts/check-interface.sh, cargo fmt --check and clippy
make format         # swift-format and cargo fmt in place
make check          # make lint, then make test; run before every push
make build-tests    # the unit and UI tests built through the scheme's two test plans, as Xcode builds them
make screenshots    # the screenshot suites' PNGs in .build/screenshots/<branch>, drawn off screen
make libtpms        # libtpms and libcrypto for the engine's TPM; every target that builds Swift makes it first
make integration    # end-to-end tests with real VMs
make update-variant # the next build of this tree, which IntegrationTests.Update swaps in
make windows-base   # the Windows suite's base install, made once per change of what it installs from
make macos-base     # the macOS suite's base install, made once per image, set-up, install code or host update
make uitest         # the app's UI tests; needs Automation Mode
make contract       # real MCP clients against a machine; they call models
make fuzz           # every fuzz target for FUZZ_SECONDS, with libFuzzer, under AddressSanitizer, the agent's too
make soak           # the release soak of Windows on the engine, one night (ADR-0118)
make cask-check     # the Homebrew cask through brew style, brew audit and livecheck; needs Homebrew (ADR-0127)
```

The macOS suite runs only when `OSMATES_MACOS_IPSW` is set, to `latest`, the newest image this Mac supports, or to an
IPSW file. Alone, it installs: `osmatesd` downloads the image into its image cache once, 25.6 GB (23.8 GiB) for macOS
27.2, and the machine keeps 28.5 to 31.8 GB (26.5 to 29.6 GiB) more; while it runs, the install holds up to 35.1 GB
(32.7 GiB) with the installer's files in your temporary folder. An IPSW file is copied for the install, so it needs its
size again. A creation from macOS 27 or later then boots once more and types into its own Terminal to install the
guest agent, for a few minutes that need no answer from you; typing into its window meanwhile can disturb it
([ADR-0080](docs/adr/0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md)).
`OSMATES_MACOS_IPSW=latest make macos-base` installs a base that way, runs the creation's checks on it and keeps it
stopped as `macbase-<fingerprint>`, or names the one that already matches the tree and this Mac. With the image
setting, `OSMATES_MACOS_BASE=auto`, or a base's name, clones that base and runs every check after the creation's on the
clone, which saves the 4.5 to 21 minutes of `vm create`. A file's build is read from its `Restore.plist` before any
machine starts. A base is refused when the image's build, the account and its set-up, a file of
`MacOSBaseManifest.installCodePaths`, this Mac's macOS build or the machine defaults differ, and when it was started,
written or snapshotted; never start it. A change to how macOS installs, the creation's code in the supervisor, the
engine or the restore image's handling, runs the suite without `OSMATES_MACOS_BASE`. A change to a file of that list
makes the base stale on its own, and the next `make macos-base` makes it again, which runs the creation's checks. Once
a base is made, the image's entry in the cache can go: an install or a new base downloads it again
([ADR-0112](docs/adr/0112-the-macos-suite-runs-on-a-clone-of-a-base-install.md)). The base's set-up pins languages
en-US and en-GB, region GB, Europe/London and the Dvorak layout, each other than a Mac set up as the project's is, so the
suite's `checksTheLocale` proves the set-up set them and its typing, shortcuts, paste and sign-in all go through
Dvorak's map. `OSMATES_MACOS_LOCALE=1` beside `OSMATES_MACOS_IPSW` runs `IntegrationTests.MacOSLocale`
(`INTEGRATION_FILTER=IntegrationTests/MacOSLocale/`), which installs a French machine of its own; without it the test is
skipped, even when named
([ADR-0125](docs/adr/0125-a-new-macos-machine-takes-its-language-region-time-zone-and-keyboard-in-its-set-up.md)).
`OSMATES_UPDATE_MACOS_SOURCE`,
`OSMATES_MACOS_QUEUE_MACHINE`, whose `IntegrationTests.MacOSQueue` needs `OSMATES_TWO_GUESTS=1`, and
`OSMATES_UITEST_MACOS_MACHINE` can name the base, which each clones. The suite also checks the forwards
`IntegrationTests.MacOSForwards` checks, once its sshd runs. Its `elements` step
allows OSMates Agent to use accessibility features as a person would, through the guest's own pointer and keyboard: it
clicks macOS's request, the switch in System Settings and types the account's password; leave the machine's window alone
meanwhile. The agent's AX code has no Rust tests that run in a guest, so this step covers it. An ad hoc build, as in CI,
asks again after every build, and a guest moved between a development and a Developer ID build asks once
([ADR-0081](docs/adr/0081-macos-accessibility-tree.md)). The Windows suite installs Windows 11 for Arm from
`OSMATES_WINDOWS_ISO`, which takes about 30 minutes and up to 20 more while BitLocker encrypts the drive and Secure
Boot's servicing restarts Windows, or runs on a base's clone as described below. The Windows ISO needs the servicing of
November 2025 or later; on an older one nothing applies the 2023 Secure Boot certificates and the suite's
`UEFICA2023Status` check fails ([ADR-0051](docs/adr/0051-firmware-trust-setup-and-tpm-state.md)).
`make integration` saves the tests' attachments, such as the Windows suite's screenshot of Device security, in
`.cache/integration-attachments`. The CLI opens the image and hands it to `osmatesd` as a descriptor, so neither
`osmatesd` nor a worker reads Downloads, Documents or the Desktop
([ADR-0047](docs/adr/0047-library-window-and-machine-creator.md)); macOS may ask once for the app that runs the tests.
`IntegrationTests.Library` resets the app's and the workers' Downloads decisions with `tccutil` and checks the privacy
log for a request from `osmatesd` or a worker; allow Terminal or Xcode to write into Downloads if macOS asks. The reset
also forgets the answer for a share in Downloads ([ADR-0043](docs/adr/0043-shared-folders.md)), which macOS asks again
at the machine's next start; the test fails while a machine with shares runs. `IntegrationTests.CloudImages`,
`IntegrationTests.MacOS`, the Windows suite's `ssh` step and the library's SSH UI tests connect from the Mac to guests
with ssh: allow Local Network once for the app macOS names, the terminal that runs `make integration` or OSMates
([ADR-0056](docs/adr/0056-ssh.md)). They leave `~/.ssh` alone, and reach machines through a configuration of their own
that includes OSMates'. `IntegrationTests.PortForwards` and the Windows suite's `forwards` step listen on the Mac's
loopback at ports 18000 to 18010 and 15300 to 15302, and fail when another program holds them.
`IntegrationTests.HostLoopback` and the Windows suite's `host-loopback` step bind UDP and TCP on the Mac's loopback, the
machine network's `.1`, its LAN address and the wildcard at 11 ports from a random base between 20000 and 40000. The
Linux guest sends raw frames to them as root; the Windows step connects with `TcpClient`. Only the test process judges
what arrived
([ADR-0153](docs/adr/0153-a-guest-never-reaches-the-macs-loopback-and-host-is-the-mac-at-any-other-address.md)). `forwardsThroughMCP`
opens the question's link, as the notification's click does, and answers it in the Agent Question window when the
terminal is trusted for Accessibility; otherwise it records a known
issue, the person's check, and adds the forwards from the command line. `OSMATES_MACOS_MACHINE=<machine>` adds
`IntegrationTests.MacOSForwards`, which forwards ports 12222 and 15310/udp to a macOS machine with Remote Login, and
stops the machine again when it started it ([ADR-0084](docs/adr/0084-port-forwards-through-the-guest-agent.md)).
`make integration` downloads fio 3.43 for Windows into `.cache/test-tools` and checks its SHA-256: the Windows suite
measures the disk with it. fio is GPLv2 and only for the tests; it is not committed or put in the app. Its thresholds
need a quiet host with memory to spare, since the disk image goes through the host's page cache. The `disk` step then
reads once more while the test keeps every processor of the Mac busy, and needs 70 percent of its quiet best
([ADR-0070](docs/adr/0070-engine-threads-run-at-user-initiated-qos.md)).
`make integration` builds the Windows suite's graphics probes into `.cache/graphics-probes` with llvm-mingw, and
downloads Microsoft's WebView2 SDK 1.0.4314.35 from nuget.org into `.cache/test-tools/webview2`, checked against its
SHA-256: the `graphics` step runs them on the guest's desktop, installs Microsoft's Compatibility Pack from the Store
with winget for a while and removes it again. Neither is committed or put in the app
([ADR-0114](docs/adr/0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md)).
`make integration` downloads alsa-utils and the six libraries it needs from Ubuntu's resolute release into
`.cache/test-tools/alsa` once, each checked against its SHA-256: `IntegrationTests.HypervisorEngine.playsAndRecordsThroughUSBAudio`
installs them in its Ubuntu guest from its seed disc. That test and the Windows suite's `sound` step have a Debug worker
play into a file and record from one through its `TestSound` default, keyed by machine, which only a Debug build reads;
the step deletes it after. The step then plays an inaudible tone through the Mac's default output, and records through
the Mac's microphone only when macOS already allows the worker, never asking.
`IntegrationTests.CoreAudioSound` plays silence on the Mac's default output, and records from its default input only when
macOS already allows the test process ([ADR-0099](docs/adr/0099-engine-machines-play-and-record-through-a-usb-audio-device.md)).
The macOS suite's sound step plays a system sound at a twentieth of the guest's volume and watches Core Audio's process
objects for the framework's service, `com.apple.Virtualization.VirtualMachine`, which runs every machine's sound on
Virtualization.framework: run one guest at a time. Its steps with the Mac's microphone run only when macOS already
allows the worker and the Mac has an input. Without the grant the run prints that only the Mac's side proved the
silence; on a Mac without an input, that neither side proved it and the unit tests do
([ADR-0144](docs/adr/0144-a-macos-machine-on-virtualization-plays-and-records-with-the-sound-it-started-with.md)).
`IntegrationTests.HostSleep` and the Windows suite's `host-sleep` step feign the Mac's sleep for their machine alone
through a Debug worker's `TestHostSleep` default, keyed by machine, `asleep` or `awake`, which only a Debug build reads
and only its changes count; they delete it after. Each deletes its guest's default route once, before a sleep, and
reads the worker's keep-awake assertion from `pmset -g assertions`. Real sleeps need a night: `sudo
scripts/schedule-wakes.sh HH:MM`, the only root step, schedules 135 wakes from that time, and
`swift scripts/sleep-cycles.swift --cycles 50 --keep-awake-from 26 <machine>...`, started in the background, sleeps the
Mac with `pmset sleepnow` between them, 50 short sleeps and a long one a machine, one machine at a time, and stops at the
first key or click; with `--injected` it holds the machines through `TestHostSleep` instead, at any time, and deletes
it when it fails, ends or gets SIGINT, SIGTERM or SIGHUP, and with `--dry-run` it prints the plan for the
`pmset -g sched` lines on its input, which `schedule-wakes.sh --dry-run HH:MM` prints without root
([ADR-0109](docs/adr/0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md)).
`make integration` also builds the state probe, `OSMatesStateProbe`, into `.build/state-probe` and signs it ad hoc with
the hypervisor entitlement: `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC` saves a small machine's
vCPUs and GIC with it in one process and restores them in another
([ADR-0064](docs/adr/0064-hypervisor-memory-and-suspend.md)) and checks that the save and the restore's read leave the
pages it never wrote untouched ([ADR-0097](docs/adr/0097-the-engines-guest-memory-counts-once.md));
`clearsTheActivePrioritiesAResetKeeps` resets one with an interrupt active on vCPU 0
([ADR-0018](docs/adr/0018-hypervisor-engine.md)). The probe imports the engine for testing, so it builds in Debug only.
`make integration`, `make windows-base`, `make macos-base`, `make contract`, `make uitest` and `make soak` share your
`osmatesd`, its LaunchAgent and your library, so one runs at a time per user, its build included: a second says which
checkout and process hold the lock and waits ([ADR-0055](docs/adr/0055-windows-suite-on-a-base-install.md)). Each
registration of `osmatesd` runs its login job, which in a login session that had no login run yet starts the machines
set to start at login, so the integration suites and `make uitest` refuse to register while a library machine has Start
at Login on; turn it off for the run ([ADR-0123](docs/adr/0123-a-machine-can-start-when-the-person-logs-in.md)).
`IntegrationTests.StartAtLogin` has launchd run the login job with `launchctl kickstart` after it removes the session
record, which stands in for a new login. A registration or a kickstart only starts the job's run, so a test reads its
exit code once launchd counts the run and holds no process for it (`loginJobEnded(after:)`). A test process you start
without make, such as `swift test --filter IntegrationTests/DisplayControl` with the variables `make integration` sets,
takes the same lock. A test ends its machines with `vm stop --force` and fails when one does not end stopped. A delete
that a revert or restart in flight refuses is tried again, the machine forced off each time, for up to 2 minutes.
Tests run one guest at a time ([ADR-0055](docs/adr/0055-windows-suite-on-a-base-install.md) point 11): a test stops a
machine before it starts another, such as its clone or a throwaway run of it; the Windows suite's own rule is below. A
test whose check needs two guests running at once has the trait `.requiresTwoGuests` with its reason and runs only with
`OSMATES_TWO_GUESTS=1`, on a Mac with room for both; otherwise it is skipped with that reason. These are
`NetworkHandoff.workersShareANetworkOwnedByTheDaemon` and `.machinesOnAHostOnlyNetworkReachEachOther`,
`DaemonRestart.machinesOnASharedNetworkReconnectAfterTheDaemonRestarts`,
`MultiInstanceWorker.eachMachineRunsInAWorkerOfItsOwn` and `.killingOneWorkerLeavesTheOtherMachineRunning`, and
`NetworkStart.aVirtualizationMachineOnNATHasANetworkOfItsOwn`. What one guest shows of them runs without the setting:
`DaemonRestart.aMachineOnASharedNetworkReconnectsAfterTheDaemonRestarts`,
`MultiInstanceWorker.aMachinesNameIsOnItsServiceAndOSMatesOnItsWorker` and `.killingAWorkerFailsItsMachine`. With the
setting, `CloudImages.holdsADebianMachineOnAFragmentedDisk` also boots each clone beside its machine while it writes.
`OSMATES_KEEP_FAILED_MACHINES=1 make integration` keeps the library machines of a test that failed, so that a guest's
crash dump, such as a Windows bugcheck's, can be read; it stops them with a forced stop, so the next test's guest runs
alone. Delete them with `osmates vm delete`. On a Mac with a battery, `OSMATES_PULL_ADAPTER=1 make integration` has
`reportsTheMacsBattery` and the Windows suite ask you to pull the power adapter and plug it back in, and checks that the
guests follow within 5 seconds ([ADR-0050](docs/adr/0050-hypervisor-battery.md)).
Each test of `IntegrationTests.VolumeRoom` makes a 16 GB disk image volume of its own and removes it at its end: the
one without a machine writes about 12 GiB to it, and the two others boot the Linux test guest six times in all and fill
it until the guest pauses, so the Mac needs about 16 GB free beside it. `IntegrationTests.CloudImages`
pauses its Debian machine for room through a Debug worker's `TestVolumeReserve` default and panics each guest's kernel;
`IntegrationTests.HypervisorEngine.bootsLinuxWhileTheHostDiskIsBusy` keeps the Mac's disk busy with four writers while
Debian and Ubuntu boot, and is timing-sensitive
([ADR-0073](docs/adr/0073-machines-keep-room-consoles-and-kernel-faults.md)).
`IntegrationTests.HypervisorEngine.suspendsLinuxOnTheEngineInARow` is the canary of `MINCORE_PAGED_OUT`: before its
first suspend it pauses its Debian machine and has the Mac push the worker's memory out, as `GuestMemory` does, only
once nobody has used the Mac for 10 minutes; on a Mac in use it records a known issue and leaves the bit unchecked
([ADR-0064](docs/adr/0064-hypervisor-memory-and-suspend.md) point 21).
`IntegrationTests.Snapshots.revertsAMachineWithADisplayToItsMemory` opens a Debian machine's window, and
`bootsAMemorySnapshotsDisksWhenItsMemoryDoesNotLoad` writes zeros over a snapshot's saved memory on purpose, so that
its revert boots the disk ([ADR-0079](docs/adr/0079-snapshots-and-machine-settings.md) point 13).
`IntegrationTests.CustomImages` makes Linux machines from vendors' arm64 disk images by URL, by a file it downloads and
from an ASIF image `diskutil` makes of the Debian RAW, one at a time, and downloads about 6.5 GB into the image cache the
first time; `runsAnImageWithoutCloudInit` presses Return through the image's first-boot questions, gives root a
password at systemd-firstboot's question for it and logs in with it, then types the agent's install command at a Debian
nocloud machine's console
([ADR-0090](docs/adr/0090-linux-machines-from-any-arm64-disk-image.md)). The unit tests' `ASIFImageTests` run
`diskutil image create` and attach nothing, and `VendorImageTests` compares vendor images with QEMU's when
`OSMATES_VENDOR_IMAGES` names a folder of them. `Tests/OSMatesImagesTests/Fixtures/make-qcow2-fixtures.sh` makes the
qcow2 fixtures with Homebrew's `qemu-img` and `qemu-io`; the fixtures are committed, so the tests need no QEMU.
`scripts/make-import-fixtures.sh` makes the import's committed VMDK and qcow2 fixtures with `qemu-img` 11 and refuses
another major version; with a folder and a size in MiB it makes the host cross-check's set outside the repository,
which `ImportCrossCheckTests` reads when `OSMATES_IMPORT_CROSSCHECK` names that folder.
`IntegrationTests.LinuxDesktop` makes desktop machines one at a time and deletes each at its end: `debian-13-desktop`
from the catalog, with Xfce on X11, in about 25 minutes, and GNOME on Ubuntu 26.04 and KDE Plasma on Fedora 44, both on
Wayland, from the plain images with the user-data fixtures in `Tests/OSMatesIntegrationTests/Fixtures`, about 45 minutes
each, about 115 in all. Each creation downloads its packages from Debian's, Ubuntu's or Fedora's mirror. Its MCP rows
read the screen with text recognition and click and type in the guest only, never on the Mac
([ADR-0136](docs/adr/0136-a-desktop-machine-is-debian-with-xfce-set-up-in-its-creation.md)). Its tree rows read and
act on the desktops' controls over AT-SPI, about 10 minutes more on Xfce and 5 on each Wayland desktop
([ADR-0146](docs/adr/0146-agents-read-a-linux-desktops-controls-through-at-spi-in-a-helper-that-runs-as-the-signed-in-user.md)).
`OSMATES_LINUX_DESKTOP_ROWS=gnome` or `kde` runs one Wayland row, and `OSMATES_LINUX_DESKTOP_KEEP=1` keeps each row's
machine, stopped, instead of deleting it, for runs that read it afterwards and then delete it.
`IntegrationTests.WindowsImport` makes another app's Windows machine from a throwaway clone of the base
`OSMATES_WINDOWS_BASE` names, with BitLocker protecting C: and the virtio drivers and the agent removed, deletes the
clone before its import and the import at its end: a prepared VMDK folder with a VMX file, an unprepared `.hdd` folder,
and with `OSMATES_IMPORT_QEMU=1` a `config.plist` bundle that Homebrew's QEMU runs first, without a TPM, which QEMU
11.1.2 under HVF refuses. It needs Homebrew's `qemu-img` 11 and about 73 GB free, as the clone with BitLocker on holds
13 GB of its own (group run 10)
([ADR-0117](docs/adr/0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md)).
FX-20's probe runs only on request, overnight: `OSMATES_MEMORY_PROBE=1 INTEGRATION_FILTER=IntegrationTests/GuestMemory
make integration`. It makes an 8 GiB machine of each Linux image, and a control one of Ubuntu whose disks are attached
as the framework does by default, one at a time, runs each 8 times (`OSMATES_MEMORY_PROBE_RUNS`), and pushes about 3 GiB
of the machine's memory out of the Mac's RAM in each run, within a budget from `vm_stat`, only after 10 minutes in which
nobody used the Mac's keyboard, mouse or trackpad (`OSMATES_MEMORY_PROBE_IDLE` in seconds). A row starts no run
that could end past 3 hours; `OSMATES_MEMORY_PROBE_ROW` picks rows, comma-separated (`debian-13`, `ubuntu-26.04`,
`fedora-44`, `ubuntu-26.04-automatic`), so that each image runs on its own. Its results go to
`.cache/integration-attachments/guest-memory`.

`scripts/network-matrix.sh` runs `IntegrationTests.NetworkStart` with the Mac in each state of the network matrix:
the firewall's stealth mode on and off, InternetSharing stopped and killed as a start begins, and a WireGuard bed in
split, split-DNS and full variants, then a full-tunnel VPN you already use, if any; `--probe` runs the day-0 probe of
`docs/spikes/probes/nw03` instead, `--row` one row, such as `stealth-off-after-restart` right after a restart, and
`--windows <machine>` adds a Windows clone. It asks for your password once, uses root only for `socketfilterfw`,
`kill`, `killall` and `wg-quick`, and its trap puts the firewall, InternetSharing and the tunnel back however it ends.
In the sharing-hung row it asks you to press Start Without Network in the library. macOS's network sharing service,
once it stops answering, comes back only with a restart of the Mac: the script asks it for a network after each row,
and stops and says so when it does not answer, so a run can leave the Mac to restart. In the full bed row the Mac may
have no internet for a few minutes. Run it with no other machine running; it writes its table and the Mac's routes to
`.build/network-matrix` ([ADR-0078](docs/adr/0078-network-start-and-readiness.md)).
`OSMATES_NETWORK_TIMING=1 INTEGRATION_FILTER=IntegrationTests/NetworkStart/timesStartsAndRestores make integration`
needs no password: it times 20 starts on each engine and 3 restores each of a 1 GiB and a 4 GiB memory snapshot from
the worker's log, and fails where a step took more than a quarter of its limit. A start that is refused or does not run
fails it with the machine's state and detail, and the others are still timed.
`INTEGRATION_FILTER=IntegrationTests/InputPath make integration` prints the median and p95 of each phase of
`input_actions`, for 200 presses on a held lease of a Debian machine and for the first press of 20 new sessions on the
test guest. It reads the intervals `osmates mcp`, `osmatesd` and the worker mark in category `input-path`, which
`log stream --signpost --style ndjson --predicate 'subsystem == "com.osmates.OSMates" AND category == "input-path"'`
shows as they come; `log stream` needs an administrator account
([ADR-0074](docs/adr/0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md) point 16).

The Windows suite is a table of named steps ([ADR-0055](docs/adr/0055-windows-suite-on-a-base-install.md)).
`OSMATES_WINDOWS_ISO=<iso> make windows-base` installs a base from the ISO and keeps it stopped as
`winbase-<fingerprint>`, or names the one that already matches the tree. With the ISO, `OSMATES_WINDOWS_BASE=auto`, or
a base's name, clones that base and runs every step but the install, about 20 minutes less. A base is refused when
the ISO, the firmware, the initial variable store, the answer disc or the machine defaults, its processor among them
([ADR-0096](docs/adr/0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md)), differ, when it was
started, written, compacted or snapshotted, after 30 days, or once a run saw Windows list other devices; never start
or compact it, and windev is never one. `OSMATES_WINDOWS_STEPS` picks steps, such as `clipboard`, `display...pause` or
`bitlocker...`, and `OSMATES_WINDOWS_MACHINE=<name>` runs them on a kept clone of a base, cloned first when
`OSMATES_WINDOWS_BASE` is set too. `INTEGRATION_FILTER` picks the suite or test `make integration` runs, such as
`IntegrationTests/Windows/checksWindows`. A change to how Windows installs, and the last run of every change, run from
the ISO. With `OSMATES_WINDOWS_ISO`, `IntegrationTests.Library` also starts five Windows creations and ends them by a
daemon restart then a delete, by Control-C, by `vm stop`, by an unregistered daemon and with a stopped worker through a
restart, checking that each worker is gone ([ADR-0063](docs/adr/0063-a-creations-worker-ends-with-its-creation.md)) and
that the stopped one fails instead of joining the library ([ADR-0072](docs/adr/0072-guest-side-faults.md)); they cut
`osmatesd` for up to two minutes, and refuse to run while another creation is in progress. A base takes about the space
of an install; a clone takes what it writes, which the `bitlocker` step gives apart from the size its `disk.img` holds,
until a snapshot shares it. The steps `disk-fragment...disk-compact` fragment the machine's disk on the host and then
compact it, which writes the disk's whole data again and needs that room and 20 GiB more while it runs
([ADR-0053](docs/adr/0053-disk-image-copies-take-the-clone-work.md)). The `disk-grow` step snapshots the machine,
grows its disk by 8 GiB while it is stopped, which needs 8 GiB more room besides what a machine needs to run, checks C:
and WinRE after the next start, waits up to 5 minutes for BitLocker to encrypt the space C: gained and say On, restarts
without a recovery key and reads BitLocker again, then reverts to its snapshot and deletes it
([ADR-0088](docs/adr/0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md)). The suite turns automatic
updates off on the machines it runs on, so update work cannot hold the shutdowns it times. The `ssh` step adds OpenSSH Server from Windows
Update, which took 9 minutes, and leaves it running; on a kept clone that has it, the step stops it first
([ADR-0056](docs/adr/0056-ssh.md)). The `typing` step turns off Notepad's spell check, which loses keys at every pace
measured, and types 1000 characters into Notepad eight times, about 5 minutes
([ADR-0066](docs/adr/0066-keys-at-a-measured-pace.md)). The `device-ids` step gives the clone's serial port other IDs
for one start through the worker's `TestSerialPortIDs` default, keyed by machine, which only a Debug build reads
([ADR-0057](docs/adr/0057-device-ids.md)); the step deletes it after, and the suite deletes a leftover one when it
starts. The `clock` step turns W32Time off and moves Windows to SE Asia Standard Time while it stops, starts and
restarts the machine, then puts both back and leaves the machine stopped
([ADR-0065](docs/adr/0065-windows-clock-keeps-local-time.md)). The `memory-snapshot` step takes a snapshot with memory
of the running machine and reverts to it, printing how long each took. It types into Notepad before the save, as a
control, and again after the revert; keys that miss Notepad attach a screenshot, `vm info`, the events and the worker's
lines since the revert, and say where Windows' keyboard focus was. It needs room for the machine's memory and 1 GiB
more, and deletes the snapshot whether it passes or fails
([ADR-0064](docs/adr/0064-hypervisor-memory-and-suspend.md)). `memory-snapshot-loop` runs 50 such cycles in a row with
the machine's memory at 8 GiB, set while it is stopped and set back after, in about 35 to 50 minutes. A run takes it
only when `OSMATES_WINDOWS_STEPS` names it, and `...` or a range through it does, so a full base run that sets `...`
takes those minutes too: name it in the base run of a change to `MemoryImage`, the engine's save or restore, or the
revert. It needs the same room and 6 GiB more, attaches `memory-snapshot-loop.json`, and
`OSMATES_MEMORY_SNAPSHOT_CYCLES` sets another number of cycles for a local run. Each revert is timed until the machine
runs again. A cycle counts toward the 10 seconds only when it starts at a load of 8 or less with 8 GiB of free,
inactive, speculative and purgeable memory; with fewer than 9 in 10 counted the step ends with a known issue and the
gate is not judged, so run it while nothing else works on the Mac. The `suspend` step types into Notepad, suspends the
machine with `vm suspend`, restarts `osmatesd` with `launchctl kickstart -k`, resumes it with `vm start` and checks the
text, the uptime, the VM generation and the clock, then quits its worker as the Dock does and resumes it again; it needs
the same room. `IntegrationTests.Suspend` does the same on a Debian machine on Virtualization.framework, then quits its
worker under each Quit setting, and ends with `vm stop`; both restart `osmatesd` once. They, the macOS suite and the quit
UI tests set OSMates' `QuitChoice` default for their quits and put yours back
([ADR-0091](docs/adr/0091-quitting-a-machine-asks-first.md)). `OSMATES_MEMORY_SNAPSHOT_LOOP=1` adds
`IntegrationTests.Snapshots.timesMemorySnapshotsInARow`, ten snapshots with memory and reverts of a Debian machine of 8
GiB on Virtualization.framework, which it reports and does not gate. `IntegrationTests.GuestRequests` has programs in
a library machine ask for its snapshots, reverts and restarts with `osmates-agent host`, on Debian 13 by default and on
`OSMATES_GUEST_REQUESTS_IMAGE=fedora-44` through `osmates ssh`; it waits out the rate's minute three times. The Windows
suite's `guest-requests` step and the macOS suite do the same as the account at the screen, and revert and restart
their machine ([ADR-0131](docs/adr/0131-programs-in-a-guest-may-ask-for-their-machines-snapshots-reverts-and-restarts.md)).
The `trim` step writes 5 GiB on C: and frees it, 4
GiB with Windows' delete notifications off and then a retrim, 1 GiB with them on and then another retrim; it needs that
room in the guest and on the Mac while it runs, and turns the notifications back on whether it passes or fails
([ADR-0075](docs/adr/0075-disks-give-freed-blocks-back.md)). The `processors` step compares Windows' processors,
caches and ACPI tables with the vCPU configuration's caches. The `activity` step keeps a thread busy on each of the
guest's CPUs for 40 seconds, reads `vm info` every 5 seconds meanwhile and for 40 seconds after, then takes a snapshot
with memory of the machine, which needs the same room as `memory-snapshot`, and deletes it
([ADR-0076](docs/adr/0076-processors-caches-and-activity.md)). The `clone` step renames the clone's processor with
`vm set --processor-name` before its first start and checks Windows' name for it, and the `smbios`, `stops`,
`snapshot-revert`, `memory-snapshot` and `moved-bundle` steps compare the processor as WMI and the registry give it
([ADR-0096](docs/adr/0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md)). The `workspace` step pushes
a small repository with a link into the machine, checks that the link is a file holding its target and that the account
owns every item, and that `git status` as the user signed in at the screen lists what the Mac's lists when Git for
Windows is in the guest (with `OSMATES_WINDOWS_GIT=1` its absence fails the step), edits the copy with PowerShell and
applies its diff on the Mac with Xcode's git; `share-events` waits in a FileSystemWatcher for the Mac's edit of a share
and checks that the Mac's file keeps its time to the nanosecond
([ADR-0082](docs/adr/0082-workspaces-and-shares-on-virtualization.md)). The `agent-file` step checks the installed
agent's version resource against the app's version and `GuestAgents.json`, expects it unsigned, or signed by
`OSMATES_WINDOWS_AGENT_PUBLISHER` when that is set, and has Defender scan it. The agent is unsigned, so Windows test
machines keep Smart App Control in evaluation or off; OSMates never changes the setting
([ADR-0089](docs/adr/0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md)).
`restart-loop` boots a clone of the machine without its disk driver, and `servicing-stop` stages a pinned cumulative
update with DISM on the machine and stops it over the update, then on a clone and forces the clone's stop in it; on a
clone of the base DISM took 7 minutes and the stop 1 to 6. The step runs from the ISO, and from a base or on a kept
clone only when `OSMATES_WINDOWS_STEPS` names it: name it in the base run of a change to the stop path, the answer
file or the agent's power methods. A selection runs only the steps it names, so a full base run sets `...` or a range
that ends with `servicing-stop`. For any run that sets `OSMATES_WINDOWS_STEPS`, and for ISO runs, `make integration`
downloads the update, 4.5 GB, into `.cache/test-tools` once and checks its SHA-256 ([ADR-0060](docs/adr/0060-stops-wait-for-windows-servicing.md)).
`restarts` has Windows restart itself 20 times, about 7 minutes, and checks that each restart starts Windows Boot
Manager within 2 minutes ([ADR-0018](docs/adr/0018-hypervisor-engine.md)). It runs from the ISO, and from a base or on a
kept clone only when `OSMATES_WINDOWS_STEPS` names it: name it in the base run of a change to the engine's reset.
Windows' restarts leave no active priority on a vCPU, so a change to how a vCPU gets its GIC CPU interface back at
power-on is checked by `IntegrationTests.HypervisorEngine.clearsTheActivePrioritiesAResetKeeps` and the suite's
`keyboard-bugcheck`.
The suite runs one Windows guest at a time, each with 8 GiB: `desktop-run`, `clone`, `restart-loop` and
`servicing-stop` stop the machine before another starts. A start of one of the run's machines while another of them
runs fails the step and ends the run, unless the step table says why the step needs both, as it does for
`disk-clone-boot` and `disk-desktop-run`, whose check is the machine's writes while its copy boots. A step that returns
with a second of them still running fails the same way
([ADR-0055](docs/adr/0055-windows-suite-on-a-base-install.md) point 11).
The steps `agent-silence` and `agent-down` hold the guest agent with a debugger for 45 seconds and stop its service for
two minutes; `IntegrationTests.AgentCore` stops a Debian machine's agent with `SIGSTOP` for 45 seconds and ends its
worker with `SIGTERM` ([ADR-0071](docs/adr/0071-guest-programs-outlive-a-silent-agent.md)).

The share tests of `IntegrationTests.CloudImages` and the workspace tests of `IntegrationTests.AgentCore` install git in
their Debian guests with apt, which needs the guest's network; `sharesAFolderUnderAGitWorkload` makes a repository of
20,000 files and 300 commits on the Mac first. The macOS suite's share checks run the agent's
`a_replay_reaches_a_kqueue_watch` in the guest when `OSMATES_AGENT_TESTS_MACOS` names the agent's test executable,
built with `cargo test --no-run --release --target aarch64-apple-darwin` in `osmates-agent`.
`docs/spikes/probes/dv02/probe.sh` is the day-0 probe of Virtualization.framework's shares, run on a Linux and a macOS
machine ([ADR-0082](docs/adr/0082-workspaces-and-shares-on-virtualization.md)).
`IntegrationTests.Discs` inserts, ejects and changes discs on a library Debian 13 machine it makes, and on a clone of
the macOS base when `OSMATES_MACOS_BASE` names one; `docs/spikes/probes/fx04-disc` is the day-0 probe of
Virtualization.framework's USB discs and saved memory
([ADR-0152](docs/adr/0152-a-disc-goes-in-and-out-while-the-machine-runs.md)).
The tests of `GuestFileQuarantine` and `HostFilesFromGuest`, and the integration suites that copy from guests, add rows
to your account's quarantine events database, one per copy, as downloads do, 640 of them for
`marksCopiesThatFinishAtOnce`
([ADR-0129](docs/adr/0129-files-a-guest-hands-the-mac-arrive-quarantined-as-downloads-do.md)).

`OSMATES_UNATTENDED=1 make integration` adds `IntegrationTests.Unattended`, which starts a library Linux machine, the
macOS machine `OSMATES_MACOS_MACHINE` names, or a clone of the macOS base with `OSMATES_MACOS_BASE` and
`OSMATES_MACOS_IPSW`, and the Windows machine the Windows suite's settings give, a base's clone with
`OSMATES_WINDOWS_BASE` and `OSMATES_WINDOWS_ISO`, one at a time and without their windows, then again after it
sleeps the Mac's displays with `pmset displaysleepnow`, which it does only once the Mac has had no input for 10 minutes;
with `OSMATES_UNATTENDED_LOCKED=1` it holds the displays on with `caffeinate -u` and runs a third time, for a screen
that locked, which needs a Mac that asks for its password once the display sleeps (`sysadminctl -screenLock status`
names a delay, not `off`). Each phase ends with a suspend of each machine and its resume through `vm start --no-window`,
in the same boot. A system or a phase it leaves out is a known issue of the run. Run it when nobody uses the Mac.
`OSMATES_DISPLAY_PROBE=1` adds `IntegrationTests.DisplayProbe`, which logs what OSMates sees of a machine's display with
its window shown and never shown, and its disk image's modification time around a guest's write
([ADR-0071](docs/adr/0071-guest-programs-outlive-a-silent-agent.md)).

`make uitest` builds and signs the app, registers its daemon, runs `UITests.xctestplan` and unregisters the daemon. UI
tests drive the app, which needs Automation Mode without authentication: `make uitest` stops first while
`automationmodetool` says it asks for authentication, which hangs the test runner, until you run
`sudo automationmodetool enable-automationmode-without-authentication` once and allow Xcode Helper under Privacy &
Security > Device Control and Data Access. Keep the screen unlocked while they run. Leave no other app's window on the
display OSMates opens on: before each click XCTest asks for the element under points there, and an app that does not
answer costs a minute a point. The test runner runs without App Sandbox
(`OSMatesUITests/OSMatesUITests.entitlements`), and `make uitest` stops if Xcode signs it with the sandbox: it
starts `osmates`, `defaults` and `diskutil` as you would, and a sandboxed runner's children would inherit its sandbox.
macOS asks you once to let the runner use your Downloads folder. Run no other `swift test` or `xcodebuild test`
meanwhile: Xcode reports their crashes, such as the fuzz runner's deliberate ones, as the running UI test's.
`MenuBarUITests` need OSMates allowed in System Settings > Menu Bar. `UITEST_FILTER` runs some classes or tests, such
as `make uitest UITEST_FILTER="OSMatesUITests/AcknowledgmentsUITests OSMatesUITests/UpdateSheetUITests"`. They use
your library, with machines of their own that they delete, and close a worker's window through Accessibility, which
the test runner needs.
`OSMATES_WINDOWS_ISO` and `OSMATES_MACOS_IPSW`, naming files in `~/Downloads`, add `InstallUITests`, which install
through the app once per item and check the privacy log as `IntegrationTests.Library` does.
`OpenedFileUITests` drags files from Finder onto the library, the creator and the Dock, opens them with OSMates and
resets the app's Downloads decisions; run it with no machine running, and with `OSMATES_WINDOWS_ISO` it opens a clone
of Microsoft's ISO in `~/Downloads` up to the Windows form
([ADR-0122](docs/adr/0122-a-file-opened-with-osmates-or-dropped-on-its-library-opens-the-creator-of-its-kind.md)).
`VirtualizationWindowUITests` and `EngineWindowUITests` run the Linux test guest, which `make uitest` builds, and the
engine's firmware in a machine's window; they skip while another machine's worker runs, so stop every other running
machine first. A machine that an earlier UI test started from a spec file and left running is turned off before they
decide, and a worker such a test left with its window after a stop is quit; a test that cannot end its own worker
fails. A window the tests start with the CLI opens released and takes no keys until it is clicked while key, so a test
clicks its display twice to type in it
([ADR-0074](docs/adr/0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md)).
`EngineQuitUITests`, `TestGuestQuitUITests` and `HeadlessQuitUITests` skip the same way; the two that quit as a logout
does send the worker a quit Apple event, and skip, naming the consent, unless the test runner may already send Apple
events to the worker, which they never ask for ([ADR-0091](docs/adr/0091-quitting-a-machine-asks-first.md)).
`SnapshotBrowserUITests`, `MachineSettingsUITests` and `AppLinkUITests` make Debian machines of their own, and one
allows the test runner on its machine and runs an agent session through `osmates mcp`
([ADR-0079](docs/adr/0079-snapshots-and-machine-settings.md)). `KeyboardShortcutsUITests` posts ⌘Tab and ⌘Space as a
keyboard does, which needs the test runner trusted for Accessibility too, and checks what the worker's trust gives: run
it once before allowing OSMates in Privacy & Security > Device Control and Data Access, through Machine > Keyboard
Shortcuts > Allow System Shortcuts…, and once after. `BackgroundWindowUITests` posts clicks, keys and ⌘Tab the same way,
moves the library's window off the machine's display through Accessibility, and needs the same trust.
`VirtualizationAgentControlUITests` and `EngineAgentControlUITests` drive the same two machines through a real
`osmates mcp` session, which allows the test runner on its machine with `osmates agents allow`, bring Finder to the
front and click the display as a person does, and read the worker's debug lines of the agent's pointer and its input
with `log stream --level debug`. They never touch the display before the agent's first call, since a lease that starts
within 30 seconds of the person's input starts paused. `LibraryAgentControlUITests` runs only with
`OSMATES_UITEST_AGENT_MACHINE` naming a running Windows machine, signed in with Notepad in front, which it leaves
running ([ADR-0085](docs/adr/0085-the-agents-pointer-and-taking-control.md)).
`LibraryUITests.testAThirdMacOSMachineWaitsForOneToStop` runs only with `OSMATES_UITEST_MACOS_MACHINE` naming a stopped
macOS machine, such as the macOS base, which it clones three times. The plan ends a UI test after 20 minutes
and an install after 2 hours. A test scrolls a form control into view with `UITestSupport.reveal(_:in:)` before
clicking it; `UITestSupport.audit` drops only what a plain SwiftUI app shows too on that macOS build, each entry
naming it. It scrolls a text its window does not show whole into view before it judges its contrast, and fails one no
scroll shows; a test whose form scrolls audits again with the form's last section revealed. `AuditReadingTests`
holds the audit logic's own tests, which need no app. `AccessibilityAuditTests` and
`MachineWindowAccessibilityAuditTests` audit every window and sheet. `KeyboardAccessUITests` walks the main flows by
keyboard: it needs Keyboard navigation on in System Settings > Keyboard, which AppKit reads from the global settings
alone (`-AppleKeyboardUIMode 2` in the argument domain leaves it off), and fails at once with that reason otherwise. It
reaches toolbar items with ⌃F5, so "Move focus to the window toolbar" must be on too, and reads focus through the
Accessibility API, so the test runner needs Accessibility access. CI compiles the UI tests with `make build-tests` and does not run them.
Every UI test class is a `UITestCase`, which turns continueAfterFailure off only for a sync test's body: a failure in
async code on the main actor with it off hangs XCTest until the 20-minute allowance kills the runner. Async code fails
a precondition with `UITestSupport.require`, which throws, and an async test turns continueAfterFailure on first.
`XCUIApplication.open(_:)` launches the app again, so a test hands a running app a file or a link with
`UITestSupport.open(_:)`, which fails when macOS does not hand it over.
A test that changes a default other tests or you read, such as `QuitChoice`, `WelcomeShown` or a Debug `osmatesd`'s
`TestRoomToRun`, calls `restoresDefault(_:_:)` before it changes it, which registers a teardown block that writes the
old value back, or deletes the key, after a failure too; never a `defer`, which a failure that stops the test passes
over. Teardown blocks run last in, first out, before `tearDown`, so a clean-up that writes such a default, as
registering `osmatesd` writes `RegisteredDaemonBuild`, is a block registered after the restore. Every test restores
`SettingsPane`, which a click on a Settings pane saves. A Debug override an earlier test left (`TestRoomToRun`, the
worker's `TestVolumeReserve` and `TestHostSleep`) is removed before the next test starts, which records whose it was. A
native Open or Save panel goes through `UITestSupport.choose(_:in:)` or `save(as:in:)`: Go to Folder takes the path
pasted, since an input method such as Telex turns a typed `/Us` into `/Ú`, and each step waits for the panel before the
next. A menu item is found under the menu the test opened, never across the app, where the Machine menu, the status
item's menu and a window's menus share titles. `UITestSupport.audit(_:window:)` with a window audits that window, its
sheets and what no window holds; a window behind it is audited by its own test in front. `AgentActivityUITests` measures
the Activity table over a Debug fixture trail of 10,000 calls in a folder of its own (`-TestActivityTrail`), never your
trail, and times each change by the app's own journal (`-TestActivityJournal`), from the click or key to the table laid
out and drawn with it, with the main thread answering within 250 ms; `make test` runs the same steps over the model and
the AppKit table in `ActivityTableTimingTests`, alone after the other unit tests, whose main thread work would count as
its own. `LibraryUITests` audits the empty library with `-TestEmptyLibrary`, which lists none of your machines. A
machine window test writes the worker's toolbar configurations back in `tearDown`, once the worker ended. A drag into
the app fails at once when no view of it took the file, which a Debug app logs (`-TestDropLog`).
Text the person reads is in the text color: a grouped form draws a row's value, a toggle's description and a footer in
the secondary color, which the audit measures below 4.5:1 on macOS 27. `LabeledContent(_:readable:)` draws a value in
it.
A view whose identifier names a container is `.accessibilityElement(children: .contain)`: otherwise SwiftUI gives that
identifier to each child in place of its own. Tests read a static text through `UITestSupport.text(of:)` and match one
through `UITestSupport.texts(_:_:)`: macOS puts its string in value, not label.
UI tests launch the app through `UITestSupport.application()`, which passes `-WelcomeShown YES` so that no test meets
the welcome sheet and none writes your defaults. `OnboardingUITests` launches without it: it deletes your
`WelcomeShown` and `RegisteredDaemonBuild` and puts them back, unregisters `osmatesd` and lets the first run register
it, copies the app onto a read-only disk image of its own and ejects it, and downloads Debian 13 again (about 300 MB)
for a machine of 4 CPUs, 4 GiB and 32 GiB that it starts and deletes, so run it with no other machine running
([ADR-0106](docs/adr/0106-the-first-run-registers-osmatesd-and-makes-a-first-machine-in-one-click.md)).
`MenuBarUITests` show the menu bar extra through the argument `-ShowsMenuBarExtra YES`, which writes nothing either;
the test that turns it on in Settings deletes your `ShowsMenuBarExtra` and puts it back, and the one whose start is
refused sets a Debug `osmatesd`'s `TestRoomToRun` and removes it. `OSMATES_UITEST_WINDOWS_MACHINE` naming a stopped
Windows machine, such as the Windows base, adds `testSuspendsAndResumesAWindowsClone`, which clones it, suspends and
resumes the clone from the menu and deletes it
([ADR-0111](docs/adr/0111-the-menu-bar-extra-lists-running-machines-while-osmates-runs.md)).
`PointerUITests` post keys, clicks, trackpad scrolls and moves as the hardware does, which needs the test runner
trusted for Accessibility: `VirtualizationPointerUITests` on the Linux test guest, and `EnginePointerUITests` on a clone
of the machine `OSMATES_UITEST_WINDOWS_MACHINE` names, signed in with the Windows suite's input recorder, which they
delete after. If `testCapturePointerSendsRelativeMotion` sees no relative motion, `log stream --level debug --predicate
'subsystem == "com.osmates.OSMates" AND category == "input"'` shows whether the posted moves reached the view as
"held move" lines; posted moves may lose their deltas while the pointer is held, and a hand check with a real mouse
then stands in ([ADR-0113](docs/adr/0113-engine-wheels-turn-by-parts-of-a-notch-and-capture-pointer-holds-a-relative-mouse.md)).
`DiagnosticsUITests` save Help > Collect Diagnostics…'s archive through the save panel and run `osmates diagnostics`
beside it: in Debug builds both read their report folders from `OSMATES_TEST_DIAGNOSTIC_REPORTS`, which the tests point
at a copy of the anonymized reports in `Packages/OSMatesKit/Tests/OSMatesDomainTests/Fixtures/Diagnostics`, as
`UpdateSheetUITests` serve an earlier `osmatesd` from a plan file
([ADR-0100](docs/adr/0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md)).
`ReportsUITests` and `OnboardingUITests.testReportSwitchesStartOff` give a Debug app the `TestReportsFolder` default:
its reports go into that folder's `posted/` in place of osmates.com, its outbox is that folder's `Reports/`, and
`TestReportsAccepts` names the kinds the folder takes, or `none`. They delete the folder's defaults suite,
`com.osmates.tests.<folder>`, after each test. A Debug build without the default says it doesn't send reports; only `make release` sets `OSMatesReportsURL`
([ADR-0126](docs/adr/0126-crash-reports-and-usage-statistics-stay-off-until-the-person-turns-them-on.md)).
`NotificationsUITests` replay notices from the file a Debug app's `TestNoticeFixture` default names, in place of
`osmatesd`, each step once the test made the file it waits for, and read what the app posted, skipped and withdrew from
the lines it writes to the file its `TestNoticeLog` default names; both go in as launch arguments, so none writes your
defaults. They make Debian machines of their own, and the hang test brings its machine's window in front through the
worker's application proxy, so stop every other running machine first. Allow OSMates to notify in System Settings >
Notifications and keep any Focus off while they run;
`testTheBannerShowsInNotificationCenter` looks for the banner in Notification Center and skips when none shows within
10 seconds. `AppLinkUITests.testAQuestionGoesToItsMachinesThread` reads the same log. `IntegrationTests.Notices` needs
a Debug build: it writes `TestNoticeLog` to the app's defaults, since `osmatesd` opens the app, `TestLibraryFree` to
`com.osmates.OSMates.Daemon`'s, which a Debug `osmatesd` reads as the library volume's free space at each room check,
and `TestMemoryAllowance`, by its machine's identifier, to `com.osmates.OSMates.Worker`'s, which a Debug worker reads
as its machine's memory allowance at each read, and deletes all three at its end
([ADR-0110](docs/adr/0110-osmatesd-decides-what-the-person-is-told-and-only-the-app-tells-them.md),
[ADR-0149](docs/adr/0149-a-running-machines-worker-keeps-to-a-memory-budget-and-osmates-says-when-it-passes-it.md)).
`CloudImages.runsAnX86ProgramThroughRosetta` needs a Debug build too: it writes `TestRosettaAvailability` to
`com.osmates.OSMates.Daemon`'s defaults, which a Debug `osmatesd` reads in place of the Mac's answer for Rosetta for
Linux at each start, and deletes it at its end. Its x86_64 program is bytes the test writes; nothing x86_64 is
downloaded, and `runsTheFixtureOnFedoraWithSELinux` installs podman, an arm64 package, in a guest that lacks it
([ADR-0134](docs/adr/0134-a-linux-machine-runs-x86-64-programs-through-rosetta-when-the-person-turns-it-on.md)).

The agent's Windows tests need a Windows guest with a user signed in, and LocalSystem outside the agent's job: a
process in that job cannot start one in the user's session. Build them with
`cargo test --no-run --target aarch64-pc-windows-gnullvm`, copy the executable's test executable, the one it names for
`src/main.rs`, into one folder of the guest beside the agent's `osmates-agent.exe`, which the tests start as the
session helper, and start it with
`Invoke-CimMethod -ClassName Win32_Process -MethodName Create` from `vm exec`, its output redirected to a file. The
tests marked `#[ignore]` need the user's desktop, where Windows delivers a drop and a drag and
`display::windows::set_mode_reads_back_the_source_mode` changes the display mode: run them with `--ignored` from
`vm exec --desktop`. The accessibility tests among them open windows of their own, and two hang PowerShell forms for
10 and 20 seconds, then end them ([ADR-0058](docs/adr/0058-windows-accessibility-tree.md)).
`logon::tests::reads_the_password_box_as_localsystem` is the exception: run it with nobody signed in, once a key has
shown the login screen's password box, through `Invoke-CimMethod` as above, not `vm exec --desktop`
([ADR-0145](docs/adr/0145-a-windows-sign-in-types-once-the-login-screens-password-box-has-the-keyboard.md)). The
library's tests, for `src/lib.rs`, read the fuzz corpus from the checkout and run on the Mac.

Suites that start `osmates mcp` first allow the test runner on their machine with `osmates agents allow <runner>
--for 24h`, on every run: the runner is signed ad hoc, and Xcode changes its code. `IntegrationTests.AgentSafety` also
opens each question's link, as the notification's click does, answers it in the Agent Question window and presses the
lease's controls through Accessibility; allow the terminal that runs `make integration` in Privacy & Security > Device
Control and Data Access, or those tests are off and the window is checked by hand
([ADR-0077](docs/adr/0077-agent-permissions-approvals-and-leases.md)). Its pause test
moves the real pointer and clicks a machine's window through the window server, on whatever is in front there: run it
only at an otherwise idle Mac. `make contract` allows each client by its program the same way.
`IntegrationTests.Audit` reads OSMates' audit trail and checks copies of its files in a temporary folder; it never
changes the trail, and it restarts `osmatesd` twice to close two files
([ADR-0098](docs/adr/0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md)).
`IntegrationTests.LibrarySpace` compares what `vm list`, `vm info` and `snapshot list` count with `du`. While your
backups are off, it switches them on with `osmates backups include` for the seconds its checks take, once
`tmutil status` shows no backup running, then off again; so does `BackupsUITests` through Settings. With backups on,
both leave the setting alone, since switching it would clear an exclusion you set on one bundle.
`IntegrationTests.Leftovers` stops `osmatesd` and a clone's worker with `SIGSTOP`, ends the clone's owner, kills
`osmatesd`, plants a cut clone and a folder of another name in the library's folder, and a staged snapshot and a 1 GiB
half-saved suspension in its own machine's bundle; each test deletes what it made
([ADR-0124](docs/adr/0124-a-listing-opens-no-disk-space-is-counted-as-du-counts-it-and-machine-bundles-stay-out-of-backups.md)).
`IntegrationTests.Recording` turns recording on only for the machines it makes and exports into a temporary folder;
the recordings stay in `~/Library/Application Support/OSMates/Recordings` until they are pruned (14 days or the
10 GiB cap)
([ADR-0101](docs/adr/0101-an-agents-session-is-recorded-beside-the-audit-trail.md)).
`IntegrationTests.Recording.measuresTheWorkerWithVideoWithoutAWindow` types for `OSMATES_VIDEO_MEASURE_SECONDS`
(600 by default) with screens only and again with video; the Windows suite's `recording` step does the same for 60
seconds unless the variable says otherwise.
`IntegrationTests.GuestData` makes its own library Debian machine, writes hostile text in it, reads it through
`osmates mcp` and deletes the machine; the Windows suite's `guest-data` step needs the desktop
([ADR-0102](docs/adr/0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md)).
`IntegrationTests.Diagnostics` runs `osmates diagnostics` on Debian machines of its own, one at a time, and the
Windows suite's `diagnostics` step on the clone after a stop through its agent. Each reads the Mac's unified log, so
run them from an administrator account. `ArchiveScan` unpacks every archive they make with `unzip`, checks each entry
with `file --mime-type` and looks for images with markers of its own, apart from the writer's
([ADR-0100](docs/adr/0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md)).

`make contract` runs the clients that `CLIENTS` names (`claude,codex,gemini,cursor,hermes` by default), each through its
own command-line tool, which must be installed and signed in; a client whose tool is not on `PATH` is skipped. Claude
Code's task row makes a library Debian machine and runs `claude -p` reading stream-json with
`CLAUDE_AUTO_BACKGROUND_TASKS=1`, its input open until the answer comes, through `/bin/sh` and `tee`, which record what
each side sends. Its question row runs `claude -p` with no built-in tools and leaves it a question nobody answers:
OSMates asks you on the Mac as it would, and the question ends with the run. Codex runs twice, with its feature
`mcp_connection_sharing` off and then on, whatever your `config.toml` says, each through `/bin/sh` and `tee`. Hermes
Agent runs in a throwaway `HERMES_HOME` with its own `XDG_STATE_HOME`, whose `config.yaml` stops Hermes from using your
Claude Code and Codex logins before `osmates mcp install hermes` adds the entry. Your Hermes `.env` is linked in, never
its `auth.json`, so it needs a
provider key there and a model that reads images; `OSMATES_CONTRACT_HERMES_MODEL` and
`OSMATES_CONTRACT_HERMES_PROVIDER` pick them. The first `screen_text` or `vm text` of a new build
takes minutes, while the system prepares Vision's text model for the binary. A worker readies Vision in the background
when a Windows machine starts, for the screens it reads during a stop and after a restart
([ADR-0060](docs/adr/0060-stops-wait-for-windows-servicing.md)). Vision reads no text in a virtual Mac,
so its unit test runs only on a real one, not in CI. A virtual Mac has no hardware HEVC encoder either, so the
`OSMatesVideoTests` that write a video run only on a real one; CI runs the writer's rules
([ADR-0101](docs/adr/0101-an-agents-session-is-recorded-beside-the-audit-trail.md)).

Every parser of untrusted bytes has a fuzz target ([ADR-0103](docs/adr/0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md),
[`docs/threat-model.md`](docs/threat-model.md)). `make test` runs the unit tests first, then, in a second `swift test`
on the same build, every target's corpus in `Packages/OSMatesKit/Fuzz` and a fixed number of seeded mutations, each
target in a child of its own, at most `OSMATES_FUZZ_JOBS` (4) at once. `make fuzz` runs each target for
`FUZZ_SECONDS` (60) with libFuzzer's coverage under AddressSanitizer; `FUZZ_TARGETS=xhci,nvme-prp` picks targets and
`FUZZ_JOBS` how many run at once. Its first run downloads libfuzzer-sys' crate, checks its SHA-256, builds libFuzzer
with Xcode's clang into `.build/fuzz/libfuzzer` and the package into `.build/fuzz/swift`. A finding fails its target
with the input and the end of the child's standard error attached, and under `make fuzz` lands in
`.build/fuzz/findings/<target>/`; `OSMATES_FUZZ_REPLAY=<target>:<file>` runs that input alone, in the test process
with `swift test --package-path Packages/OSMatesKit --filter FuzzTests/replays` or under AddressSanitizer with
`make fuzz`. A fixed finding's input joins the corpus as `crash-<12 hex digits>`, which is never rewritten;
`OSMATES_FUZZ_WRITE_SEEDS=1 swift test --package-path Packages/OSMatesKit --filter FuzzTests/writesSeeds` writes the
`seed-*` files again once a target's encoding changes.

The guest agent's targets, `agent_*`, live in `osmates-agent/fuzz`, a cargo-fuzz crate on the nightly its
`rust-toolchain.toml` pins, with their bodies in `osmates-agent/src/fuzzing.rs`. `make fuzz` installs cargo-fuzz into
`.build/cargo-fuzz` and that nightly through rustup, and runs them after the Swift targets; `make fuzz-agent` runs only
the agent's targets and `make fuzz-swift` only the Swift ones. `make fuzz FUZZ_TARGETS=agent_gitignore` runs one, and
its findings land in `.build/fuzz/agent/findings/<target>/`; `make fuzz OSMATES_FUZZ_REPLAY=agent_<target>:<file>`
runs one input again through `cargo fuzz run`. `cargo test` replays their corpus in
`osmates-agent/fuzz/corpus` on the pinned stable, so `make test` and CI need no nightly;
`OSMATES_FUZZ_WRITE_SEEDS=1 cargo test writes_seeds` in `osmates-agent` writes their seeds again.

Signing uses the development team in `Configs/Shared.xcconfig`. To build without signing, run
`make build XCODEBUILD_FLAGS=CODE_SIGNING_ALLOWED=NO`, as CI does.

In Xcode, `OSMates` is the only scheme. Product > Test, and the test tools of Xcode's MCP server, run the package's
unit tests through the scheme's test plan, `UnitTests.xctestplan`. Run `make libtpms` before the first test on a
fresh clone, and again after `scripts/build-libtpms.sh` or the OpenSSL or libtpms manifest in `ThirdParty` changes.

Every copy of OSMates.app has the same bundle identifier, and `osmatesd` runs from whichever copy macOS chose for
the LaunchAgent. Running the app from Xcode puts a second copy in DerivedData, so the daemon can end up running that
copy's older code. `make integration` checks which copy the daemon runs from and switches to the one under test, at
the start and after every daemon restart a test makes.
When you try a build by hand, register it and restart the daemon first:

```sh
"$APP/Contents/MacOS/OSMates" --register-daemon
launchctl kickstart -k gui/$(id -u)/com.osmates.OSMates.Daemon
```

`--register-daemon` keeps the job definition launchd already has. After a change to a LaunchAgent's property list, such
as a new Mach service in osmatesd's, unregister first. Until then `osmatesd` logs the login or Remote service its job
lacks and serves the others:

```sh
"$APP/Contents/MacOS/OSMates" --unregister-daemon
"$APP/Contents/MacOS/OSMates" --register-daemon
```

A rebuilt app is another build of OSMates
([ADR-0093](docs/adr/0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md)): every process tells its
build by the signature of the `OSMates.app` it runs from, and the messages between processes of two builds are only the
bootstrap's, so the `osmates` of one checkout exits 75 against the `osmatesd` of another. An `osmatesd` whose app was
rebuilt under it restarts at the new build's first request when it runs nothing; while it runs machines or jobs it
refuses new launches until the new app finishes the update: run the app, or
`"$APP/Contents/MacOS/OSMates" --finish-update`. After the kickstart above, machines that ran keep their
workers of the earlier build: the new `osmatesd` lists them with that build and ends them only through `vm suspend`,
`vm stop` or a finish. Any change to the engine's sources changes its revision (`scripts/engine-revision.sh`, written
into the app's Info.plist by the last build phase), and the engine refuses memory another revision saved.

## Where code goes

| Change | Place |
|---|---|
| A value, identifier or validation rule | `OSMatesDomain` |
| A key of `config.json` | `OSMatesDomain`; from the first release on, an optional key whose absence means what the machine did before it, or a new `MachineConfiguration` version with its migration and a line under Changed in the release's text ([ADR-0094](docs/adr/0094-a-machines-first-start-on-another-version-saves-it-first.md)) |
| A key or origin of a snapshot's `manifest.json` | `OSMatesDomain`; from the first release on, only optional keys and new `SnapshotOrigin` cases, whose snapshots an earlier build leaves out of its listing and keeps on disk ([ADR-0094](docs/adr/0094-a-machines-first-start-on-another-version-saves-it-first.md)) |
| An ID a guest sees, such as a USB or PCI ID | `OSMatesHypervisor/DeviceIdentifiers.swift` and the table of [ADR-0057](docs/adr/0057-device-ids.md); the serial port's product string is also part of the bootstrap |
| Behaviour that coordinates machines, workers or networks | a use case in `OSMatesApplication/UseCases` |
| Something a use case needs from the outside world | a port in `OSMatesApplication/Ports`, implemented by an adapter and faked in `OSMatesTesting` |
| A message between processes | `OSMatesContracts`; the bootstrap of [ADR-0093](docs/adr/0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) in `UpdateBootstrap.swift`, `BootstrapMessages.swift` and `Packages/OSMatesKit/Tests/OSMatesXPCTests/Fixtures/update-bootstrap.json` stays as it is from the first release on |
| Code that calls an Apple framework | the adapter module for that framework |
| Code on a Core Audio realtime thread | `OSMatesAudioRealtime`, in C and Objective-C, which the SDK's realtime-safe initializers need, and nothing that blocks: the target treats function-effect warnings as errors ([ADR-0099](docs/adr/0099-engine-machines-play-and-record-through-a-usb-audio-device.md)) |
| Code that runs in a guest | `osmates-agent/` (Rust); its protocol changes with `OSMatesGuestAgent` and ADR-0032, except the bootstrap of ADR-0040 and `osmates-agent/tests/fixtures/bootstrap.json`, which stay as they are from the first release on |
| An MCP tool | its definition in `OSMatesMCP/ToolDefinitions.swift`, which `ToolSchemaTests` checks, within the `tools/list` budget that `MCPStaticSurfaceTests` holds ([ADR-0120](docs/adr/0120-the-tool-list-has-a-size-budget-that-ci-holds.md)), the one kind of operation it may do (two for `vm_run`) in `ToolOperations.swift`, by which profiles list it, and the `AgentOperation` osmatesd classifies its requests as ([ADR-0077](docs/adr/0077-agent-permissions-approvals-and-leases.md)); a computer-use tool also gets its `osmates agent` command in `OSMatesCLI/AgentScreenCommands.swift`, with its arguments built in `OSMatesMCP/AgentCommandLine.swift` and a row in `AgentCommandLineTests`, which `AgentCommandReferenceTests` checks against the reference; and the skill in `plugins/osmates`, within the 4,096 bytes `SkillTests` hold, if it changes how tools are used ([ADR-0143](docs/adr/0143-agents-drive-machines-with-osmates-agent-in-the-session-mcp-opens.md)); a change to `screen_elements`' reads keeps each mode within the ceiling `ElementReadBudgetTests` holds on the trees recorded in `OSMatesMCPTests/Fixtures/Elements` ([ADR-0142](docs/adr/0142-element-reads-come-interactive-as-a-skeleton-or-as-changes-within-a-budget.md)) |
| Code or data from another project that the app links, carries or downloads | a folder in `ThirdParty` with its license and notices unchanged, a README and `component.json` ([`ThirdParty/README.md`](ThirdParty/README.md)); code linked into anything OSMates ships must pass the license policy, which every build checks ([ADR-0087](docs/adr/0087-open-source-notices-and-sbom.md)) |
| An error a person or an agent can act on | its words in `ServiceError.explanation` or the Domain cause, its steps as `RecoveryAction`, and how each surface runs them in `CommandLineRecovery`, `MCPRecovery` and the app's `RecoveryText`; no OSMates command, flag or tool in the words, which `ServiceWordsScanTests` checks ([ADR-0104](docs/adr/0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md)) |
| Wiring, argument parsing, process lifetime | the executable target |
| A UI model: its state, its rules and the requests it makes | `OSMatesPresentation`, an `@MainActor @Observable` model that returns typed values, tested with fakes in `Packages/OSMatesKit/Tests` |
| A view of the app or the worker, SwiftUI or AppKit, and its words | `OSMatesInterface`, with its text in `Resources/Localizable.xcstrings` and a screenshot suite in `Tests/OSMatesInterfaceTests/Screenshots`; today's views move there as UI-17's parts rewrite them ([ADR-0047](docs/adr/0047-library-window-and-machine-creator.md) point 2) |
| The App, its scenes, the delegates, window controllers and menus that compose views | the `OSMates` and `OSMatesWorker` targets, their text in `OSMates/Localizable.xcstrings` and `OSMatesWorker/Localizable.xcstrings` |
| Sending the library to a machine, one of its views or an Agents destination from any window | `LibraryNavigation` from the environment, then the library window; the destination takes what was asked once it shows ([architecture](docs/architecture.md#conventions), [ADR-0155](docs/adr/0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)) |
| A word or symbol both the app and the worker show: a machine's status, an action's title, a confirmation, a failure's button | `OSMatesInterface`, read from the engine's types (`MachineStatus`, `MachineAction`), never a copy per surface |
| An AppKit control that imports no model, such as `ListingTable` | `OSMatesInterface`, in `Tables/`, where package tests run it; the views hand it their rows and text ([ADR-0047](docs/adr/0047-library-window-and-machine-creator.md) point 2, amended by FX-135) |
| Crash reports and usage statistics | the summaries and `ReportEnvelope` in `OSMatesDomain`, whose checks match the site's, with `Fixtures/Reports` as the contract both repositories test against; the `Reporter` use case; `OSMatesReports` (outbox, transport, MetricKit, switches), which only the app links; and `ReportsModel` in `OSMatesPresentation` ([ADR-0126](docs/adr/0126-crash-reports-and-usage-statistics-stay-off-until-the-person-turns-them-on.md)) |

Rules:

- Domain and Application never import a system framework other than Foundation, except the domain's Compression
  ([ADR-0100](docs/adr/0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md)) and CryptoKit
  ([ADR-0098](docs/adr/0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md)).
- Adapters do not import each other.
- Add a port only when it has a second implementation, and a fake counts.

`docs/architecture.md` explains each rule.

## Interface conventions

The app and the worker use system parts the way Apple's own apps do. `make lint` holds what a search can find
(Enforcement, below).

Look:

| Do | Don't |
|---|---|
| Secondary text with `.foregroundStyle(.secondary)`; values in the readable foreground `LabeledContent+Readable.swift` keeps | Red text for errors, `.foregroundStyle(.red)`, `Color.red`, `NSColor.systemRed` |
| An error or a warning as a `Label` with `xmark.octagon.fill` or `exclamationmark.triangle.fill` in `.multicolor`, the text in the normal color, or `ExplanationView` | Color as the only signal |
| Two facts as title and subtitle, three as title, subtitle and a trailing value, or `LabeledContent` rows | Facts joined with a middle dot or a dash |
| State as a word with its SF Symbol from `OSMatesInterface` (`MachineStatusLabel`) | Capsule badges, colored dots, a filled circle for running |
| System sizes: `.presentationSizing(.fitted)` with a minimum and an ideal size, `.defaultSize` for a window | `.frame(width:)` with a number on a sheet or a window; `.presentationSizing(.form)`, a fixed 470 x 400 on macOS 27 |
| Exact text (commands, keys, JSON) as selectable `.monospaced()` text in a form row, or a `GroupBox` for a block | Code on a rounded fill |
| Empty, failed and unavailable states as `ContentUnavailableView`, each with its action | A blank table, or "None" after a failed read |
| Content images at fit size or the system icon size | Placeholders and spinners drawn in shapes |
| System fonts through the control's text styles, section headers from `Section` | `.font(.system(size:))`, bold headers made by hand |
| Liquid Glass only where the system puts it: toolbar, sidebar, sheets | Glass or material cards in content, `.glassEffect` on custom views |
| The system's drop highlight | A drawn drop border |
| The accent color for the one custom overlay, the agent's pointer | Purple, shadows, gradients, a forced dark appearance |

Words:

- Title Case for window titles, menu items, buttons, toolbar labels, section headers and tabs ("Take Snapshot…", "Show
  Agent Activity"); sentence case for descriptions, footers, help tags, alerts that ask and notifications ("Delete
  “ubuntu”?", "ubuntu is ready").
- An ellipsis only when the command asks for more before it acts.
- Machine and file names in curly double quotes in sentences and titles: “ubuntu”.
- One word per idea: Start a stopped machine, Resume a suspended or paused one, Shut Down asks the guest, Force Stop cuts
  power, Restart. Stopped and Failed are states. "Machine", never "VM" or "guest" in the app's own words, but where
  guest names the system inside.
- Name what happens, not the mechanism; no SHA-256, JSON-RPC or relay ratios in primary text.
- A button says its action; never OK for a choice. Cancel cancels.
- No em dash and no middle dot in any string.
- Every string the app or the worker shows is in a String Catalog: the app's, the worker's or `OSMatesInterface`'s.
  Text osmatesd words, explanations and notices, shows as osmatesd gives it.

Keyboard and accessibility:

- Every command is in a menu, with the standard shortcut where one exists.
- `.keyboardShortcut(.defaultAction)` only on a safe affirmative button (Continue, Create, Connect, Save Diagnostics,
  Finish Update, Revert when the state is saved first); never on Allow, Delete, Force Stop, Revoke, Disconnect or Undo
  Agent Session.
- Escape cancels every sheet; an approval's Escape is Don't Allow.
- A row that combines its children gives a label and a value; an icon-only button has a label; decoration is hidden.
- Nothing is told by color alone.

Enforcement:

- `make build` runs `scripts/sync-strings.sh`, which brings each String Catalog in step with the strings the build
  extracted, as only an Xcode IDE build does by itself. Commit what it writes; a rebase takes main's catalog and builds
  again rather than merging one by hand.
- `make lint` runs `scripts/check-interface.sh` over `OSMates/`, `OSMatesWorker/` and `OSMatesInterface`: red text
  (also `.red` and `.systemRed` as implicit members), color literals, drawn shapes, corner radii, shadows, gradients, fixed font sizes, fixed widths, an em dash or a
  middle dot in a string, and a status word written outside `OSMatesInterface` fail, and so does a key the code uses
  that its catalog lacks, an interpolation of a type the check can't tell matching any format specifier
  (`scripts/test-check-interface.sh`). An offender that stays takes one line in
  `scripts/check-interface/allow/permanent.txt`, the only allow list, which holds the measured exceptions, none today;
  a line whose file or offender is gone fails too: the agent's pointer, the one drawing no system control replaces, shapes its name's material with a mask image. UI-17's per-part lists are
  gone with their parts. `--list` prints every offender.
- A pull request that changes what a person sees carries before and after images. A view in `OSMatesInterface` has a
  suite in `Tests/OSMatesInterfaceTests/Screenshots/<Area>Screenshots.swift` over fixture models: `make screenshots`
  draws in en_US whatever the Mac's region and writes `<surface>-<state>-<light|dark>[-small].png` into
  `.build/screenshots/<branch>`, through `Screenshots` in `OSMatesTesting`, which draws in a window never put on screen and needs no Screen Recording permission;
  `make test` runs the suites without writing. `Screenshots.appIcon` is the icon of the `make build` app, the generic
  one without it; `SCREENSHOT_FRAMES=<folder>` gives the Dock tile's shots real guests' screens, `top-bar.png` and
  `taskbar.png`, which no repository file holds. Only a window's content draws: its title bar and toolbar, menus, a
  sheet's presentation and glass behind other windows don't draw off screen, and the pull request says so. A `List`
  fills its rows on later turns of the main queue, which the harness's own turns don't reach from a test's main-actor
  job: `LibraryShots` in `LibraryScreenshots.swift` lets a view settle in a window of its own first. A sidebar's text
  is vibrant, which only Core Animation's filters draw and a view's bitmap leaves nearly black in dark: `LibraryShots`
  hands the harness the settled layers as a `CARenderer` drew them. A selected row draws without its emphasis, as in
  a window that is not key. `OSMATES_PSEUDOLANGUAGE=double` draws every string at twice its length; `accented` draws
  from an accented copy of OSMatesInterface's catalog made by `scripts/accented-strings.py`, since Foundation's own
  accented mode accents the letters of `%lld` and crashes on strings that mix `%lld` and `%@`. Push buttons in a row go
  in `ButtonRow` (`OSMatesInterface/Layout`), which stacks them when their titles don't fit.

## Docs

`docs/guide` is the user documentation: one Markdown file per page, which osmates.com publishes at
`https://osmates.com/docs/<page>` from the branch `site` at each release
([ADR-0092](docs/adr/0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md)).

- A change in behaviour updates its guide in the same pull request. The guides describe `main`, the next release.
- A page starts with its `#` title and a paragraph that says what it covers, and `docs/guide/navigation.json` lists
  it once. It has no front matter and no raw HTML: a placeholder such as `<machine>` goes in code.
- Link another page by its file, such as `known-issues.md#...`, the rest of the repository by a relative path, and the
  site's own pages, such as the reference, absolutely: `https://osmates.com/docs/cli/vm/create`,
  `https://osmates.com/docs/mcp/vm_exec`.
- The guides are public copy: short sentences, the reader as "you", contractions, no em dash, and no competing
  product named.
- After a command, an option or an MCP tool changes, run `make docs-reference` and commit `docs/reference`.
  `GuideTests` checks every `osmates` command in the guides' code blocks and code spans, with its options and the
  values the reference lists, and every tool name and `https://osmates.com` link, against it.
- An open roadmap item with an effect users see has a section in `docs/guide/known-issues.md`, which ends with
  "Workaround: ..." or "No workaround yet.". The pull request that finds it adds the section, and the one that fixes
  it removes the section.
- A docs fix for the published release merges into `main` first, and is then cherry-picked onto `site`; osmates.com's
  pin moves to it at its next deploy.

## API changes

The command line's commands, options, `--json` output, error object and exit statuses, the MCP tools with their
arguments and structured content, and the error codes are one API, versioned by OSMates' own version under SemVer
([ADR-0130](docs/adr/0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md)).
`docs/guide/api.md` says what users may rely on.

- After a change to any of it, run `make docs-reference` and commit `docs/reference`, `api.json` and `schemas/`
  included. `make api-baseline` then `swift test --filter APIBaselineTests` prints each change since the last release
  as an `::notice title=API::` line, as CI does on every pull request.
- From 1.0.0, a breaking change (a command, option, tool, status, code or field removed, made required or narrowed)
  waits for the next major, and an addition needs a minor release; CI fails otherwise. Within a major, a new output
  property is optional.
- A command that takes `--json` conforms to `JSONCommand` and holds `@OptionGroup var output: OutputOptions<T>`, `T`
  the Codable type it prints, with `form` `.lines` when it prints one value a line; a second type it prints with a
  flag is `JSONOutput<T, A>` with `alternativeFlag`. A command that exits with statuses beyond the common ones
  conforms to `CommandExitStatuses`. `make docs-reference` fails on a `--json` command that doesn't conform, on a
  `--help`, `-h`, `help` or `--version` of the built `osmates` that does not exit 0 with its text on standard output
  alone, and on a wrong command line that does not exit 64.
- A new MCP tool gets a case in `ToolOutputs`, the schema of its structured content from the types it encodes, also
  when its result holds an image; `ToolOutputsTests` fails until it has one, and every MCP test validates the tool's
  results against it. The server leaves structured content out of a result with an image, but for a failure's
  `error`, so its text says everything too.
- An `osmates agent` command conforms to `AgentToolCommand`, which names its tool: its `--json` prints that tool's
  structured content and its failures MCP's error object, `osmates api-reference` gives it the tool's output, and
  statuses beyond the common ones come from `CommandExitStatuses`, as for the other commands
  ([ADR-0143](docs/adr/0143-agents-drive-machines-with-osmates-agent-in-the-session-mcp-opens.md)).
- The schemas come from the Codable types (`TypeSchema`): a new raw enum under an output is `CaseIterable`, an enum
  with associated values conforms to `EncodedCases` in its own file, and a type with hand-written Codable conforms to
  `SchemaDescribed` (`OSMatesAPI`): a Domain type in `DomainSchemas.swift`, an adapter's type in its own module.
  `make docs-reference` stops naming the type and the path until it does.
- A new `ServiceError` case is listed in `ServiceError.EncodedCase` and has a sample in `ServiceErrorSamples`; the
  build fails until it is.
- A command fails by throwing: a `ServiceError`, a `CommandLineFailure` for a failed check (`checkFailed`) or a
  Control-C (`interrupted`), or a `ValidationError` for input found wrong while it runs. A check that reads only the
  command line goes in `validate()` or an argument's `transform`, so it exits 64 before the command runs. Never print
  an error and exit by hand. An MCP tool fails with `MCPToolResult.failure(_:)` or `MCPRecovery`, so every `isError`
  result carries `error`, and no structured content holds `null`.
- A duration in an output is `Milliseconds`, never `Duration`.

## Rules every change follows

- **Public APIs only.** No private SPI, no undocumented behaviour, no workarounds for SIP, TCC or guest OS
  requirements ([ADR-0002](docs/adr/0002-public-apis-only.md)).
- **Style.** Follow the [Swift API Design Guidelines](https://www.swift.org/documentation/api-design-guidelines/)
  and keep `make lint` clean (`make format` fixes most findings). Do not force-unwrap, force-try or use
  implicitly unwrapped optionals.
- **Concurrency.** Swift 6 language mode with complete checking. `@unchecked Sendable` needs a comment that says
  how the value is kept safe.
- **Tests.**
  - Use Swift Testing, except in `OSMatesUITests`, which uses XCTest and XCUIAutomation as Apple advises for UI
    tests.
  - Test new use cases and domain rules with fakes in `Packages/OSMatesKit/Tests`.
  - Add a new unit test target to `UnitTests.xctestplan` in Xcode.
  - Cover behaviour that needs a signed build or a VM in `OSMatesIntegrationTests`.
  - Record a platform bug as a `withKnownIssue` canary, not as a skipped test.
- **Untrusted bytes.** A change that adds or changes code reading bytes from a guest, a guest's disk, the network, a
  download, a file or link another program hands over, or an MCP client adds or updates its row in
  [`docs/threat-model.md`](docs/threat-model.md) and its fuzz target, names the target in its module's registry and
  in `FuzzCorpus.suites`, writes its seeds, and runs `make fuzz FUZZ_TARGETS=<its targets>`. Device code copies a
  guest structure once and checks the copy, as `NVMeCommand`, `TRB` and the virtqueue's descriptors do; a guest address
  is checked to lie in RAM with its whole extent when the device takes it, and arithmetic on one not yet checked uses
  `addingReportingOverflow` ([ADR-0103](docs/adr/0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md)).
- **Decisions.** A change to the process model, module boundaries, platform requirements or project
  conventions needs a new ADR in `docs/adr`. Number it after the last one, and write it as context, decision and
  consequences ([ADR-0001](docs/adr/0001-record-architecture-decisions.md)). Do not edit an accepted ADR's
  decision; supersede it with a new one.

## Releases

A release's version is `MARKETING_VERSION` in `Configs/Shared.xcconfig`: each beta is `0.N.0`, counting up from 0.1.0,
a fix `0.N.P`, and 1.0.0 comes at M8. `CFBundleVersion` is the same number, which Sparkle compares, and a version is
published once ([ADR-0083](docs/adr/0083-notarized-releases-and-sparkle-updates.md)). Set it in the release's pull
request, with the update's notes in `docs/releases/<version>.md`: no title, and only the Keep a Changelog headings that
apply, as `## Added`, `## Changed`, `## Deprecated`, `## Removed`, `## Fixed` and `## Security`, and links that are
absolute URLs. `make release` refuses a version without its notes. Sparkle shows them, then Known issues, the sections
of [`docs/guide/known-issues.md`](docs/guide/known-issues.md) with their links made absolute, among them the unsigned
Windows agent's, which links `https://osmates.com/docs/windows-guest-agent`
([ADR-0089](docs/adr/0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md) point 4), then links to
its SBOM and to WinFsp's source, which it puts beside the DMG
([ADR-0087](docs/adr/0087-open-source-notices-and-sbom.md)), then the release before it on its channel, from the
appcast, and the guide's way back to it
([ADR-0094](docs/adr/0094-a-machines-first-start-on-another-version-saves-it-first.md)).
After the merge, tag the merge commit `v<version>`, or `v<version>-beta.<n>` for Sparkle's beta channel, and push the
tag: `.github/workflows/release.yml` checks that the commit is on `main` and has that `MARKETING_VERSION`, runs the
targets below on it, `make release`, `make publish` and `make announce`, then moves the branch `site` to the tag through
GitHub's refs API, which osmates.com publishes the docs from. GitHub refuses the workflow's token that move when it crosses a change to `.github/workflows`: then the job
fails and prints the `git push --force origin <tag>^{commit}:refs/heads/site` to run by hand. If a release stops
before it publishes, delete its tag before you tag that version again. The same targets make a release on a Mac:

```sh
make release VERSION=0.2.0 [CHANNEL=beta]   # .build/release/0.2.0: the notarized DMG, its checks, dSYMs, appcast
make publish VERSION=0.2.0                  # uploads feed/ to the bucket behind OSMATES_DOWNLOADS
make announce VERSION=0.2.0                 # posts docs/releases/0.2.0.md to #osmates-releases, or skips without the webhook
make sbom DMG=<image>                       # a disk image's SPDX document and WinFsp's source beside it, by hand
```

While the beta is private, the Makefile sets `OSMATES_FEED_URL` to `https://osmates.com/beta/appcast.xml`, the app's
`SUFeedURL`, and `OSMATES_DOWNLOADS` to `https://osmates.com/beta/files/`, the URL the appcast, the notes and the SBOM
name the files under. osmates.com's Worker serves both from the folder `beta/` of the R2 bucket `osmates-downloads` to a tester's Mac or
browser alone, so `make release` without `CHANNEL=beta` stops: a build of the default channel can't connect to them.
A release of the default channel needs both set to public addresses, with the feed at `<downloads>appcast.xml`, where
its Homebrew cask's livecheck reads it. No other build has a feed: `Configs/Shared.xcconfig` leaves
`OSMATES_FEED_URL` empty, and the updater starts only with a feed and a key
([ADR-0154](docs/adr/0154-a-beta-mac-links-to-osmates-com-for-its-gated-updates-and-each-release-is-announced-in-discord.md)).

A release on the default channel also gets its Homebrew cask, `.build/release/<version>/osmates.rb`, beside `feed/` and
not in it, so `make publish` never uploads it: `scripts/cask.sh write` fills `scripts/homebrew/osmates.rb` with the
version, the disk image's SHA-256 and the downloads URL. A beta gets none. `make test` renders it with
`scripts/test-cask.sh`, which needs no Homebrew, and `make cask-check`, which `.github/workflows/cask.yml` runs when the
cask's files change, checks the template with `brew style`, `brew audit --cask --strict` and `brew livecheck` against
`scripts/homebrew/appcast-fixture.xml` on 127.0.0.1, in a throwaway tap it removes
([ADR-0127](docs/adr/0127-osmates-goes-on-the-path-through-a-link-and-a-homebrew-cask.md)).

A build before 1.0.0, or one released with `CHANNEL=beta`, is a beta: About says so beside its version, and Help > Known
Issues links what it lacks
([ADR-0155](docs/adr/0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)).
`CHANNEL` sets the build setting `OSMATES_RELEASE_CHANNEL`, which the app's and the worker's Info.plist carry as
`OSMatesReleaseChannel` and the release checks
([ADR-0092](docs/adr/0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md)).
A release also sets `OSMATES_REPORTS_URL`, which the app's Info.plist carries as `OSMatesReportsURL`, and checks that
only the app's binary carries `OSMatesReports`
([ADR-0126](docs/adr/0126-crash-reports-and-usage-statistics-stay-off-until-the-person-turns-them-on.md)).

`make release` first checks that the tree is committed, with no untracked file in the folders the build reads, that
`docs/soak/<version>` has a committed passing soak record of the release's code (below), and that every credential is
there, and names any that is not. Before anything is notarized it builds `osmates-sbom` and fetches
WinFsp's source and `pyspdxtools` 0.8.5 into `.build/sbom`, with its dependencies, each pinned by SHA-256 in
`scripts/spdx-tools-requirements.txt`; they need CPython 3.10 to 3.14 on the `PATH` (`brew install python@3.14`). After
stapling it writes `OSMates-<version>.spdx.json` for the app in the DMG, which `pyspdxtools` validates, and puts it and
`winfsp-2.1-source.tar.gz` beside the DMG in `feed/`, which `make publish` uploads. While the bucket has no appcast it
stops, since a missing feed is also a bucket that is not set up: the first release is
`make release VERSION=0.1.0 CHANNEL=beta FIRST_RELEASE=1`, made on a Mac: `release.yml` never sets `FIRST_RELEASE`, so
the first release cannot come from a tag. After its `make publish`, run `make announce VERSION=0.1.0` with
`DISCORD_RELEASES_WEBHOOK` set to the webhook URL, then tag it `v0.1.0-beta.1` and push the tag: the workflow sees the
disk image in the bucket, skips the build and the announcement, and only moves `site`. It skips only the newest version
of the published appcast, on the tag's channel, with no tag of that version on another commit. It stops at
a disk image the appcast doesn't list, which a publish cut off before its appcast leaves. On a Mac the credentials are:

- the team's Developer ID Application and Developer ID Installer identities in the login keychain. Only the team's
  Account Holder makes them; choose the G2 Sub-CA, since a certificate of the previous one expires in February 2027;
- `notarytool`'s keychain profile `osmates-notary`:
  `xcrun notarytool store-credentials osmates-notary --key AuthKey_<id>.p8 --key-id <id> --issuer <issuer>`, with a
  team API key from App Store Connect;
- Sparkle's EdDSA key in the login keychain under the account `osmates`, whose public key `scripts/release.sh` holds
  and passes to the release's archive alone: no other build, Debug or Release, checks for updates. Sparkle's tools are
  in `.build/xcode/SourcePackages/artifacts/sparkle/Sparkle/bin` after a build: `generate_keys --account osmates -p`
  prints the public key and `-x <file>` exports the private one. macOS may ask once whether `generate_appcast` and
  `sign_update` may use the key.

`make release` and `make publish` need the AWS CLI (`brew install awscli`), which speaks R2's S3 API, and
`R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` and `R2_BUCKET` (`osmates-downloads`; the Makefile's `R2_FOLDER` is `beta/` while the beta is private)
in the environment, from an R2 API token with Object Read & Write on that bucket. The gated URLs answer 401 to anyone
without a tester's token, so `scripts/appcast.sh` reads the published appcast with `get-object` and looks for a
published disk image with `head-object`, through `scripts/r2.sh`, and `release.sh` hands the four values to it alone,
never to the build. `make publish` uploads what the bucket does not have, and stops at a file the bucket
has with other bytes, since the appcast describes the local one: once a disk image is up, its version is spent, and a
release made again needs a new `MARKETING_VERSION`. The workflow takes the same credentials from repository secrets:
`DEVELOPER_ID_P12` (one `.p12` with both identities, base64) and `DEVELOPER_ID_P12_PASSWORD`, `NOTARY_API_KEY_P8` (the
`.p8`, base64), `NOTARY_API_KEY_ID` and `NOTARY_API_ISSUER_ID`, `SPARKLE_PRIVATE_KEY` (what
`generate_keys --account osmates -x <file>` writes), and the four `R2_` values, which the job that reads the tag gets
too. `make announce` posts to `#osmates-releases` on Discord through the secret `DISCORD_RELEASES_WEBHOOK`, the
channel's webhook URL, as OSMates: a line naming the version, then one embed with `docs/releases/<version>.md`, cut before a
heading to fit Discord's 4,096 characters, "Full notes in the update window." and a link to `https://osmates.com/beta`,
with no mentions. Without the secret it says it skips. The URL reaches `curl` only through a config on a pipe, and a
post Discord refuses fails the step without failing the release; run `make announce` again. `scripts/test-announce.sh`
checks the message and the post against `scripts/fakes/curl`, and `scripts/test-release.sh` and
`scripts/test-appcast.sh` check the addresses and the bucket's reads against `scripts/fakes/aws`, all in `make test`. A release builds with the network, for
the timestamps and the notary service, and downloads the disk images of the appcast's items, which Sparkle makes its
deltas from.

Every release, beta and fix included, passes the release soak of its code first
([ADR-0118](docs/adr/0118-every-release-passes-a-nights-soak-of-windows-on-the-engine.md)). `scripts/release-soak.sh`
checks the Mac, then runs `make windows-base` and `make soak`: this tree's Release build on a throwaway clone
`it-soak-<run>` of the Windows base with 6 GiB and no window, 50 restarts of Windows, 10 cold boots, Windows Setup's
in-place upgrade from the base's ISO, 50 restarts, the pinned cumulative update, 10 cold boots and end checks, with
`osmatesd` restarted on purpose 4 times and the guest's display, network, disk, clock, devices and event log checked
after every boot, and the worker's memory against its budget
([ADR-0149](docs/adr/0149-a-running-machines-worker-keeps-to-a-memory-budget-and-osmates-says-when-it-passes-it.md)).
It takes about 4 to 6 hours on an M4 Pro, holds the integration lock and the Mac's one guest, needs
60 GB free beside the base, the ISO and the 4.5 GB update it fetches, and keeps the Mac from idle sleep; a laptop keeps
its lid open and its adapter in. A run cut short, by its time limit or a killed process, goes on at the next `make soak`
of the same request (commit, phases, build kind, app and ISO) in the same boot of the Mac, with its clone and the
clone's base still there, and redoes the cut cycle; otherwise it starts again and names any panic report.
`OSMATES_SOAK_ONLY=restarts-1:3,cold-boots-1:2`, or the script's `--only`, runs some phases, which never makes a record.
The report, the record, diagnostics and any minidumps or Setup logs are in `.build/soak/<run>`. `scripts/release-soak.sh
record <run folder>` copies a passed, full record of a tree with no uncommitted changes in its code to
`docs/soak/<version>/<chip>.json`, and `make release` refuses a version without a committed passing record of a commit
whose code is the release's; notes, known issues and records may change after the soak. On another Apple silicon Mac,
`scripts/release-soak.sh --app <OSMates.app>` soaks a published release from the repository at its tag, which needs
about 110 GB free with the base's install; its record says `installed` and documents that chip only.

A release goes out in this order
([ADR-0092](docs/adr/0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md)):

0. The release's pull request is up to date with `main`, and its update pin in `scripts/fetch-test-tools.sh` is
   Microsoft's newest cumulative update for the base's Windows version. `scripts/release-soak.sh` runs on its head,
   and `record` is committed to it. From the soak's start until that pull request merges, nothing that changes code
   merges into `main`, or the gate refuses and the soak runs again.
1. The release's pull request, with its notes, merges.
2. Its tag is pushed; for 0.1.0, `make release` and `make publish` run on a Mac first.
3. The workflow moves `site` to the tag.
4. The owner moves osmates.com's docs pin to the tag and deploys it the same day.
5. For 0.1.0 only, invitations go out after that deploy.

Until step 4, a page new in that release answers 404 on the site; the notes carry the known issues in full.

The workflow's `tap` job commits a default-channel release's `osmates.rb` to the Homebrew tap `osmates/homebrew-tap`
as `Casks/osmates.rb`, after `scripts/cask.sh check --online` passes on it, so that `brew install --cask
osmates/tap/osmates` installs it. It runs only once the repository variable `HOMEBREW_TAP` names the tap, and pushes
with `TAP_DEPLOY_KEY`, a deploy key with write access to the tap alone; `GITHUB_TOKEN` reaches only this repository.
Whoever makes the repository public at RL-14 sets the tap up once, from a temporary folder:

```sh
gh repo create osmates/homebrew-tap --public --add-readme
ssh-keygen -t ed25519 -N '' -C homebrew-tap -f tap-key
gh repo deploy-key add tap-key.pub -R osmates/homebrew-tap --allow-write -t release
gh secret set TAP_DEPLOY_KEY -R osmates/osmates < tap-key
gh variable set HOMEBREW_TAP -R osmates/osmates -b osmates/homebrew-tap
```

Then delete the folder with the key. Until then the job is skipped, and a beta never runs it. The guide's Homebrew
section and a line in the README come with the tap's first cask.

`IntegrationTests.ReleaseInstall` checks a release on a clean Mac: with `OSMATES_MACOS_IPSW`, it installs a new macOS
machine and opens `OSMATES_RELEASE_APP`, the app `make release` exported, for the first time with the system in
German, Japanese and English; `OSMATES_RELEASE_DMG`, the notarized disk image, adds Gatekeeper's checks of a download
dragged to Applications in Finder, offline too, Register, a machine's worker launched from that copy, and a second
account that registers its own `osmatesd`. `OSMATES_RELEASE_PREVIOUS_DMG`, a release older than the feed's newest beta,
runs `updatesThroughSparkle` and `anUpdateGoesOnWithADownload`, each on a machine of its own: that release installed,
then updated through Sparkle from its feed, idle or with a creation's download going at 1 MB/s. A beta's guest Mac
reads the gated feed only once a tester connects it: with `OSMATES_RELEASE_BETA_SIGN_IN=1` the suite clicks Connect…
in the guest's Settings > Updates and waits 15 minutes while you open the machine's window from the library and sign
in with Discord in the guest's browser; without it the suite stops before Check for Updates…
([ADR-0154](docs/adr/0154-a-beta-mac-links-to-osmates-com-for-its-gated-updates-and-each-release-is-announced-in-discord.md)).
With `OSMATES_RELEASE_DMG` too, `updatesByDraggingOverTheOldCopy` drags the later release over the earlier one while it
runs, and `copiesElsewhereLeaveTheDaemonAlone` opens a copy of the earlier one from another folder. With
`OSMATES_RELEASE_DMG` and `OSMATES_MACOS_BASE`, `putsOsmatesOnThePath` installs the disk image on a clone of the macOS
base as its account, with its `~/.zprofile` and `~/.local` moved aside, turns on Settings > Command Line's two
switches, runs `osmates` by name in a new Terminal window, moves the app to `~/Applications` and opens it again, then
turns both switches off; `OSMATES_HOMEBREW_PKG`, Homebrew's signed installer package, adds `installsWithHomebrew`, which
installs Homebrew on another clone, then the release through a local tap with its cask, and zaps it
([ADR-0127](docs/adr/0127-osmates-goes-on-the-path-through-a-link-and-a-homebrew-cask.md)).

`IntegrationTests.Update` updates the build under test while machines run: `make update-variant` builds the next build
of this tree, its version's patch 99 and its guest agents of another build, into `.build/xcode-update-variant`, and
`make integration` passes it as `OSMATES_UPDATE_VARIANT` once it is there. The suite installs the build under test in
its work folder, swaps the variant over it with `RENAME_SWAP` and deletes the earlier copy, as Sparkle does, on library
Debian 13 machines it makes; `OSMATES_WINDOWS_BASE` adds a throwaway clone of that base, and
`OSMATES_UPDATE_MACOS_SOURCE`, a stopped macOS library machine such as the macOS base, a clone of it. Each machine is
checked for the `Before OSMates <version>` snapshot its first start on the next build takes and for a revert to it,
and a Debian machine stopped before the update is started on the next build and taken back to the earlier one, which
the suite swaps back over it ([ADR-0094](docs/adr/0094-a-machines-first-start-on-another-version-saves-it-first.md)). The
Windows clone's processor is compared before the update and after the next build's cold start. To check that a
build's standard processor reaches no machine made before it
([ADR-0096](docs/adr/0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md)), build the variant from a
detached worktree of this tree with `ProcessorModel.standard` edited, by
`make update-variant UPDATE_VARIANT=<this tree>/.build/xcode-update-variant` there. It registers `OSMATES_APP`'s
`osmatesd` again at the end of each test.

## Commits and pull requests

- Keep each commit to one logical change and make sure it builds.
- Write the subject line in the imperative mood.
- A pull request says what changed and why, and how it was tested. Name the integration tests you ran if the
  change touches workers, networking or the daemon.
- CI runs `make lint`, `make api-baseline`, `make test` with `GuideTests` and `APIBaselineTests`, an unsigned
  `make build`, `make docs-reference` and a check that `docs/reference` is committed, `make build-tests`,
  `scripts/check-schemas.py` with the pinned `jsonschema`, and lychee on the guides' links on every pull request,
  `make cask-check` when the cask's files change, and a release on every `v*` tag.
- GitHub Actions has started no job since about 2026-10-11. Until it does, run `make check` on your Mac before a
  merge; its `::notice` lines stand in for CI's, and a release comes from `make release` on a Mac.

## Developer Certificate of Origin

Every commit carries a `Signed-off-by:` line with your name and email, which `git commit -s` adds. With it, you certify
the [Developer Certificate of Origin 1.1](https://developercertificate.org) for that commit. A pull request with a
commit that lacks it is not merged. `git rebase --signoff origin/main` adds the line to every commit of a branch.

## License

By contributing, you agree that your contributions are licensed under the project's
[MIT License](LICENSE).
