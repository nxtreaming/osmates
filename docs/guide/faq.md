# FAQ

The questions people ask first, about the Mac it needs, 3D, QEMU, Windows licenses, x64 systems, macOS machines, other devices and data.

## Does it run on Linux or on an Intel Mac?

No. OSMates needs macOS 27 or later on a Mac with Apple silicon.

## Does Windows get 3D?

Not on the GPU yet. Windows draws 3D with WARP, its own software renderer. On WARP, Direct3D 9, 11 and 12 programs run, Direct3D 11 and 12 at feature level 12_1, and WebView2, also in a WPF window, and Edge draw WebGL in software. WebGPU finds no adapter. OpenGL programs get Windows' OpenGL 1.1 until you install Microsoft's OpenCL, OpenGL and Vulkan Compatibility Pack from the Microsoft Store; then x64 and Arm64 programs alike get OpenGL 4.6 on Direct3D 12. macOS machines get Metal through Virtualization.framework's GPU. Linux machines have no 3D yet. These results are from Windows 11 build 26300, Edge 156 and the Compatibility Pack's 1.2608.3.0; a later Windows, Edge or pack can change them.

## Does OSMates use QEMU?

No. Windows runs on OSMates' own engine, written in Swift on Apple's Hypervisor.framework. It presents the same virtual hardware layout as QEMU's `virt` machine, so the standard EDK2 firmware and the virtio-win drivers run in Windows unchanged. The firmware is EDK2 as Debian packages it. Its PCI devices keep the Red Hat device IDs that QEMU uses, and Red Hat assigned OSMates the subsystem ID `1af4:1101`. Linux and macOS run on Apple's Virtualization.framework.

## Do I need a Windows license?

Yes. Bring your own. Pro, and the editions that install as Pro, get Microsoft's public setup keys, which leave Windows unactivated; Home installs with the key you give when you create it. OSMates never activates Windows: enter your key in Settings > System > Activation. A clone is another PC to Windows and needs a license of its own. [Activation](windows.md#activation) says what each change does.

## Can I run x64 systems?

No. Every guest is an Arm64 system: Windows 11 on Arm, and arm64 Linux and macOS. OSMates refuses an x86_64 disk image, and says why. Windows 11 on Arm runs x64 programs itself, and `osmates vm exec --arch x64` picks a program's x64 code. A Linux machine runs x86_64 Linux programs through Rosetta once you turn it on: [Linux machines](linux.md#run-x86_64-programs-with-rosetta) says how.

## How many macOS machines can I run?

Two at a time. That's Apple's limit. A third can wait for one to stop: [macOS machines](macos.md#run-two-macos-machines-at-once) says how.

## Can I use my machines from another device?

Yes, through what macOS already has. Turn on Screen Sharing, and Remote Login for ssh, in System Settings > General > Sharing.

- From another Mac, connect with Screen Sharing. You see the whole screen of your Mac, machine windows included.
- From an iPhone, an iPad or another computer, a VNC app connects to Screen Sharing.
- Or `ssh` to your Mac and run `osmates` there.

These work on the same network, or through a VPN you run yourself, such as Tailscale.

Your machines run while your Mac is awake and you're logged in. After a restart with FileVault on, your Mac waits at the login screen. On a Mac with Apple silicon and macOS 26 or later, you can unlock FileVault over SSH while Remote Login is on. Then log in once through Screen Sharing.

OSMates' own remote viewing is coming.

## What does OSMates collect?

Nothing unless you turn it on. Settings > Privacy has two switches, both off: Send crash reports and Send usage statistics. [Send crash reports and usage statistics](diagnostics.md#send-crash-reports-and-usage-statistics) says what each sends and what never goes.

- It checks osmates.com for updates, which sees your IP address and the app's version. A beta's checks also carry its Mac's token, which tells osmates.com your Discord account.
- It downloads Linux images straight from Debian, Ubuntu and Fedora, or from the URL you give it, and macOS from Apple.
- The engine's firmware comes from Debian's archive, the first time a Windows machine needs it.
