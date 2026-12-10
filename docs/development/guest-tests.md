# Run guest tests

Run integration tests against real machines, prepare reusable bases and check releases with a soak.

## Before you run

The suites are `OSMatesIntegrationTests` in `Packages/OSMatesIntegration`, a package of their own that depends on
OSMatesKit by path, so no unit test build compiles them; their plans and manifests, which decide without a machine, are
OSMatesKit's `OSMatesIntegrationSupport`, whose tests run with the unit tests. `make integration` builds the app, agent
variant, `OSMatesStateProbe` and Linux test guest, then the suites in `Packages/OSMatesIntegration/.build`. It registers
the `osmatesd` LaunchAgent, its login job and Remote helper, then unregisters them after the run. The first run
downloads Alpine Linux into `.cache/` to build the test guest. Use `INTEGRATION_FILTER` to select a suite or test. See
the [test target list](testing.md#test-targets).

`make integration`, `make windows-base`, `make macos-base`, `make contract`, `make uitest`, `make soak`,
`make soak-week`, `make benchmark` and `make mcp-conformance` share your
`osmatesd`, its LaunchAgent and your library, so one runs at a time per user, its build included: a second names the
checkout and process using the lock and waits ([ADR-0055](../adr/0055-windows-suite-on-a-base-install.md)). Each
registration of `osmatesd` runs its login job, which in a login session that had no login run yet starts the machines
set to start at login, so the integration suites and `make uitest` refuse to register while a library machine has Start
at Login on; turn it off for the run ([ADR-0123](../adr/0123-machine-start-at-login.md)).

### Login jobs and cleanup

`IntegrationTests.StartAtLogin` has launchd run the login job with `launchctl kickstart` after it removes the session
record, which stands in for a new login. A registration or a kickstart only starts the job's run, so a test reads its
exit code once launchd counts the run and holds no process for it (`loginJobEnded(after:)`). A test process you start
without make, such as `swift test --package-path Packages/OSMatesIntegration --filter IntegrationTests/DisplayControl` with the variables `make integration` sets,
takes the same lock. A test ends its machines with `vm stop --force` and fails when one does not end stopped. A delete
that a revert or restart in flight refuses is tried again, the machine forced off each time, for up to 2 minutes.

### Tests with two guests

Tests run one guest at a time ([ADR-0055](../adr/0055-windows-suite-on-a-base-install.md) point 11): a test stops a
machine before it starts another, such as its clone or a throwaway run of it; the Windows suite's own rule is below. A
test whose check needs two guests running at once has the trait `.requiresTwoGuests` with its reason and runs only with
`OSMATES_TWO_GUESTS=1`, on a Mac with room for both; otherwise it is skipped with that reason. These are
`NetworkHandoff.workersShareANetworkOwnedByTheDaemon` and `.machinesOnAHostOnlyNetworkReachEachOther`,
`DaemonRestart.machinesOnASharedNetworkReconnectAfterTheDaemonRestarts`,
`MultiInstanceWorker.eachMachineRunsInAWorkerOfItsOwn` and `.killingOneWorkerLeavesTheOtherMachineRunning`, and
`NetworkStart.aVirtualizationMachineOnNATHasANetworkOfItsOwn`. What one guest shows of them runs without the setting:
`DaemonRestart.aMachineOnASharedNetworkReconnectsAfterTheDaemonRestarts`,
`MultiInstanceWorker.aMachinesNameIsOnItsServiceAndOSMatesOnItsWorker` and `.killingAWorkerFailsItsMachine`. With the
setting, `CloudImages.holdsADebianMachineOnAFragmentedDisk` also boots each clone beside its machine while it writes,
and `TemplateForAgents.runsOneCommandPerCloneOfIt` runs its three clones at once.

## macOS installations and bases

The macOS suite runs only when `OSMATES_MACOS_IPSW` is set, to `latest`, the newest image this Mac supports, or to an
IPSW file. Alone, it installs: `osmatesd` downloads the image into its image cache once, 25.6 GB (23.8 GiB) for macOS
27.2, and the machine keeps 28.5 to 31.8 GB (26.5 to 29.6 GiB) more; while it runs, the install holds up to 35.1 GB
(32.7 GiB) with the installer's files in your temporary folder. An IPSW file is copied for the install, so it needs its
size again. A creation from macOS 27 or later then boots once more and types into its own Terminal to install the
guest agent, for a few minutes that need no answer from you; typing into its window meanwhile can disturb it
([ADR-0080](../adr/0080-macos-creation-installs-guest-agent.md)).

### Create and reuse a base

`OSMATES_MACOS_IPSW=latest make macos-base` installs a base that way, runs the creation's checks on it and keeps it
stopped under a fingerprinted name, or names the one that already matches the tree and this Mac. With the image
setting, `OSMATES_MACOS_BASE=auto`, or a base's name, clones that base and runs every check after the creation's on the
clone, which saves the 4.5 to 21 minutes of `vm create`. A file's build is read from its `Restore.plist` before any
machine starts. A base is refused when the image's build, the account and its set-up, a file of
`MacOSBaseManifest.installCodePaths`, this Mac's macOS build or the machine defaults differ, and when it was started,
written or snapshotted; never start it. A change to how macOS installs, the creation's code in the supervisor, the
engine or the restore image's handling, runs the suite without `OSMATES_MACOS_BASE`. A change to a file of that list
makes the base stale on its own, and the next `make macos-base` makes it again, which runs the creation's checks. Once
a base is made, the image's entry in the cache can go: an install or a new base downloads it again
([ADR-0112](../adr/0112-macos-tests-use-base-install-clones.md)). The base's set-up pins languages
en-US and en-GB, region GB, Europe/London and the Dvorak keyboard layout. `checksTheLocale` verifies those
settings. Typing, shortcuts, paste and sign-in all use the Dvorak map. `OSMATES_MACOS_LOCALE=1` beside `OSMATES_MACOS_IPSW` runs `IntegrationTests.MacOSLocale`
(`INTEGRATION_FILTER=IntegrationTests/MacOSLocale/`), which installs a French machine of its own; without it the test is
skipped, even when named
([ADR-0125](../adr/0125-macos-creation-applies-regional-settings.md)).

### Base clones and accessibility

`OSMATES_UPDATE_MACOS_SOURCE`,
`OSMATES_MACOS_QUEUE_MACHINE`, whose `IntegrationTests.MacOSQueue` needs `OSMATES_TWO_GUESTS=1`, and
`OSMATES_UITEST_MACOS_MACHINE` can name the base, which each clones. The suite also checks the forwards
`IntegrationTests.MacOSForwards` checks, once its sshd runs. Its `elements` step
allows OSMates Agent to use accessibility features as a person would, through the guest's own pointer and keyboard: it
clicks macOS's request, the switch in System Settings and types the account's password; leave the machine's window alone
meanwhile. The agent's AX code has no Rust tests that run in a guest, so this step covers it. An ad hoc build, as in CI,
asks again after every build, and a guest moved between a development and a Developer ID build asks once
([ADR-0081](../adr/0081-macos-accessibility-tree.md)).

## Permissions, networking and tools

`make integration` saves the tests' attachments, such as the Windows suite's screenshot of Device security, in
`.cache/integration-attachments`. The CLI opens the image and hands it to `osmatesd` as a descriptor, so neither
`osmatesd` nor a worker reads Downloads, Documents or the Desktop
([ADR-0047](../adr/0047-library-window-and-machine-creator.md)); macOS may ask once for the app that runs the tests.
`IntegrationTests.Library` resets the app's and the workers' Downloads decisions with `tccutil` and checks the privacy
log for a request from `osmatesd` or a worker; allow Terminal or Xcode to write into Downloads if macOS asks. The reset
also forgets the answer for a share in Downloads ([ADR-0043](../adr/0043-shared-folders.md)), which macOS asks again
at the machine's next start; the test fails while a machine with shares runs. `IntegrationTests.CloudImages`,
`IntegrationTests.MacOS`, the Windows suite's `ssh` step and the library's SSH UI tests connect from the Mac to guests
with ssh: allow Local Network once for the app macOS names, the terminal that runs `make integration` or OSMates
([ADR-0056](../adr/0056-ssh.md)). They leave `~/.ssh` alone, and reach machines through a configuration of their own
that includes OSMates'. `IntegrationTests.PortForwards` and the Windows suite's `forwards` step listen on the Mac's
loopback at ports 18000 to 18010 and 15300 to 15302, and fail when another program holds them.

### Egress and DNS

`IntegrationTests.Egress.keepsItsThroughput` compares a filtered Debian 13 machine's throughput with a direct one's and
counts the filter's CPU. It runs only with `OSMATES_EGRESS_CALIBRATE_TO`, a new file where a passing run writes its
bounds, or `OSMATES_EGRESS_CALIBRATION`, such a file from a passing run of the same build configuration to check
against ([ADR-0086](../adr/0086-worker-enforces-network-egress-policy.md)). `IntegrationTests.GuestDNS` checks a name
only the Mac's VPN resolves when `OSMATES_SPLIT_DNS_NAME` names it and `OSMATES_SPLIT_DNS_ADDRESS` gives its IPv4
address, which its allowlist step needs in 10.99.0.0/24; without them those steps are left out
([ADR-0015](../adr/0015-linux-machines-from-cloud-images.md)).

### Host loopback and forwards

`IntegrationTests.HostLoopback` and the Windows suite's `host-loopback` step bind UDP and TCP on the Mac's loopback, the
machine network's `.1`, its LAN address and the wildcard at 11 ports from a random base between 20000 and 40000. The
Linux guest sends raw frames to them as root; the Windows step connects with `TcpClient`. Only the test process judges
what arrived
([ADR-0153](../adr/0153-guest-isolation-from-host-loopback.md)). `forwardsThroughMCP`
opens the question's link, as the notification's click does, and answers it in the Agent Question window when the
terminal is trusted for Accessibility; otherwise it records a known
issue, the person's check, and adds the forwards from the command line. `OSMATES_MACOS_MACHINE=<machine>` adds
`IntegrationTests.MacOSForwards`, which forwards ports 12222 and 15310/udp to a macOS machine with Remote Login, and
stops the machine again when it started it ([ADR-0084](../adr/0084-port-forwards-through-the-guest-agent.md)).

### Disk and graphics tools

`make integration` downloads fio 3.43 for Windows into `.cache/test-tools` and checks its SHA-256: the Windows suite
measures the disk with it. fio is GPLv2 and only for the tests; it is not committed or put in the app. Its thresholds
need a quiet host with memory to spare, since the disk image goes through the host's page cache. The `disk` step then
reads once more while the test keeps every processor of the Mac busy, and needs 70 percent of its quiet best
([ADR-0070](../adr/0070-engine-threads-use-user-initiated-qos.md)).

`make integration` builds the Windows suite's graphics probes into `.cache/graphics-probes` with llvm-mingw, and
downloads Microsoft's WebView2 SDK 1.0.4314.35 from nuget.org into `.cache/test-tools/webview2`, checked against its
SHA-256: the `graphics` step runs them on the guest's desktop, installs Microsoft's Compatibility Pack from the Store
with winget for a while and removes it again. Neither is committed or put in the app
([ADR-0114](../adr/0114-windows-driver-updates-and-display-recovery.md)).

### Sound

`make integration` downloads alsa-utils and the six libraries it needs from Ubuntu's resolute release into
`.cache/test-tools/alsa` once, each checked against its SHA-256: `IntegrationTests.HypervisorEngine.playsAndRecordsThroughUSBAudio`
installs them in its Ubuntu guest from its seed disc. That test and the Windows suite's `sound` step have a Debug worker
play into a file and record from one through its `TestSound` default, keyed by machine, which only a Debug build reads;
the step deletes it after. The step then plays an inaudible tone through the Mac's default output, and records through
the Mac's microphone only when macOS already allows the worker, never asking.
`IntegrationTests.CoreAudioSound` plays silence on the Mac's default output, and records from its default input only when
macOS already allows the test process ([ADR-0099](../adr/0099-engine-uses-usb-audio.md)).

The macOS suite's sound step plays a system sound at a twentieth of the guest's volume and watches Core Audio's process
objects for the framework's service, `com.apple.Virtualization.VirtualMachine`, which runs every machine's sound on
Virtualization.framework: run one guest at a time. Its steps with the Mac's microphone run only when macOS already
allows the worker and the Mac has an input. Without the grant the run prints that only the Mac's side proved the
silence; on a Mac without an input, that neither side proved it and the unit tests do
([ADR-0144](../adr/0144-macos-audio-configuration-at-startup.md)).

### Sleep and wake

`IntegrationTests.HostSleep` and the Windows suite's `host-sleep` step feign the Mac's sleep for their machine alone
through a Debug worker's `TestHostSleep` default, keyed by machine, `asleep` or `awake`, which only a Debug build reads
and only its changes count; they delete it after. Each deletes its guest's default route once, before a sleep, and
reads the worker's keep-awake assertion from `pmset -g assertions`. Real sleeps need a night: `sudo
scripts/test/schedule-wakes.sh HH:MM`, the only root step, schedules 135 wakes from that time, and
`swift scripts/test/sleep-cycles.swift --cycles 50 --keep-awake-from 26 <machine>...`, started in the background, sleeps the
Mac with `pmset sleepnow` between them, 50 short sleeps and a long one a machine, one machine at a time, and stops at the
first key or click; with `--injected` it holds the machines through `TestHostSleep` instead, at any time, and deletes
it when it fails, ends or gets SIGINT, SIGTERM or SIGHUP, and with `--dry-run` it prints the plan for the
`pmset -g sched` lines on its input, which `schedule-wakes.sh --dry-run HH:MM` prints without root
([ADR-0109](../adr/0109-machine-sleep-and-wake-behavior.md)).

### Memory pressure, heat and displays

`IntegrationTests.HostStress` needs a Debug build and no other running machine. It feigns the Mac's condition for its
own Debian 13 machine and loads, heats and sleeps nothing: a Debug `osmatesd` takes `TestMemoryPressure` (`normal`,
`warning`, `critical`) and `TestThermalState` (`nominal`, `fair`, `serious`, `critical`) from
`com.osmates.OSMates.Daemon`'s defaults beside macOS's, and a Debug worker takes `TestScreenSize`, keyed by machine, the
visible area of its window's screen in points such as `800x600`. Each counts on a change only, so a value an earlier
run left does nothing. The suite writes the calm values and deletes the keys at its end, restarts `osmatesd` before its
memory row so that no earlier notice holds the new one back, and reads the notice through the app's `TestNoticeLog` as
`IntegrationTests.Notices` does. A display plugged in, a lid closed and a real hot or short Mac are hand checks
([ADR-0170](../adr/0170-host-memory-heat-and-displays.md)).

The guest's cursor on the Mac's pointer is a hand check on a real window too: a Debug worker takes `TestCursorLog`,
keyed by machine, the path of a file it writes a line to for each cursor shape a display's view puts on the pointer,
with the display, the size and hot spot in points, the SHA-256 of the shape's pixels, and the app's current cursor 100
ms later. With the machine's window in front under the pointer, a text field the guest opens under its cursor logs the
I-beam after the arrow, and `screencapture -C` shows it on the Mac's pointer while the window's own capture leaves it
out ([ADR-0226](../adr/0226-displays-extend-one-desktop.md)).

View > Enter Full Screen on All Displays is a hand check on real windows, through an accessibility action on the menu
item. A Debug worker takes `TestScreens`, keyed by machine, the Mac's screens as `x,y,WxH@scale` in points with the menu
bar screen first, such as `0,0,1512x982@2 1512,0,2560x1440@1`, and `TestSeparateSpaces`, keyed by machine, a boolean.
The fake screens decide the ports, the sizes, the scales and the layout the guest gets, while the windows go full
screen on the real screens; a change of `TestScreens` is a change of the Mac's screens, and one an earlier run left does
nothing until it changes. Deleting the key gives the real screens back. Two real screens, such as a second Mac by
AirPlay, check where each window lands. A Debug worker started with `TestAppearance`, `dark` or `light`, draws its
windows and menus in that appearance, for images of both.

### Saved processor state

`make integration` also builds the state probe, `OSMatesStateProbe`, into `.build/state-probe` and signs it ad hoc with
the hypervisor entitlement: `IntegrationTests.HypervisorEngine.restoresEveryRegisterAndTheGIC` saves a small machine's
vCPUs and GIC with it in one process and restores them in another
([ADR-0064](../adr/0064-hypervisor-memory-and-suspend.md)) and checks that the save and the restore's read leave the
pages it never wrote untouched ([ADR-0097](../adr/0097-guest-memory-counted-once.md));
`clearsTheActivePrioritiesAResetKeeps` resets one with an interrupt active on vCPU 0
([ADR-0018](../adr/0018-hypervisor-engine.md)). The probe imports the engine for testing, so it builds in Debug only.

## Linux and host checks

`OSMATES_KEEP_FAILED_MACHINES=1 make integration` keeps the library machines of a test that failed, so that a guest's
crash dump, such as a Windows bugcheck's, can be read; it stops them with a forced stop, so the next test's guest runs
alone. Delete them with `osmates vm delete`. On a Mac with a battery, `OSMATES_PULL_ADAPTER=1 make integration` has
`reportsTheMacsBattery` and the Windows suite ask you to pull the power adapter and plug it back in, and checks that the
guests follow within 5 seconds ([ADR-0050](../adr/0050-hypervisor-battery.md)).

### Disk space and memory pressure

Each test of `IntegrationTests.VolumeRoom` makes a 16 GB disk image volume of its own and removes it at its end: the
one without a machine writes about 12 GiB to it, and the two others boot the Linux test guest six times in all and fill
it until the guest pauses, so the Mac needs about 16 GB free beside it. `IntegrationTests.CloudImages`
pauses its Debian machine for room through a Debug worker's `TestVolumeReserve` default and panics each guest's kernel;
`IntegrationTests.HypervisorEngine.bootsLinuxWhileTheHostDiskIsBusy` keeps the Mac's disk busy with four writers while
Debian and Ubuntu boot, and is timing-sensitive
([ADR-0073](../adr/0073-guest-disk-space-and-kernel-faults.md)).
`IntegrationTests.HypervisorEngine.suspendsLinuxOnTheEngineInARow` is the canary of `MINCORE_PAGED_OUT`: before its
first suspend it pauses its Debian machine and has the Mac push the worker's memory out, as `GuestMemory` does, only
once nobody has used the Mac for 10 minutes; on a Mac in use it records a known issue and leaves the bit unchecked
([ADR-0064](../adr/0064-hypervisor-memory-and-suspend.md) point 21).

### Snapshots and image fixtures

`IntegrationTests.Snapshots.revertsAMachineWithADisplayToItsMemory` opens a Debian machine's window, and
`bootsAMemorySnapshotsDisksWhenItsMemoryDoesNotLoad` writes zeros over a snapshot's saved memory on purpose, so that
its revert boots the disk ([ADR-0079](../adr/0079-snapshots-and-machine-settings.md) point 13).
`IntegrationTests.CustomImages` makes Linux machines from vendors' arm64 disk images by URL, by a file it downloads and
from an ASIF image `diskutil` makes of the Debian RAW, one at a time, and downloads about 6.8 GB into the image cache the
first time. From its second start each machine's kernel writes to `serial.log`, and a panic fails the machine, except
on Alpine, whose Limine has no tool for its command line
([ADR-0073](../adr/0073-guest-disk-space-and-kernel-faults.md) point 7). `runsAnImageWithoutCloudInit` presses Return
through the image's first-boot questions, gives root a password at systemd-firstboot's question for it and logs in with
it, then types the agent's install command at a Debian nocloud machine's console
([ADR-0090](../adr/0090-linux-machines-from-arm-disk-images.md)). The unit tests' `ASIFImageTests` run
`diskutil image create` and attach nothing, and `VendorImageTests` compares vendor images with `qemu-img` conversions when
`OSMATES_VENDOR_IMAGES` names a folder of them. `Packages/OSMatesKit/Tests/OSMatesImagesTests/Fixtures/make-qcow2-fixtures.sh` makes the
qcow2 fixtures with Homebrew's `qemu-img` and `qemu-io`. The fixtures are committed, so tests need neither tool.
`scripts/test/make-import-fixtures.sh` makes the import's committed VMDK and qcow2 fixtures with `qemu-img` 11 and refuses
another major version; with a folder and a size in MiB it makes the host cross-check's set outside the repository,
which `ImportCrossCheckTests` reads when `OSMATES_IMPORT_CROSSCHECK` names that folder. `OSMATES_EXPORT_CROSSCHECK=1`
adds `ExportCrossCheckTests`, which export a 4,100 MiB disk as qcow2 and RAW and check both with Homebrew's
`qemu-img`, writing and hashing gigabytes
([ADR-0147](../adr/0147-importing-machines-and-exporting-disks.md)).

### Linux desktops

`IntegrationTests.LinuxDesktop` makes desktop machines one at a time and deletes each at its end. Two come from the
catalog with no step by hand: `debian-13-desktop`, Xfce on X11, in about 25 minutes, and `ubuntu-26.04-desktop`, GNOME
on Wayland, in about 35 minutes ([ADR-0234](../adr/0234-ubuntu-desktop-from-the-cloud-image.md)). KDE Plasma on Fedora
44, also on Wayland, comes from the plain image with 3D on and the user-data fixture in
`Packages/OSMatesIntegration/Tests/OSMatesIntegrationTests/Fixtures`, in about 45 minutes. Every desktop row, Xfce,
GNOME, KDE Plasma and Omarchy, runs on the OSMates engine with 3D, as the catalog's desktops do;
`OSMATES_LINUX_DESKTOP_ENGINE=virtualization` runs them on Apple Virtualization, so both engines stay covered
([ADR-0223](../adr/0223-linux-desktops-on-the-engine.md)). Each creation downloads its packages from Debian's, Ubuntu's
or Fedora's mirror, and Ubuntu's Firefox from the Snap Store. Each row checks that the guest has one output per display,
and the Wayland rows and Omarchy that the agent's layout has the machine's scale from the first sign-in
([ADR-0057](../adr/0057-device-ids.md), [ADR-0226](../adr/0226-displays-extend-one-desktop.md)). Its MCP rows read the
screen with text recognition and click and type in the guest only, never on the Mac
([ADR-0136](../adr/0136-debian-desktop-creation-with-xfce.md)). Its tree rows read and act on the desktops' controls
over AT-SPI, about 10 minutes more on Xfce and 5 on each Wayland desktop
([ADR-0146](../adr/0146-linux-accessibility-through-user-session-helper.md)). `OSMATES_LINUX_DESKTOP_ROWS=gnome` or
`kde` runs one Wayland row, and `OSMATES_LINUX_DESKTOP_KEEP=1` keeps each row's machine, stopped, instead of deleting
it, for runs that read it afterwards and then delete it.

### Linux on OSMates' own engine

`IntegrationTests.LinuxOnTheEngine` makes Debian 13, Ubuntu 26.04 and Fedora 44 machines on the engine one at a time,
with `vm create --engine hypervisor` and then with `vm_create`'s `engine`, and deletes each at its end. The command
line's rows check the guest's vsock driver, the kernel on the PL011 from the second boot, a getty on the virtio console
at hvc0, the Mac's battery, OSMates Audio, the mouse's back and forward buttons, a suspend and a memory snapshot. The
MCP rows check that the agent answers and that `vm_info` names the engine.
`OSMATES_LINUX_ENGINE=hypervisor` makes `IntegrationTests.AgentCore` and `IntegrationTests.GuestAgent` create their
Linux machines on the engine, so that the same agent checks run on both engines
([ADR-0187](../adr/0187-linux-on-the-engine.md)).
`IntegrationTests.LinuxOnTheEngine/drawsWithTheMacsGPU` makes a Debian 13 machine on the engine with a display and 3D
acceleration and starts it on the Mac's 16 KiB pages. Linux 6.12's driver takes no blob alignment, so the test checks
that the machine recorded 4 KiB pages and said so in `vm events`, installs `mesa-utils`, `mesa-vulkan-drivers`,
`vulkan-tools`, `kmscube` and `glmark2-es2-drm` from Debian's mirror, and checks that `vulkaninfo` has no Venus device
in that run. It stops and starts the machine, which then has 4 KiB pages, and checks virgl on ANGLE, Venus in
`vulkaninfo`, kmscube and glmark2 on the GPU's scanout, a screenshot at the display's size and the refusals to save
memory. It then names the machine in the worker's `TestFailingGPURenderers` default, which a Debug build reads, and
checks that the next run keeps the 2D GPU ([ADR-0193](../adr/0193-accelerated-gpu-on-the-engine.md) point 7).
`IntegrationTests.LinuxOnTheEngine/runsVulkanThroughVenusOnADesktop` boots a copy of a prepared Omarchy disk on the
engine at 2880 x 1800, scale 2, with 3D acceleration, on the Mac's 16 KiB pages, as its driver takes blob alignment.
`OSMATES_ENGINE_DESKTOP_DISK` names the disk: Linux 7.2 or later,
Mesa 26.2.4 or later with its Venus driver, `vulkan-tools`, `mesa-utils`, `kmscube` and `glmark2`, and `nvme` in the
initramfs. `OSMATES_ENGINE_DESKTOP_USER` names its desktop's user, `osmates` when unset. The test checks Venus in
`vulkaninfo` with the geometry shaders, transform feedback and polygon modes DXVK needs and the single texel
alignment for texel buffers vkd3d-proton needs, `vkcube` and glmark2 on Hyprland's display, virgl on ANGLE in
`eglinfo`, a 2880 x 1800 screenshot, kmscube on another console and the refusal to suspend. Without the disk it is
skipped ([ADR-0166](../adr/0166-vulkan-through-venus-on-kosmickrisp.md), ADR-0193).
`IntegrationTests.HypervisorEngine.wakesFromSuspendToIdleByKey` keeps Ubuntu's console on through suspend with the PM
core's messages; `OSMATES_ENGINE_SLEEP_DEBUG=1` also puts each device's suspend and resume call and the kernel's debug
lines there, which slows each cycle ([ADR-0178](../adr/0178-linux-wakes-through-root-port-pme.md)).

### Windows imports

`IntegrationTests.WindowsImport` makes another app's Windows machine from a throwaway clone of the base
`OSMATES_WINDOWS_BASE` names, with BitLocker protecting C: and the virtio drivers and the agent removed, deletes the
clone before its import and the import at its end: a prepared VMDK folder with a VMX file, an unprepared `.hdd` folder,
and with `OSMATES_IMPORT_QEMU=1` a `config.plist` bundle booted first by Homebrew's `qemu-system-aarch64`.
That boot has no TPM because version 11.1.2 refuses one under HVF. It needs Homebrew's `qemu-img` 11 and about 73 GB free, as the clone with BitLocker on holds
13 GB of its own
([ADR-0117](../adr/0117-imported-windows-machines-keep-system-uuid.md)). `OSMATES_IMPORT_SCREENS=<folder>` saves a
screenshot there before each key of the agent's install from the disc, which types blind before any agent answers.

### Guest memory measurements

The guest memory test runs only on request, overnight: `OSMATES_MEMORY_PROBE=1 INTEGRATION_FILTER=IntegrationTests/GuestMemory
make integration`. It makes an 8 GiB machine of each Linux image, and a control one of Ubuntu whose disks are attached
as the framework does by default, one at a time, runs each 8 times (`OSMATES_MEMORY_PROBE_RUNS`), and pushes about 3 GiB
of the machine's memory out of the Mac's RAM in each run, within a budget from `vm_stat`, only after 10 minutes in which
nobody used the Mac's keyboard, mouse or trackpad (`OSMATES_MEMORY_PROBE_IDLE` in seconds). A row starts no run
that could end past 3 hours; `OSMATES_MEMORY_PROBE_ROW` picks rows, comma-separated (`debian-13`, `ubuntu-26.04`,
`fedora-44`, `ubuntu-26.04-automatic`), so that each image runs on its own. Its results go to
`.cache/integration-attachments/guest-memory`.

### Forced stops and disk formats

`IntegrationTests.ForcedStops` turns a Debian 13 library machine off 20 times with `vm stop --force` while its guest
writes, in about 40 minutes. After each cut the machine must boot clean: systemd running, `/` writable, ext4 clean with
no recorded errors and no file system error in the kernel log. The person's file and time zone must stay, and every
round the guest flushed before the cut must come back whole. With `OSMATES_MACOS_IPSW` and `OSMATES_MACOS_BASE` it
does the same on a clone of the base in about 2 hours, with `diskutil verifyVolume` on the Data volume after each boot
and the scroll bar setting in place of the time zone. `OSMATES_DISK_FORMAT=asif` runs the cuts on an ASIF copy of the
root disk ([ADR-0124](../adr/0124-machine-listing-storage-accounting-and-backups.md)).

The disk format measurement runs only on request: `OSMATES_DISK_FORMATS=1 INTEGRATION_FILTER=IntegrationTests/DiskFormats
make integration`. It makes one Debian 13 machine, and with the macOS variables one clone of the base, copies its disk
into an ASIF image and measures both from the same bytes:

- what the image gives back after the guest deletes 4 GiB and trims;
- how much it grows over a day of writes and deletes;
- writes in order and at random.

The copy needs about as much room as the guest holds, so leave about 20 GB free for Debian and 70 GB for macOS. The
rows go to `.cache/integration-attachments/disk-formats` as CSV. While a row runs, a Debug worker's
`TestASIFRootDisks` default attaches the copy. A run cut short leaves it set:
`defaults delete com.osmates.OSMates.Worker TestASIFRootDisks` removes it.

### Network and input measurements

`scripts/test/network-matrix.sh` runs `IntegrationTests.NetworkStart` with the Mac in each state of the network matrix:
the firewall's stealth mode on and off, InternetSharing stopped and killed as a start begins, then a full-tunnel VPN
you already use, if any, which it asks you to turn on and off. `--probe` runs the diagnostic probe of
`scripts/probes/network-start` instead, `--row` one row, such as `stealth-off-after-restart` right after a restart, and
`--windows <machine>` adds a Windows clone. It asks for your password once, uses root only for `socketfilterfw`, `kill`
and `killall`, and its trap puts the firewall and InternetSharing back however it ends. No row sets the Mac's routes or
name servers, or tunnels the Mac to a machine on the same Mac: on 2026-12-09 a WireGuard server in a library machine
left the Mac without name service ([ADR-0078](../adr/0078-network-start-and-readiness.md)).

In the sharing-hung row it asks you to press Start Without Network in the library. Once macOS's network sharing service
stops answering, `sudo pfctl -E` brings it back until the Mac restarts, but the matrix asks for a restart instead: pf
held on would hide the bug in the rows after. The script asks the service for a network after each row, and stops and
says so when it does not answer, so a run can leave the Mac to restart. Run it with no other machine running; it
writes its table and the Mac's routes to `.build/network-matrix`
([ADR-0078](../adr/0078-network-start-and-readiness.md)).

To move shared networks on real guests without a VPN, a Debug osmatesd treats the interface in its
`TestUplinkInterface` default as a VPN's tunnel:

```sh
defaults write com.osmates.OSMates.Daemon TestUplinkInterface en1
defaults delete com.osmates.OSMates.Daemon TestUplinkInterface
```

Within 10 seconds of each, every shared network that names no interface is made again and each machine's events show
the move. Name the interface of the Mac's default route so the guests keep the internet
([ADR-0078](../adr/0078-network-start-and-readiness.md), amended 2026-12-08).

`OSMATES_NETWORK_TIMING=1 INTEGRATION_FILTER=IntegrationTests/NetworkStart/timesStartsAndRestores make integration`
needs no password: it times 20 starts on each engine and 3 restores each of a 1 GiB and a 4 GiB memory snapshot from
the worker's log, and fails where a step took more than a quarter of its limit. A start that is refused or does not run
fails it with the machine's state and detail, and the others are still timed.

`OSMATES_NETWORK_SEEDED_SYSTEM=1` is for a Mac whose `osmatesd` has macOS 27.0 (26A428) in `LastNetworkedSystem` while
it runs another: `failsWithTheHostsReasonWhenVmnetRefuses` then also checks that the refusal names that change of macOS
([ADR-0104](../adr/0104-shared-errors-and-recovery-actions.md)).

`INTEGRATION_FILTER=IntegrationTests/InputPath make integration` prints the median and p95 of each phase of
`input_actions`, for 200 presses on a held lease of a Debian machine and for the first press of 20 new sessions on the
test guest. It reads the intervals `osmates mcp`, `osmatesd` and the worker mark in category `input-path`, which
`log stream --signpost --style ndjson --predicate 'subsystem == "com.osmates.OSMates" AND category == "input-path"'`
shows as they come; `log stream` needs an administrator account
([ADR-0074](../adr/0074-input-lifetime-and-background-windows.md) point 16).

## Windows installations and bases

The Windows suite installs Windows 11 for Arm from
`OSMATES_WINDOWS_ISO`, which takes about 30 minutes and up to 20 more while Secure Boot's servicing restarts Windows,
or runs on a base clone as described below. The answer file keeps device encryption off, so C: stays decrypted until
the `bitlocker` step turns BitLocker on with the TPM, and that step checks that C: was fully decrypted and that Windows
logged no BitLocker-Driver 24641 before it ([ADR-0024](../adr/0024-windows-machines.md) point 3). The Windows ISO needs the servicing of
November 2025 or later; on an older one nothing applies the 2023 Secure Boot certificates and the suite's
`UEFICA2023Status` check fails ([ADR-0051](../adr/0051-firmware-trust-setup-and-tpm-state.md)).

### Create and reuse a base

The Windows suite is a table of named steps ([ADR-0055](../adr/0055-windows-suite-on-a-base-install.md)).
`OSMATES_WINDOWS_ISO=<iso> make windows-base` installs a base from the ISO and keeps it stopped under a fingerprinted name, or names the one that already matches the tree. With the ISO, `OSMATES_WINDOWS_BASE=auto`, or
a base's name, clones that base and runs every step but the install, about 20 minutes less. A base is refused when
the ISO, the firmware, the initial variable store, the answer disc or the machine defaults, its processor among them
([ADR-0096](../adr/0096-machines-keep-their-processor-model.md)), differ, when it was
started, written, compacted or snapshotted, after 30 days, or once a run saw Windows list other devices; never start
or compact it, and a development machine cannot be used as a base. `OSMATES_WINDOWS_STEPS` picks steps, such as `clipboard`, `display...pause` or
`bitlocker...`, and `OSMATES_WINDOWS_MACHINE=<name>` runs them on a kept clone of a base, cloned first when
`OSMATES_WINDOWS_BASE` is set too. `INTEGRATION_FILTER` picks the suite or test `make integration` runs, such as
`IntegrationTests/Windows/checksWindows`. Test installation changes and the final version of a change from the ISO. With `OSMATES_WINDOWS_ISO`, `IntegrationTests.Library` also starts five Windows creations and ends them by a
daemon restart then a delete, by Control-C, by `vm stop`, by an unregistered daemon and with a stopped worker through a
restart, checking that each worker is gone ([ADR-0063](../adr/0063-creation-workers-end-with-creation.md)) and
that the stopped one fails instead of joining the library ([ADR-0072](../adr/0072-guest-side-faults.md)); they cut
`osmatesd` for up to two minutes, and refuse to run while another creation is in progress. A base takes about the space
of an install; a clone takes what it writes, which the `bitlocker` step gives apart from the size its `disk.img` holds,
until a snapshot shares it. The steps `disk-fragment...disk-compact` fragment the machine's disk on the host and then
compact it, which writes the disk's whole data again and needs that room and 20 GiB more while it runs
([ADR-0053](../adr/0053-disk-image-cloning-and-compaction.md)). The `disk-grow` step snapshots the machine,
grows its disk by 8 GiB while it is stopped, which needs 8 GiB more room besides what a machine needs to run, checks C:
and WinRE after the next start, waits up to 5 minutes for BitLocker to encrypt the space C: gained and say On, restarts
without a recovery key and reads BitLocker again, then reverts to its snapshot and deletes it
([ADR-0088](../adr/0088-growing-machine-disks-and-guest-volumes.md)). The `firmware-update` step puts Debian's release build
of EDK2, which `scripts/test/fetch-test-tools.sh .cache/test-tools edk2` fetches and `make integration` passes as
`OSMATES_EDK2_OTHER`, in the machine with BitLocker suspended by hand, then runs `vm update-firmware` from it twice
around a revert, and checks that the drive unlocks, that PCR 7's variables in `nvram.bin` keep their bytes and that
Win32_BIOS reads the new build; it prints PCR 0 and 7 before and after
([ADR-0172](../adr/0172-firmware-updates-between-bitlocker-suspend-and-resume.md)). The suite turns automatic
updates off on the machines it runs on, so updates cannot delay the shutdowns it times. The `ssh` step adds OpenSSH Server from Windows
Update, which can take about 9 minutes, and leaves it running; on a kept clone that has it, the step stops it first
([ADR-0056](../adr/0056-ssh.md)). The `typing` step turns off Notepad's spell check, which loses keys at every pace
measured, and types 1000 characters into Notepad eight times, about 5 minutes
([ADR-0066](../adr/0066-keys-at-a-measured-pace.md)). The `device-ids` step gives the clone's serial port other IDs
for one start through the worker's `TestSerialPortIDs` default, keyed by machine, which only a Debug build reads
([ADR-0057](../adr/0057-device-ids.md)); the step deletes it after, and the suite deletes a leftover one when it
starts. The `clock` step turns W32Time off and moves Windows to SE Asia Standard Time while it stops, starts and
restarts the machine, then puts both back and leaves the machine stopped
([ADR-0065](../adr/0065-windows-clock-keeps-local-time.md)). The `memory-snapshot` step takes a snapshot with memory
of the running machine and reverts to it, printing how long each took. It types into Notepad before the save, as a
control, and again after the revert; keys that miss Notepad attach a screenshot, `vm info`, the events and the worker's
lines since the revert, and say where Windows' keyboard focus was. It needs room for the machine's memory and 1 GiB
more, and deletes the snapshot whether it passes or fails
([ADR-0064](../adr/0064-hypervisor-memory-and-suspend.md)). `memory-snapshot-loop` runs 50 such cycles in a row with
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
([ADR-0091](../adr/0091-quitting-a-machine-asks-first.md)). `OSMATES_MEMORY_SNAPSHOT_LOOP=1` adds
`IntegrationTests.Snapshots.timesMemorySnapshotsInARow`, ten snapshots with memory and reverts of a Debian machine of 8
GiB on Virtualization.framework, which it reports and does not gate. `IntegrationTests.GuestRequests` has programs in
a library machine ask for its snapshots, reverts and restarts with `osmates-agent host`, on Debian 13 by default and on
`OSMATES_GUEST_REQUESTS_IMAGE=fedora-44` through `osmates ssh`; it waits out the rate's minute three times. The Windows
suite's `guest-requests` step and the macOS suite do the same as the account at the screen, and revert and restart
their machine ([ADR-0131](../adr/0131-guest-initiated-snapshots-reverts-and-restarts.md)).
The `apps-only` step runs only when `OSMATES_WINDOWS_STEPS` names it, in a Debug build: it drives the worker's apps-only
view through its `AppsOnlyCheck` default, turns the view on with `vm apps-only`, opens Notepad and File Explorer with
the agent's `apps/open`, waits up to 90 seconds for each to show under its own launcher, types into Notepad and opens
its File menu through Notepad's host, minimises and restores it three times, and prints the check's report of frames,
black frames, restores and input to frame. Its windows show on the Mac's screen for a few minutes, and the launchers
of the clone's apps stay in `~/Applications/OSMates` until the clone goes; run it on a clone of a base with
`OSMATES_WINDOWS_ISO=<iso> OSMATES_WINDOWS_BASE=auto OSMATES_WINDOWS_STEPS=apps-only
INTEGRATION_FILTER=IntegrationTests/Windows/checksWindows make integration`
([ADR-0249](../adr/0249-windows-apps-in-mac-windows.md)). For checks by hand, the same default also takes `watch`,
`apps`, `icon <app>`, `act <window> <action>` and `arrange <windows>`, which answer with the agent's own
`windows/watch`, `apps/list`, `apps/icon`, `windows/act` and `windows/arrange`; `type-desktop <text>`, which sends keys
straight into the machine's keyboard as the machine window does, for a baseline; and `marks`, which gives the times
inputs went to the machine in `mach_absolute_time` nanoseconds, so a screen recording of a window can time each one.
The `trim` step writes 5 GiB on C: and frees it, 4
GiB with Windows' delete notifications off and then a retrim, 1 GiB with them on and then another retrim; it needs that
room in the guest and on the Mac while it runs, and turns the notifications back on whether it passes or fails
([ADR-0075](../adr/0075-disks-give-freed-blocks-back.md)). The `processors` step compares Windows' processors,
caches and ACPI tables with the vCPU configuration's caches. The `activity` step keeps a thread busy on each of the
guest's CPUs for 40 seconds, reads `vm info` every 5 seconds meanwhile and for 40 seconds after, then takes a snapshot
with memory of the machine, which needs the same room as `memory-snapshot`, and deletes it
([ADR-0076](../adr/0076-processors-caches-and-activity.md)). The `clone` step renames the clone's processor with
`vm set --processor-name` before its first start and checks Windows' name for it, and the `smbios`, `stops`,
`snapshot-revert`, `memory-snapshot` and `moved-bundle` steps compare the processor as WMI and the registry give it
([ADR-0096](../adr/0096-machines-keep-their-processor-model.md)). The `workspace` step pushes
a small repository with a link into the machine, checks that the link is a file holding its target and that the account
owns every item, and that `git status` as the user signed in at the screen lists what the Mac's lists when Git for
Windows is in the guest (with `OSMATES_WINDOWS_GIT=1` its absence fails the step), edits the copy with PowerShell and
applies its diff on the Mac with Xcode's git; `share-events` waits in a FileSystemWatcher for the Mac's edit of a share
and checks that the Mac's file keeps its time to the nanosecond
([ADR-0082](../adr/0082-workspaces-and-shares-on-virtualization.md)). The `agent-file` step checks the installed
agent's version resource against the app's version and `GuestAgents.json`, expects it unsigned, or signed by
`OSMATES_WINDOWS_AGENT_PUBLISHER` when that is set, and has Defender scan it. The agent is unsigned, so Windows test
machines keep Smart App Control in evaluation or off: the step fails when it is on, and notes its state and the policy
Code Integrity loaded. OSMates never changes the setting ([ADR-0089](../adr/0089-windows-agent-versioning-and-signing.md)).
`restart-loop` boots a clone of the machine without its disk driver, and `servicing-stop` stages a pinned cumulative
update with DISM on the machine and stops it over the update, then on a clone and forces the clone's stop in it; on a
clone of the base allow about 7 minutes for DISM and 1 to 6 for the stop. The step runs from the ISO, and from a base or on a kept
clone only when `OSMATES_WINDOWS_STEPS` names it: name it in the base run of a change to the stop path, the answer
file or the agent's power methods. A selection runs only the steps it names, so a full base run sets `...` or a range
that ends with `servicing-stop`. For any run that sets `OSMATES_WINDOWS_STEPS`, and for ISO runs, `make integration`
downloads the update, 4.5 GB, into `.cache/test-tools` once and checks its SHA-256 ([ADR-0060](../adr/0060-stops-wait-for-windows-servicing.md)).
`restarts` has Windows restart itself 20 times, about 7 minutes, and checks that each restart starts Windows Boot
Manager within 2 minutes ([ADR-0018](../adr/0018-hypervisor-engine.md)). It runs from the ISO, and from a base or on a
kept clone only when `OSMATES_WINDOWS_STEPS` names it: name it in the base run of a change to the engine's reset.
Windows' restarts leave no active priority on a vCPU, so a change to how a vCPU gets its GIC CPU interface back at
power-on is checked by `IntegrationTests.HypervisorEngine.clearsTheActivePrioritiesAResetKeeps` and the suite's
`keyboard-bugcheck`.
The suite runs one Windows guest at a time, each with 8 GiB: `desktop-run`, `clone`, `restart-loop` and
`servicing-stop` stop the machine before another starts. A start of one of the run's machines while another of them
runs fails the step and ends the run, unless the step table says why the step needs both, as it does for
`disk-clone-boot` and `disk-desktop-run`, whose check is the machine's writes while its copy boots. A step that returns
with a second of them still running fails the same way
([ADR-0055](../adr/0055-windows-suite-on-a-base-install.md) point 11).

### Windows 3D

Every Windows machine on the engine with a display has 3D unless it is turned off: the accelerated GPU, PCI revision 2
in place of the 2D GPU's revision 1 ([ADR-0057](../adr/0057-device-ids.md), amendment of 2026-11-14), with the
Microsoft-signed Windows 3D driver package, which loads with Secure Boot on and test signing off
([ADR-0193](../adr/0193-accelerated-gpu-on-the-engine.md), the Windows amendment). The Windows suite makes its base
with `--no-3d` and runs `osmates vm set <clone> --no-3d` on each clone it makes, so its steps keep the 2D GPU and
viogpudo. Run the 3D round on a fresh clone of the base with 3D left on. Its VM maps its memory in 4 KiB pages, and
the guest's first touch of its memory costs about a quarter of a second more a GiB (ADR-0193 point 7). BAR 0 is
64 MiB of memory, where the package's driver hands Windows' basic display a framebuffer when it stops, and the
device's registers are in BAR 4, 32 KiB of their own.

A suspend or a snapshot with memory of such a machine stops its GPU through the agent first (`device/stop`); a
snapshot starts it again after its save (`device/start`), and a resume at the agent's first hand-out
([ADR-0248](../adr/0248-windows-3d-saves-memory-with-the-gpu-stopped.md)). The save waits up to 10 seconds for the
renderer to hold no context of the guest's and fails after, with the counts in the worker's log. The worker's log
says "stopped the GPU for the save" and "started the GPU again". Direct3D and Vulkan programs lose their device, and
with the signed package many quit with an access violation in its user-mode drivers, as Start, Search and DWM can.
The 3D round suspends and resumes the clone with a Direct3D 11 program and vkcube open, takes a snapshot with memory
and reverts to it, then checks that the desktop draws on the GPU again, that a new Direct3D 11 program and vkcube
run at the display's rate, and that Windows logged no 4101, no live kernel report and no bug check.

At each boot, before the agent serves, the worker checks the GPU's drivers through the agent (`device/drivers`). On
the accelerated GPU it installs the package on that GPU's device alone (`device/install`) when it is missing, from
`C:\Program Files\OSMates\Drivers\viogpu3d`, which it deletes after, and deletes `TdrDebugMode`, which the
package sets to 1. The first start on the 2D GPU after that finds the package on the 2D GPU too: Windows gives it to
that GPU's instance as it starts, where it fails with code 43 and the desktop shows the firmware's framebuffer for a
few seconds. The worker then removes the package with `pnputil /delete-driver <oemN.inf> /uninstall`, trying again
while Windows holds it in use, and viogpudo drives the 2D GPU from then on. It deletes an INF only while
`C:\Windows\INF\<oemN.inf>` has the SHA-256 of the package's INF, as Windows gives a freed name to the next package.
The worker's log names each change: look for "Windows 3D driver" and "TdrDebugMode" in
`osmates vm logs <clone> --source worker`. In the guest, `pnputil /enum-devices /class Display /drivers` shows which
INF drives each GPU, and `reg query HKLM\SYSTEM\CurrentControlSet\Control\GraphicsDrivers` shows the timeout values.

Vulkan runs through Venus and Direct3D 11 through the device's capability set 7, which every build offers through
DXMT's `libdxmt-native.dylib`: `make dxmt` builds it and the build embeds it in the worker's `Contents/Frameworks`,
signed with the same team and hardened runtime as the libraries beside it, as the render server refuses any other.
A worker without it, or a Mac whose guest addresses stop short of the GPU's high window, starts Windows on the 2D GPU
and says why in the worker's log: without the set, the desktop's compositor and every Direct3D program get no device,
the desktop stays black and Windows stops the GPU about two minutes after it starts. With it the desktop composes on
the GPU, Direct3D 11 programs for ARM64, x64 and x86 get feature level 11_1 and present at the display's 60 frames a
second, and Direct3D 12 and Direct3D 9 report no device. Without `TdrDebugMode`, a GPU that stops answering for 4
seconds ends in a reset that the desktop recovers from and the program sees as a removed device, and a longer stall
in bug check 0x116 and a restart of Windows.

Direct3D 12, and Direct3D 9 on it, wait for DXMT's own release of Direct3D 12. Before then a Debug build tries it on
the machines the worker's `DeveloperDirect3D12` default names, which only a Debug build reads:
`defaults write com.osmates.OSMates.Worker DeveloperDirect3D12 -array <id>` before the clone starts, with the `id`
of `osmates vm info <clone> --json`, and `defaults delete com.osmates.OSMates.Worker DeveloperDirect3D12` after. For
such a machine the capability set offers Direct3D 12 and DXIL, 0xF7 in place of 0xB6, as the bundled DXMT exports
`D3D12CreateDevice`, which the worker reads from its exports without loading it, and the Direct3D contexts'
processes bind DXMT's Direct3D 12: feature level 11_1 at most, shader model 6.0, DXBC and DXIL shaders. The worker's
log says "Direct3D contexts may use Direct3D 12", or "Direct3D 12 stays off" with the library that exports none. Any
other machine has neither (ADR-0193, the Windows amendment's Direct3D 12).

A Windows 3D driver under development, such as OSMates' own viogpu3d, is test-signed, so it loads only with Secure
Boot off and test signing on. A Debug build turns Secure Boot off on a shut-down clone:
`osmates vm set <clone> --no-secure-boot`, and `--secure-boot` turns it on again. It writes EDK2's `SecureBootEnable`
into the clone's `nvram.bin` and keeps every key. A Release build refuses both for Windows, the app never offers
them, and a base, which is no clone, refuses them too (ADR-0193 point 11). Before the stop, suspend BitLocker in the
guest with `manage-bde -protectors -disable C: -RebootCount 0`, as Secure Boot's state is in PCR 7. From the next
start the boot's 3D driver step leaves the clone's GPU drivers alone: it installs no package, removes none and keeps
`TdrDebugMode`, and the worker's log says "leaves the GPU's driver as it is". A first start with Secure Boot on has
installed the signed package already, so remove it with `pnputil /delete-driver <oemN.inf> /uninstall` before you
install yours. `bcdedit /set testsigning on` and a restart let the driver load; install it with
`pnputil /add-driver <inf> /install` once the agent serves, and it stays across restarts. `--secure-boot` gives the
clone the signed package again at its next start. While Secure Boot is off, the clone's renderer also shares images
between the guest's virgl and Venus contexts: it keeps the textures the guest shares in shared memory, gives Venus
memory a texture for a kernel driver's copies, and offers Venus external memory and the linear DRM format modifier,
which a Direct3D driver that renders through Venus imports its surfaces with. The worker's log says the clone "keeps
the images its 3D driver shares in shared memory"; any other run has none of it.

### Agent interruptions

The steps `agent-silence` and `agent-down` pause the guest agent with a debugger for 45 seconds and stop its service for
two minutes; `IntegrationTests.AgentCore` stops a Debian machine's agent with `SIGSTOP` for 45 seconds and ends its
worker with `SIGTERM` ([ADR-0071](../adr/0071-guest-programs-outlive-a-silent-agent.md)).

## Shares and discs

The share tests of `IntegrationTests.CloudImages` and the workspace tests of `IntegrationTests.AgentCore` install git in
their Debian guests with apt, which needs the guest's network; `sharesAFolderUnderAGitWorkload` makes a repository of
20,000 files and 300 commits on the Mac first. For the macOS suite's agent test executable and `OSMATES_AGENT_TESTS_MACOS`, see
[macOS share tests](guest-agent.md#macos-share-tests).
`scripts/probes/shared-folders/probe.sh` is the diagnostic probe of Virtualization.framework's shares, run on a Linux
and a macOS machine ([ADR-0082](../adr/0082-workspaces-and-shares-on-virtualization.md)).

`IntegrationTests.Discs` inserts, ejects and changes discs on a library Debian 13 machine it makes, and on a clone of
the macOS base when `OSMATES_MACOS_BASE` names one; `scripts/probes/usb-disc` is the diagnostic probe of
Virtualization.framework's USB discs and saved memory
([ADR-0152](../adr/0152-optical-disc-changes-while-running.md)).

The tests of `GuestFileQuarantine` and `HostFilesFromGuest`, and the integration suites that copy from guests, add rows
to your account's quarantine events database, one per copy, as downloads do, 640 of them for
`marksCopiesThatFinishAtOnce`
([ADR-0129](../adr/0129-quarantining-files-transferred-from-guests.md)).

## Unattended guests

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
([ADR-0071](../adr/0071-guest-programs-outlive-a-silent-agent.md)).

## Agent sessions and library data

Suites that start `osmates mcp` first allow the test runner on their machine with `osmates agents allow <runner>
--for 24h`, on every run: the runner is signed ad hoc, and Xcode changes its code. `IntegrationTests.AgentSafety` also
opens each question's link, as the notification's click does, answers it in the Agent Question window and presses the
lease's controls through Accessibility; allow the terminal that runs `make integration` in Privacy & Security > Device
Control and Data Access, or those tests are off and the window is checked by hand
([ADR-0077](../adr/0077-agent-permissions-approvals-and-leases.md)). Its pause test
moves the real pointer and clicks a machine's window through the window server, on whatever is in front there: run it
only at an otherwise idle Mac. `make contract` allows each client by its program the same way.

`IntegrationTests.AgentCommandLine.windowsElementsClipboardAndSignIn` runs only with `OSMATES_AGENT_CLI_WINDOWS`
naming a running clone of the Windows base, which keeps the base unchanged
([ADR-0143](../adr/0143-agent-commands-share-mcp-sessions.md)).

### Audit, backups and cleanup

`IntegrationTests.Audit` reads OSMates' audit trail and checks copies of its files in a temporary folder; it never
changes the trail, and it restarts `osmatesd` twice to close two files
([ADR-0098](../adr/0098-persistent-audit-trail-with-hash-chains.md)).

`IntegrationTests.LibrarySpace` compares what `vm list`, `vm info` and `snapshot list` count with `du`. While your
backups are off, it switches them on with `osmates backups include` for the seconds its checks take, once
`tmutil status` shows no backup running, then off again; so does `BackupsUITests` through Settings. With backups on,
both leave the setting alone, since switching it would clear an exclusion you set on one bundle.

`IntegrationTests.Leftovers` stops `osmatesd` and a clone's worker with `SIGSTOP`, ends the process that created the clone, kills
`osmatesd`, plants a cut clone and a folder of another name in the library's folder, and a staged snapshot and a 1 GiB
half-saved suspension in its own machine's bundle; each test deletes what it made
([ADR-0124](../adr/0124-machine-listing-storage-accounting-and-backups.md)).

### Recordings and diagnostics

`IntegrationTests.Recording` turns recording on only for the machines it makes and exports into a temporary folder;
the recordings stay in `~/Library/Application Support/OSMates/Recordings` until they are pruned (14 days or the
10 GiB cap)
([ADR-0101](../adr/0101-recording-and-exporting-agent-sessions.md)).
`IntegrationTests.Recording.measuresTheWorkerWithVideoWithoutAWindow` types for `OSMATES_VIDEO_MEASURE_SECONDS`
(600 by default) with screens only and again with video; the Windows suite's `recording` step does the same for 60
seconds unless the variable says otherwise.

`IntegrationTests.GuestData` makes its own library Debian machine, writes hostile text in it, reads it through
`osmates mcp` and deletes the machine; the Windows suite's `guest-data` step needs the desktop
([ADR-0102](../adr/0102-guest-content-is-marked-and-bounded.md)).

`IntegrationTests.Diagnostics` runs `osmates diagnostics` on Debian machines of its own, one at a time, and the
Windows suite's `diagnostics` step on the clone after a stop through its agent. Each reads the Mac's unified log, so
run them from an administrator account. `ArchiveScan` unpacks every archive they make with `unzip`, checks each entry
with `file --mime-type` and looks for images with markers of its own, apart from the writer's
([ADR-0100](../adr/0100-shared-diagnostics-archive-for-all-clients.md)).

### Shortcuts

`IntegrationTests.Shortcuts` runs the app's App Intents through four shortcuts you make once in the Shortcuts app.
Make them, then set `OSMATES_SHORTCUTS=1`; otherwise it is skipped with that reason. No public API makes a shortcut
([ADR-0180](../adr/0180-app-intents-for-library-machines.md)).

1. In the Shortcuts app, make the folder **OSMates Checks**.
2. In it, make four shortcuts. Each starts with **Get Text from Input**, then **Find Machines** where **Name** is the
   text, limit 1, then one action:
   - **Check Start**: **Start Machine**, **Open Window** off, **Wait Until** **Its Guest Agent Answers**.
   - **Check Snapshot**: **Take Snapshot**, no name, **Include Memory** on.
   - **Check Suspend**: **Suspend Machine**.
   - **Check Shut Down**: **Shut Down Machine**.
3. Run each once by hand on a stopped machine, so macOS asks what it asks then.

The test opens the build under test hidden, so the intents run in it, makes a library Debian 13 machine, runs each
shortcut with `shortcuts run <name> --input-path <file>` and deletes the machine. Renaming an intent type or one of its
parameters breaks the four shortcuts; make them again.

## Client contract tests

`make contract` runs the clients that `CLIENTS` names (`claude,codex,gemini,cursor,hermes` by default), each through its
own command-line tool, which must be installed and signed in. A client whose tool isn't on `PATH` is skipped. Most rows
start `osmates mcp` through `/bin/sh` and `tee`, which keep what each side sends.

- `claude` reads the test pattern's square through `claude -p`, and chains `screen_capture` and `screen_wait` in one
  Code Mode script. That row asks for `claude-opus-5-5`, since Code Mode runs only on Opus 5.5, Sonnet 5.5 and later.
- Its task row makes a library Debian machine and runs `claude -p` reading stream-json with
  `CLAUDE_AUTO_BACKGROUND_TASKS=1`, its input open until the answer comes.
- Its question row runs `claude -p` with no built-in tools and leaves it a question nobody answers. OSMates asks you on
  the Mac as it would, and the question ends with the run.
- Its skill row runs `claude` in a terminal that `script` opens, since only an interactive session loads a server's
  skills, and checks that `/skills` lists `osmates:osmates` from the server. The session reads none of your user
  settings, so none of your plugins load, Chrome integration is off, and the row types nothing into a dialog. Run it
  from a checkout in a folder you've trusted in `claude`; otherwise it stops at the trust question. It fails if your
  `settings.json`, or a choice kept in `.claude.json` such as Chrome integration's, changed during the run.
- `codex` reads the square three times: with its feature `mcp_connection_sharing` off, on, and as your `config.toml`
  has it.
- Two more `codex exec` runs call `vm_stop`. `codex exec` cancels every call that needs approval, and it needs one for
  a tool marked destructive or open-world. As `osmates mcp install codex` registers the server, the call never reaches
  OSMates. With `default_tools_approval_mode = "approve"` on the server's entry it does, and the grant you gave in
  OSMates decides.
- Hermes Agent runs in a throwaway `HERMES_HOME` with its own `XDG_STATE_HOME`, whose `config.yaml` stops it from using
  your `claude` and `codex` logins before `osmates mcp install hermes` adds the entry. Your Hermes `.env` is linked in,
  never its `auth.json`, so it needs a provider key there and a model that reads images;
  `OSMATES_CONTRACT_HERMES_MODEL` and `OSMATES_CONTRACT_HERMES_PROVIDER` pick them.

The first `screen_text` or `vm text` of a new build takes minutes, while the system prepares Vision's text model for the
binary. A worker readies Vision in the background when a Windows machine starts, for the screens it reads during a stop
and after a restart ([ADR-0060](../adr/0060-stops-wait-for-windows-servicing.md)). Vision reads no text in a virtual
Mac, so its unit test runs only on a real one, not in CI. A virtual Mac has no hardware HEVC encoder either, so the
`OSMatesVideoTests` that write a video run only on a real one; CI runs the writer's rules
([ADR-0101](../adr/0101-recording-and-exporting-agent-sessions.md)).

## Benchmarks

`make benchmark BENCH_MACHINE=<machine>` measures one guest on clones of a stopped machine
([ADR-0171](../adr/0171-benchmarks-and-mcp-conformance-runs.md)). It builds Release and registers that build's
`osmatesd` for the run. It refuses while any machine runs. Run it once per system, on a machine that started once and
stopped, such as a Linux library machine or a clone of the Windows or macOS base.

| Metric | Measured with | Unit |
|---|---|---|
| `run-first-command` | `osmates run <machine> -- /bin/echo osmates-bench`, on Windows `osmates run <machine> -- cmd.exe /c "echo osmates-bench"`, to the program's first output, 20 times | s |
| `run-to-exit` | the same runs, to the command's exit | s |
| `boot-to-agent` | `vm start --wait agent --no-window` of the clone, 5 times | s |
| `fio-sequential-read`, `fio-sequential-write` | `scripts/test/benchmark.fio`, 1 MiB at queue depth 8, 3 runs of 10 seconds | MB/s |
| `fio-random-read`, `fio-random-write` | the same job file, 4 KiB in 4 jobs at queue depth 8, 3 runs of 10 seconds | IOPS |
| `iperf3-guest-to-host` | the guest's iperf3 sends to the Mac's at its default gateway, 3 runs of 10 seconds | Gbit/s |
| `screenshot` | `vm screenshot`, 20 times | s |
| `snapshot`, `snapshot-with-memory`, `revert-to-memory` | `snapshot create`, with `--memory`, and a revert to that one, 5 times | s |

After the last boot the run waits 60 seconds (`--settle`) before fio. fio runs one section of the job file at a time,
`warm-up` first, with `BENCH_FILE`, `BENCH_ENGINE` and `BENCH_THREAD` set for the guest's system.

A group that fails keeps the samples it took, and the next group still runs. The run then exits 1, names each failed
group in `run.json`'s `failures` and writes no `summary.json`. A machine without a display gets a `screenshot` row
without a value that says so.

The run writes one folder, `.build/benchmark/<run>`:

- `samples.csv`: a row a sample, with its time, the command as typed, the Mac, its macOS build and the OSMates build.
- `commands.txt`: every command the run ran, with its time; paths in the checkout are relative to it.
- `benchmark.fio`: the job file it ran.
- `run.json`: the Mac's name, model, chip, cores and memory, the macOS version and build, the OSMates version, build,
  configuration and commit, the source machine's configuration (`machineConfiguration`: CPUs, memory and disk sizes,
  disk bus, network kind, 3D, the machine it was cloned from and its image), the `make` line, the counts and the
  tools' versions.
- `summary.json`: p50 and p95 a metric, linear between the closest ranks, with the sample count and the extremes.
- `metal-mac.json` and `metal-guest.json`, on macOS only: the Metal probe's reports from the Mac and the guest.

`BENCH_OPTIONS` passes the script's options, such as `--runs 5` or `--only fio,iperf3`.
`python3 -I scripts/test/benchmark.py summary --output <file> <run folder>...` joins one run per system into the JSON
osmates.com/benchmarks reads, with each file's SHA-256; `--placeholder` writes the same shape with nothing measured.
`scripts/test/test-benchmark.sh` checks the script against fakes of `osmates` and iperf3.

Each system gets its tools in its own way:

- A Linux guest installs fio and iperf3 from its distribution; the clone's network is open.
- A macOS guest runs fio 3.43 and iperf3 3.22, which `make benchmark` builds from their checked release tarballs into
  `.cache/test-tools/bench/macos`. The Mac runs that iperf3 as the server, on port 5201 of the guest's gateway only.
- A Windows guest installs fio from the x64 installer the Windows suite uses, so fio runs under Windows' x64
  emulation. ESnet ships no Windows build of iperf3, so put `iperf3.exe` and its DLLs in
  `.cache/test-tools/bench/windows-iperf3`, or its row says it was not measured.

fio writes a 4 GiB file in the guest. If the Mac's firewall asks whether iperf3 may accept incoming connections, allow
it. A Linux run takes about an hour; a Windows run takes longer.

### Metal

A macOS run also measures Metal (`--only metal` alone) with `osmates-metal-probe`. `make benchmark` builds it from
`scripts/test/metal-probe` into `.build/metal-probe`. It uses public Metal API, so the guest needs nothing installed.
It runs on the Mac first, with no machine running. Then the run copies it into the guest and runs it with
`osmates vm exec` after the settle.

The probe prints one JSON report:

- `operatingSystem`: `version` and `build`.
- `device`: the default device's `name`, `families` (the `MTLGPUFamily` Apple, Mac, Common and Metal cases it supports,
  such as `apple9` or `metal4`), `argumentBuffersTier`, `raytracing`, `maxBufferLength`, `maxThreadgroupMemoryLength`,
  `hasUnifiedMemory` and `recommendedMaxWorkingSetSize`; sizes in bytes.
- `compute`: `threads`, `floatOperations` and 20 `samples` of fused multiply-adds on float4 values.
- `render`: `width`, `height`, `layers` and 20 `samples` of a pass that blends its layers into an RGBA8 target.

Each sample has `wallMilliseconds`, from commit to completion, and `gpuMilliseconds`, null when the device gives no
GPU timestamps. Two runs of each benchmark come first and are left out. The probe checks what the GPU computed and
exits 1 on a wrong result. benchmark.py checks each field of a report before it keeps one.

`summary.json` adds `metalBenchmarks`, each benchmark's `label`, `unit` (ms), `rateUnit` and `method`. Each run adds
`metal`, null for Windows and Linux. For macOS it holds:

| Key | Value |
|---|---|
| `note` | Empty, or why Metal was not measured |
| `files` | `metal-guest.json` and `metal-mac.json` with their SHA-256 |
| `guest`, `mac` | `operatingSystem` and `device` as reported, and `benchmarks`: `samples`, `work`, `p50`, `p95`, `min`, `max` and `gpuP50` of each, and `rate`, the work over the p50 time |

## MCP conformance

`make mcp-conformance` checks `osmates mcp serve` with the official MCP TypeScript SDK's client,
`@modelcontextprotocol/client` 2.4.0. `scripts/test/mcp-conformance/package-lock.json` pins it and what it needs with
npm's integrity hashes, and `npm ci` installs them into `.build/mcp-conformance`. It needs Node.js 20 or later.

The client connects pinned to 2026-07-28, then through the 2025 handshake at 2025-11-25. Each time it checks:

- the server's name, version and instructions, and `ping` in the 2025 era;
- `tools/list`, and that each tool's input and output schema compiles with the SDK's validator;
- the resource and template lists;
- `vm_list`.

The SDK checks every result against the specification's schemas, and structured output against the tool's schema.
`CONFORMANCE_MACHINE=<stopped machine>` also starts a clone of it and allows node to observe the clone for the run.
The client then calls `vm_info`, `vm_snapshots`, `vm_events`, `screen_capture` and the `info` resource. A clone without
a display skips `screen_capture`, and the results list it under `skipped` with the reason. The clone is deleted at the
end. The results are in `.build/mcp-conformance/results-<time>.json`.

The official conformance suite, `@modelcontextprotocol/conformance`, tests a server only over HTTP and sends no token.
Most of its server scenarios also call tools of its own test server, so it does not run here.

## Release soak

A release of the default channel, from 1.0.0, gets the release soak of its code before its tag; a beta gets none
([ADR-0118](../adr/0118-windows-overnight-soak-before-release.md) point 17,
[Release soak](releasing.md#release-soak)). `scripts/release/release-soak.sh` checks the Mac, then runs
`make windows-base` and `make soak`: this tree's Release build on a throwaway clone `it-soak-<run>` of the Windows base
with 6 GiB and no window, 50 restarts of Windows, 10 cold boots, Windows Setup's in-place upgrade from the base's ISO,
50 restarts, the pinned cumulative update, 10 cold boots, the displays and end checks, with `osmatesd` restarted on
purpose 4 times and the guest's display, network, disk, clock, devices and event log checked after every boot, and the
worker's memory against its budget ([ADR-0149](../adr/0149-worker-memory-budget-and-notifications.md)). Allow 4 to 6
hours on an M4 Pro, the displays phase on top, and 60 GB free beside the base, ISO and downloaded 4.5 GB update.

The displays phase checks the display's size by numbers on the clone, then on a `debian-13-desktop` it makes on the
OSMates engine and one on Apple Virtualization, one at a time with its window on the Mac's screen, each desktop deleted
after ([ADR-0245](../adr/0245-display-sizes-checked-by-numbers.md)). At scale 1 and 2 it resizes to a size off the
standard list and then stops and starts the machine, and each time compares the window's points times the scale with
the worker's display, `vm info`, the guest's mode and Linux's preferred mode. The record keeps every pair. To run the
check alone, on clones of stopped library machines, with any build:

```sh
OSMATES_DISPLAY_SIZES_MACHINES=<a Windows machine>,<a Linux desktop> \
  make integration INTEGRATION_FILTER=IntegrationTests/DisplaySizes
```

A Debug build with `OSMATES_DISPLAY_SIZES_WINDOW_SCALE=1` gives each clone's window one pixel a point through the
worker's `TestWindowScale`, and the check must then fail at scale 2.

The soak uses the integration lock and runs one guest. It prevents idle sleep; keep a laptop open and plugged in. A run
cut short, by its time limit or a killed process, goes on at the next `make soak` of the same request (commit, phases,
build kind, app, ISO and activation file) in the same boot of the Mac, with its clone and the clone's base still there,
and redoes the cut cycle; otherwise it starts again and names any panic report.
`OSMATES_SOAK_ONLY=restarts-1:3,cold-boots-1:2`, or the script's `--only`, runs some phases, which never makes a record.

The report, the record, diagnostics and any minidumps or Setup logs are in `.build/soak/<run>`.
`scripts/release/release-soak.sh record <run folder>` copies a passed, full record of a tree with no uncommitted
changes in its code to `docs/soak/<version>/<chip>-macos-<major>.json`. A release of the default channel needs a
committed passing record of a commit whose code is its own, made on the major of the macOS SDK it builds with;
`scripts/release` is not part of that code, and notes, known issues, records and the release scripts may change after
the soak. A beta needs no record, but a record committed for its version must vouch for it. There is no soak on macOS
26 ([ADR-0221](../adr/0221-current-and-previous-macos.md)).

On another Apple silicon Mac, `scripts/release/release-soak.sh --app <OSMates.app>` soaks a published release from the
repository at its tag, which needs about 110 GB free with the base's install; its record says `installed` and
documents that chip only. The official app's soak imports `OSMATES_SOAK_OFFLINE_FILE` first; see
[The official build](testing.md#the-official-build).

## Week soak

`OSMATES_WINDOWS_ISO=<the ISO> make soak-week` runs one throwaway clone `it-week-<run>` of the Windows base for a week
and judges its worker's memory ([ADR-0211](../adr/0211-week-long-soak-of-one-machine.md)). It takes this tree's
Release build, or `SOAK_APP`, as `make soak` does. `SOAK_HOURS` sets the length, 168 by default and 336 at most; a run
under 168 hours, such as `SOAK_HOURS=2` to try the harness, is partial.

The clone has 6 GiB, no window and a share of the run's folder. Before the week starts, the guest writes every page of
its free memory once, so the worker already holds the guest's memory at the first read. Then:

- every 5 minutes the run reads `vm info --json`, the worker's memory, `osmatesd`'s process and the clone's events;
- every 15 minutes it runs `cmd /c ver` in the guest;
- every hour it copies 16 MiB in and out with `vm copy`, passes 16 MiB through the share both ways, fetches 16 MiB
  from the Mac, resizes the display and pauses the machine for 30 seconds;
- once a day it restarts `osmatesd`, which the worker rejoins.

The run fails on any `memoryOverBudget` event, a worker whose footprint grows more than 64 MiB from the first day to the
last, a new worker, a restart of the guest or of `osmatesd` that it did not make, a stall of `vm info` or the agent, and
any failed check of the hourly round. It needs 16 GiB of memory and 30 GB free beside the base, and stops as the host's,
not as a failure, under 10 GB free, after 10 minutes of critical memory pressure, or when the clone is held paused for
the volume's room. A clone paused while the Mac sleeps is read again at the next tick; any other pause ends the run.

The week holds the integration lock from start to end. Run it on a Mac where no other integration run happens that week:
the Mac runs one guest at a time, and every other run registers its own build's `osmatesd`, the one launchd job and Mach
services that Debug and Release share, which the week's worker would then rejoin. A run cut short, by its time limit, a
killed process or a restart of the Mac, goes on at the next `make soak-week` with the same commit, build, app and
length. After a restart of the Mac the clone starts on a new worker, the guest writes its free memory again, and the run
no longer counts as a full week. The report, `junit.xml`, `memory.csv` with the series, and the clone's diagnostics are
in `.build/soak-week/<run>`.

## Release install tests

`IntegrationTests.ReleaseInstall` checks a release on a clean Mac: with `OSMATES_MACOS_IPSW`, it installs a new macOS
machine and opens `OSMATES_RELEASE_APP`, a release's app, from its published disk image or from `make release`, for
the first time with the system in German, Japanese and English; `OSMATES_RELEASE_DMG`, the notarized disk image, adds
Gatekeeper's checks of a download dragged to Applications in Finder, offline too, the background service registered
from the Welcome window's second page, its pages up to the report switches, a machine's worker launched from that copy,
and a second account that registers its own `osmatesd`
([ADR-0236](../adr/0236-welcome-window-asks-the-goal.md)). `OSMATES_RELEASE_PREVIOUS_DMG`, a release
older than the feed's newest beta, runs `updatesThroughSparkle` and `anUpdateGoesOnWithADownload`, each on a machine of
its own: that release installed, then updated through Sparkle from its feed, idle or with a creation's download going
at 1 MB/s. With `OSMATES_RELEASE_PREVIOUS_DMG=OSMates-0.1.0.dmg`, whose feed is osmates.com's old address, the update
comes through that address's 301, downloads.osmates.com's 302 to the appcast on GitHub Pages and the release's files on
GitHub ([ADR-0216](../adr/0216-one-public-appcast-for-both-channels.md)).
With `OSMATES_RELEASE_DMG` too, `updatesByDraggingOverTheOldCopy` drags the later release over the earlier one while it
runs, and `copiesElsewhereLeaveTheDaemonAlone` opens a copy of the earlier one from another folder. With
`OSMATES_RELEASE_DMG` and `OSMATES_MACOS_BASE`, `putsOsmatesOnThePath` installs the disk image on a clone of the macOS
base as its account, with its `~/.zprofile` and `~/.local` moved aside, turns on Settings > Command Line's two
switches, runs `osmates` by name in a new Terminal window, moves the app to `~/Applications` and opens it again, then
turns both switches off; `OSMATES_HOMEBREW_PKG`, Homebrew's signed installer package, adds `installsWithHomebrew`, which
installs Homebrew on another clone, then the release through a local tap with its cask, and zaps it
([ADR-0127](../adr/0127-command-line-installation-and-homebrew-cask.md)).
`OSMATES_RELEASE_FORCES_HANG=1` is only for a guest macOS whose MetricKit reports a stopped app's hang: with
`OSMATES_RELEASE_DMG`, `installsOnACleanMac` then turns the crash switch on, stops the app for 6 seconds and waits for
its hang in the Reports outbox, with osmates.com resolving to loopback in the guest
([ADR-0126](../adr/0126-optional-crash-reports-and-usage-statistics.md)).

## Update tests

`IntegrationTests.Update` updates the build under test while machines run: `make update-variant` builds the next build
of this tree, its version's patch 99 and its guest agents of another build, into `.build/xcode-update-variant`, and
`make integration` passes it as `OSMATES_UPDATE_VARIANT` once it is there. The suite installs the build under test in
its work folder, swaps the variant over it with `RENAME_SWAP` and deletes the earlier copy, as Sparkle does, on library
Debian 13 machines it makes; `OSMATES_WINDOWS_BASE` adds a throwaway clone of that base, and
`OSMATES_UPDATE_MACOS_SOURCE`, a stopped macOS library machine such as the macOS base, a clone of it. Each machine is
checked for the `Before OSMates <version>` snapshot its first start on the next build takes and for a revert to it,
and a Debian machine stopped before the update is started on the next build and taken back to the earlier one, which
the suite swaps back over it ([ADR-0094](../adr/0094-snapshots-before-machine-version-changes.md)). The
Windows clone's processor is compared before the update and after the next build's cold start. To check that a
build's standard processor reaches no machine made before it
([ADR-0096](../adr/0096-machines-keep-their-processor-model.md)), build the variant from a
detached worktree of this tree with `ProcessorModel.standard` edited, by
`make update-variant UPDATE_VARIANT=<this tree>/.build/xcode-update-variant` there. It registers `OSMATES_APP`'s
`osmatesd` again at the end of each test.

See also: [Development docs](index.md), [Testing](testing.md), [Guest agent development](guest-agent.md), [Releasing](releasing.md).
