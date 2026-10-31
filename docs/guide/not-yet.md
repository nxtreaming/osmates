# What isn't there yet

Some things OSMates doesn't do yet, and some limits come from Apple. Read it before you install.

## OSMates doesn't do these yet

- USB devices from your Mac don't reach a guest.
- You can't change or eject a disc while the machine runs. Shut the machine down first.
- Linux and macOS machines on Virtualization.framework have no sound.
- Linux machines have no 3D. Windows has none on the GPU: see the [FAQ](faq.md#does-windows-get-3d).
- Linux and macOS machines share no clipboard with your Mac.
- Machines get NAT or a network they share. Bridged and host-only networks aren't there from the app or `vm set`, and neither is IPv6 on NAT.

## Apple sets these limits

- iCloud and your Apple Account work only in a macOS machine installed from macOS 15 or later. A machine upgraded to 15 from an older macOS gets no iCloud.
- Move a macOS machine to another Mac, or run a second copy of it, and macOS asks you to sign in to iCloud again. In a clone, iCloud may ask too: see [macOS machines](macos.md#use-icloud).
- Virtualization.framework sets a macOS machine's serial number, and there's no way to choose it.
- A macOS 27 machine can enroll in MDM, but by public reports it gets no profiles.
- Virtualization.framework runs at most two macOS machines at once. A third waits when you ask it to; [macOS machines](macos.md#run-two-macos-machines-at-once) says how.
- A Linux disk image starts only from `\EFI\BOOT\BOOTAA64.EFI`, since Virtualization.framework can't add a boot entry. OSMates refuses an image without it.
- Apple silicon runs no Linux kernel built for 64 KiB pages. Its machine shows no console, and the guest agent never answers.

Apple explains the iCloud rules in [Using iCloud with macOS virtual machines](https://developer.apple.com/documentation/virtualization/using-icloud-with-macos-virtual-machines).
