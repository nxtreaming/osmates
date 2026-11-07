# Linux machines

Pick Debian, Ubuntu or Fedora. OSMates fetches the image, checks it and adds your account. You can also bring your own arm64 disk image, as a file or an https URL. Linux machines run on Apple's Virtualization.framework.

## Create one

```sh
osmates vm images
osmates vm create dev --image debian-13 --memory 4G --disk 32G --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start dev --wait agent
```

The images are Debian 13, Ubuntu 26.04 LTS and Fedora 44. Debian 13 is the default.

- The first machine from an image downloads it, and checks it against the vendor's checksums.
- cloud-init adds an account named after you, with sudo and the SSH keys you pass. `--user` picks another name.
- `--wait agent` returns once the guest agent answers. It prints the guest's addresses, and whether it reaches the internet, resolves names and has its clock set.

## Create a desktop machine

`debian-13-desktop` is Debian 13 with the Xfce desktop on X11, Firefox ESR and a terminal. It's made for agents that work through the screen, and for you:

```sh
osmates vm create desk --image debian-13-desktop
osmates vm start desk
```

- Its creation downloads Debian's image, then boots the machine once to install the desktop: a few minutes, and about 331 MB of packages from Debian's mirror. The creator shows Installing the desktop with how far it is. Without a network the creation fails, with the guest's words.
- It always has a display, which a desktop needs, and is never Headless. It starts at 1280 x 800; `--display` picks another size.
- It signs in by itself at every start. The account has no password, as on every library Linux machine, and SSH keys work as usual.
- It never locks and never sleeps. Lock Screen and Ctrl+Alt+L do nothing, the screen doesn't blank, and Suspend is greyed in the Log Out dialog. The power button, and `vm stop`, shut it down.
- Log Out and Switch User leave it at the login screen, which the account can't pass. `osmates vm info` then says the login screen shows. Stop and start the machine, or run `osmates vm exec desk -- systemctl restart lightdm`, and it signs in again.
- `osmates vm exec desk --desktop -- firefox-esr` runs a program on the desktop, as the signed-in user, with the session's display. A program that hands its window to one already open, such as a second Firefox, exits at once.
- `osmates vm resize desk 1600x900`, and resizing its window, change the desktop's mode. Widths go in steps of 8.
- A second desktop is fastest as a clone: `osmates vm clone desk desk-2` takes seconds and installs nothing.
- Agents read and use its controls with `screen_elements` and `element_action`, and you with `osmates vm elements desk` and `osmates vm act`. GTK apps are always there; Qt apps and Firefox appear while the desktop has its accessibility bus on, which the image turns on at each sign-in. Thunar lists its files in View > Detailed List, and Settings Manager lists no items of its icon views ([known issue](known-issues.md#xfce-settings-managers-icons-and-thunars-icon-view-arent-listed)). Only Firefox's controls take `scroll_into_view`.
- A desktop on Wayland, such as GNOME or KDE Plasma from your user-data, and GTK 4 apps give no positions, so their controls have no boxes ([known issue](known-issues.md#controls-on-a-linux-wayland-desktop-or-in-gtk-4-apps-have-no-position)). GTK 4's check boxes take no action by ref ([known issue](known-issues.md#check-boxes-in-gtk-4-apps-cant-be-toggled-by-ref)).

Your user-data runs before the desktop is installed. To undo what the image sets, as root in the guest: `rm /etc/apt/preferences.d/osmates-desktop` lets a screen locker install, and `systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target` brings sleep back.

## Make one from any disk image

`--image` also takes the path of an arm64 disk image, or its https URL:

```sh
osmates vm create web --image https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2 \
    --checksum https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2.sha256
osmates vm create box --image ~/Downloads/alpine.qcow2
```

- A URL needs `--checksum`: `sha256:<hex>`, `sha512:<hex>`, a bare digest, or the URL of the vendor's checksum file. Without one, OSMates downloads nothing. When it finds a checksum file beside the image, the error names it.
- A file is read where it is. A second machine from the same file or URL starts from the image OSMates already unpacked.
- OSMates reads qcow2, RAW, RAW or tar in xz, and ASIF. It goes by what's in the file, not its name.
- A qcow2 image with zstd, a backing file or an external data file needs `qemu-img convert` first. OSMates' error gives the command.
- It refuses an image a new machine's firmware can't start, such as an x86_64 one, and says why.
- The machine's disk is at least the image's size.
- Some images can't run on a Mac at all. [What isn't there yet](not-yet.md#apple-sets-these-limits) says which.

[The app](app.md#create-a-machine) makes these machines from a file you choose or drop. A URL with its checksum is the command line's, and `vm_create`'s for agents.

## Move Linux from another app

Bring an arm64 Linux machine over from another Mac app, with its system, accounts, host keys and files. OSMates reads VMDK disks with a VMX file, `.hdd` folders, bundles with a `config.plist` and qcow2, RAW or ASIF disks, and a RAW, qcow2 or VMDK disk file alone. It converts the disks' current state and never changes the original.

```sh
osmates vm import --check ~/Machines/Debian
osmates vm import ~/Machines/Debian --user alex
osmates vm start debian --wait agent
```

- The disk must start from `\EFI\BOOT\BOOTAA64.EFI`: OSMates' firmware starts with new settings and doesn't see the old app's boot entries. Debian 13, Ubuntu and Fedora's installers write that loader. A Debian 12 or older, or a hand-made install, may not: in the machine, in its app, run `sudo grub-install --force-extra-removable` once, then import it again. OSMates refuses such a disk and says so.
- A disk on SATA, SCSI or IDE in its app is on virtio here. An initramfs built only for its own hardware may not find it, as Fedora's dracut builds it: run `sudo dracut -f --regenerate-all --no-hostonly` in the old app first. NVMe stays NVMe.
- The machine keeps the MAC address its settings give, unless a machine of yours has it; `--new-identity` gives it a new one. A network set up for an old interface name or MAC stays down until you change it in the guest.
- It gets no cloud-init seed: its host keys, accounts and network settings stay as they were. `--user` names its account; without it, the account is the first one that signs in to its desktop.
- Its other disks come along as disk 2 and on, unless `--without-other-disks`.

Its agent comes from the OSMATES disc, which the machine gets at each start until its agent answers. Install it in the old app first, so it answers at the first start here: save the disc with `osmates vm import --preparation-disc ~/Desktop/OSMates.iso`, attach it to the machine in its app, and run as root:

```sh
d=$(findfs LABEL=OSMATES) && mount -o ro "$d" /mnt && sh /mnt/osmates-install; umount /mnt
```

The same command works here once the machine runs; `osmates vm info` and the library give it. `osmates-install` installs the agent and its systemd unit or OpenRC script and touches no account. An x86_64 disk, or a machine its app starts from a kernel file, is refused. A machine with snapshot layers beside its disk comes in once its app merged them.

To set a Linux disk up anew instead, with cloud-init, OSMates' account and a new instance, make it [from the disk image](#make-one-from-any-disk-image): `osmates vm create <name> --image <file>`, or Use as Disk Image… in the import form.

## Export a disk

`osmates vm export` writes a shut-down machine's disk into a file, as RAW or qcow2, which other apps and QEMU read:

```sh
osmates vm export debian ~/Desktop/debian.qcow2 --format qcow2
osmates vm export debian ~/Desktop/data.img --disk 2
```

- The file is new; `--replace` writes over one that exists. OSMates never writes into its own library.
- It reads a clone of the disk, so the machine can start again right away. A cancelled or failed export leaves no file it made; a file it was replacing is left empty.
- RAW takes only what the disk holds on a volume that keeps holes, such as APFS; on exFAT it takes the disk's whole size. A FAT32 volume doesn't take a file over 4 GB.
- Bring it back with `osmates vm import <file>`, with a new MAC address, or with `osmates vm create <name> --image <file>`, as a new instance.

The app has no Export Disk…; the command does it.

## Add your own user-data

`--user-data` hands cloud-init your own user-data, on any Linux machine:

```sh
osmates vm create api --user-data setup.yaml
```

The app doesn't take user-data in the first beta: use this command, or `vm_create`'s `user_data` from an agent.

- cloud-init applies it at the first boot, with OSMates' account and the guest agent. Where both set a value, such as the host name, yours wins.
- On Fedora, and other images whose cloud-init prefers the fully qualified name, `hostname` alone keeps the machine's name. Add `fqdn`, or `prefer_fqdn_over_hostname: false`.
- It takes up to 1 MiB of anything cloud-init reads: cloud-config, a script, a MIME document and the rest, gzipped too. OSMates refuses a file cloud-init would ignore.
- A clone doesn't run it again.
- User-data that writes `users` as a string or a map leaves the machine without OSMates' account.
- User-data that turns off cloud-init's users or per-boot scripts leaves the machine without OSMates' account or the guest agent.

## Install the guest agent by hand

An image without cloud-init still boots, and you use it through its screen. Give it one with `--display`. Its first boot may ask questions before the login prompt, as Debian 13 nocloud's does: Return skips each, but give root a password when it asks for one, or root is locked and you can't log in.

The guest agent never answers there. Once the machine has run three minutes without it, or `osmates vm start --wait agent` gave up, `osmates vm info` gives a command. Run it as root in the guest, and it installs the guest agent from the machine's seed. The library shows the same command, with Copy.

The guest agent runs under systemd or OpenRC. Without it, OSMates can't run programs, copy files, share folders or forward ports, and `osmates ssh` can't find the guest.

## Run programs and copy files

The guest agent answers over vsock, so the guest needs no network or SSH key for it. Programs run as root unless you name an account:

```sh
osmates vm exec dev -- uname -a
osmates vm exec dev --user "$USER" -- sh -c 'echo $HOME'
osmates vm copy notes.txt dev:/tmp/
osmates vm copy dev:/tmp/notes.txt .
```

[Files, the clipboard and shared folders](files.md) has more.

## Use a disc

A disc is a read-only USB disk in the guest, with the image's file system:

```sh
osmates vm disc insert dev ~/Downloads/tools.iso
osmates vm exec dev -- lsblk -f
osmates vm exec dev -- mount -o ro /dev/sda /mnt
```

Unmount it before you eject it in OSMates: Eject unplugs the disk at once. Ejecting it in the guest doesn't reach OSMates, which shows the disc until you eject it there too. After a resume or a snapshot revert the disc comes back as a new disk, which you mount again.

- A machine without a display that started without a disc takes one only while it's shut down. Shut it down, insert the disc, and start it.
- The disc has to be on your Mac's own disk. Move an image on an external volume to your Mac first.

## Run x86_64 programs with Rosetta

A Linux machine runs Linux programs built for Intel processors through Rosetta once you turn it on. It's off for every new machine. Shut the machine down, then turn on Run x86_64 Programs with Rosetta in the Hardware pane of its Settings window, or run:

```sh
osmates vm set dev --rosetta
```

From its next start, `osmates vm info dev` says whether the guest set it up. Statically linked programs run as they are. Programs that load libraries need their x86_64 libraries in the guest, which OSMates doesn't install. A container brings its own, so `podman run --platform linux/amd64` runs an x86_64 image.

The guest agent mounts Rosetta read-only at `/run/osmates/rosetta` and registers it with the kernel as the binfmt_misc entry `rosetta`. On a systemd guest, the unit `osmates-rosetta.service` does that at each boot from the machine's second, before the guest's services and containers start, so they find it too; in the boot that writes the unit, Rosetta comes when the agent connects. On an OpenRC guest the agent does it once it connects, so services that start at boot come up before Rosetta is registered. After `osmates vm set dev --no-rosetta` and a restart, the guest has no Rosetta mount and no binfmt_misc entry. Rosetta comes after the guest's packaged x86_64 handlers, such as qemu-user's, at boot and whenever systemd-binfmt runs again, so it serves first; a handler you register by hand afterwards serves until the next boot.

Without the guest agent, mount and register it yourself, as root in the guest:

```sh
mkdir -p /media/rosetta
mount -t virtiofs -o ro rosetta /media/rosetta
printf '%s' ':rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/media/rosetta/rosetta:PCF' > /proc/sys/fs/binfmt_misc/register
```

The guest agent then counts that entry as the guest's own and leaves it.

A Mac without Rosetta for Linux starts the machine without it, and `osmates vm info` says why. On macOS 27 Rosetta for Linux comes with the system. A suspended machine resumes with or without Rosetta as it was suspended, whatever the setting says now. Suspended with Rosetta, on a Mac without it, the machine starts only from its disk: `osmates vm stop dev --discard`, then `osmates vm start dev`.

## Reach it over SSH

Library Linux machines take ssh without any setup:

```sh
osmates ssh dev
```

[Network, forwarded ports and SSH](network.md#reach-a-machine-with-ssh) has the details.

## Give it a display

The plain library images, `debian-13`, `ubuntu-26.04` and `fedora-44`, make servers with a console, marked Headless. `--display` gives a new machine a screen, a keyboard and a pointer:

```sh
osmates vm create desk --display 1600x900
```

A console keeps the mode it chose at its start: after `vm resize`, it shows inside the new size with bars around it. A [desktop machine](#create-a-desktop-machine) changes its mode, and widths on a Linux display go in steps of 8.

A Linux machine with a display saves its memory only while its guest drives the USB controller of that keyboard and pointer. The library's images do. Without that driver, Suspend shuts the machine down, and snapshots keep its disks only.

`osmates vm type` can't paste into Linux yet, so use `--method keys` there. Linux guests share no clipboard with your Mac yet.

## Read a kernel panic

A guest whose kernel panics and doesn't come back leaves its machine `failed`. `osmates vm events <vm>` and `osmates vm logs <vm> --source console` show the kernel's message. That needs the kernel's messages in the console log. The library's images write them there from their second boot. [Some images don't](known-issues.md#some-linux-images-keep-kernel-messages-off-the-console-log).

## Find its files on your Mac

Machines live in `~/Library/Application Support/OSMates/Machines`, and downloaded images in `~/Library/Caches/OSMates/Images`.
