---
status: accepted
date: 2026-11-10
---

# ADR-0173: A Linux installer's official ISO installs from an answer disc made from the machine's seed: Ubuntu Server through autoinstall, Fedora Server through a kickstart

## Context

### Every installer

- Omarchy installs from its own ISO with a CIDATA drive, a console sign-in and OSMates' set-up
  ([ADR-0156](0156-omarchy-installs-from-its-signed-iso.md)). Other distributions ship official arm64 ISOs, and each
  installer reads its answers its own way: Ubuntu's Subiquity reads autoinstall from cloud-init's NoCloud data source,
  Fedora's Anaconda reads a kickstart from a volume labeled `OEMDRV`, and Debian's installer reads a preseed file only
  when a boot parameter or a changed ISO names one. The installer, not the distribution, decides the format: Ubuntu
  Desktop's installer takes Subiquity's autoinstall too.
- Every Linux machine's seed already holds its host name, OSMates' account with the Mac user's ID, the SSH keys, the
  network by MAC address with the Mac's DNS servers, and the locale, zone and keyboards the creation resolved
  ([ADR-0015](0015-linux-machines-from-cloud-images.md), [ADR-0082](0082-workspaces-and-shares-on-virtualization.md),
  [ADR-0165](0165-linux-creation-sets-locale-time-zone-and-keyboard.md)).
- A clone gets a new MAC address, and its seed a new instance, so a cloud image's cloud-init writes the network and
  the host name again ([ADR-0033](0033-clones-and-runs.md) points 3 and 4).
- `VZEFIBootLoader` takes a variable store and nothing else, and `VZEFIVariableStore` sets only Secure Boot's keys,
  so there is no kernel parameter for the firmware to pass. A direct kernel boot through `VZLinuxBootLoader` could
  carry one, but starts the installer without UEFI, which an arm64 installation needs for its boot loader, and needs
  the kernel and initrd taken out of the ISO on the Mac.

### Ubuntu Server

- Ubuntu publishes `ubuntu-26.04.1-live-server-arm64.iso`, 3,076,861,952 bytes, at
  `https://cdimage.ubuntu.com/ubuntu/releases/26.04/release/`. Its `SHA256SUMS` lists the 26.04 and 26.04.1 files side
  by side and gives this ISO `af78753c94b924c85c4964c670692a853f7c80299a4064e317edad95462e3168`. `SHA256SUMS.gpg`
  verified on 2026-11-10 under the Ubuntu CD Image Automatic Signing Key (2012),
  `8439 38DF 228D 22F7 B374 2BC0 D94A A3F0 EFE2 1092`.
- The ISO's `boot/grub/grub.cfg`, read from the published file on 2026-11-10, has `set timeout=30` and boots
  `linux /casper/vmlinuz $cmdline --- console=tty0` by default.
- Subiquity's documentation, as of 2026-11-10:
  - the suggested way to give autoinstall is cloud-init's NoCloud data source, a `#cloud-config` user-data whose only
    key is `autoinstall`; its quick start writes the seed with `cloud-localds`, whose volume is labeled `cidata`;
  - `identity` is required unless a `user-data` section is present, which "will be merged with the user data that the
    installer may produce";
  - `ssh` `install-server` defaults to false, and `allow-pw` to true without `authorized-keys`;
  - `shutdown` defaults to `reboot`;
  - `late-commands` run "in the installer environment with the installed system mounted at `/target`", with
    `curtin in-target --` for commands in the target, and `error-commands` "after the installation has failed";
  - `storage` takes the `direct` layout with a `match` on `path`, and `swap` `size: 0` for no swap file;
  - `keyboard` takes `layout`, `variant` and `toggle`, the `grp:` option without its prefix; `locale` defaults to
    `en_US.UTF-8`; `timezone` takes a zone; `network` takes netplan's format, used in the installation and the
    installed system;
  - "Before the Ubuntu Installer actually makes changes to the target system, a prompt is shown", which `autoinstall`
    on the kernel's command line skips.
- In Subiquity's source on its main branch, 2026-11-10:
  - each client without a TUI prints "Confirmation is required to continue.", then "Continue with autoinstall?
    (yes|no)" as a line of its own, and reads one line until it is `yes`;
  - late and error commands run through `sh -c` with `TARGET_MOUNT_POINT` set, and a failed late command fails the
    installation;
  - the installed system gets the installation's netplan and `subiquity-disable-cloudinit-networking.cfg`, which
    turns cloud-init's network configuration off;
  - the installed system's cloud-init gets the `None` data source with the installer's user-data, and its first boot
    writes `/etc/cloud/cloud-init.disabled` on every release after 22.04;
  - curtin gets `reorder_uefi: false`, so the installed system's boot entry comes first;
  - a non-interactive installation writes `/run/casper-no-prompt`, so casper asks nothing at the reboot.
- Netplan's reference, as of 2026-11-10: `match` takes `driver`, the kernel driver's name, with the networkd
  renderer, its default.
- The live server's installer layer in livecd-rootfs runs Subiquity on every `serial-getty@.service`
  (`subiquity-serial.conf`). systemd's getty generator starts one on `hvc0` where the device exists.

### Fedora Server

- Fedora publishes `Fedora-Server-dvd-aarch64-44-1.7.iso` at dl.fedoraproject.org, 3,662,544,896 bytes. Its
  `Fedora-Server-44-1.7-aarch64-CHECKSUM` gives it `ba8372682294d0d76f79427cae1273d36891b192ac9bf0f0f9de4e97a7cbe218`
  and verified on 2026-11-10 under the Fedora 44 key, `36F6 12DC F27F 7D1A 48A8 35E4 DBFC F71C 6D9F 90A6`. The DVD
  carries the Server environment's packages and every glibc language pack, and no cloud-init.
- The ISO's `EFI/BOOT/grub.cfg` waits 60 seconds, then boots its second entry, "Test this media & install Fedora 44",
  with `rd.live.check` and `inst.stage2=hd:LABEL=Fedora-S-dvd-aarch64-44` and no `console=`.
- Anaconda's `dracut/kickstart-genrules.sh` and `fetch-kickstart-disk` on its main branch, and its boot options'
  section on `inst.wait_for_disks`, as of 2026-11-10: without `inst.ks` on the kernel's command line, the initramfs
  waits up to 5 seconds for a volume labeled `OEMDRV` after the other disks and reads `/ks.cfg` from it. It also looks
  for a driver disc there, and passes over one with no `rhdd3` and no ISO at its top. If it reads the kickstart before
  the network device appears, `parse-kickstart` names the device `ksdev0` by its MAC address with `ifname=`, which
  Anaconda keeps in the installed system.
- Anaconda's generator puts the installer on the console's terminal and a root shell on `hvc0`. A root password from
  the kickstart, locked or not, counts as its administrator, so no spoke of its text interface is left to fill, and
  `text` from a kickstart skips its question about a remote display. `--non-interactive` ends the installation, with
  the `%onerror` section, where it would otherwise wait. `network` binds the installed system's profile to the
  interface's name. Anaconda binds `/dev`, `/proc`, `/sys` and `/run` into the target, and its users module installs
  every `sshkey` of a user. SELinux enforces in the installed system and only permits in the installer.
- pykickstart's F44 handler, as of 2026-11-10: a `%post` runs with the target at `ANA_INSTALL_PATH`, or at
  `/mnt/sysimage`, the path it documents, and the parser warns at a user's second `sshkey`.
- The ISO's comps names `server-product-environment`. Fedora Server's documentation gives about 1 GiB of memory and
  2.5 GiB of disk for the installed system; the rest of the memory an installation needs is Anaconda's package
  transaction's.

### Debian

- Debian publishes `debian-13.7.0-arm64-netinst.iso`, 735,358,976 bytes, at
  `https://cdimage.debian.org/debian-cd/13.7.0/arm64/iso-cd/`, SHA-256
  `6e93fa1759bd9d4b0fc11e938987de6967ee7de5297dac1be27c3a75cc17024b`. Its `SHA256SUMS.sign` verified on 2026-11-10
  under the Debian CD signing key, `DF9B 9C49 EAA9 2984 3258 9D76 DA87 E80D 6294 BE9B`.
- Its boot, read from that file: GRUB `2.12-9+deb13u2` runs `EFI/debian/grub.cfg`, which finds the ISO by
  `/.disk/id/a0bf5d39-9bcd-44b4-98bd-b304a52b54b5` and reads `boot/grub/grub.cfg`. That file sets no `timeout`, which
  GRUB's manual reads as "wait indefinitely". Its first entry, Install, boots `/install.a64/vmlinuz --- quiet` with no
  preseed parameter. `auto=true priority=critical` is only under "Advanced options ..." in "... Automated install".
- The installation guide for trixie on arm64, appendix B, as of 2026-11-10: initrd preseeding needs `preseed.cfg` in
  the initrd, which means remastering the image; file and network preseeding need `preseed/file` or `preseed/url` as
  a boot parameter; the language, country and keyboard questions come before a file or network preseed loads, and
  only boot parameters or auto mode, "selecting that boot choice", put them off. A DHCP `filename` that is a URL is
  read only once the network is up.
- The installer's code, preseed 1.125 in the ISO's `install.a64/initrd.gz`: the initrd has no `preseed.cfg`;
  `file-preseed` is installable only when `preseed/file` is set; auto mode starts only with `auto-install/enable`; no
  preseed step looks a file up by volume label. localechooser asks the language at critical priority, and it and the
  keyboard step come before the file and network preseed steps.

## Decision

1. **One path for installers.** `LinuxInstaller` names the installer, not the distribution: `omarchy`, `subiquity`,
   titled Ubuntu, and `anaconda`, titled Fedora. A distribution whose ISO runs one of them takes its case. Every
   installer's template uses ADR-0156's path: a catalog ISO pinned by its SHA-256 and kept as downloaded, a staging
   bundle with an empty root disk, the ISO and an answer disc, one boot in an install worker without a window with
   the root disk alone and both discs required, the console's report lines of ADR-0136, the installer's limit of
   20 minutes, Resume with a new answer disc, and a restarted osmatesd's adoption. `InstallerAnswers` is the answer
   disc of any installer, `OmarchyAnswers`, `AutoinstallAnswers` or `KickstartAnswers`, and its `volumeName` the
   disc's label: `cidata` for Omarchy and Ubuntu, `OEMDRV` for Fedora.
2. **Debian keeps its cloud image.** Its ISO waits at its menu and its installer reads no answers it is not told
   about at boot, so preseed gets no case and Debian 13 no installer template. Debian machines keep coming from the
   cloud image, which takes the same account, keys, locale, zone and keyboards (ADR-0015, ADR-0165).
3. **The catalog.** An installer ISO's id is the distribution, its release, its edition and `-iso`, and its digest is
   the one the distribution's signed checksum file lists. Both templates are headless as their cloud images are, with
   4 CPUs, 4 GiB and 32 GiB by default and at least 2 GiB of memory and 8 GiB of disk. They take the creation's
   locale, zone and keyboards, and no user-data, password, Secure Boot setting, 3D or sound.
   - `ubuntu-26.04-server-iso`, "Ubuntu Server 26.04 LTS (ISO)", is Ubuntu's ISO above. Its minimums cover Ubuntu's
     1.5 GB and 5 GB for an ISO installation, and the installed system takes 6 GiB.
   - `fedora-44-server-iso`, "Fedora Server 44 (ISO)", is Fedora's DVD, not the netinst, so the installation needs no
     network. Its minimum memory leaves room for Anaconda's package transaction. The creator offers every language,
     unlike Fedora Cloud's English.
4. **Ubuntu's answers come from the seed.** The answer disc holds `user-data`, `meta-data` with the seed's instance,
   the agent, `osmates-install` and `osmates-setup`. `user-data` is a `#cloud-config` whose only key is
   `autoinstall`:
   - `locale`, `keyboard` and `timezone` from the creation's values (ADR-0165), the keyboards as `layout`, `variant`
     and `toggle` `alt_shift_toggle` for more than one;
   - `network`, the seed's netplan with DHCP, `dhcp-identifier: mac` and the Mac's DNS servers, matched by the
     `virtio_net` driver, not the seed's MAC address: the installed system keeps that netplan and nothing writes it
     again, so a clone's new MAC address matches it too;
   - `storage`, the `direct` layout on `/dev/vda` and no swap file, as a cloud image has none;
   - `ssh`, OpenSSH installed and passwords refused;
   - `user-data` for the installed system's first boot: the host name, the seed's account, with its ID, keys, sudo
     without a password and a locked password, and the per-instance script that sends the kernel's messages to the
     console (ADR-0073);
   - `late-commands`, the mount of the answer disc and `osmates-setup`, and `error-commands`, one failure line.

   There is no `identity` section, so no password or hash is written: a Linux machine takes no password, as before.
5. **Fedora's answers come from the seed.** The answer disc holds `ks.cfg`, the agent, `osmates-install` and
   `osmates-setup`. `KickstartAnswers` writes `ks.cfg`:
   - `text --non-interactive`;
   - `lang`, `keyboard --xlayouts` in Anaconda's `layout (variant)` form with `--switch=grp:alt_shift_toggle` for
     more than one, and `timezone <zone> --utc`, or Anaconda's en_US.UTF-8, US and UTC without them;
   - `network` on the seed's MAC address with DHCP, the Mac's DNS servers and the host name, which Anaconda binds to
     the interface's name, so a clone keeps it;
   - `ignoredisk --only-use=vda`, `zerombr`, `clearpart --all --initlabel`, `reqpart` and an ext4 root that grows
     over the rest, with no swap partition;
   - `bootloader --append="console=hvc0 console=tty0"`, in place of the console script of ADR-0073;
   - `rootpw --lock`; `user` with the seed's name, ID, bash and `--lock`, and one `sshkey` for each line of its keys;
   - `services --enabled=sshd`, `firstboot --disable` and `reboot`;
   - `%packages` with `@^server-product-environment`, a `%post --nochroot --erroronfail` that mounts the disc and runs
     `osmates-setup`, and `%onerror` with point 7's failure line.

   No command names a source, so Anaconda installs from the DVD it booted. Every value is a single-quoted word, and a
   control character in one becomes a space, so no value changes the file's structure. No password or hash is
   written.
6. **The console's answer.** `VirtualMachineSpec.consoleInput` carries ADR-0156's sign-in or an answer: a prompt the
   guest prints as a whole line, ended or waiting, and the word the worker types once. A carriage return or a line feed
   ends a line, and escape sequences go, as for the sign-in. Ubuntu's answer is `yes` to "Continue with autoinstall?
   (yes|no)" on `hvc0`. Anaconda asks nothing, so Fedora's spec has no `consoleInput`, and the worker types nothing
   into the root shell on `hvc0`.
7. **The set-up.** `osmates-setup` copies the agent and `osmates-install` into the target, runs the script there,
   which installs the agent and enables its units without starting them, and checks the agent is in place. It prints
   `progress 80` and `progress 90`, and `failed <step>: exit <code>` on a failure, which marks it so the error command
   stays quiet; any other failure prints `failed the installer stopped with an error`.
   - Ubuntu's runs in the live system with the target at `TARGET_MOUNT_POINT`, and runs the script with
     `curtin in-target`.
   - Fedora's runs in the installer's system with the target at `ANA_INSTALL_PATH`, or at `/mnt/sysimage`, and runs
     the script with `chroot`. It then writes `/etc/sudoers.d/90-osmates` for sudo without a password and runs
     `restorecon -F` on the agent, its two units and that file. Its steps add `failed sudo` and `failed selinux`.
8. **The first boot ends through the agent.** The installer reboots, Ubuntu's by its default and Fedora's by
   `reboot`, and the firmware starts the installed system, where the agent starts. The live system has no agent, so
   osmatesd takes the first `agentConnected` of the install worker as the installed system's. It shows Finishing and
   runs, through the agent, `LinuxInstaller.finishScript`, which prints `progress 100` and `installed` and powers the
   guest off:
   - Ubuntu's, once `cloud-init status --wait` gives 0 or 2, after its cloud-init made the account and host name;
     otherwise it prints `failed cloud-init: exit <code>`;
   - Fedora's, once `systemctl is-system-running --wait` gives `running` or `degraded`; otherwise it prints
     `failed boot: <state>`.

   A run that fails is tried again every 5 seconds while the guest runs. An osmatesd that adopts the worker asks its
   agent's status, since an agent that answered before is not announced again.
9. **Completion.** The creation shows Installing Ubuntu or Installing Fedora without a fraction, then Finishing. It
   ends at the guest's own stop after `installed`, and fails with the guest's words at a failure line, at a stop
   before `installed` ("Ubuntu stopped before its installation finished"), or at the limit ("Ubuntu was not
   installed in time."), with Fedora's name for Fedora.
10. **The installed system.** Ubuntu's cloud-init is off after the first boot, and Fedora's system has no cloud-init,
    so neither reads the machine's seed again; the agent updates itself. A clone sets its host name through its agent
    (ADR-0156 point 10), and keeps its network: Ubuntu's netplan matches the driver and Fedora's profile the
    interface's name. `vm info` shows the locale the guest's localed reports.

## Consequences

- `osmates vm create <name> --image ubuntu-26.04-server-iso` or `fedora-44-server-iso`, `vm_create` and the creator's
  Linux list make a machine that the distribution's own installer installed, without a question to the person.
- OSMates answers Ubuntu's one confirmation on the console. A later Subiquity that words it otherwise leaves the
  installation waiting until the limit fails it, and so does a kickstart Anaconda did not read ("Fedora was not
  installed in time.").
- GRUB waits its 30 seconds before Ubuntu's installer starts. Fedora's waits 60 seconds, then the media check reads the
  whole ISO before Anaconda starts.
- With a network, Ubuntu's installer takes security updates from Ubuntu's mirror, its default; without one, it
  installs from the ISO. Fedora's installs from the DVD either way, and the system has the DVD's packages without
  updates until `dnf upgrade`.
- Ubuntu's installed system has no swap file, an ext4 root on the whole disk and OpenSSH. Fedora's has an EFI system
  partition, an ext4 root on the rest and OpenSSH, and Fedora Server's firewalld, Cockpit and zram swap as Fedora ships
  them. Neither has a Secure Boot setting.
- Ubuntu's netplan gives DHCP to every virtio network device; a machine has one.
- If Anaconda's initramfs reads the kickstart before the network device appears, the installed system's profile is
  bound to `ksdev0` by its MAC address, and a clone's other MAC address no longer matches it.
- A new point release changes the URL and the digest in the catalog.
- The installer's and OSMates' lines share `hvc0`; OSMates reads only whole lines with its prefix.
- Debian from its ISO waits until Debian's ISO boots an automated entry by itself or its installer reads answers from
  a drive it is not told about.

## Alternatives

- **The installer's parameters on the kernel's command line** by changing the ISO's `grub.cfg` or rebuilding the ISO:
  the ISO would no longer be the one its distribution signed. This is `autoinstall` for Ubuntu, `inst.ks=` for Fedora
  and `preseed/file` or auto mode for Debian.
- **Typing at GRUB's menu to edit the boot entry, or into Debian's installer's dialogs:** keys into a boot menu or a
  dialog depend on its timing and layout.
- **A direct kernel boot with the parameters:** no UEFI for the installer, and the kernel and initrd taken out of the
  ISO on the Mac.
- **A remastered Debian ISO or initrd:** Debian did not sign it.
- **A second drive with Debian's `/.disk/id` file and OSMates' own `grub.cfg`:** GRUB's `search` could take it for the
  ISO.
- **`autoinstall.yaml` at the medium's root:** it needs a changed ISO; on another drive it is not read.
- **An `identity` section:** it needs a password hash and sets no user ID; the seed's account is the one every Linux
  machine of OSMates has.
- **Ubuntu's network matched by the seed's MAC address, as on a cloud image:** a clone's new MAC address would match no
  device, with no cloud-init to write the netplan again, and the clone would have no network.
- **`shutdown: poweroff` and the creation's end at that stop:** the installed system's first boot would run at the
  person's first start, and nothing would show that its agent answers.
- **cloud-init's `power_state` after the first boot:** it may turn the guest off before the agent's first answer
  reaches osmatesd.
- **osmatesd's own stop once the agent answers:** it could cut cloud-init's last stage, such as a package it installs.
- **Fedora's netinst ISO:** it needs the network for every package.
- **`autopart`:** it takes Fedora Server's LVM layout, whose root logical volume has 15 GiB at most and leaves the rest
  of the disk unused.
- **cloud-init in Fedora's installed system:** the DVD does not carry it.

## Amendments

- Points 1, 3 and 9 are amended by [ADR-0204](0204-more-linux-isos-and-installs-by-hand.md) (2026-11-13):
  `LinuxInstaller` names what an ISO installs, `ubuntuServer` and `fedoraServer` among them, each with its program
  and its title; `KickstartAnswers` takes a product, and Fedora Workstation and CentOS Stream install from their
  network install ISOs with a 60-minute limit; openSUSE Leap installs through Agama. Point 2: Kali, Ubuntu Desktop,
  Pop!_OS and Arch Linux are not in the catalog either, and every one of them installs by hand.
- Points 3 to 5 are amended by [ADR-0215](0215-linux-account-passwords.md) on 2026-12-02: both templates take an
  optional password, which SSH refuses. Ubuntu's `user-data` gives the account its hash, `lock_passwd: false` and
  `sudo`, without `identity`, and `allow-pw` stays false. The kickstart's `user` takes `--groups=wheel --iscrypted
  --password=<hash>` in place of `--lock`, and Fedora's set-up writes `/etc/ssh/sshd_config.d/10-osmates.conf`, which
  keeps SSH to keys.
- Points 1, 4 and 5 are amended by [ADR-0223](0223-linux-desktops-on-the-engine.md) on 2026-12-04: Fedora Workstation
  installs on the machine's engine, the OSMates engine by default; the answers take the root disk's name and the
  kernel's console from that engine, and console input runs on either engine. Server ISOs keep Apple Virtualization.
- The finish scripts of Kickstart, Agama and Autoinstall are amended on 2026-12-04: each console line goes again, a
  second apart and ten times at most, until hvc0 takes it. `serial-getty@hvc0` is `Type=idle`, ordered after
  `plymouth-quit-wait.service`, with `TTYReset` and `TTYVHangup`: systemd hangs hvc0 up as the boot's last jobs end,
  which is when `systemctl is-system-running --wait` returns. Fedora Workstation's agent answers about 14 s before
  that, with 3D on or off, so the finish script writes `installed` as hvc0 is hung up, and a write on a descriptor
  opened before the hangup fails with EIO. The creation then lost the line and failed as "stopped before its
  installation finished". Measured on its guest, 100 lines a second through 30 restarts of the getty: one line written
  once lost 1 of about 780 to EIO in each of two runs; the same lines through `say` lost none, one of them taken at its
  second try.
- Amended by [ADR-0235](0235-machine-names-and-host-names.md) on 2026-12-05: the installers' answers carry the machine's host name.
