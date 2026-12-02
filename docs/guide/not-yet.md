# What isn't supported yet

Some things don't work in OSMates yet, and they can change what you plan to run.

A problem with a workaround is in [Fix a known problem](known-issues.md). What depends on the engine, such as sound, cameras, and the battery, is in [What each system supports](engines.md).

## Graphics and displays

- Windows draws 3D in software, without your Mac's GPU. See [Use 3D graphics](windows-use.md#use-3d-graphics).
- Windows draws only its first display, the one its virtio-win display driver drives.
- Windows and Linux show no HDR. Their display drivers draw 8-bit color only.
- Linux with [3D acceleration](linux-graphics.md#limits) on can't suspend or keep memory in a snapshot.
- Xfce, and GNOME without 3D acceleration, don't follow [Retina](linux-graphics.md#draw-sharp-on-a-retina-screen).

## Windows

- Windows logs TPM-WMI events 1040 and 1041 at every start. Its virtual TPM has no endorsement key certificate Microsoft trusts, so features that need TPM attestation don't work.
- Games with kernel anti-cheat that refuses to run in a machine don't run.

## Linux

- Linux shares only plain text with your Mac's clipboard. See [Share the clipboard](files.md#share-the-clipboard).
- You can't drag files onto or out of a Linux machine's window. Use a [shared folder](files.md#share-a-folder-of-your-mac) instead.
- The ready-made desktops are Debian 13 with Xfce, Omarchy with Hyprland, and Fedora Workstation with GNOME from its ISO. Another desktop needs [your own user-data](linux.md#add-your-own-user-data).
- Omarchy, and Ubuntu Server and Fedora Server from their ISOs, take no user-data.

## Network

- Bridged networks aren't available. Machines use NAT or a shared network.

## Apple's limits

- iCloud depends on the original macOS installation and the Mac it runs on. See [Use iCloud](macos.md#use-icloud).
- You can't choose a macOS machine's serial number.
- macOS 26 and 27 machines are reported to get no push notifications (APNs). An MDM profile installs, but nothing else arrives, and iMessage and Platform SSO don't work.
- Only two macOS machines run at once. A third [waits for one to stop](macos.md#run-two-macos-machines-at-once).
- A Linux disk image must start from `\EFI\BOOT\BOOTAA64.EFI`. OSMates refuses an image without it.
- Linux kernels built for 64 KiB pages don't run on Apple silicon.
