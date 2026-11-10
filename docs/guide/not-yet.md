# Check what's still missing

Check these limits before you plan a task around OSMates. For problems with features already available, see [Known issues](known-issues.md).

## Check devices, sound and graphics

- USB devices connected to your Mac don't reach a machine.
- Linux machines other than [Debian 13 Desktop and Omarchy](linux.md#hear-and-record-sound) have no sound.
- Linux machines get 3D on your Mac's GPU only with [3D acceleration](linux.md#use-3d-acceleration) on: OpenGL ES 3.0 and desktop OpenGL 2.1, and Vulkan 1.4 on Linux 7.2 or later.
- A Linux machine with 3D acceleration on can't be suspended or keep its memory in a snapshot.
- Windows draws 3D in software, without GPU acceleration. See [Does Windows get 3D?](faq.md#does-windows-get-3d).
- Linux shares only plain text with your Mac's clipboard, not images or files.
- You can't drag files onto or out of a macOS machine's window yet. Copy and paste them, or use a [shared folder](files.md#share-a-folder-of-your-mac).
- Xfce keeps its own scale. With [Retina](linux.md#draw-sharp-on-a-retina-screen) off, it looks twice the size and soft in a Retina window; with Retina on, it looks small.
- On the standard display, without 3D acceleration, GNOME doesn't pick a Retina scale by itself.

## Choose a Linux desktop

The library offers Debian 13 with Xfce and [Omarchy](linux.md#create-an-omarchy-machine) with Hyprland. To install another desktop on Debian, Ubuntu or Fedora, supply [your own user-data](linux.md#add-your-own-user-data). Omarchy takes no user-data.

## Check network and agent limits

Bridged networks, static addresses and IPv6 on NAT aren't available yet.

For agent shell access and its limits, see [Let an agent use the command line](agents.md#let-an-agent-use-the-command-line).

There's no checked recipe yet for running an accessibility driver of your choice through `vm_exec` with `desktop` across all three systems.

## Check editions and accounts

Signing in to an account and buying Pro or Team aren't available yet. During the beta, every build runs everything. See [Choose an edition](editions.md).

## Check Apple's limits

- iCloud depends on the original macOS installation and the Mac running it. See [Use iCloud](macos.md#use-icloud) for eligibility and sign-in after a move or clone.
- Apple sets a macOS machine's serial number. You can't choose it.
- Public reports say a macOS 27 machine can enroll in MDM but receives no profiles.
- You can run at most two macOS machines at once. A third can [wait for one to stop](macos.md#run-two-macos-machines-at-once).
- A Linux disk image must boot from `\EFI\BOOT\BOOTAA64.EFI`. Apple's Virtualization framework can't add a boot entry, so OSMates refuses images without that file.
- Linux kernels built for 64 KiB pages don't run on Apple silicon. The machine shows no console and its guest agent never answers.

Apple explains the iCloud rules in [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines).
