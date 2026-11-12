# Questions

Short answers about what OSMates runs, Windows graphics, licenses, remote access and data collection.

## Does it run on Linux or on an Intel Mac?

No. OSMates needs macOS 27 or later on a Mac with Apple silicon. See [Requirements](requirements.md).

## Does Windows get 3D?

Yes, in software. Windows doesn't use your Mac's GPU. macOS machines get Metal. Linux machines get OpenGL ES 3.0 with 3D acceleration, and Vulkan 1.4 on Linux 7.2 or later. See [Use 3D graphics](windows-use.md#use-3d-graphics).

## How does Windows run?

OSMates' own engine runs Windows. Apple's Virtualization framework runs macOS and, by default, Linux. A Linux server can [run on OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) instead.

## Do I need a Windows license?

Yes. Bring a license for each machine, clones included. See [Activate Windows](windows.md#activate-windows).

## Can I run x64 systems?

No. Every machine runs an Arm64 system. Windows 11 for Arm runs x64 programs itself. Linux runs x86_64 programs through Rosetta. See [Run x86_64 programs with Rosetta](linux-use.md#run-x86_64-programs-with-rosetta).

## How many macOS machines can I run?

Two at a time. That's Apple's limit. OSMates Free also stops at two machines of any system. A third can wait for one to stop. See [Run two macOS machines at once](macos.md#run-two-macos-machines-at-once).

## Can I use my machines from another device?

Yes. A paired Mac opens your machines in its own windows. See [Open a host's machine](remote.md#open-a-hosts-machine). A browser in your tailnet views and drives them too. See [View and drive a machine](remote.md#view-and-drive-a-machine). From other devices, use Screen Sharing or Remote Login. See [Use your machines from another device](remote.md#use-your-machines-from-another-device).

## What does OSMates collect?

Crash reports and usage statistics are off until you turn them on. Update checks send your IP address and app version to osmates.com. See [Send crash reports and usage statistics](diagnostics.md#send-crash-reports-and-usage-statistics).
