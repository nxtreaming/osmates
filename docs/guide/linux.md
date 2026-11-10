# Linux machines

Create a Linux server or desktop, or bring over a machine you already use. OSMates downloads the image, checks it and adds your account.

## Create one

1. Choose File > New Machine….
2. Pick Debian 13 (trixie), Ubuntu 26.04 LTS or Fedora 44 Cloud, then click Continue.
3. Name the machine, choose its resources and add an SSH public key if you want SSH access.
4. Click Create, then start the machine when creation finishes.

Debian 13 is the default. The first machine using an image downloads it and checks the vendor's checksums.

From Terminal:

```sh
osmates vm images
osmates vm create dev --image debian-13 --memory 4G --disk 32G --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start dev --wait agent
```

cloud-init creates an account with your user name, sudo access and the SSH keys you supplied. Add `--user` to choose another name.

`--wait agent` waits for the guest agent. See [Check a machine's network](network.md#check-a-machines-network) for the address and connection checks it prints.

## Choose language, region, time zone and keyboard

New Linux machines start with your Mac's language, region, time zone and keyboard layouts. Change them in Language & Region in the creation form, or from Terminal:

```sh
osmates vm create dev --language de --region DE --time-zone Europe/Berlin --keyboard de
```

cloud-init sets them at the first boot. `localectl` and `timedatectl` show them in the guest.

- The language and region make one locale, such as `de_DE.UTF-8`. If Linux has no locale for your Mac's language in your region, the machine takes the language's own region. The form says when.
- Fedora 44 Cloud has English locales only. With another language, the machine keeps Fedora's own locale.
- `--keyboard` takes up to four layouts, such as `fr` or `us(dvorak)`, or Apple layout IDs. Alt+Shift switches between them. If the first can't type ASCII, US goes first.
- Machines created by agents use the US layout.
- User-data that sets `locale`, `timezone` or `keyboard` wins over these.
- Omarchy and imported machines keep their own settings.

`osmates vm info dev` shows what cloud-init was given and what the guest uses now.

### Type on another keyboard layout

OSMates types text only when the guest's layout is US. With another layout, `vm type` names the layout and types nothing. Its default `auto` method then pastes through the guest's clipboard. Pastes press Control with the key that gives V on that layout.

A server console has no clipboard tools, so `vm type` takes no text there until the layout is US. Run `localectl set-x11-keymap us` in the guest to switch.

## Create a desktop machine

Choose Debian 13 Desktop in New Machine, or run:

```sh
osmates vm create desk --image debian-13-desktop
osmates vm start desk
```

This image includes Xfce on X11, Firefox ESR and a terminal. Creation boots Debian once to install the desktop. Expect a few minutes and about 331 MB of packages from Debian's mirror. The form shows Installing the desktop and its progress. Without a network connection, creation fails and shows the guest's error.

The desktop starts at 1280 × 800. Add `--display` when creating it to choose another size. It always has a display and is never marked Headless.

It draws with your Mac's GPU. See [Use 3D acceleration](#use-3d-acceleration) for what that gives and what it rules out.

### Open programs and resize the desktop

```sh
osmates vm exec desk --desktop -- firefox-esr
osmates vm resize desk 1600x900
```

`--desktop` runs as the signed-in user with their display. A program may exit immediately if it gives its window to an existing process, as a second Firefox does.

Resizing the window also changes the desktop's mode. Widths use multiples of eight. For another desktop with the same setup, clone it:

```sh
osmates vm clone desk desk-2
```

The clone doesn't install the desktop again.

### Get back after logging out

The account signs in automatically at every start. Like other accounts created from the library's Linux images, it has no password; SSH keys still work.

Log Out and Switch User leave it at a login screen it can't pass. `osmates vm info desk` reports that screen. Stop and start the machine, or run:

```sh
osmates vm exec desk -- systemctl restart lightdm
```

The desktop never locks or sleeps. Lock Screen and Ctrl+Alt+L do nothing, the screen doesn't blank and Suspend is unavailable in Log Out. The power button and `vm stop` shut it down.

To change those defaults, run these commands as root inside the guest:

```sh
rm /etc/apt/preferences.d/osmates-desktop
systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
```

The first lets you install a screen locker. The second restores sleep. Your cloud-init user-data runs before desktop installation, so use these afterwards.

### Read and use desktop controls

Agents use `screen_elements` and `element_action`. From Terminal, use `osmates vm elements desk` and `osmates vm act`.

GTK apps expose their controls. Qt apps and Firefox need the accessibility bus, which this image starts at each sign-in. Only Firefox controls accept `scroll_into_view`.

- In Thunar, choose View > Detailed List to expose files. Settings Manager's icon views don't expose their items. See [the Xfce limitation](known-issues.md#find-items-in-xfce-settings-manager-and-thunar).
- Wayland desktops, such as GNOME or KDE Plasma installed by your user-data, and GTK 4 apps give no control positions. Use references instead of coordinates. See [controls without positions](known-issues.md#use-linux-controls-that-have-no-position).
- GTK 4 check boxes can't be toggled by reference. See [the check-box limitation](known-issues.md#toggle-a-gtk-4-checkbox).

## Create an Omarchy machine

[Omarchy](https://omarchy.org) is Arch Linux with the Hyprland desktop. Choose Omarchy in New Machine, or run:

```sh
osmates vm create dev --image omarchy
osmates vm start dev
```

The first Omarchy machine downloads Omarchy's 6 GB installer for Arm and checks it against the checksum of Omarchy's signed release. Later machines reuse it.

Creation installs Omarchy without questions, adds the guest agent and turns on SSH. Once the installer is downloaded, this takes a minute or two. The form shows Installing Omarchy while the installer runs, which reports no progress, then Installing the desktop and its progress while OSMates sets it up. If the installation fails, the form shows the guest's error.

If the image cache and your machines are on different volumes, the installer downloads to the cache's volume, and your machines' volume also needs room for a 6 GB copy of it while Omarchy installs. New Machine counts the copy.

The machine starts with 4 CPUs, 8 GB of memory, a 64 GB disk and a 2880 × 1800 [Retina](#draw-sharp-on-a-retina-screen) display. It needs at least 4 GB of memory and a 32 GB disk.

### Sign in to Omarchy

Your account signs in to Hyprland at every start. It has no password and uses sudo without one; SSH keys you added at creation still work.

The desktop never locks or sleeps. Omarchy's lock screen is turned off, so nothing locks it, `omarchy-system-lock` included. Super+Ctrl+L does nothing, Lock is gone from the System menu, the idle lock and screensaver are off, and Suspend and Hibernate are unavailable. The rest of Omarchy is as it ships.

To change those defaults, first give your account a password with `passwd`, then:

- Run `omarchy plugin enable omarchy.lock` on the desktop to turn the lock screen back on.
- Remove the `hl.unbind("SUPER + CTRL + L")` line from `~/.config/hypr/bindings.lua`.
- Remove the `"system.lock"` entry from `~/.config/omarchy/extensions/omarchy-menu.jsonc`.
- Set `idle.lock` in `~/.config/omarchy/shell.json` to the seconds before the idle lock, then press Super+Ctrl+I to turn Stay Awake off.
- Run `sudo rm /etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf`, then unmask the sleep targets as on [the Debian desktop](#get-back-after-logging-out).

### Use Omarchy

- Resize the window to change Hyprland's mode. OSMates sets it through `hyprctl`, at the machine's scale.
- Hyprland draws at twice the size on the Retina display, so text is sharp on a Retina screen.
- Hyprland draws with your Mac's GPU: [3D acceleration](#use-3d-acceleration) is on for a new Omarchy machine.
- Copy and paste plain text between Omarchy and your Mac. See [Share the clipboard](files.md#share-the-clipboard).
- Run programs on the desktop with `osmates vm exec dev --desktop`. Agents can read the screen and use the keyboard and pointer.
- Clone it with `osmates vm clone dev dev-2`. Omarchy has no cloud-init, so the guest agent sets the clone's host name at its first start.
- Shut it down from the window or with `osmates vm stop dev`. Omarchy ignores the power button, so shutdown goes through the guest agent.

These aren't available yet:

- User-data. Omarchy has no cloud-init.
- Control positions, as on other Wayland desktops. See [controls without positions](known-issues.md#use-linux-controls-that-have-no-position).
- Images or files on the clipboard.

## Hear and record sound

Debian 13 Desktop and Omarchy machines play on your Mac's default output from their first start. Recording uses its default input when you allow it. Other Linux machines have no sound.

1. Shut the machine down.
2. Use the window's Sound button, I/O > Sound or Machine Settings… > Sound to change mute or microphone settings.
3. Start the machine again to apply them.

In Terminal:

```sh
osmates vm set desk --no-mute
osmates vm set desk --microphone
```

Inside the guest, `pactl list cards short` lists the sound card. Debian 13 Desktop plays through PulseAudio and Omarchy through PipeWire.

The microphone starts off, and agents' machines start muted. A running or suspended machine keeps the settings it started with, as on [macOS](macos.md#hear-and-record-sound).

## Make one from any disk image

Choose or drop an arm64 disk image in [New Machine](app.md#create-a-machine).

To use an HTTPS URL:

1. Set Source to URL under Disk Image.
2. Enter the URL.
3. Enter the image's checksum.

If OSMates finds a checksum file beside the image, Use Checksum File fills it in. Check that it's the vendor's.

From Terminal:

```sh
osmates vm create box --image ~/Downloads/alpine.qcow2
osmates vm create web --image https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2 \
    --checksum https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2.sha256
```

Agents pass the same values to `vm_create`.

A URL requires a checksum. Use `sha256:<hex>`, `sha512:<hex>`, a bare digest or the vendor's checksum-file URL. Without it, OSMates downloads nothing. If it finds a checksum file beside the image, the error names it.

OSMates reads a local file in place and reuses the unpacked image for later machines from that file or URL. The new disk is at least as large as the image.

| Image format | What OSMates accepts |
|---|---|
| qcow2 | No zstd compression, backing file or external data file. For these, the error gives a conversion command. |
| RAW | Plain, or compressed with xz. |
| tar | Compressed with xz. |
| ASIF | Accepted directly. |

The file's contents decide its format, not its name. OSMates rejects images the new firmware can't start, including x86_64 images. Some arm64 images also can't run on a Mac; see [Apple's limits](not-yet.md#check-apples-limits).

## Move Linux from another app

Import an arm64 Linux machine to keep its system, accounts, host keys and files. OSMates copies the disks' current state and leaves the original unchanged.

It reads VMDK disks with a VMX file, `.hdd` folders and bundles with a `config.plist` and qcow2, RAW or ASIF disks. A standalone RAW, qcow2 or VMDK disk also works.

### Prepare the original machine

1. Check that the disk has `\EFI\BOOT\BOOTAA64.EFI`. OSMates starts with new firmware settings and can't use the old app's boot entries. Debian 13, Ubuntu and Fedora installers write this loader. For older Debian or a custom install, run `sudo grub-install --force-extra-removable` in the original machine.
2. For an initramfs built only for the old hardware, rebuild it with virtio support. On Fedora, run `sudo dracut -f --regenerate-all --no-hostonly`.
3. Save the OSMATES disc, attach it in the original app and install the guest agent as root:

   ```sh
   osmates vm import --preparation-disc ~/Desktop/OSMates.iso
   ```

   Inside the guest:

   ```sh
   d=$(findfs LABEL=OSMATES) && mount -o ro "$d" /mnt && sh /mnt/osmates-install
   umount /mnt
   ```

4. Shut the machine down. If its disks have snapshot layers, merge them in the original app first.

The guest installer adds the agent and its systemd unit or OpenRC script. It doesn't change accounts. Installing it before import lets it answer at the first start in OSMates.

### Import and start it

Open the machine's folder or disk through File > Open…, or use:

```sh
osmates vm import --check ~/Machines/Debian
osmates vm import ~/Machines/Debian --user alex
osmates vm start debian --wait agent
```

`--check` reads the source without importing it. OSMates rejects x86_64 disks, machines started from a separate kernel file and disks missing the fallback boot loader.

- SATA, SCSI and IDE disks become virtio disks. NVMe stays NVMe.
- The MAC address stays the same unless another machine in your library uses it. `--new-identity` assigns a new one. Guest networking tied to an old interface name or MAC needs changing inside Linux.
- Accounts, host keys and network settings stay as they were. There is no cloud-init seed. `--user` names the account; otherwise OSMates uses the first account that signs in to the desktop.
- Other disks become disk 2 and onwards. Add `--without-other-disks` to leave them behind.

If you didn't install the guest agent, the OSMATES disc appears at every start until it answers. Run the guest installation command above. `osmates vm info` and the library show it too.

To create a fresh instance from the disk instead, use `osmates vm create <name> --image <file>` or Use as Disk Image… in the import form. This adds cloud-init and an OSMates account as described in [Make one from any disk image](#make-one-from-any-disk-image).

## Add your own user-data

1. Choose a Linux system in New Machine.
2. Click Choose… beside User Data, under Advanced.
3. Select your user-data file.

Kind shows the file's kind, such as `#cloud-config`. To take the file out, click Remove.

From Terminal:

```sh
osmates vm create api --user-data setup.yaml
```

Agents pass it as `vm_create`'s `user_data`.

cloud-init applies it on the first boot alongside OSMates' account and guest agent. Your values win where both set the same thing, such as the host name. Cloning doesn't run it again.

Use up to 1 MiB of cloud-init content, including cloud-config, a script or a MIME document. Gzip is accepted. OSMates rejects files cloud-init would ignore.

On Fedora and other images that prefer a fully qualified name, `hostname` alone leaves the machine's name unchanged. Also set `fqdn`, or `prefer_fqdn_over_hostname: false`.

User-data can remove parts OSMates needs. A `users` value written as a string or map leaves out OSMates' account. Disabling cloud-init users or per-boot scripts can leave out the account or guest agent.

## Install the guest agent by hand

An image without cloud-init can still boot. Give it a screen with `--display` and complete any first-boot questions there. Debian 13 nocloud, for example, lets Return skip questions. Set a root password when asked or root stays locked.

If the guest agent hasn't answered after three minutes, or `vm start --wait agent` times out:

1. Run `osmates vm info <machine>`, or select the machine in the library.
2. Copy the installation command it shows.
3. Run it as root inside the guest.

The command installs from the machine's seed. The agent supports systemd and OpenRC. Without it, OSMates can't run programs, copy files, share folders or forward ports, and `osmates ssh` can't find the guest.

## Run programs and copy files

The guest agent connects over vsock. Programs run as root unless you choose an account:

```sh
osmates vm exec dev -- uname -a
osmates vm exec dev --user "$USER" -- sh -c 'echo $HOME'
```

See [Copy files and share folders](files.md).

## Reach it over SSH

Follow [Reach a machine with SSH](network.md#reach-a-machine-with-ssh) to use `osmates ssh`. You can also use the keys you supplied at creation with another SSH client.

## Give it a display

The `debian-13`, `ubuntu-26.04` and `fedora-44` images create servers with a console, marked Headless. Add a screen, keyboard and pointer at creation:

```sh
osmates vm create desk --display 1600x900
```

A console keeps the mode it chose at startup. After `vm resize`, it appears inside the new size with bars around it. An X11 desktop or a Hyprland desktop changes its mode. Hyprland needs `hyprctl` and an active Wayland session. Other Wayland desktops choose their own mode. Linux displays are up to 4088 × 4095, with widths in multiples of eight.

For saving memory with a display, see [snapshot requirements](snapshots.md#take-and-revert-snapshots) and [suspend limits](snapshots.md#suspend-a-machine).

Linux desktops share plain text with your Mac's clipboard. See [Share the clipboard](files.md#share-the-clipboard). Sharing, `osmates vm clipboard read`, `osmates vm clipboard write` and paste-based typing need clipboard tools in the guest. X11 needs `xclip`, included in the Debian desktop. Wayland needs `wl-copy` and `wl-paste` from `wl-clipboard`, included in Omarchy. The tools run as the signed-in user; a missing tool is named in the error. On the US layout, use `--method keys` when they're missing.

⌘V pastes by pressing Ctrl+V in the guest, which terminals don't take as paste.

### Draw sharp on a Retina screen

A Linux display draws one pixel per point unless you turn on Retina. In a Retina window, that looks twice the size and soft. With Retina on, the display has two pixels per point, the window's own pixels on a Retina screen.

Turn it on in Machine Settings… > Display > Retina, or resize with a scale of 2:

```sh
osmates vm resize dev 2880x1800 --scale 2
```

The guest decides how big to draw:

- Hyprland, in Omarchy, draws at twice the size. Omarchy machines start with Retina on.
- GNOME and other desktops that pick their scale from the display's size draw at twice the size with [3D acceleration](#use-3d-acceleration) on. On the standard display they stay at scale 1 and look small.
- Xfce keeps its own scale and looks small. Debian 13 Desktop machines start with Retina off.

At scale 2, heights are even.

## Use 3D acceleration

A Linux machine with a display can draw with your Mac's GPU. Programs get OpenGL ES 3.0, and desktop OpenGL 2.1, through Mesa's virgl driver, which Linux distributions already include. Multisampling works: `GL_MAX_SAMPLES` is at least 4.

Linux 7.2 or later with Mesa 26.2.4 or later also gets Vulkan 1.4, through Mesa's Venus driver. Omarchy has both. Debian 13 has neither and stays on OpenGL.

Debian 13 Desktop and Omarchy machines have 3D acceleration on. To turn it on for another machine:

1. Shut the machine down.
2. Open Machine Settings… > Display and turn on 3D Acceleration. Or run:

   ```sh
   osmates vm set dev --3d
   ```

3. Start the machine. Inside the guest, `eglinfo -B` names `virgl` as the renderer.

To create a machine with it, add `--3d` with a display. Add `--no-3d` to create a Debian 13 Desktop machine without it.

```sh
osmates vm create box --display 1600x900 --3d
osmates vm create desk --image debian-13-desktop --no-3d
```

`osmates vm set dev --no-3d` returns the machine to the standard display, drawn in software, from its next start. If the GPU can't start, the machine also starts on the standard display.

### Add Vulkan to Omarchy

Omarchy doesn't install Mesa's Venus driver. In a terminal inside the guest, install it and `vulkaninfo`:

```sh
sudo pacman -Syu vulkan-virtio vulkan-tools
```

`vulkaninfo --summary` then names a Venus device. Vulkan programs and GTK 4 apps you start after that draw with your Mac's GPU.

### Check what 3D acceleration doesn't do

- A machine with it on can't be suspended or keep its memory in a snapshot. `vm suspend` and `snapshot create --memory` explain why. Automatic snapshots save only disks.
- Vulkan needs Linux 7.2 and Mesa 26.2.4 or later. Debian 13 has neither.
- Desktop OpenGL stops at 2.1. A program that needs a newer version can't create its context. Run it with `LIBGL_ALWAYS_SOFTWARE=1` to draw in software.
- Multisampled array textures aren't available.
- The machine has one display.
- A snapshot with memory taken while it was off resumes on the standard display until the next restart.

## Use a disc

A disc appears as a read-only USB disk with the image's file system:

```sh
osmates vm disc insert dev ~/Downloads/tools.iso
osmates vm exec dev -- lsblk -f
osmates vm exec dev -- mount -o ro /dev/sda /mnt
```

Use `lsblk -f` to check the device name before mounting. Unmount it in Linux before choosing Eject in OSMates, which disconnects it immediately. Ejecting inside Linux doesn't update OSMates; eject it there too.

After resume or snapshot revert, the disc returns as a new disk. Mount it again.

A Headless machine started without a disc must shut down before you insert one. Disc images must be on your Mac's own disk; copy them from external volumes first.

## Run x86_64 programs with Rosetta

1. Shut the machine down.
2. Open Machine Settings… > Hardware and turn on Run x86_64 Programs with Rosetta. Or run:

   ```sh
   osmates vm set dev --rosetta
   ```

3. Start the machine, then check `osmates vm info dev` for the guest's setup result.

Rosetta is off on new machines. Statically linked Intel Linux programs run directly. Other programs need x86_64 libraries inside the guest; OSMates doesn't install those. Containers bring their own libraries, so `podman run --platform linux/amd64` can run an x86_64 image.

### Start services that need Rosetta

The guest agent mounts Rosetta read-only at `/run/osmates/rosetta` and registers the `rosetta` binfmt_misc entry.

On systemd guests, `osmates-rosetta.service` prepares it before services and containers from the second boot onwards. During the boot that creates that unit, it becomes available when the guest agent connects. On OpenRC, it always waits for that connection, after boot services have started.

Rosetta registers after packaged x86_64 handlers at boot and whenever systemd-binfmt runs again, so Rosetta takes precedence. A handler you register manually afterwards takes precedence until the next boot.

### Set up Rosetta without the guest agent

Run as root inside the guest:

```sh
mkdir -p /media/rosetta
mount -t virtiofs -o ro rosetta /media/rosetta
printf '%s' ':rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/media/rosetta/rosetta:PCF' > /proc/sys/fs/binfmt_misc/register
```

The guest agent leaves that manually registered entry alone.

### Turn Rosetta off or resume on another Mac

Run `osmates vm set dev --no-rosetta` and restart. The managed mount and binfmt_misc entry are removed.

macOS 27 includes Rosetta for Linux. On a Mac without it, the machine starts without Rosetta and `vm info` explains why.

A suspended machine keeps the Rosetta state it had when suspended. If it needs Rosetta and the Mac lacks it, discard saved memory and start from disk:

```sh
osmates vm stop dev --discard
osmates vm start dev
```

## Export a disk

Follow [Export a disk](files.md#export-a-disk) for RAW and qcow2 files you can use in another app.

## Read a kernel panic

A kernel panic that doesn't recover leaves the machine `failed`. Read the message with:

```sh
osmates vm events dev
osmates vm logs dev --source console
```

This needs kernel messages in the console log. Library images write them there from their second boot. See [images that don't log kernel messages](known-issues.md#get-linux-kernel-messages-in-the-console-log).

## Find its files on your Mac

| Files | Location |
|---|---|
| Machines | `~/Library/Application Support/OSMates/Machines` |
| Downloaded images | `~/Library/Caches/OSMates/Images` |
