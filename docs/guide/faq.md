# Questions about OSMates

Find answers about supported systems, Windows graphics, licenses, remote access and data collection.

## Does it run on Linux or on an Intel Mac?

No. OSMates needs macOS 27 or later on a Mac with Apple silicon.

## Does Windows get 3D?

Yes, in software. Windows uses WARP, its software renderer, rather than your Mac's GPU.

| What you run in Windows | What you get |
|---|---|
| Direct3D 9, 11 and 12 programs | Software rendering; Direct3D 11 and 12 reach feature level 12_1 |
| Edge and WebView2, including in a WPF window | WebGL in software |
| WebGPU | No adapter |
| OpenGL programs, x64 or Arm64 | OpenGL 1.1, or 4.6 after installing Microsoft's OpenCL, OpenGL and Vulkan Compatibility Pack |

Get the Compatibility Pack from the Microsoft Store inside Windows. It runs OpenGL 4.6 on Direct3D 12.

These results were checked with Windows 11 build 26300, Edge 156 and Compatibility Pack 1.2608.3.0. Later versions may differ.

macOS machines get Metal. Linux machines get OpenGL ES 3.0 on your Mac's GPU with [3D acceleration](linux.md#use-3d-acceleration), and Vulkan 1.4 on Linux 7.2 or later.

## How does Windows run?

Windows runs on OSMates' own engine, written in Swift on Apple's Hypervisor framework.

Its virtual hardware layout lets the standard EDK2 firmware and virtio-win drivers run unchanged. The firmware comes from Debian's EDK2 package. PCI devices keep the Red Hat device IDs those drivers expect. Red Hat assigned OSMates the subsystem ID `1af4:1101`.

Linux and macOS run on Apple's Virtualization framework.

## Do I need a Windows license?

Yes. Bring your own license for each machine, including clones. Follow [Activate Windows](windows.md#activate-windows) to enter your key and check how hardware changes affect activation.

## Can I run x64 systems?

No. Every machine runs an Arm64 system: Windows 11 for Arm, Linux or macOS. OSMates refuses an x86_64 disk image and explains why.

You can still run some x64 programs:

- Windows 11 for Arm runs them itself. Use `osmates vm exec --arch x64` to pick a program's x64 code.
- Linux runs x86_64 programs through Rosetta once you turn it on. See [Run x86_64 programs with Rosetta](linux.md#run-x86_64-programs-with-rosetta).

## How many macOS machines can I run?

Two at a time. That's Apple's limit. You can ask a third to wait for one to stop. See [Run two macOS machines at once](macos.md#run-two-macos-machines-at-once).

## Can I use my machines from another device?

Yes. Use your Mac's Screen Sharing to see machine windows, or SSH to run commands.

1. On the Mac running OSMates, open System Settings > General > Sharing.
2. Turn on Screen Sharing. Turn on Remote Login too if you want SSH.
3. From another Mac, connect with Screen Sharing. From an iPhone, iPad or another computer, use a VNC app. For commands, connect with `ssh` and run `osmates` there.

Screen Sharing shows your Mac's whole screen, including machine windows. These connections work on the same network or through a VPN you run yourself.

Your Mac must be awake and logged in. After a restart with FileVault on, it waits at the login screen. Apple silicon Macs with macOS 26 or later can unlock FileVault over SSH when Remote Login is on. Then log in once through Screen Sharing.

OSMates can also [pair your Macs](remote.md#pair-your-macs) so an agent on one Mac uses machines on another. Viewing those machines directly in OSMates isn't available yet.

## What does OSMates collect?

Crash reports and usage statistics are off by default. [Send crash reports and usage statistics](diagnostics.md#send-crash-reports-and-usage-statistics) explains how to turn them on and what each sends.

OSMates also goes online for updates and downloads:

- Update checks contact osmates.com, which receives your IP address and app version. Beta checks also send your Mac's token, linked to your Discord account.
- Linux images come directly from Debian, Ubuntu and Fedora, or from the URL you supply. macOS images come from Apple.
- The first Windows machine that needs firmware downloads it from Debian's archive.
