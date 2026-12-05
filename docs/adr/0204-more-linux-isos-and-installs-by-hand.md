---
status: accepted
date: 2026-11-13
---

# ADR-0204: Fedora Workstation, CentOS Stream and openSUSE Leap install from their official ISOs with an answer disc, and any arm64 ISO installs by hand in the machine's window

## Context

### What ADR-0173 left

- [ADR-0173](0173-linux-installers-from-an-answer-disc.md) installs Ubuntu Server and Fedora Server from their
  official ISOs with an answer disc made from the machine's seed, and keeps Debian on its cloud image because its ISO
  waits at its menu and its installer reads no answers it is not told about at boot. The rules stay: the ISO as its
  distribution signed it, no key at a boot menu, no key or click in an installer's dialogs.
- `LinuxInstaller` named the installer, titled by the one distribution that ran it. Anaconda now runs three.
- Every ISO below was read on 2026-11-13 from its published file over HTTP ranges, without downloading it whole.

### Ubuntu Desktop

- `ubuntu-26.04.1-desktop-arm64.iso`, 4,154,798,080 bytes at `https://cdimage.ubuntu.com/ubuntu/releases/26.04/release/`,
  is in the `SHA256SUMS` that verified under the Ubuntu CD Image Automatic Signing Key (2012) on 2026-11-13. Its
  `boot/grub/grub.cfg` has `set timeout=30` and boots "Try or Install Ubuntu".
- Subiquity's documentation ("Providing autoinstall configuration", 2026-11-13) takes autoinstall from cloud-init, from
  `autoinstall.yaml` on the medium or from `subiquity.autoinstallpath` on the kernel's command line.
- Subiquity's `install.py` on its main branch confirms by itself only with `autoinstall` on the kernel's command line;
  otherwise it waits in `NEEDS_CONFIRMATION`. The desktop's installer, `ubuntu-desktop-provision`'s
  `installer_wizard.dart` and `installer_service.dart`, shows its Confirm page for a non-interactive autoinstall, and
  only its Install button sends `meta/confirm`. The live desktop runs no Subiquity client on `hvc0`.

### Fedora Workstation

- Fedora publishes `Fedora-Workstation-Live-44-1.7.aarch64.iso`, a live system whose `grub.cfg` boots
  `rd.live.image`. Its initramfs has no Anaconda kickstart rules, so it reads no `OEMDRV` volume; Anaconda runs there
  only when the person starts it from the desktop.
- Fedora's kickstart documentation installs any environment from a network install ISO with `url` and `repo`.
  `Fedora-Everything-netinst-aarch64-44-1.7.iso`, 1,247,682,560 bytes, has
  `814801fbdda7492d9ee24dab8426c72b29f1635fe98d4ba675ede7e81189d57e` in `Fedora-Everything-44-1.7-aarch64-CHECKSUM`,
  which verified under the Fedora 44 key on 2026-11-13. Its `EFI/BOOT/grub.cfg` waits 60 seconds and boots "Test this
  media & install Fedora 44", as the Server DVD's does, so Anaconda reads `OEMDRV` as in ADR-0173.
- Fedora 44's comps lists `workstation-product-environment`. `mirrors.fedoraproject.org/metalink` answers for
  `fedora-44` and `updates-released-f44` on aarch64 with `repomd.xml`'s digests, and `fedora-repos`' own repo files
  name these metalinks. A mirror list names mirrors alone, some over plain HTTP, and Anaconda checks no package's
  signature during the installation (Red Hat Bugzilla 1299508, an open RFE on 2026-11-13).
- GDM signs an account in by itself with `AutomaticLoginEnable` and `AutomaticLogin` in `/etc/gdm/custom.conf`.
  dconf's system database `local` sets GNOME's defaults, written to `/etc/dconf/db/local.d/` and compiled by
  `dconf update`. GNOME's first-login set-up is the `gnome-initial-setup` package.

### Kali

- `kali-linux-2026.3-installer-arm64.iso`, 4,051,513,344 bytes, is in `SHA256SUMS`, which verified under Kali's
  archive key `827C 8569 F251 8CC6 77FE CA1A ED65 462E C8D5 E4C5` on 2026-11-13.
- Its `boot/grub/grub.cfg` sets no `timeout`, so GRUB waits for a key. Its Install entry boots Debian's installer with
  `preseed/file=/cdrom/simple-cdd/default.preseed`, Kali's own file on the ISO, and without `auto=true`; "... Graphical
  automated install" is under "Advanced options". It is Debian's installer, which reads no preseed from another volume
  (ADR-0173's Debian).

### Pop!_OS

- System76's API gives `https://iso.pop-os.org/24.04/arm64/generic/3/pop-os_24.04_arm64_generic_3.iso` with a SHA-256
  and no signature. Its `grub.cfg` boots a live session after 10 seconds.
- Its installer is System76's own. Neither System76's install documentation nor the installer documents an answer file
  or an unattended installation, as of 2026-11-13.

### CentOS Stream

- `mirror.stream.centos.org/10-stream/BaseOS/aarch64/iso/` keeps the newest ISOs only, now
  `CentOS-Stream-10-20261106.0-aarch64-boot.iso`, and the same file as `CentOS-Stream-10-latest-aarch64-boot.iso` with
  `CentOS-Stream-10-latest-aarch64-boot.iso.SHA256SUM` beside it. CentOS publishes no signature of these files.
- The boot ISO's `EFI/BOOT/grub.cfg` waits 60 seconds and boots "Test this media & install CentOS Stream 10", as
  Fedora's do. Its Anaconda reads `OEMDRV` the same way (Red Hat's installation guide, "Automatic installation with
  Kickstart", 2026-11-13).
- CentOS Stream 10's AppStream comps lists `server-product-environment`. `mirrors.centos.org/metalink` answers for
  `centos-baseos-10-stream` and `centos-appstream-10-stream` on aarch64 with `repomd.xml`'s digests;
  `centos-stream-release`'s `centos.repo` names them with `protocol=https,http`.

### Arch Linux

- Arch Linux publishes its ISO for x86_64 alone. Arch Linux ARM ships root file system tarballs and no ISO, and
  archinstall runs only when a command or `script=` on the kernel's command line starts it.

### openSUSE Leap

- `Leap-16.0-offline-installer-aarch64-Build178.27.install.iso`, 4,642,045,952 bytes at
  `download.opensuse.org/distribution/leap/16.0/offline/`, has a SHA-512 of
  `a6328f07...96e577d4` in its `.sha512` file, whose `.sha512.asc` verified with GnuPG on 2026-11-13 under the openSUSE
  Project Signing Key `AD48 5664 E901 B867 051A B15F 35A2 F86E 29B7 00A4`, the key of `repomd.xml.key` in Leap 16.0's
  repository. It is a version 3 signature, which OSMates' OpenPGP verifier does not read. The ISO holds Leap's packages
  in `/install`.
- Its `boot/grub2/grub.cfg` has `set timeout=60` and `default=0`, "Install Leap 16.0 (aarch64)". Its live system is
  Agama 17 (`LiveOS/.packages.gz`: `agama-autoinstall-17+570`).
- Agama's documentation ("Unattended installation", 2026-11-13): without `inst.auto`, Agama looks for `autoinst.jsonnet`,
  `autoinst.json` or `autoinst.xml` at the root of a file system named `OEMDRV`, and the first found starts the
  installation right away. Agama 17's `agama-autoinstall` is wanted by `multi-user.target`, loads those locations, then
  installs and reboots unless `inst.install=0` or `inst.finish` say otherwise.
- Agama 17's profile schema: `user` takes `fullName`, `userName` and `password` with `hashedPassword`, and no ID or
  keys; `root` without a password gets `!`; `network.connections` takes `method4`, `method6` and `nameservers`, bound to
  an interface only when it names one; `storage.drives` takes partitions with a `filesystem` `path` and a `size`
  range, and an EFI system partition comes with `boot`; `bootloader.extraKernelParams`; `scripts.post` runs a script
  after the installation, `chroot: false` in the installer's system with the target at `/mnt`, and the installation goes
  on whatever it exits with. Leap 16.0's product enforces SELinux and makes `/` Btrfs with snapshots.
- Agama 17's keymaps are the console's names, `de-nodeadkeys`, and its key `us(dvorak)` also reads as `us-dvorak`.

### Any ISO

- A library machine's DVD drive holds a disc by its path, which the next start's worker opens without following a link
  and outside the library ([ADR-0152](0152-optical-disc-changes-while-running.md)); the person ejects or changes it.
- Virtualization.framework shows a disc as a USB disk; its firmware starts a hybrid ISO's `\EFI\BOOT\BOOTAA64.EFI`
  from the FAT volume its partition table names, which the unpacker's boot check reads as it reads a RAW disk
  ([ADR-0090](0090-linux-machines-from-arm-disk-images.md) point 8).
- A machine whose agent never answered shows the seed's `osmates-install` command, which installs the agent from the
  seed's disc on any system with systemd or OpenRC (ADR-0090). An imported Linux machine has no seed, since a new
  instance would change the person's system; it takes its agent from the OSMATES disc, whose `osmates-install` touches
  no account ([ADR-0147](0147-importing-machines-and-exporting-disks.md) point 3).
- Ubuntu's ISOs run cloud-init in their live system (Subiquity above), and NoCloud reads any volume labelled `cidata`,
  as the seed is. cloud-init's `users` locks the password of an account its user-data names even when the account
  exists, with `lock_passwd` true, which the seed sets (`cloudinit/distros/__init__.py` on cloud-init's main branch,
  2026-11-13).
- A Linux ISO opened with OSMates was refused as holding no Windows
  ([ADR-0122](0122-file-opening-selects-machine-creator.md) point 11).

## Decision

1. **One case per installation.** `LinuxInstaller` names what an ISO installs: `omarchy`, `ubuntuServer`,
   `fedoraServer`, `fedoraWorkstation`, `centOSStream` and `openSUSELeap`, each with its `program`, `omarchy`,
   `subiquity`, `anaconda` or `agama`, its title for the creation's words and its desktop. `InstallerAnswers` stays one
   case per program, and `KickstartAnswers.Product` says which of Anaconda's three it writes.
2. **Fedora Workstation.** `fedora-44-workstation-iso`, "Fedora Workstation 44 (ISO)", is Fedora's network install
   ISO, pinned by the digest of its signed CHECKSUM. Its kickstart is Fedora Server's with `url` and `repo` on Fedora's
   metalinks for `fedora-44` and `updates-released-f44`, `@^workstation-product-environment` and
   `-gnome-initial-setup`. Its `%post` also writes GDM's automatic sign-in of the account, the dconf defaults that turn
   off the lock screen, the idle delay and sleep and turn on toolkits' accessibility, masks the sleep targets, makes
   `graphical.target` the default and relabels what it wrote. It has Debian 13 Desktop's display, sound, 4 CPUs, 8 GiB
   and 64 GiB by default and at least 4 GiB and 20 GiB, as Fedora asks; 3D stays off until GNOME is checked with it.
3. **CentOS Stream.** `centos-stream-10-iso`, "CentOS Stream 10 (ISO)", is the newest boot ISO by its `latest` name,
   its digest read at each download from the checksum file beside it over HTTPS, as CentOS signs none. Its kickstart is
   Fedora Server's with `url` and `repo` on CentOS's metalinks for BaseOS and AppStream. It is headless, with Fedora
   Server's resources and at least 10 GiB of disk.
4. **openSUSE Leap.** `opensuse-leap-16.0-iso`, "openSUSE Leap 16.0 (ISO)", is the offline installer, pinned by the
   SHA-512 openSUSE signed. Its answer disc, labeled `OEMDRV`, holds `autoinst.json`, the agent, `osmates-install` and
   `osmates-setup`. `AgamaAnswers` writes the profile through JSONEncoder: product `Leap_16.0`, the host name, the
   seed's account with `!` as its hashed password, one connection with DHCP on any Ethernet device and the Mac's DNS
   servers, `/` on `/dev/vda` from 5 GiB to the whole disk with no swap, the kernel's consoles, the creation's
   language, zone and first keyboard as a console keymap (US for a layout Agama 17's keymaps lack), and a post script
   that mounts the disc and runs `osmates-setup`. The set-up gives the account the Mac user's ID, writes its keys,
   installs the agent through `osmates-install` in a chroot, writes sudo without a password, enables sshd and relabels
   for SELinux, printing ADR-0173's progress and failure lines. The first boot ends through the agent as Fedora's does.
   It is headless with 4 CPUs, 4 GiB and 32 GiB, at least 2 GiB and 16 GiB.
5. **Limits.** An installation that takes its packages from the distribution's mirrors, Fedora Workstation's and
   CentOS Stream's, has a desktop set-up's 60 minutes; the others keep 20.
6. **Not in the catalog.** Ubuntu Desktop: its installer's Install button is the only confirmation without
   `autoinstall` on the kernel's command line. Kali: its menu waits for a key and its installer is Debian's. Pop!_OS: no
   documented unattended installation. Arch Linux: no arm64 ISO. Debian stays as ADR-0173 decided. All of them install
   by hand from their ISO (point 7).
7. **Linux from an ISO.** `linux-iso`, "Linux from an ISO", takes any arm64 ISO the person chooses, a new
   `installerDisc` source. The creation stages an empty disk, the OSMATES disc and the configuration with the ISO's path
   as its drive's disc and `linux-iso` with the ISO's name as its source, and boots nothing; nothing is downloaded or
   copied. It has a 1280x800 display, 4 CPUs, 8 GiB and 64 GiB by default, and no user-data, locale, Secure Boot or
   engine choice; as a desktop's, its form offers no headless display. The person starts it, installs in the window,
   ejects the disc, and installs the agent with the command the machine shows until its agent answers. It takes its
   agent as an imported Linux machine does (ADR-0147 point 3): no seed, now or at later starts, the OSMATES disc at each
   cold start until the agent answered in the run before, and the OSMATES command, which touches no account. A clone of
   it is a plain Linux machine with a seed, as every clone is (ADR-0147 point 2). `MachineRequest.disc` carries the
   path; a request for another template with one is refused. Before Create, osmatesd reads the ISO through its
   descriptor in the unpacker's process with format `iso` and the boot check, and an ISO without an arm64 loader is
   refused with the check's reason.
8. **Opening an ISO.** An ISO opened with OSMates or dropped on it is read for Windows first. Without Windows, it is
   read as Linux from an ISO: with an arm64 loader it opens that form with the file and that reading; otherwise the first
   step says the ISO holds no Windows Setup and why a Linux machine would not start from it. The CLI's
   `vm create --image linux-iso --iso <path>` resolves the path as `vm disc insert` does and reads the ISO the same way.
   The app's form resolves the path of an ISO chosen, dropped or opened with that check too, as the library and the
   window do for a disc they insert, and shows its refusal under the file row.

## Consequences

- Six distributions install from their official ISOs without a question, Fedora Workstation as a desktop that signs in
  by itself. Fedora Workstation and CentOS Stream need the network for every package; a slow mirror takes the
  installation toward its 60 minutes.
- CentOS Stream's machines are as new as its newest ISO, which changes every few weeks; an older one in the cache is
  used offline.
- Agama goes on after a failed post script and reboots: OSMates' failure line fails the creation, and an Agama that
  never starts the installation fails at the limit ("openSUSE was not installed in time.").
- openSUSE Leap types on its first layout alone, as Agama sets one keymap.
- A distribution that keeps its installer's question for itself installs from its ISO only by hand. Linux from an ISO
  reaches its agent only once the person runs the command. Until then nothing of OSMates runs in its live system or
  changes its installed one: no account, key, host name or network setting. Its account is the one the person makes
  in the installer.
- The ISO of a machine from an ISO stays where it is: moved, the drive starts empty (ADR-0152).
- A new point release changes the catalog's URL and digest, except CentOS Stream's.

## Alternatives

- **Ubuntu Desktop through Subiquity's `meta/confirm` from cloud-init's `runcmd` in the live session:** the API between
  the installer's client and server, not a documented interface.
- **Clicking Install in the desktop installer, or typing at Kali's menu:** keys and clicks depend on the layout and
  timing, as ADR-0173 found for Debian.
- **Fedora Workstation's live ISO:** its installer reads no kickstart.
- **Mirror lists in place of metalinks:** they carry no `repomd.xml` digest, so nothing would check what a mirror
  serves.
- **Ubuntu Desktop's packages on the Server ISO, or a desktop on a cloud image:** not Ubuntu Desktop's installer, and
  user-data already installs one on a cloud image (ADR-0090).
- **CentOS Stream's DVD:** 10 GB of packages a rolling release outdates within weeks, and its dated name leaves the
  mirror with the next ISO.
- **Pinning CentOS Stream's dated ISO:** the mirror removes it when the next one comes.
- **AutoYaST for openSUSE:** Leap 16.0's installer is Agama; it reads AutoYaST profiles only in part.
- **A copy of the person's ISO in the bundle for Linux from an ISO:** the drive could not eject it, and it takes the
  ISO's size again.
- **The seed on Linux from an ISO, as on every other Linux machine:** a live system's cloud-init, as Ubuntu's, would
  apply it, and so would an installed system's that reads it: OSMates' account with the Mac's keys, sudo without a
  password and a locked password, also over an account of that name the person made, and the agent in the live
  system, whose answer there would hide the command after the installation.
- **Typing the agent's installation into the installed system:** the person's installer decides the account, the
  console and the shell.

## Amendments

- Point 4, 2026-11-22: the profile names the product `openSUSE_Leap`, as the pinned ISO's Agama lists it (its other
  is `openSUSE_Leap_Micro`); with `Leap_16.0` Agama answered 400 to the product, never started the installation and
  sat at its login prompt. The profile's one pre-script starts a unit of its own with `systemd-run`, which waits for
  `agama-autoinstall.service` to end. When its journal says it skipped the automatic installation, the unit prints
  `OSMATES-DESKTOP failed Agama did not take the profile: ...` with Agama's error from `agama-web-server`'s journal,
  and the creation fails at once with it, instead of at the 20 minutes. A profile Agama takes brings no line.
- Point 7, 2026-12-02: an ISO on another volume than the machine's was taken, and each start then left the drive
  empty, as Virtualization.framework's clone of it cannot be made there (ADR-0152 point 3), so the firmware found
  nothing to boot and the machine stopped within a second, with no reason shown. The creation now refuses such an ISO
  with that reason, and so does a disc recorded for a shut-down Virtualization.framework machine. A machine whose
  root disk has no allocated block, so was never written, starts only from its disc: without one osmatesd refuses
  the start (`nothingToStartFrom`), and the worker fails the start, keeping the record, when the disc does not open
  or cannot be cloned, as for a required disc. The form says the ISO is read where it is, shows no public keys, which
  no seed installs, and says the installer makes the account; Microsoft's download link is the Windows form's alone.
- Points 2 and 4 are amended by [ADR-0215](0215-linux-account-passwords.md) on 2026-12-02: Fedora Workstation's
  account takes the password its creation needs, through the kickstart, and is in `wheel`; GNOME locks when the person
  locks it, never when idle. openSUSE's profile gives the account the hash of an optional password, or `!` without
  one. With a password, the set-up writes `/etc/ssh/sshd_config.d/10-osmates.conf`, which keeps SSH to keys.
- Point 2 is amended on 2026-12-04: Fedora Workstation starts with 3D on. A creation with 3D failed when the finish
  script's `installed` met the serial getty's hangup of hvc0, which ADR-0173's amendment of that day closes; the race
  does not depend on 3D. Made with 3D on, it installed and signed in to GNOME on Wayland with virgl on the engine at a
  simulated 26.4 and on macOS 27, in 24 minutes there with the ISO already downloaded, and on Apple Virtualization on
  macOS 27. The installer's stop on Apple Virtualization soon after the switch to its root, seen once before, did not
  come back and has no known cause.
- Point 7 and its amendment of 2026-12-02 are amended by [ADR-0228](0228-isos-on-other-volumes.md) on 2026-12-04: on
  Apple Virtualization, an ISO on another volume than the machine is copied into the bundle at the creation, through
  the descriptor its client hands, and drive 1 holds the copy until its disc changes or is ejected; the engine reads
  the ISO where it is. The boot check reads the ISO's El Torito catalog before its MBR, so Debian's, Fedora's and
  Kali's ISOs are taken.
- Point 7 and its amendment of 2026-12-02 are amended on 2026-12-05: a Linux machine whose root disk gives its
  firmware no program to start, not only one never written, starts only from its disc.
  - The case: an Ubuntu Desktop machine from an ISO, made with 0.1.0 on Apple Virtualization, had a GPT with an ESP
    of 1 GiB that mkfs.fat had made and nothing had written to, and a root partition of 63 GiB with 5.1 GiB written.
    Its installation stopped before the boot loader, and each start booted the ISO, which went unnoticed. Once the
    ISO was deleted, each start left the drive empty, dropped its record, and the guest stopped 69 ms after the
    framework started it, shown only as stopped.
  - The check: at a cold start, osmatesd reads the disk's partition tables, each volume's boot sector, and a FAT
    volume's root, `\EFI` and the folders of `\EFI` for a file with something in it whose name ends in `.efi`, the
    removable loader or one a boot entry names. A disk without a partition table or FAT volume holds none. A disk
    in an image format, such as ASIF, one that does not read, a damaged table or volume, more than 32 folders in
    `\EFI`, or a loader only in a deeper folder starts as before. Both engines start Linux from the bundle's RAW
    `disk.img`.
  - The refusal: without a disc, `nothingToStartFrom` says the disk has no boot loader and the drive is empty, and
    names the ISO a machine installed by hand was made from. A disc that does not open, is on another volume for
    Apple Virtualization, or cannot be cloned fails the start with the same error, which names the disc and why and
    keeps its record. The worker reports it as a start failure, so a failed machine carries it too. Each offers the
    action `insertDisc`: `osmates vm disc insert <machine> <iso>` on the command line, Insert Disc… in the library
    and the window, and a request to the person in MCP.
  - The record: a disc of a machine that starts from its disk still leaves the drive empty and its record goes
    ([ADR-0152](0152-optical-disc-changes-while-running.md) point 7), as the record is the drive the guest sees.
    Only a machine that needs its disc keeps it, as only that start fails.
  - The creations: each one from an ISO with an answer disc ends once the installed system booted from its disk,
    through its agent's first answer or, for Omarchy, its console's sign-in, so none finishes without a boot loader.
    Linux from an ISO finishes with an empty disk, as point 7 decided.
- Points 2 and 6 are amended by [ADR-0234](0234-ubuntu-desktop-from-the-cloud-image.md) on 2026-12-06: Ubuntu's
  desktop ISO stays out of the catalog for the reason given, and Ubuntu's desktop comes from its cloud image with
  `ubuntu-desktop-minimal`, as `ubuntu-26.04-desktop`. Fedora Workstation's dconf defaults are the constant that
  desktop's set-up writes too.
