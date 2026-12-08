---
status: accepted
date: 2026-12-06
---

# ADR-0234: Ubuntu 26.04 LTS Desktop is Ubuntu's cloud image with Ubuntu Desktop's default selection, set up in the creation as Debian's desktop is

## Context

- The first run offers a person who wants a desktop an Ubuntu desktop first, as the one most people know, once the
  catalog has one ([ADR-0236](0236-welcome-window-asks-the-goal.md) point 6). The catalog had none: Debian 13 Desktop
  is Xfce on Debian's cloud image
  ([ADR-0136](0136-debian-desktop-creation-with-xfce.md) point 2), and Ubuntu's desktop ISO stayed out of it because
  its installer confirms only with `autoinstall` on the kernel's command line or its Install button
  ([ADR-0204](0204-more-linux-isos-and-installs-by-hand.md) point 6). GNOME on Ubuntu 26.04 was a test row made through
  user-data (ADR-0136 point 15).
- Ubuntu's arm64 cloud image of 26.04, `ubuntu-26.04` in the catalog, was 928,380,928 bytes on 2026-12-05 (build of
  2026-12-04), 2.37 GiB allocated once unpacked; the catalog's figure was 650 MiB. Its manifest has cloud-init 26.2,
  the `linux-virtual` 7.0 kernel, dracut, netplan with cloud-init's configuration for systemd-networkd, snapd with no
  snap seeded, `unattended-upgrades`, `needrestart` and `cloud-initramfs-dyn-netconf`, and no NetworkManager.
- `cloud-initramfs-dyn-netconf` puts dracut's network modules in the initramfs, whose hook leaves
  `/run/systemd/network/zzzz-dracut-default.network`, DHCP on every link, for the system's systemd-networkd. The image
  enables systemd-networkd, its socket and its wait-online service. On a server netplan's own
  `10-netplan-primary.network` matches the link first.
- Ubuntu's archive for 26.04 (`resolute`, ports.ubuntu.com, read on 2026-12-05):
  - `ubuntu-desktop-minimal` 1.570.4 is the metapackage of Ubuntu Desktop's default selection; `ubuntu-desktop` is the
    extended one. It depends on `gdm3`, `gnome-shell`, `ubuntu-session`, `ubuntu-settings`, `pipewire-pulse`,
    `wireplumber`, `zenity` and `at-spi2-core` among others, and recommends `firefox`, `snapd`, `network-manager`,
    `gnome-initial-setup`, `kdump-tools` and Ubuntu's crash and update tools.
  - `firefox` is a package whose preinst installs Firefox's snap from the Snap Store, as Ubuntu ships Firefox.
  - `gdm3` 50.3 reads `/etc/gdm3/custom.conf`, one of its dpkg conffiles; dpkg's `--force-confold` keeps a conffile
    already on the disk. `gdm3` depends on `dconf-cli`.
  - `ubuntu-session` gives the `ubuntu` session on Wayland alone; there is no X11 session.
  - `ubuntu-settings` ships `/usr/lib/netplan/00-network-manager-all.yaml`, which makes NetworkManager netplan's
    renderer. Netplan gives NetworkManager cloud-init's `dhcp4: true` as `ipv4.method=auto` and `ipv6.method=ignore`.
  - `gnome-initial-setup` starts GNOME's first-login set-up for a new account.
  - `virtio-gpu`, `virtio_snd`, `virtio_input` and `usbhid` are in `linux-modules`, which the cloud image has, not in
    `linux-modules-extra`.
- GNOME's documented way to give every account defaults is a dconf system database under the `user` profile, which
  Ubuntu doesn't ship and Fedora Workstation's set-up writes already (ADR-0204 point 2).
- Measured on a Mac mini with M4 Pro and 24 GiB on macOS 27.0.1, on 2026-12-06, with the image cached, on a line that
  fetched Ubuntu's archive at 1.8 MB/s:
  - The set-up's APT run installed 873 packages and upgraded 18, 611,882,730 bytes in 5 minutes 33 seconds.
  - Firefox's preinst installed seven snaps, `snapd`, `core26`, `bare`, `mesa-2604`, `gtk-common-themes`,
    `gnome-core26` and `firefox`, 1,123,799,040 bytes, about 9 minutes of dpkg's half with their download.
  - The set-up boot took 21 minutes 23 seconds from its start to its `installed` line, and the creation 21 minutes 37
    seconds. The bundle peaked 4.04 GiB above the unpacked image, and the machine took 5.8 GiB on the Mac once made.
  - Its first start reached the agent in 10 seconds and GDM's sign-in in about 20: GNOME 50.1 on Wayland, the
    `ubuntu` session, no first-login window, `[drm] features: +virgl`, and `eglinfo` naming `virgl` over ANGLE's Metal
    renderer. Keys opened a terminal and typed in it, a click answered a `zenity` question, and `vm resize` to 1600 x
    900 and back showed each size within a second, with the machine's window following.
  - NetworkManager and systemd-networkd both managed the link, through netplan's profile and dracut's default, and
    the second dropped the link's IPv6 address when NetworkManager turned IPv6 off. With systemd-networkd disabled,
    NetworkManager alone had the link, IPv4 and the name servers.
  - Software Updater named 23 updates at the first sign-in, those newer than the image's packages that the set-up's
    APT run did not need.
  - Debian 13 Desktop's set-up boot, from the same build, took 8 minutes 57 seconds, its 332 MB of packages fetched at
    945 kB/s, and the desktop signed in at its first start.

## Decision

1. **Template.** The catalog gains `ubuntu-26.04-desktop`, "Ubuntu 26.04 LTS Desktop": the `ubuntu-26.04` cloud image,
   the same cache entry, with GNOME on Wayland under GDM installed in the creation, as ADR-0136 installs Xfce. It runs
   on the OSMates engine with 3D and sound by default ([ADR-0223](0223-linux-desktops-on-the-engine.md)); Apple
   Virtualization stays a choice. Defaults 4 CPUs, 8 GiB and 64 GiB, as Fedora Workstation's; at least 4 GiB and 25
   GiB, as Ubuntu Desktop asks; a 1280 x 800 display at scale 1; `installedSize` 6 GiB, the measured 4.04 GiB with room
   as Debian's has. It is the first desktop in the catalog, so New Machine lists it first and the creator suggests the
   name `ubuntu`. `GuestImage.defaultID` stays `debian-13`. The `ubuntu-26.04` image's download figure becomes the
   measured 885 MiB.
2. **The desktop.** `LinuxDesktop` names its desktop by `Kind`, `xfce` or `gnome`, which picks its sign-in files and
   its steps after the packages. `LinuxDesktop.gnome` installs `ubuntu-desktop-minimal` and `wl-clipboard`, for the
   guest agent's clipboard on Wayland, with Ubuntu's recommends. The APT pin keeps out `gnome-initial-setup`, which
   would ask for what the seed set.
3. **Seed.** OSMates' part of the seed writes the pin, `/etc/gdm3/custom.conf` with `AutomaticLoginEnable=true` and
   `AutomaticLogin` set to the account, `/etc/dconf/profile/user` (`user-db:user`, `system-db:local`),
   `/etc/dconf/db/local.d/00-osmates` and OSMates' GNOME Shell extension, `window-places@osmates.com`, in
   `/usr/share/gnome-shell/extensions`, then the session script, the set-up script and its unit as ADR-0136 point 4
   has them. The dconf defaults are Fedora Workstation's: no lock when idle, an idle delay of 0, no sleep on power, and
   toolkits' accessibility on. Fedora's kickstart takes them from the same constant. The extension tells the guest
   agent where windows are, for its controls' boxes ([ADR-0146](0146-linux-accessibility-through-user-session-helper.md)
   point 8); it names GNOME 50, and the session script enables it at each login with `gnome-extensions enable`.
4. **Set-up.** ADR-0136 point 5, the same script: the apt-daily hold, `apt-get update` and `install` with three tries,
   `--force-confold`, so `gdm3` keeps the seed's `custom.conf`, the console's progress, failure and `installed` lines,
   the masked sleep targets, `graphical.target`, `apt-get clean`, `fstrim`, the marker and the power-off. After the
   packages it runs `dconf update` where Xfce's copies the panel's defaults, then disables systemd-networkd, its socket
   and its wait-online service, each failure named `settings` or `network`. Firefox's snaps download inside dpkg's
   half of the progress.
5. **Figures.** `LinuxDesktop.packagesDownload` is what the set-up downloaded when measured, snaps included, and the
   new `setUpTime` is the measured set-up boot, from its start to its `installed` line, downloads included. Both
   desktops carry them, so a download's size and a set-up's time come from the catalog: Ubuntu's are 1,735,681,770
   bytes and 21 minutes 23 seconds, Debian's 331,225,732 bytes and 8 minutes 57 seconds, each as measured above.
6. **Signed in by itself.** GDM signs the account in at every start, into the `ubuntu` session on Wayland. GNOME locks
   only on Super+L or the system menu, never when idle, and never sleeps; GDM's greeter and the lock screen take the
   password ([ADR-0215](0215-linux-account-passwords.md)). The account is in `sudo`.
7. **Network.** From the start after the set-up, NetworkManager alone has the network, as on Ubuntu Desktop, through
   `ubuntu-settings`' netplan renderer and cloud-init's configuration: DHCPv4 on the link with the machine's MAC
   address and the Mac's name servers, so GNOME shows the connection. The set-up boot stays on systemd-networkd.
8. **Surfaces.** New Machine's Linux list, `vm images`, `vm create --image ubuntu-26.04-desktop`, `vm_create`'s
   description, the agents' toolbox, `--3d`'s and `--mute`'s help and the refusal of sound on a machine without it
   name it, or the catalog's desktops. In `vm images --json` a template's `desktop` has `id` `xfce` or `gnome` and
   `setUpTime` in milliseconds beside `packagesDownload`.
9. **Tests.** Unit tests cover the template, the seed's files and their order, the pin, GDM's file, the dconf
   defaults, the extension's metadata and calls, the set-up script's steps after the packages and shell syntax of both
   desktops' scripts. The GNOME row of `IntegrationTests.LinuxDesktop` creates the catalog's template instead of its
   user-data fixture, which goes, and checks GDM's sign-in, no first-login set-up, the dconf values, the masked sleep,
   virgl, NetworkManager and Firefox's boxes against the screen's text.

## Consequences

- The welcome's first machine for a desktop is Ubuntu's own, as `FirstMachineOffer` puts it first: GNOME, its dock,
  Firefox, Ubuntu's fonts and themes, App Center's absence aside, since it comes from a snap the archive's metapackage
  does not name. Its download is the template's image and `packagesDownload`, about 2.7 GB.
- A creation downloads the image once, 928 MB, and the packages and snaps each time, 1.74 GB, from ports.ubuntu.com
  and the Snap Store: 2.66 GB for the first machine. The set-up's time follows the line: about 21 minutes at 1.8 MB/s,
  where Debian's desktop needs about 9 at half that. `FirstMachineOffer` still calls every desktop from a cloud image
  ready in a few minutes; `setUpTime` is there for the welcome's words. A second desktop is fastest as a clone.
  Without either server, the creation fails at `apt-get update` or at Firefox's preinst, with the guest's words, after
  three tries.
- Ubuntu's Software Updater, unattended security updates, snap refreshes and crash reports run as Ubuntu ships them,
  so updates newer than the image show at the first sign-in.
- The machine has IPv4 alone, as cloud-init's configuration asks DHCPv4 alone; IPv6 on the link is a change to the
  seed for every Linux machine.
- Firefox's controls, and those of other apps outside GTK 4, have screen positions through OSMates' extension; GNOME's
  own GTK 4 apps have none (ADR-0146 point 8). The extension shows in GNOME's Extensions app and comes back at the next
  login when the person turns it off. A GNOME machine made before it has no positions. GNOME resizes through
  Mutter's `DisplayConfig` ([ADR-0226](0226-displays-extend-one-desktop.md)). On the OSMates engine GNOME lists the
  firmware's screen as one more display, as on Fedora Workstation, which the guide names as a known issue.
- After the automatic sign-in, GNOME's login keyring stays locked until the password unlocks it, as on Fedora
  Workstation.
- Usage statistics count the machine as `other`, as every desktop.

## Alternatives

- **Ubuntu's desktop ISO.** 4.15 GB, and its installer confirms only with `autoinstall` on the kernel's command line or
  its Install button (ADR-0204 point 6). A changed `grub.cfg` alters media Ubuntu signs, and `meta/confirm` from the
  live session is the installer's private API.
- **Ubuntu Server's ISO with the desktop's packages.** 3.08 GB and the same packages after it, for no part of the
  desktop's installer.
- **`ubuntu-desktop`, the extended selection.** LibreOffice, Thunderbird and more that a first desktop does not need.
- **Firefox from Mozilla's APT repository, or no snapd.** A third-party archive, or a desktop without a browser.
- **systemd-networkd for the desktop's network.** netplan's renderer set back to networkd leaves NetworkManager's
  devices unmanaged, so GNOME and the programs that ask NetworkManager see no network.
- **Removing `cloud-initramfs-dyn-netconf`.** The default network goes with it, but so does a package of the cloud
  image, and its initramfs changes; disabling three units leaves the image's packages as they are.
- **GNOME's defaults as a GSettings override.** Ubuntu's own way for its defaults, but compiled only when a package
  triggers it, and Fedora Workstation already sets them through dconf.
- **cloud-init's `packages` module**, as the fixture did: no progress, no pin, and a run after the person's `runcmd` and
  any reboot it asks for (ADR-0136 Alternatives).
