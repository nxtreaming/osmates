---
status: proposed
date: 2026-11-09
---

# ADR-0156: Omarchy installs from its signed ISO with a CIDATA drive, and the worker signs in on its console once

## Context

Omarchy is Arch Linux ARM with Hyprland. It publishes no arm64 disk image: its installer is an ISO, signed by
Omarchy's key `40DF B630 FF42 BCFF B047 046C F013 4EE6 80CA C571`. Omarchy 4.5.0 for aarch64 is 6,071,351,296 bytes,
SHA-256 `c9a9dd1107c10924eeb1e885226f9884080b1ffbf227d1f7f9ad255e4cebfb17`.

What the ISO and the platform gave on 2026-11-09, on Virtualization.framework with the ISO and a CIDATA image as
read-only USB mass storage and a 64 GiB virtio disk:

- The ISO boots in the generic platform's EFI. Its loader, `omarchy-cidata-load`, mounts the volume labeled `cidata`
  or `CIDATA` and copies `user_configuration.json` and `user_credentials.json`, with `authorized_keys` and
  `user_encrypt_installation.txt` when present, then the installer runs without questions. It writes its root image
  in about 40 seconds and reboots by itself. The installed system boots in about 5 seconds to SDDM's greeter on
  Hyprland, with sshd on when `authorized_keys` was given.
- The configuration is archinstall's format with an `omarchy_install` block. The installer reads the disk layout,
  host name, locale, mirrors and packages from it, and the accounts and SHA-512-crypt hashes from the credentials.
  It runs no `custom_commands` and has no documented post-install hook; it copies only its own files off the drive.
  The live system runs cloud-init, the installed one has none.
- The installer turns SDDM's autologin on only for an encrypted install. Omarchy's session is
  `/usr/local/share/wayland-sessions/omarchy.desktop`, and `omarchy-toggle-idle` keeps the idle lock and screensaver
  off with `~/.local/state/omarchy/indicators/stay-awake`.
- Both the live and the installed system run a getty on `hvc0`; the live one is named `omarchy-n1x-rescue` and signs
  root in without a password. Root signs in on the installed system's `hvc0` with the credentials' hash.
- Virtualization.framework's `requestStop` does not stop the installed system.
- A disk attached with automatic caching corrupts guest memory under the installer's `O_DIRECT` writes (ADR-0073).

## Decision

1. **Template.** `GuestImage.catalog` gains `omarchy`, Omarchy's ISO by its https URL with its SHA-256 pinned: the
   catalog has no checksum file to read, and the pinned digest is of the file Omarchy's signature verified. An image
   with a pinned `digest` takes no `checksums` URL. Its format `iso` keeps the download as the cache entry's disk,
   read-only and never unpacked. The template `omarchy`, "Omarchy", is listed under Linux after the desktops of cloud
   images, with `installer: .omarchy`: 4 CPUs, 8 GiB, 64 GiB and a 1920 x 1080 display by default, at least 4 GiB of
   memory and 32 GiB of disk, which Omarchy's configurator asks for. It is a desktop, and takes no user-data.
2. **Staging.** The machine is a library Linux machine on Virtualization.framework with its seed, as every Linux
   machine of an image. Its staging bundle gets an empty root disk, the ISO as its installation media, cloned from
   the cache where the volume allows, and an answer disc. The disc is an ISO 9660 image with Joliet names labeled
   `cidata`, which `hdiutil makehybrid` writes as it writes the seed, and holds at its root:
   - `user_configuration.json` and `user_credentials.json` (point 3), and `user_encrypt_installation.txt` with `false`;
   - `authorized_keys`, the person's SSH keys, only when there are some;
   - the guest agent, `osmates-install` and OSMates' set-up, `osmates-setup`, which the loader leaves alone.

   The creation's space check counts the ISO once: as its download where the image cache is on the library's
   volume, and as its copy where the cache is on another volume, whose download stops with that volume's name when it
   fills (ADR-0104). The copy stays for a resumed installation, and the creation records it as staged, so a resume
   counts no second copy. The installed system counts on the library's volume.
3. **The answers.** `user_configuration.json` follows the upstream fixture for arm64: Limine's `limine_aa64.efi`,
   `linux-omarchy`, Omarchy's ARM mirror, UTC, a US keyboard, the stable packages, and a full-disk layout of
   `/dev/vda` with a 1 MiB gap, a 2 GiB ESP and Btrfs to the disk's end less 1 MiB. The host name is the machine's.
   `user_credentials.json` names the account with sudo and a random password nobody knows, and root with another
   random password. Both are SHA-512-crypt hashes at the default 5,000 rounds, written by musl 1.2.5's
   `src/crypt/crypt_sha512.c`, carried unchanged as the package's `CMuslCrypt` target: macOS's `crypt(3)` writes
   DES only, and its LibreSSL `openssl passwd` has no `-6`. musl is a component linked into OSMates (ADR-0087), with
   the file's SHA-256 in `ThirdParty/musl`.
4. **The installation boot.** An install worker without a window boots the staged machine once with the root disk
   alone, the ISO in the first drive and the answer disc in the second, both required. Every disk is attached with
   caching, as a machine's disks are, since automatic caching corrupts memory under the installer's writes.
5. **Console sign-in.** The spec carries `consoleSignIn`: the installed system's prompt, `<name> login:`, root, root's
   password and one command. The worker gives the virtio console an input pipe and types root, the password at
   `Password:` and the command at the root prompt, once each, up to 3 attempts. The live system's prompt names another
   host and is left alone. The command mounts the answer disc and runs `osmates-setup`.
6. **Set-up.** `osmates-setup` refuses to run in the live system, installs the agent with `osmates-install`, gives the
   account the Mac user's ID when no account has it (ADR-0082), adds it to `render`, writes
   `/etc/sddm.conf.d/autologin.conf` for Omarchy's session, turns off what would lock the screen or sleep, enables
   sshd, gives the account sudo without a password, locks the account's and root's passwords, and writes
   `/var/lib/osmates/desktop-installed`. It reports on the console with the desktop's lines (ADR-0136),
   `progress 50` to `progress 100` and `installed`, then powers the machine off.

   The account has no password to unlock with, so, as the Debian desktop pins its lockers out (ADR-0136), the set-up
   uses Omarchy 4.5's own switches and leaves the rest as shipped:
   - `omarchy.lock`, the shell's lock screen plugin, added to `disabledPlugins` in `~/.config/omarchy/shell.json`,
     Omarchy's switch for a first-party plugin, so that no command can lock, `omarchy-system-lock` and
     `omarchy-shell lock lock` included; the file's other settings stay;
   - the account's `stay-awake`, which keeps the shell's idle lock and screensaver off, and `idle.lock` 0 in the same
     file, so that turning Stay Awake off starts no idle lock;
   - `hl.unbind("SUPER + CTRL + L")` added to `~/.config/hypr/bindings.lua`, which loads after Omarchy's bindings;
   - `"system.lock": {"when": "false"}` in `~/.config/omarchy/extensions/omarchy-menu.jsonc`, which hides the menu's
     Lock row;
   - `/etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf`, Omarchy's switch that turns sleep off and takes Suspend
     and Hibernate out of its menu, and the sleep targets masked.
7. **Completion.** The creation shows Installing Omarchy, without a fraction, until the set-up's first line, then the
   desktop's step. It ends at `installed` and the guest's own stop, and fails with the guest's words, a stop before
   `installed`, or 20 minutes. Cancel, Resume and a restarted daemon's adoption are the desktop's. Resume stages a new
   answer disc and password.
8. **Stop.** The Linux agent answers `power/off` where systemd runs, and runs `systemctl poweroff --no-block` once the
   answer is out, as the macOS agent runs `shutdown`. A guest without systemd keeps the power button.
9. **3D.** The machine has Virtualization.framework's virtio GPU without acceleration until the accelerated GPU
   setting lands.
10. **Clones.** The installed system has no cloud-init, so a clone's guest keeps its source's host name. A clone of an
    Omarchy machine records `guestHostName`, its own name. At its agent's next answer osmatesd runs
    `/usr/bin/hostnamectl set-hostname <name>` through the agent, and clears the record once it exits 0; otherwise
    it asks again at the agent's next answer.

## Consequences

- An Omarchy machine is one click in the creator, `osmates vm create <name> --image omarchy` and `vm_create`.
- The live installer's own progress is not on the console. Its screen draws a picture whose fill is partly paced by
  time, and reading the live system's state would need a sign-in to it, so the creator names the installer without a
  fraction until the set-up's first line.
- Root's password exists from the installation to the set-up's end, on the answer disc as a hash and in the worker.
- The account has no password, and nothing can lock the screen; someone who gives it one can turn the lock screen
  back on with `omarchy plugin enable omarchy.lock`.
- A later Omarchy that moves these switches needs the set-up changed with it.
- A new Omarchy release changes the URL and digest in the catalog.
- A musl update replaces `crypt_sha512.c` with the release's and its digest in `ThirdParty/musl`; glibc's and
  OpenSSL's hashes check it.

## Alternatives

- **The live system's cloud-init.** Omarchy's own harness gives the live root an SSH key through user-data on the
  same drive. It needs a DMI serial Virtualization.framework does not set, and the live system reboots seconds after
  the installation, so a hook there would race the installer.
- **SSH into the installed system.** The installer turns sshd on only with `authorized_keys`, and the account's sudo
  needs its password; the console needs neither.
- **A disk image built ahead.** Omarchy publishes none, and building one on the Mac needs the same installation.
- **The power button.** The installed system ignores it, and the grace then cuts power.
- **Removing the lock screen's files.** They are part of Omarchy's shell package, and the PAM file it checks comes
  back with an update; the documented switches keep the package as shipped.
- **SHA-512-crypt written here on CryptoKit.** CryptoKit gives SHA-512 alone, so the scheme's rounds and encoding
  would be code of our own; musl's is maintained, MIT, and one file.
- **Homebrew's OpenSSL or Python.** Neither comes with macOS; Python's `crypt` calls the system's `crypt(3)`, and
  3.13 removed it.

## Amendments

- This decision changes point 2 of [ADR-0136](0136-debian-desktop-creation-with-xfce.md): a desktop template may
  install from an installer's ISO; its set-up reports with the same lines.
- This decision changes point 2 of [ADR-0049](0049-shut-down-through-the-guest-agent.md): the Linux agent takes
  `power/off` where systemd runs.
- This decision changes points 2 and 3 of [ADR-0015](0015-linux-machines-from-cloud-images.md): a catalog image may
  pin its digest instead of naming a checksum file, and an installer's ISO is kept as downloaded.
- This decision amends [ADR-0087](0087-open-source-notices-and-sbom.md): musl is linked into OSMates as well as into
  the Linux agent, for its SHA-512-crypt.
- This decision changes point 4 of [ADR-0033](0033-clones-and-runs.md): a clone without cloud-init takes its host name
  through its agent (point 10).
- Point 1 is amended by [ADR-0157](0157-accelerated-linux-graphics.md) (2026-11-09): the `omarchy` template's display
  is 2880 x 1800 at scale 2, which Hyprland draws at twice the size.
- Amended by [ADR-0144](0144-macos-audio-configuration-at-startup.md) on 2026-11-10: the template has `sound`, so
  the machine and its install boots have the virtio sound device, which `linux-omarchy` and PipeWire take.
- Amended by [ADR-0173](0173-linux-installers-from-an-answer-disc.md) on 2026-11-10: points 2 to 7 are the path
  of every installer's ISO. Point 5's sign-in is one kind of the spec's `consoleInput`, beside an answer typed once
  at a prompt line, and `InstallerAnswers` is the answer disc of any installer, Omarchy's files now `OmarchyAnswers`.
- Point 6 is amended on 2026-11-11: `autologin.conf` also sets SDDM's `Relogin=true`, so a sign-out from Omarchy's
  menu signs the account in again instead of leaving a greeter that its locked password cannot pass. The Debian
  desktop keeps [ADR-0136](0136-debian-desktop-creation-with-xfce.md)'s LightDM, which has no such setting.
- Point 6 is amended on 2026-11-13: Relogin alone brought no session back after `loginctl terminate-session`. The cause
  is read from SDDM's and uwsm's source, not observed, since no SDDM or uwsm journal of such a terminate was kept.
  logind ends the login session at once while the user's manager still stops its uwsm units, so `uwsm start` in the new
  session refuses with status 1 ("A compositor or graphical-session* target is already active"), and SDDM reads a
  session's status 1 as `HELPER_AUTH_ERROR`: it keeps the display, neither signs in again nor shows its greeter.
  `autologin.conf` also sets `[Wayland] SessionCommand` to `/usr/local/lib/osmates/wayland-session`, which the set-up
  writes: it waits up to 30 s while the graphical session's targets or uwsm's session, envelope, bindpid, compositor or
  environment units are active, activating, deactivating or reloading, runs SDDM's own
  `/usr/share/sddm/scripts/wayland-session` with the session's Exec, and hands SDDM 2 for a status of 1, so that Relogin
  tries again, after 2 s for any failure. It logs what it waited for and the session's status to the journal as
  `osmates-session`; those lines, with SDDM's and uwsm's journals after a terminate, will show whether the cause holds.
  Omarchy's session entry still starts with `uwsm start`, as uwsm asks of a display manager's entry, and uwsm's README
  offers a display manager's wrapper command for this place.
- Point 6 is amended on 2026-11-15: the 2026-11-13 cause was not the one that stopped Relogin. After
  `loginctl terminate-session` no seat0 session opened at all, so SDDM never started one. logind stops a session's
  scope with SIGTERM and right after SIGHUP to what remains (`SendSIGHUP=yes` on every session scope). `sddm-helper`
  handles SIGTERM alone, so SIGHUP ends it; Qt gives a child ended by a signal the signal's number as its exit code,
  and SDDM 0.21's `Display::slotHelperFinished` takes 1 for `HELPER_AUTH_ERROR` and restarts nothing (sddm/sddm#1908,
  still in SDDM's master). The set-up writes `/etc/systemd/system/sddm.service.d/osmates-hangup.conf`, which starts
  SDDM as `/usr/bin/nohup /usr/bin/sddm`: an ignored SIGHUP stays ignored across fork and exec, and SDDM's QProcess
  children reset no signal, so the helper of a terminated session ends through its SIGTERM handler with 255, and
  Relogin signs the account in again. The session command keeps its wait and its 2 for 1, and first logs
  `session <id> starts on VT <n>`. What the helper starts itself (the session command, `uwsm start` and uwsm's signal
  handler) ignores SIGHUP too and still ends with logind's SIGTERM; the compositor and the apps, which the user's
  systemd manager starts, keep the default.
- Point 7 is amended by [ADR-0136](0136-debian-desktop-creation-with-xfce.md) on 2026-11-28: a guest still running
  2 minutes after `installed`, counted as the limit is, is turned off by its worker, and the creation ends as
  installed. The 20 minutes no longer count once `installed` is read.

Tests: `InstallerAnswersTests.theSessionWaitsForTheLastOneAndNeverEndsAsAFailedSignIn`, `MachineTemplateTests.theOmarchyTemplateInstallsFromItsISO`, `InstallerAnswersTests`, `ConsoleSignInTests`, `SHA512CryptTests`, `ComponentManifestTests.carriesMuslsSHA512CryptUnchanged`, `SBOMBuilderTests.linksAreStaticOrDynamic`, `DisplayPresetTests.aTemplatesOwnDisplayComesFirst`, `ImageCacheTests.keepsAnInstallersISOAsDownloaded`, `ImageCacheTests.refusesAnISOThatIsNotThePinnedOne`, `ConsoleDrainTests.typesTheSignInIntoTheConsoleInput`, `VirtualMachineConfigurationBuilderTests.theConsoleTakesInputOnlyWhenGiven`, `MachineLibraryTests.anOmarchyMachineInstallsFromTheCachedISO`, `MachineLibraryTests.theAnswersNameTheMachineAndItsAccount`, `VirtualMachineSupervisorTests.installsOmarchyInAnInstallWorker`, `VirtualMachineSupervisorTests.anOmarchySetUpFailsWithTheGuestsWords`, `VirtualMachineSupervisorTests.anOmarchyInstallationHasItsOwnLimit`, `VirtualMachineSupervisorTests.cancellingAnOmarchyInstallationEndsTheWorkerFirst`, `VirtualMachineSupervisorTests.resumeInstallsOmarchyAgainWithANewSignIn`, `VirtualMachineSupervisorTests.anAdoptedOmarchyInstallationKeepsItsChecks`, `MachineCreatorModelTests.theOmarchyChoiceTakesItsDisplayAndNoUserData`, `power::tests`, `InstallerAnswersTests.setUpLeavesNothingThatLocksTheScreen`, `InstallerAnswersTests.theLockRowEntryKeepsTheMenuReadable`, `InstallerAnswersTests.theShellSettingsTurnTheLockScreenOff`, `MachineCreationTests.installingLinux`, `MachineStatusWordsTests.aCreationShowsItsStepAndHowFarItIs`, `LibraryModelTests.showsAnOmarchyInstallationsScreen`, `MachineLibraryTests.anOmarchyEstimateCountsTheISOCopyFromAnotherVolume`, `MachineLibraryTests.anOmarchyStagingNeedsRoomForTheISOCopy`, `MachineLibraryTests.aResumedOmarchyInstallationNeedsNoRoomForAnotherCopy`, `MachineLibraryTests.anOmarchyEstimateCountsTheISOAndTheInstall`, `MachineLibraryTests.anOmarchyCloneLeavesItsHostNameToItsAgent`, `VirtualMachineSupervisorTests.aClonesAgentSetsItsGuestsHostNameOnce`, `VirtualMachineSupervisorTests.aGuestThatDidNotTakeItsHostNameIsAskedAtTheNextAnswer`, `FileMachineStoreTests.AttachedVolumes.tellsWhetherAFileIsOnTheLibrarysVolume`, `InstallerAnswersTests.sddmsHelpersOutliveTheHangUpOfAnEndedSession`.
