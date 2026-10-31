# FAQ

The questions people ask first, about the Mac it needs, 3D, QEMU, Windows licenses, money and data.

## Does it run on Linux or on an Intel Mac?

No. OSMates needs macOS 27 or later on a Mac with Apple silicon.

## Does Windows get 3D?

Not on the GPU yet. Windows draws 3D with WARP, its own software renderer, and GPU 3D comes after 1.0. macOS machines get Metal through Virtualization.framework's GPU. Linux machines have no 3D yet.

## Does OSMates use QEMU?

No. Windows runs on OSMates' own engine, written in Swift on Apple's Hypervisor.framework. It presents the same virtual hardware layout as QEMU's `virt` machine, so the standard EDK2 firmware and the virtio-win drivers run in Windows unchanged. The firmware is EDK2 as Debian packages it. Its PCI devices keep the Red Hat device IDs that QEMU uses, and Red Hat assigned OSMates the subsystem ID `1af4:1101`. Linux and macOS run on Apple's Virtualization.framework.

## Do I need a Windows license?

Yes. Bring your own. OSMates installs Windows with Microsoft's public KMS client setup keys, which leave it unactivated, and OSMates never activates it. Enter your key in Settings > System > Activation, or give it when you create a Home machine.

## Can I run x64 systems?

No. Every guest is an Arm64 system: Windows 11 on Arm, and arm64 Linux and macOS. OSMates refuses an x86_64 disk image, and says why. Windows 11 on Arm runs x64 programs itself, and `osmates vm exec --arch x64` picks a program's x64 code.

## How many macOS machines can I run?

Two at a time. That's Apple's limit. A third can wait for one to stop: [macOS machines](macos.md#run-two-macos-machines-at-once) says how.

## Will it cost money?

Not for personal, non-commercial use, non-profits or public and non-profit schools. Companies, government and self-employed people who use it for paid work pay per user, per year: see the [pricing](https://osmates.com/pricing). The app never nags you about a license.

## What does OSMates collect?

Nothing. The app has no telemetry and sends no crash reports.

- It checks downloads.osmates.com for updates, which sees your IP address and the app's version.
- It downloads Linux images straight from Debian, Ubuntu and Fedora, or from the URL you give it, and macOS from Apple.
- The engine's firmware comes from Debian's archive, the first time a Windows machine needs it.
