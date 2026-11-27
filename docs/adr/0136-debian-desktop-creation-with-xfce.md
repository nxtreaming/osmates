---
status: proposed
date: 2026-11-02
---

# ADR-0136: Debian desktop creation with Xfce and resizing through X11 and Hyprland Lua

## Context

Agents drive a machine through its screen, its keyboard and pointer, programs on its desktop and, later, its
accessibility tree. Library Linux machines are servers: a cloud image, no display unless asked, an account
with SSH keys and no password, and a guest agent that runs programs as root or another account but answers `-32007`
for `desktop`. Windows has the desktop path (ADR-0041) and a display that follows the window through the agent
(ADR-0044).

What the platform gives:

- Virtualization.framework passes a new size to a virtio scanout with `reconfigure(sizeInPixels:)`, and "the guest
  may or may not respond to the new size". The test guest's console keeps its mode, pillarboxed (ADR-0048).
- Linux's virtio-gpu driver reads the display information again on the device's display event and sends a hotplug
  event. Virtualization.framework's device gives no EDID, so the connector's preferred mode is a CVT mode of the
  host's size, whose width CVT rounds down to a multiple of 8: 1603 shows as 1600. Xfce does not follow it by
  itself; `xrandr --output Virtual-1 --auto` takes it in about 10 ms.
- Opening a DRM primary node while no process is master makes the opener master, and the display server's own
  set-master then fails. A process that only wants to read the mode must not open the node.
- logind names the active session of a seat, its user, type (`x11`, `wayland`), class and X11 display. A desktop
  imports its variables into the user's systemd manager, whose `Environment` property D-Bus returns as a string
  array. at-spi2-core's bus launcher keeps `org.a11y.Status.IsEnabled`, which toolkits read to decide whether to
  register their apps.
- APT reports progress on a descriptor (`APT::Status-Fd`). It takes the package lists' lock once, without waiting,
  and Debian's cloud image runs apt-daily timers that may keep it. `apt-get update` exits 0 when an index fails to
  download for a network reason, a warning, unless `--error-on=any`; the cloud image ships no package lists.
- On the serial console, systemd's terminal reset as the getty starts and the getty's login prompt both end without a
  newline, at times no script can predict.
- Debian's `cloud-final.service` runs after `multi-user.target`. A target orders itself after the units it wants,
  unless a unit orders itself against the target.
- logind answers CanSuspend `no` for a masked sleep target and `na` for a mode the system lacks; Xfce's Log Out
  dialog greys the first and leaves the second out. LightDM signs a user in by itself when it starts, not after a
  session ends.
- Debian publishes no arm64 desktop disk image: its live images are amd64 only. Desktop installers are ISOs, whose installation is not automated.

## Decision

1. **Template.** The catalog gains `debian-13-desktop`, "Debian 13 Desktop": the `debian-13` cloud image with Xfce 4.20
   on X11 under LightDM. `MachineTemplate` gains `image`, the catalog image it downloads (its own id for the plain
   images), and `desktop`. Defaults 4 CPUs, 4 GiB, 32 GiB, a 1280 x 800 display at scale 1; at least 2 GiB and 16 GiB.
   The machine's image is recorded as `debian-13-desktop`. `GuestImage.catalog` keeps its three images, and the
   welcome's first machine stays `debian-13`.
2. **Packages on the cloud image.** The desktop is packages installed on the cloud image, not an official desktop
   image or an installer: the cloud image already brings cloud-init, OSMates' account, keys and agent, the cache, and
   the same creation. Ubuntu and Fedora get no desktop in the catalog; any desktop stays possible through user-data.
3. **Xfce's set.** `xfce4 xfce4-terminal lightdm at-spi2-core dbus-user-session firefox-esr xclip`, with Debian's
   recommends (Xorg, LightDM's GTK greeter, icons, notifications). An APT pin at priority -1 in
   `/etc/apt/preferences.d/osmates-desktop` keeps out `light-locker`, `xfce4-screensaver`, `xscreensaver` and
   `mate-screensaver`, the lockers `xfce4-session` recommends.
4. **Seed.** OSMates' part of a desktop machine's seed also writes the pin,
   `/etc/lightdm/lightdm.conf.d/50-osmates.conf` (`autologin-user`, `autologin-user-timeout=0`,
   `autologin-session=xfce`), an XDG autostart entry and its session script, the set-up script and its unit, and a
   per-instance script that enables the unit and starts it without waiting. The desktop comes from the template the
   machine's image names, so a seed written again before a boot keeps it; cloud-init writes these once per instance,
   and on a clone the unit's marker stops a second install. The person's user-data still comes first.
5. **Set-up.** `osmates-desktop-setup.service` runs while `/var/lib/osmates/desktop-installed` is missing, once the
   network is online, after `cloud-final.service` and so after the person's `runcmd`. `multi-user.target` wants it, and
   the unit orders itself after that target too: otherwise the target would wait for the unit, which waits for
   cloud-final, which waits for the target, and systemd would delete the set-up's job or cloud-final's. Its script stops
   the apt-daily timers for this boot and waits for a run already started, then runs `apt-get update` and `apt-get
   install` with up to three tries each, 30 seconds apart. `update` takes `--error-on=any`, without which a fetch that
   fails for a network reason still exits 0; `install` takes a 10-minute dpkg lock wait and `APT::Status-Fd`. The
   script writes `OSMATES-DESKTOP progress <0-100>` to `/dev/hvc0` at each whole percent, downloads for the first half
   and dpkg for the second, and `progress 100` once the install ends, since dpkg's last percent may round down to 99.
   Then it masks the sleep targets, gives the panel's defaults to the system xfconf channel, sets `graphical.target`,
   cleans APT's cache, trims `/`, writes the marker and `OSMATES-DESKTOP installed`, and powers off. A failed step
   writes `OSMATES-DESKTOP failed <step>: exit <n>` and leaves the guest up. Each of these lines starts with a line
   break, since the serial getty's prompt and systemd's terminal resets leave the console's line open. APT's output
   goes to the console too.
6. **Creation.** A desktop creation downloads and checks as `debian-13` does, then, in the install phase, an install
   worker boots the staged machine once without a window. `osmatesd` reads the console log's last 16 KiB at most once
   a second: progress becomes `Installing the desktop, N%`, a failed line fails the creation with the guest's words
   marked as the guest's (ADR-0102), and a stop without `installed` fails it. The set-up has 60 minutes. Resume recreates
   the disk from the cached image, rewrites the seed, and repeats setup, discarding the previous installation attempt.
   Cancel and delete end the worker first (ADR-0063). A restarted
   `osmatesd` takes the worker back with the same checks, limit and outcome, and a stop someone asked for says the
   desktop's set-up was stopped.
7. **Signed in by itself.** LightDM signs the account in at every start. The account keeps no password. No locker is
   installed, so Lock Screen does nothing; the session's script turns the X server's blanking and DPMS off; the sleep
   targets are masked, so the Log Out dialog shows Suspend greyed; with no power manager logind powers off on the
   power key. Log Out and Switch User end at LightDM's greeter, which the account cannot pass, and the image does not
   sign in again: the desktop returns at the next start or when LightDM restarts. Text consoles cannot log in.
   `vm sign-in` still refuses Linux, and says a desktop signs in by itself when it starts.
8. **Accessibility bus.** The session's script sets `org.a11y.Status.IsEnabled` on `org.a11y.Bus`, which D-Bus starts,
   so GTK, Qt and Firefox register the apps they start; on X11 the bus's address is also on the root window. The accessibility helper reads the registry as the session's user over that bus, through the session code of point 9.
9. **Programs on the desktop.** The user at the screen is the user of seat0's active local session of class `user` and
   type `x11` or `wayland`. `user` names the account expected there; nobody is `-32008`, the greeter is `-32008` with a
   reason that names the next start, and another user is `-32008` with `data.user`. The environment: the account's
   `HOME`, `USER`, `LOGNAME`, `SHELL`, a default `PATH`, the X11 runtime path and the session bus; over them the user's
   systemd manager's `Environment`, read as the account over D-Bus as JSON within 2 seconds of a lookup that takes at
   most 5, `loginctl` included; for an X11 session `DISPLAY` from logind and `XAUTHORITY` from the home when missing,
   for Wayland, `WAYLAND_DISPLAY`, `XDG_RUNTIME_DIR` and `HYPRLAND_INSTANCE_SIGNATURE` come from the session's
   environment, with no guessed socket or runtime path. Updated 2026-11-08: environments of processes owned by the
   account and naming the active `XDG_SESSION_ID` supply direct desktop sessions; the user's manager supplies
   variables imported by uwsm. A Wayland environment with `HYPRLAND_INSTANCE_SIGNATURE` identifies Hyprland.
   The standard runtime path is used only to contact the user manager when discovering Wayland. The request's variables
   come last. The program runs as the account, in its home, in a process group of its own, and lives as every Linux program
   does: it ends with the agent's unit, and with a signal, a timeout or a release. It is not in logind's session, so
   polkit counts it inactive. A program that hands its window to a running instance exits at once. `architecture` stays
   `-32007`; a system without logind answers `-32007`.
10. **Session state.** The Linux agent reports a graphical guest also while `display-manager.service` is enabled, by the
    exit status of `systemctl is-enabled --quiet`, since the name is an alias, and a login screen until the autologin
    session is active and again after a Log Out. `osmates run --desktop` from a Linux source waits for that session
    within its settle and refuses a login screen that stays: the account has no password to type. Updated 2026-11-05: the state names a user once logind reports seat0's session `active` and local, as a program on the
    desktop needs. logind makes the autologin's session seat0's active one while it still opens, before the user's
    manager has started, and the state named the account then while `run --desktop` met nobody. A
    source with a display waits for a session with a user, also through answers that are not graphical yet, and says
    it has no desktop when none comes; one without a display answers at once, as before.
11. **Display sizes.** A desktop template has no headless preset. The virtio GPU of Virtualization.framework gives
    the guest no EDID, so a Linux display there is 320 to 8192 pixels each way with its width a multiple of 8, and
    the guest's CVT mode is the size asked for; windows ask for sizes fitted to that, as engine windows do.
12. **The Linux agent's `display/set`.** Scale 1 only, within 6 seconds from the request, which bound every helper it
    runs, `loginctl` and `systemctl` too, without opening a DRM device. Xfce does not follow the connector by itself,
    so the agent applies the mode. With a local X11 user session, it lists the outputs
    as the session's user with `xrandr --query` until a connected output prefers the size, for up to 4 seconds, runs
    `xrandr --output <it> --auto`, and answers with the mode `xrandr --current` shows once it is the size or the time is
    up. Updated 2026-11-08: on Hyprland, the agent reads `hyprctl -j monitors`, selects the focused active monitor
    or the first active monitor, and uses `hyprctl eval` to call the documented
    [Lua monitor API](https://wiki.hypr.land/configuring/core/monitors/):
    `hl.monitor({output="<name>",mode="<width>x<height>@<rate>",position="auto",scale=1})`.
    The output name is quoted as a Lua string, the refresh rate comes from the monitor, and the code is one
    argument in an argument vector. The agent requires the `ok` reply documented for
    [eval](https://wiki.hypr.land/configuring/core/advanced-configuration/using-hyprctl/).
    It polls the same monitor within the original six-second deadline and returns the actual
    mode, including a size that stayed unchanged. Every command runs as the session's user with its environment.
    A missing `hyprctl` returns `-32007` and names the tool. Other Wayland compositors and text consoles still answer
    `-32007`. Scale remains 1. The greeter, or nobody while a display manager is enabled, answers `-32008`.
13. **The host's step.** `DisplayResizing` runs the guest step for Linux when the agent is connected. With no agent
    yet in this run, or an agent that answers `-32007`, the step is left out and the outcome is today's; once an agent
    has connected, a resize while it restarts waits for it. `-32008` waits for the desktop as Windows' does, and a
    sign-in runs the step again. A Linux answer may name another size; one that is not the target fails the change:
    "The desktop keeps its W x H mode: the guest did not take the new size." The answer sets no guest state, whose
    words are Windows' scale. From the agent's request to its answer the display counts as between two sizes, apart
    from the device's own reconfiguration, which may end first, for at most the host's 10-second wait for the agent;
    an answer starts a new epoch even at the same size (ADR-0108), and a refusal or a timeout ends the span without
    one. A resume after a pause or a snapshot is not an agent that connected.
14. **Surfaces.** The creator's "Debian 13 Desktop" choice, which names the packages it downloads, `vm images`,
    `vm create --image debian-13-desktop` and `vm_create`. `vm resize`, `vm_resize` and the toolbox say that a Linux
    X11 or Hyprland desktop changes its mode and a console keeps its own.
15. **Test matrix.** Xfce on X11 is the product. GNOME on Ubuntu 26.04 and KDE Plasma on Fedora 44, both Wayland,
    are rows of `IntegrationTests.LinuxDesktop`, made through user-data fixtures: screen, input, desktop programs and
    resize. Clipboard and accessibility support add clipboard and tree rows to the suite.
16. **Untrusted lines.** `DesktopSetUpReport` reads only lines that start with `OSMATES-DESKTOP `: a progress from 0 to
    100, `installed`, and `failed` with up to 200 printable ASCII characters. It has the `desktop-setup-console` fuzz
    target.

## Consequences

- A desktop creation downloads its packages from Debian's mirror each time; a second desktop is fastest as a clone.
  Without a network the creation fails at `apt-get update` with the guest's words, after three tries. A mirror of one
  suite, such as trixie-security, that stays down through the three tries fails it too.
- Agents get a desktop that is signed in, never locks and never sleeps. Anyone with the machine's window has the
  account, which has passwordless sudo, as every library Linux machine's does.
- A Log Out or Switch User leaves the machine at LightDM's greeter: `vm info` says the login screen shows, desktop
  programs answer `-32008`, and a resize waits until the machine or LightDM restarts.
- A program an agent opened on the desktop ends when the agent restarts, as at an update of OSMates.
- `vm resize` on a Linux X11 or Hyprland desktop says whether the guest followed. A console and other Wayland
  desktops report what the display shows, as before. A Linux display on Virtualization.framework takes widths in steps of 8.
- Linux draws at one pixel a point; a Retina window shows it at twice the size, soft.
- KDE or GNOME rows that do not follow a resize become known issues with what was measured.
- Usage statistics count a desktop machine as `other`: ADR-0126's list of catalog images names the three cloud images.

## Alternatives

- An official desktop image: none for Debian on arm64; Fedora's aarch64 desktop disk images have no cloud-init and
  start their own first-run set-up, so the account and agent would need the screen.
- An ISO install: not yet automated, and slower than packages on a cached image.
- Packages through cloud-init's `packages` module: it gives no progress and takes the recommended locker; the unit
  after `cloud-final` runs after the person's `runcmd` and starts again after a reboot the person's user-data asks
  for.
- Reading the scanout through DRM ioctls: the open alone can make the agent master while the display server starts,
  and then the desktop never comes up.
- A daemon in the session or a udev rule that follows the connector on X11: udev runs only short tasks, as root and
  outside the session, no packaged helper follows a virtio connector on X11, and the host already asks the agent for
  each size, as for Windows, so the agent applies it and says what the guest shows.
- Signing in again after Log Out: LightDM signs in by itself only when it starts, and a timed autologin through the
  greeter would show the greeter at every start.
- Hiding Suspend in the Log Out dialog: the xfconf key for it is undocumented and its system default is a file of
  the xfce4-session package; the greyed button cannot suspend.
- Running desktop programs through `systemd-run --user --scope`: the program would run in the user's manager, outside
  the agent's unit, so a restart of the agent would not end it as it ends every other program the agent started.

## Amendments

- This decision changes points 1 and 7 of [ADR-0015](0015-linux-machines-from-cloud-images.md) and point 10 of
  [ADR-0090](0090-linux-machines-from-arm-disk-images.md): a catalog template names the image it downloads, and
  a desktop template adds its parts to OSMates' part of the seed;
- This decision changes point 3 of [ADR-0034](0034-signing-in.md): Linux's `session/state` is graphical while a display manager is
  enabled, and shows a login screen until a user's graphical session is active;
- This decision changes points 2 and 13 of [ADR-0041](0041-programs-on-the-users-desktop.md): Linux runs `desktop` programs, and a
  throwaway run from a Linux source waits for its autologin; macOS answers `-32007` until desktop programs are supported;
- This decision changes point 5 of [ADR-0044](0044-display-follows-the-window.md) and point 11 of
  [ADR-0048](0048-the-machine-window.md): Linux X11 and Hyprland desktops answer `display/set`;
- This decision changes point 10 of [ADR-0047](0047-library-window-and-machine-creator.md): the creator offers the desktop;
- This decision changes points 1 and 7 of [ADR-0063](0063-creation-workers-end-with-creation.md): a desktop creation has an
  install worker, as Windows' has, and a restarted daemon takes it back with its own checks;
- This decision changes points 1 and 4 of [ADR-0108](0108-input-coordinates-reference-display-frames.md): a Linux guest step counts as
  resizing from the agent's request to its answer, for at most 10 seconds, and an answer starts an epoch at the
  same size.

- Point 2 is amended by [ADR-0156](0156-omarchy-installs-from-its-signed-iso.md): the `omarchy` template installs
  Omarchy's Hyprland desktop from its ISO, and its set-up reports with this desktop's console lines.

- Point 1 is amended by [ADR-0144](0144-macos-audio-configuration-at-startup.md) on 2026-11-10: the template has
  `sound`, so a desktop machine gets the virtio sound device and its settings from its creation, which PulseAudio,
  recommended by Xfce's panel plugin, takes.

- Point 9 is amended by
  [ADR-0146](0146-linux-accessibility-through-user-session-helper.md):
  the greeter's `-32008` carries `loginScreen` in its data, and the host says to restart the machine only then.
- Points 11 and 12 and the consequence that Linux draws at one pixel a point are amended by
  [ADR-0157](0157-accelerated-linux-graphics.md) (2026-11-09): a Linux display on Virtualization.framework is at most
  4088 x 4095 and may have scale 2, in whole points; `display/set` takes scale 1 or 2, Hyprland takes the scale with
  the mode and answers with it, and an X11 desktop keeps its own scale. The Debian 13 Desktop stays at scale 1.

- Point 6 is amended on 2026-11-18: `osmatesd` reads the console log on from where its last read ended, 64 KiB at a
  time, at most once a second and to its end after the guest's stop, so `installed` counts however much the guest
  prints after it. Fedora Workstation printed 20 KB of its shutdown after `installed`, past the 16 KiB tail read
  before, and its finished installation was refused. A line ends at CR or LF and keeps its first KiB, as the log's
  own lines do (ADR-0073), and each run of the worker starts the reading over. The installers of
  [ADR-0173](0173-linux-installers-from-an-answer-disc.md) read their consoles the same way, and the template's set-up
  of [ADR-0162](0162-template-for-agents.md) too, on from its last read at each check.

- Points 5 and 6 are amended on 2026-11-28: a guest still running 2 minutes after its `installed` line, counted as the
  limit is, is turned off by its worker as at any creation's end, and the creation ends as installed; the machine's
  events say that `osmatesd` turned it off. Once `installed` is read, the 60-minute limit no longer counts, and a
  restarted `osmatesd` that takes the worker back gives the same grace. A Debian 13 desktop wrote `installed`, began
  its power-off and never stopped, so the creation stayed at 100% until the caller gave up; where the guest hangs is
  not known yet, and the worker's log now notes each reset and stop of the accelerated GPU. The set-up runs `sync`
  after the marker, before the line, so the power-off keeps the marker and dpkg's state. Omarchy's set-up, which
  reports with the same lines and syncs before its line already, has the same grace.

Tests: `display::hyprland::tests`, `desktop::discovery::tests`, `IntegrationTests.LinuxDesktop`, `MachineTemplateTests.theDesktopTemplateDownloadsDebiansImage`, `DisplayTests.linuxWidthsOnVirtualizationGoInStepsOfEight`, `DisplayPresetTests.aDesktopHasNoHeadlessPreset`, `CloudInitSeedTests`, `DesktopSetUpReportTests`, `MachineCreationTests.installingDesktop`, `MachineLibraryTests`, `VirtualMachineSupervisorTests`, `VirtualMachineRunnerDisplayTests`, `GuestAgentClientTests`, `JobQueueTests`, `DisplayStreamTests`, `MachineCreatorModelTests`, `CloudInitSeedTests.aDesktopSeedSetsUpXfce`, `CloudInitSeedTests.theSetUpUnitAvoidsTheBootCycle`, `CloudInitSeedTests.theSetUpReportsOnTheConsole`, `CloudInitSeedTests.theSetUpHoldsOffAptDaily`, `CloudInitSeedTests.theSetUpMasksSleep`, `CloudInitSeedTests.aPlainImageHasNoDesktopParts`, `MachineLibraryTests.aDesktopRecordsItsTemplateAsItsImage`, `MachineLibraryTests.aSeedWrittenAgainKeepsTheDesktop`, `MachineLibraryTests.aCloneSeedHasTheDesktopAndNoUserData`, `MachineLibraryTests.aDesktopNeedsRoomForItsPackages`, `VirtualMachineSupervisorTests.createsADesktopInAnInstallWorker`, `VirtualMachineSupervisorTests.failsWithTheGuestsWordsOnAFailedLine`, `VirtualMachineSupervisorTests.failsWhenTheGuestStopsBeforeInstalled`, `VirtualMachineSupervisorTests.resumeStagesTheDesktopAgain`, `VirtualMachineSupervisorTests.theDesktopSetUpHasItsOwnLimit`, `VirtualMachineSupervisorTests.cancellingADesktopSetUpEndsTheWorkerFirst`, `VirtualMachineSupervisorTests.aStoppedDesktopSetUpSaysSo`, `VirtualMachineSupervisorTests.adoptedDesktopCreationKeepsItsChecks`, `VirtualMachineSupervisorTests.readsTheConsoleAtMostOnceASecond`, `VirtualMachineRunnerDisplayTests.linuxRunsTheGuestStepWithAnAgent`, `VirtualMachineRunnerDisplayTests.linuxWithoutAnAgentKeepsItsOutcome`, `VirtualMachineRunnerDisplayTests.linuxWithoutAnAgentKeepsItsOutcomeAfterAPauseAndASnapshot`, `VirtualMachineRunnerDisplayTests.aLinuxResizeWhileTheAgentRestartsWaits`, `VirtualMachineRunnerDisplayTests.anOlderLinuxAgentIsNotNeeded`, `VirtualMachineRunnerDisplayTests.aLinuxGuestThatKeepsItsModeFails`, `VirtualMachineRunnerDisplayTests.aLinuxDesktopNotSignedInYetWaits`, `VirtualMachineRunnerDisplayTests.theDisplayIsBetweenSizesUntilTheGuestAnswers`, `VirtualMachineRunnerDisplayTests.aFailedLinuxSetNamesLinux`, `VirtualMachineRunnerDisplayTests.aSignInRunsTheLinuxStepAgain`, `GuestAgentClientTests.aLinuxDisplayAnswerMayDifferFromTheRequest`, `GuestAgentClientTests.aLinuxAnswerOutOfRangeClosesTheConnection`, `GuestAgentClientTests.aWindowsAnswerStillMustMatch`, `JobQueueTests.aLinuxCloneWaitsForItsAutologin`, `JobQueueTests.aLinuxLoginScreenIsRefused`, `JobQueueTests.aLinuxCloneWaitsThroughAnswersThatAreNotGraphicalYet`, `JobQueueTests.aLinuxCloneWithoutADisplayDoesNotWait`, `DisplayStreamTests.aGuestModeInsideTheSameSizeStartsAnEpoch`, `DisplayStreamTests.aGuestStepWithoutAnAnswerKeepsTheEpoch`, `MachineCreatorModelTests.theDesktopChoiceTakesItsDisplay`, `MachineCreatorModelTests.theDesktopDetailNamesThePackages`, `desktop`, `display`, `session`, `a_session_that_still_opens_names_no_user`, `ConsoleReadingTests`, `FileMachineStoreTests.readsTheConsoleOnFromAnOffset`, `VirtualMachineSupervisorTests.installedCountsHoweverMuchTheGuestPrintsAfterIt`, `VirtualMachineSupervisorTests.aFedoraInstallationThatPrintsALongShutdownIsInstalled`, `VirtualMachineSupervisorTests.sealedCountsHoweverMuchTheGuestPrintsAfterIt`, `VirtualMachineSupervisorTests.aGuestThatDoesNotStopAfterInstalledIsTurnedOff`, `VirtualMachineSupervisorTests.progressOneHundredWithoutInstalledStillTimesOut`.
