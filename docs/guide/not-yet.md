# Check what's still missing

Check these limits before you plan a task around OSMates. For problems with features already available, see [Known issues](known-issues.md).

## Check devices, sound and graphics

- USB devices connected to your Mac don't reach a machine.
- Linux machines using Apple's Virtualization framework have no sound.
- Linux machines get 3D on your Mac's GPU only with [3D acceleration](linux.md#use-3d-acceleration) on: OpenGL ES 3.0 and desktop OpenGL 2.1, without Vulkan or multisampling.
- A Linux machine with 3D acceleration on can't be suspended or keep its memory in a snapshot.
- Windows draws 3D in software, without GPU acceleration. See [Does Windows get 3D?](faq.md#does-windows-get-3d).
- Linux shares only plain text with your Mac's clipboard, not images or files. macOS machines don't share their clipboard.
- Linux desktops draw at one pixel per point. In a Retina window, they appear at twice the size.

## Choose a Linux desktop

The library offers Debian 13 with Xfce and [Omarchy](linux.md#create-an-omarchy-machine) with Hyprland. To install another desktop on Debian, Ubuntu or Fedora, supply [your own user-data](linux.md#add-your-own-user-data) from the command line. Omarchy takes no user-data.

## Check network and agent limits

Bridged networks, static addresses and IPv6 on NAT aren't available yet.

A program in a machine needs its keys and tokens inside that machine. There's no credential proxy to keep the real values in your Mac's Keychain and pass them only to allowed hosts.

The `agent-sandbox` preset keeps the source machine's network access and screen lock. It doesn't set an allowlist or turn the lock off.

For agent shell access and its limits, see [Let an agent use the command line](agents.md#let-an-agent-use-the-command-line).

There's no checked recipe yet for running an accessibility driver of your choice through `vm_exec` with `desktop` across all three systems. Free, Pro and Team editions aren't available yet either.

## Check Apple's limits

- iCloud depends on the original macOS installation and the Mac running it. See [Use iCloud](macos.md#use-icloud) for eligibility and sign-in after a move or clone.
- Apple sets a macOS machine's serial number. You can't choose it.
- Public reports say a macOS 27 machine can enroll in MDM but receives no profiles.
- You can run at most two macOS machines at once. A third can [wait for one to stop](macos.md#run-two-macos-machines-at-once).
- A Linux disk image must boot from `\EFI\BOOT\BOOTAA64.EFI`. Apple's Virtualization framework can't add a boot entry, so OSMates refuses images without that file.
- Linux kernels built for 64 KiB pages don't run on Apple silicon. The machine shows no console and its guest agent never answers.

Apple explains the iCloud rules in [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines).
