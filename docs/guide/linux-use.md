# Use a Linux machine

Run programs, add a display, turn on 3D acceleration, Rosetta and Secure Boot, and find a machine's files.

## Run programs

Programs run as root unless you pick an account:

```sh
osmates vm exec dev -- uname -a
osmates vm exec dev --user "$USER" -- sh -c 'echo $HOME'
```

To copy files, see [Copy files and share folders](files.md). To connect with SSH, see [Connect with ssh and forward ports](ssh.md#reach-a-machine-with-ssh). For discs and disk export, see [Insert a disc](window.md#insert-a-disc) and [Export a disk](storage.md#export-a-disk).

## Give it a display

The `debian-13`, `ubuntu-26.04` and `fedora-44` images make servers with a console only. The machine is marked Headless. Add a screen, keyboard and pointer when you create it:

```sh
osmates vm create desk --display 1600x900
```

Linux displays are up to 4088 × 4095, with widths in multiples of eight.

Linux desktops share plain text with your Mac's clipboard. See [Share the clipboard](files.md#share-the-clipboard). X11 needs `xclip` in the guest, and Wayland needs `wl-clipboard`. The Debian desktop and Omarchy include them. If a tool is missing, the error names it. Use `--method keys` to type instead.

⌘V presses Ctrl+V in the guest, which terminals don't treat as paste.

### Draw sharp on a Retina screen

A Linux display draws one pixel per point unless you turn on Retina. In a Retina window that looks twice the size and soft. With Retina on, the display has two pixels per point.

Open **Machine Settings… > Display** and turn on **Retina**. In Terminal, resize with a scale of 2:

```sh
osmates vm resize dev 2880x1800 --scale 2
```

How big the guest draws depends on the desktop:

- Hyprland in Omarchy draws at twice the size. Omarchy machines start with Retina on.
- GNOME and other desktops that pick a scale from the display's size draw at twice the size with [3D acceleration](#use-3d-acceleration) on. On the standard display they stay at scale 1 and look small.
- Xfce keeps its own scale and looks small. Debian 13 Desktop machines start with Retina off.

At scale 2, heights are even.

## Use 3D acceleration

A machine with a display can draw with your Mac's GPU. Programs get OpenGL ES 3.0 and desktop OpenGL 2.1 through Mesa's virgl driver, which distributions include.

Linux 7.2 or later with Mesa 26.2.4 or later also gets Vulkan 1.4, through Mesa's Venus driver. Omarchy has both. Debian 13 has neither and stays on OpenGL.

Debian 13 Desktop and Omarchy have 3D acceleration on. For another machine:

1. Shut the machine down.
2. Open **Machine Settings… > Display** and turn on **3D Acceleration**.
3. Start the machine. Inside the guest, `eglinfo -B` names `virgl` as the renderer.

In Terminal:

```sh
osmates vm set dev --3d
```

To create a machine with it, add `--3d` and a display. Add `--no-3d` to create a Debian 13 Desktop machine without it.

```sh
osmates vm create box --display 1600x900 --3d
```

`osmates vm set dev --no-3d` returns the machine to the software display at the next start. The machine does the same if the GPU can't start.

### Add Vulkan to Omarchy

Omarchy doesn't install Mesa's Venus driver. In a terminal in the guest, update Omarchy first. It refuses an update through `pacman -Syu`.

```sh
omarchy update
```

Then install the driver with `vulkaninfo`:

```sh
sudo pacman -S --needed vulkan-virtio vulkan-tools
```

`vulkaninfo --summary` then names a Venus device. Vulkan programs and GTK 4 apps you start after that draw with your Mac's GPU.

### On OSMates' own engine

A server on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) can have 3D acceleration once it has a display. Create it with both:

```sh
osmates vm create dev --image debian-13 --engine hypervisor --display 1600x900 --3d
```

For a machine with a display, turn it on in **Machine Settings… > Display** as above.

On the engine:

- The window shows the firmware's screen until Linux's display driver starts.
- The keyboard, pointer and boot menu work without the guest agent.
- A machine can have up to 4 displays. Each opens in its own window.

### What it can't do

- On Virtualization.framework, the keyboard and pointer work once the guest agent runs. The boot menu takes no keys. Turn 3D acceleration off to use it.
- A machine on Virtualization.framework without the guest agent gets no keyboard or pointer. See [Install the guest agent by hand](linux.md#install-the-guest-agent-by-hand).
- A machine with it on can't be suspended or save memory in a snapshot. Automatic snapshots save disks only.
- Vulkan needs Linux 7.2 and Mesa 26.2.4 or later. Debian 13 has neither.
- Desktop OpenGL stops at 2.1. For a program that needs newer, set `LIBGL_ALWAYS_SOFTWARE=1`.
- A machine on Virtualization.framework has one display.
- A memory snapshot taken while the machine was off resumes on the software display until the next restart.

## Run x86_64 programs with Rosetta

Every machine runs an Arm64 system, and OSMates refuses x86_64 disk images. Rosetta lets a Linux machine run x86_64 programs.

1. Shut the machine down.
2. Open **Machine Settings… > Hardware** and turn on **Run x86_64 Programs with Rosetta**.
3. Start the machine. `osmates vm info dev` shows the result of the guest's setup.

In Terminal:

```sh
osmates vm set dev --rosetta
```

Rosetta is off on new machines. Statically linked Intel programs run directly. Other programs need x86_64 libraries in the guest, which OSMates doesn't install. A container brings its own: `podman run --platform linux/amd64` runs an x86_64 image.

A machine on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) has no Rosetta.

### Start order

The guest agent mounts Rosetta at `/run/osmates/rosetta` and registers the `rosetta` binfmt_misc entry. On systemd this happens before services start, from the second boot. On OpenRC it happens after boot services.

### Without the guest agent

Run as root in the guest:

```sh
mkdir -p /media/rosetta
mount -t virtiofs -o ro rosetta /media/rosetta
printf '%s' ':rosetta:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x02\x00\x3e\x00:\xff\xff\xff\xff\xff\xfe\xfe\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:/media/rosetta/rosetta:PCF' > /proc/sys/fs/binfmt_misc/register
```

The agent leaves that entry alone.

### Turn it off

Run `osmates vm set dev --no-rosetta` and restart the machine.

### Move to a Mac without Rosetta

Rosetta for Linux ships with macOS 27. On a Mac without it, the machine starts without Rosetta and `vm info` says why.

A suspended machine keeps the Rosetta state it had. If it needs Rosetta and this Mac has none, discard the saved memory and start from disk:

```sh
osmates vm stop dev --discard
osmates vm start dev
```

## Use Secure Boot

Debian 13 and Ubuntu 26.04 machines start with Secure Boot on. So does a machine from any image whose boot loader is signed with Microsoft's 2011 key. The firmware then starts only signed boot loaders, and most distributions load only signed kernel modules, so modules you build yourself, such as DKMS modules, don't load.

Fedora 44 machines start with Secure Boot off. Fedora's boot loader is signed only with Microsoft's 2023 key, and its system didn't start with Secure Boot on. You can still turn it on.

To check it, run `mokutil --sb-state` in the machine.

To turn it off or on:

1. Shut the machine down.
2. Open **Machine Settings… > Hardware** and turn **Secure Boot** off or on.
3. Start the machine.

In Terminal:

```sh
osmates vm set dev --no-secure-boot
```

To create a machine with it off, choose **Off** for **Secure Boot** in New Machine, or add `--no-secure-boot` to `osmates vm create`.

### Load a module you signed

1. In the machine, run `sudo mokutil --import key.der`. It asks for a one-time password.
2. Restart the guest. The machine stops.
3. Start it and open its window. MokManager asks you to enroll the key, with the password.
4. Choose **Reboot** in MokManager. The machine stops again.
5. Start it. Modules signed with your key now load.

Limits:

- A machine from an image whose boot loader isn't signed starts with Secure Boot off. Asking for Secure Boot with that image is refused with the reason.
- If the window shows a firmware or shim message instead of Linux, the boot loader or kernel isn't signed with a trusted key. Turn Secure Boot off.
- A machine without a display can't answer MokManager. Turn Secure Boot off instead.
- A machine on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) has no Secure Boot.

## Read a kernel panic

A kernel panic that doesn't recover leaves the machine `failed`. Read the message:

```sh
osmates vm events dev
osmates vm logs dev --source console
```

Library images log kernel messages from their second boot. If the log has none, see [Linux console log has no kernel messages](known-issues.md#linux-console-log-has-no-kernel-messages).

## Find its files on your Mac

| Files | Location |
|---|---|
| Machines | `~/Library/Application Support/OSMates/Machines` |
| Downloaded images | `~/Library/Caches/OSMates/Images`, unless you [moved them](volumes.md#keep-downloaded-images-on-another-drive) |
