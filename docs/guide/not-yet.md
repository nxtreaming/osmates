# What isn't supported yet

These limits can affect a plan. For problems in features that exist, see [Fix a known problem](known-issues.md).

## Devices, sound and graphics

- Machines that don't run on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) may refuse USB cameras, microphones and Bluetooth adapters. Windows machines take them, as [Use USB devices](usb.md) shows.
- Linux machines other than [Debian 13 Desktop and Omarchy](settings.md#hear-and-record-sound) have no sound, unless they [run on OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine).
- Linux 3D needs [3D acceleration](linux-use.md#use-3d-acceleration). It gives OpenGL ES 3.0, OpenGL 2.1 and, on Linux 7.2 or later, Vulkan 1.4.
- A Linux machine with 3D acceleration on can't be suspended or keep memory in a snapshot.
- Windows draws 3D in software. See [Use 3D graphics](windows-use.md#use-3d-graphics).
- Windows draws only its first display. Its display driver from virtio-win drives one.
- Windows and Linux show no HDR. Their display drivers draw 8-bit color only.
- Linux shares only plain text with your Mac's clipboard. See [Share the clipboard](files.md#share-the-clipboard).
- You can't drag files onto or out of a Linux machine's window. Use a [shared folder](files.md#share-a-folder-of-your-mac).
- Xfce keeps its own scale. With [Retina](linux-use.md#draw-sharp-on-a-retina-screen) off it looks twice as large and soft in a Retina window. With Retina on it looks small.
- Without 3D acceleration, GNOME doesn't pick a Retina scale by itself.

## Linux desktops

- The library offers Debian 13 with Xfce and Omarchy with Hyprland.
- Another desktop on Debian, Ubuntu or Fedora needs [your own user-data](linux.md#add-your-own-user-data).
- Omarchy, and Ubuntu Server and Fedora Server from their ISOs, take no user-data.

## Network and editions

- Bridged networks aren't available.
- Pro and Team aren't on sale yet. Until they are, the beta has no [account sign-in](account.md). See [Choose an edition](editions.md).

## Apple's limits

- iCloud depends on the original macOS installation and the Mac running it. See [Use iCloud](macos.md#use-icloud).
- You can't choose a macOS machine's serial number.
- macOS 26 and 27 machines are reported to get no push notifications (APNs). An MDM profile installs, but nothing else arrives. iMessage and Platform SSO don't work.
- Two macOS machines can run at once. A third [waits for one to stop](macos.md#run-two-macos-machines-at-once).
- A Linux disk image must boot from `\EFI\BOOT\BOOTAA64.EFI`. OSMates refuses images without it.
- Linux kernels built for 64 KiB pages don't run on Apple silicon.
