# Create a Linux machine

Create a Linux server, a desktop or an Omarchy machine, install a distribution from its ISO, or start one from your own arm64 disk image. Any arm64 ISO also installs by hand in the machine window.

## Create one

1. Choose **File > New Machine…**.
2. Pick **Debian 13 (trixie)**, **Ubuntu 26.04 LTS** or **Fedora 44 Cloud**, then click **Continue**.
3. Enter a name and choose resources. Add an SSH public key if you want SSH.
4. Click **Create**, then start the machine.

Debian 13 is the default. The first machine from an image downloads it and checks the vendor's checksums.

In Terminal:

```sh
osmates vm images
osmates vm create dev --image debian-13 --memory 4G --disk 32G --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start dev --wait agent
```

The machine gets an account with your Mac's user name, sudo access and your SSH keys. Add `--user` to pick another name. To check the machine's address, see [Check a machine's network](network.md#check-a-machines-network).

## Choose language, region, time zone and keyboard

A new machine starts with your Mac's language, region, time zone and keyboard layouts. To change them, use **Language & Region** in the creation form, or run:

```sh
osmates vm create dev --language de --region DE --time-zone Europe/Berlin --keyboard de
```

- The language and region make one locale, such as `de_DE.UTF-8`. If Linux has none for your region, the machine takes the language's own region.
- Fedora 44 Cloud has English locales only. With another language, it keeps Fedora's own locale.
- `--keyboard` takes up to four layouts, such as `fr` or `us(dvorak)`. Alt+Shift switches between them.
- User-data that sets `locale`, `timezone` or `keyboard` wins.
- Ubuntu Server and Fedora Server from their ISOs get them from their installers.
- Omarchy and imported machines keep their own settings.
- Machines an agent creates use the US layout.

`osmates vm info dev` shows what the machine was given and what the guest uses. Typing with `vm type` needs the US layout. See [Type with another keyboard layout](window.md#type-with-another-keyboard-layout).

## Run a server on OSMates' own engine

A Debian, Ubuntu or Fedora server runs on Virtualization.framework unless you pick OSMates' own engine when you create it. You can't change the engine later.

1. In the creation form, set **Engine** to **OSMates’ own engine**.
2. Click **Create**.

In Terminal:

```sh
osmates vm create dev --image debian-13 --engine hypervisor
```

On OSMates' own engine, the machine sees your Mac's battery, has back and forward mouse buttons and has sound. It can also have your Mac's [camera](camera.md) and a [security key](security-key.md). With a display it can have [3D acceleration](linux-use.md#use-3d-acceleration). It has no Rosetta or Secure Boot.

**Machine Settings… > Hardware** shows the engine, and so does `osmates vm info dev`.

Desktops, Omarchy, Debian 13 for Agents, server ISOs, disk images and imported machines run on Virtualization.framework only.

### Use more than one display

1. Shut the machine down.
2. Open **Machine Settings… > Display** and choose a number in **Displays**.

In Terminal:

```sh
osmates vm set dev --displays 2
```

Each display opens in its own window once Linux draws on it. Type and point in the first window.

## Create a desktop machine

Choose **Debian 13 Desktop** in New Machine, or run:

```sh
osmates vm create desk --image debian-13-desktop
osmates vm start desk
```

The desktop is Xfce on X11 with Firefox ESR and a terminal. Creation boots Debian once to install it and downloads about 331 MB of packages. That takes a few minutes and needs a network connection. The form shows the progress.

The display starts at 1280 × 800. Add `--display` to choose another size. 3D acceleration is on. See [Use 3D acceleration](linux-use.md#use-3d-acceleration).

To get another desktop with the same setup, clone it. The clone doesn't install the desktop again.

```sh
osmates vm clone desk desk-2
```

### Log back in

The account signs in at every start and has no password. SSH keys still work.

**Log Out** and **Switch User** leave a login screen you can't pass. Stop and start the machine, or run:

```sh
osmates vm exec desk -- systemctl restart lightdm
```

The desktop never locks or sleeps. **Lock Screen** and Ctrl+Alt+L do nothing. To change that, run these as root in the guest:

```sh
rm /etc/apt/preferences.d/osmates-desktop
systemctl unmask sleep.target suspend.target hibernate.target hybrid-sleep.target suspend-then-hibernate.target
```

The first line lets you install a screen locker. The second turns sleep back on.

### Control the desktop from an agent

Agents use the `screen_elements` and `element_action` tools. In Terminal, use `osmates vm elements desk` and `osmates vm act`. Some controls aren't exposed. See [Linux controls have no position](known-issues.md#linux-controls-have-no-position), [GTK 4 checkbox can't be toggled](known-issues.md#gtk-4-checkbox-cant-be-toggled), [GTK 3 list checkbox can't be toggled](known-issues.md#gtk-3-list-checkbox-cant-be-toggled) and [Xfce Settings Manager and Thunar items are missing](known-issues.md#xfce-settings-manager-and-thunar-items-are-missing).

## Create an Omarchy machine

[Omarchy](https://omarchy.org) is Arch Linux with the Hyprland desktop. Choose **Omarchy** in New Machine, or run:

```sh
osmates vm create dev --image omarchy
osmates vm start dev
```

The first Omarchy machine downloads Omarchy's 6 GB installer for Arm and checks it against the signed release. Later machines reuse it. If your machines are on another volume than the image cache, that volume needs room for a 6 GB copy too.

Creation installs Omarchy without questions and takes a minute or two after the download. If it fails, the form shows the error.

A new machine gets 4 CPUs, 8 GB of memory, a 64 GB disk and a 2880 × 1800 display with [Retina](linux-use.md#draw-sharp-on-a-retina-screen) on. The minimum is 4 GB of memory and a 32 GB disk.

### Sign in to Omarchy

Your account signs in to Hyprland at every start and after you log out. It has no password and uses sudo without one. SSH keys still work.

The desktop never locks or sleeps. The lock screen, idle lock, screensaver, Suspend and Hibernate are off.

To turn them back on, first set a password with `passwd`. Then:

- Run `omarchy plugin enable omarchy.lock`.
- Remove the `hl.unbind("SUPER + CTRL + L")` line from `~/.config/hypr/bindings.lua`.
- Remove the `"system.lock"` entry from `~/.config/omarchy/extensions/omarchy-menu.jsonc`.
- Set `idle.lock` in `~/.config/omarchy/shell.json` to the idle seconds, then press Super+Ctrl+I to turn Stay Awake off.
- Run `sudo rm /etc/systemd/sleep.conf.d/omarchy-sleep-disabled.conf` and unmask the sleep targets as in [Log back in](#log-back-in).

### Work in Omarchy

- Resize the window to change Hyprland's resolution. Text stays sharp on a Retina screen.
- Run programs with `osmates vm exec dev --desktop`.
- Stop it from the window or with `osmates vm stop dev`. Omarchy ignores the power button.
- Copy plain text to and from your Mac. See [Share the clipboard](files.md#share-the-clipboard).

Omarchy has no user-data and no control positions. Images and files don't go through the clipboard.

## Install Ubuntu Server from its ISO

Choose **Ubuntu Server 26.04 LTS (ISO)** in New Machine, or run:

```sh
osmates vm create srv --image ubuntu-26.04-server-iso --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start srv --wait agent
```

The first machine downloads Ubuntu's 3 GB server installer for Arm and checks it against the checksum Ubuntu signed. Later machines reuse it.

Ubuntu's own installer runs without questions. It uses the whole disk, installs OpenSSH and your account, then restarts into the new system. The form shows the progress until the guest agent answers. The machine then stops.

The account is the same as on the cloud image: your Mac's user name, sudo without a password, and your SSH keys. It has no password.

It's a server with no display, like the cloud image. Reach it with `osmates ssh srv`.

- It takes no user-data.
- Secure Boot stays off.
- The installer takes security updates from Ubuntu's mirror when the machine has a network connection.

## Install Fedora Server from its ISO

Choose **Fedora Server 44 (ISO)** in New Machine, or run:

```sh
osmates vm create fed --image fedora-44-server-iso --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start fed --wait agent
```

The first machine downloads Fedora's 3.7 GB Server DVD for Arm and checks it against the checksum Fedora signed. Later machines reuse it.

Fedora's own installer runs without questions. The DVD's boot menu waits 60 seconds, then the installer checks the DVD. It uses the whole disk, installs OpenSSH and your account, and restarts into the new system. The form shows the progress until the guest agent answers. The machine then stops.

The account is the same as on the cloud image: your Mac's user name, sudo without a password, and your SSH keys. Neither it nor root has a password.

It's a server with no display, like the cloud image. Reach it with `osmates ssh fed`.

- It takes no user-data.
- Secure Boot stays off.
- It gets every language, not only English like Fedora 44 Cloud.
- The packages come from the DVD, so it installs without a network connection. Run `sudo dnf upgrade` for updates.

## Install Fedora Workstation from its ISO

Choose **Fedora Workstation 44 (ISO)** in New Machine, or run:

```sh
osmates vm create ws --image fedora-44-workstation-iso
osmates vm start ws
```

The first machine downloads Fedora's 1.2 GB network installer for Arm and checks it against the checksum Fedora signed.

Fedora's own installer runs without questions. It downloads GNOME and the rest from Fedora's mirrors, so it needs a network connection. That can take up to an hour on a slow mirror. The form shows the progress until the guest agent answers.

GNOME signs in by itself at every start. The screen doesn't lock and the machine doesn't sleep. The account has no password, and SSH keys work.

- The display starts at 1280 × 800.
- It takes no user-data.
- Secure Boot stays off.

## Install CentOS Stream from its ISO

Choose **CentOS Stream 10 (ISO)** in New Machine, or run:

```sh
osmates vm create cs --image centos-stream-10-iso --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start cs --wait agent
```

The first machine downloads CentOS's newest 1 GB boot ISO for Arm. CentOS signs no checksum, so the checksum file beside it is read over HTTPS.

The installer takes every package from CentOS's mirrors, so it needs a network connection. It installs the Server environment, OpenSSH and your account, then restarts. The machine stops once the guest agent answers.

It's a server with no display. The account works as on Fedora Server: sudo without a password, your SSH keys, no password.

## Install openSUSE Leap from its ISO

Choose **openSUSE Leap 16.0 (ISO)** in New Machine, or run:

```sh
osmates vm create leap --image opensuse-leap-16.0-iso --ssh-key ~/.ssh/id_ed25519.pub
osmates vm start leap --wait agent
```

The first machine downloads openSUSE's 4.6 GB offline installer for Arm and checks it against the checksum openSUSE signed.

The boot menu waits 60 seconds. Then openSUSE's installer runs without questions and installs from the ISO, with no network connection. It uses the whole disk with Btrfs snapshots and no swap. The machine stops once the guest agent answers.

It's a server with no display. The account has sudo without a password and your SSH keys, and no password.

- It uses only your first keyboard layout.
- It takes no user-data.

## Install any Linux from its ISO

Use this for a distribution the library doesn't install by itself, such as Ubuntu Desktop, Kali or Pop!_OS.

1. Download the distribution's ISO for arm64 (aarch64).
2. In New Machine, choose **Linux from an ISO File…**, or drop the ISO on the library.
3. Click **Create**, then **Start**.
4. Install the system in the machine window.
5. When the installer asks you to remove the medium, eject the disc in the window.
6. Install the guest agent. See [Install the guest agent by hand](#install-the-guest-agent-by-hand).

In Terminal:

```sh
osmates vm create mine --image linux-iso --iso ~/Downloads/distro-arm64.iso
osmates vm start mine
```

Nothing is copied. The machine opens the ISO where it is at each start until you eject it. An ISO for x86_64 PCs is refused before the machine is made.

- It takes no user-data, language or Secure Boot setting. The installer asks for those.
- Nothing from OSMates runs in the live system or changes the installed one until you install the guest agent.
- The guest agent's install command adds no account and no SSH keys. Make your account in the installer.

## Make one from any disk image

Choose or drop an arm64 disk image in New Machine. To use an HTTPS URL:

1. Under **Disk Image**, set **Source** to **URL**.
2. Enter the URL.
3. Enter the image's checksum.

If a checksum file sits beside the image, **Use Checksum File** fills it in. Check that it's the vendor's.

In Terminal:

```sh
osmates vm create box --image ~/Downloads/alpine.qcow2
osmates vm create web --image https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2 \
    --checksum https://download.opensuse.org/distribution/leap/16.0/appliances/Leap-16.0-Minimal-VM.aarch64-Cloud.qcow2.sha256
```

Agents pass the same values to [`vm_create`](https://osmates.com/docs/mcp/vm_create). A URL needs a checksum: `sha256:<hex>`, `sha512:<hex>`, a bare digest or the URL of the vendor's checksum file. Without it nothing downloads.

| Format | Accepted |
|---|---|
| qcow2 | Without zstd compression, backing file or external data file. The error shows a conversion command. |
| RAW | Plain or xz-compressed |
| tar | xz-compressed |
| ASIF | Yes |

The file's contents decide its format, not its name.

Limits:

- x86_64 images are rejected.
- Kernels built for 64 KiB pages don't run. See [Apple's limits](not-yet.md#apples-limits).
- Images the firmware can't start are rejected.

To bring over a machine you already run, see [Move a machine from another app](import-machine.md#move-linux-from-another-app).

## Add your own user-data

Pass cloud-init user-data when you create a machine.

1. Choose a Linux system in New Machine.
2. Under **Advanced**, click **Choose…** beside **User Data**.
3. Select your user-data file.

**Kind** shows the file's kind, such as `#cloud-config`. Click **Remove** to take the file out.

In Terminal:

```sh
osmates vm create api --user-data setup.yaml
```

Agents pass it as `vm_create`'s `user_data`.

The data runs on the first boot, next to OSMates' own setup. Your values win where both set the same thing. A clone doesn't run it again.

- The limit is 1 MiB. It can be cloud-config, a script or a MIME document, gzipped or not.
- On Fedora and other images that prefer a full name, set `fqdn` or `prefer_fqdn_over_hostname: false` along with `hostname`.
- A `users` value written as a string or map removes OSMates' account. Disabling cloud-init users or per-boot scripts can remove the account or the guest agent.

To install another desktop on Debian, Ubuntu or Fedora, put it in user-data. The library offers Debian 13 with Xfce, Omarchy and Fedora Workstation.

## Install the guest agent by hand

An image without cloud-init, or a system you installed from an ISO, still boots, but gets no guest agent. Create it with `--display` and answer the first-boot questions on screen. Set a root password if asked, or root stays locked.

If the agent hasn't answered after three minutes, or `vm start --wait agent` times out:

1. Run `osmates vm info <machine>`, or select the machine in the library.
2. Copy the installation command it shows.
3. Run it as root in the guest.

It supports systemd and OpenRC. Without the agent, you can't run programs, copy files, share folders or forward ports, and `osmates ssh` can't find the machine.
