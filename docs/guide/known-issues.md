# Known issues

These are the problems you may hit in this release, which machines they affect and what to do about each.

## Updating macOS inside a machine can leave it stuck

A macOS machine updated from inside the guest to 14.8.9, 15.8, 15.8.1 or 26.7.x can hang at a black screen. Or it can use only about 1.75 GB of memory, however much it has. It's Apple's bug, and a host on macOS 27.2 RC still has it.

Workaround: take a snapshot before you update macOS inside a machine, and revert to it if the update breaks. Or install that version in a new machine from its IPSW.

## iCloud Private Relay in a macOS 27 machine shows the IP address of your Mac

By public reports, Private Relay in a macOS 27 guest shows sites the IP address of your Mac ([Apple Developer Forums](https://developer.apple.com/forums/thread/847322)).

No workaround yet.

## A full-tunnel VPN on your Mac cuts machines on NAT off

With a full-tunnel VPN on your Mac, a machine on NAT may get an address while nothing past your Mac answers. By public reports, macOS's NAT doesn't send traffic into the VPN's tunnel without root. The window and `osmates vm info` say so.

No workaround yet.

## macOS network sharing service stops answering

On macOS 27.0, the network sharing service that machines' networks use can stop answering unless the firewall's stealth mode is on. Then a machine stops instead of waiting, or starts without an address. Once it stops answering, only a restart of your Mac brings it back.

The error names the step that failed and what the firewall reports, and says when macOS changed since a machine last had its network, as after an update.

Workaround: in System Settings > Network > Firewall, turn the firewall on, choose Options and turn on Enable stealth mode. Then restart your Mac. To start a machine once without its network, use Start Without Network, or `osmates vm start <machine> --no-network`.

## Linux and macOS machines have no battery

Machines on Virtualization.framework don't see the battery of your Mac. Windows machines do.

No workaround yet.

## Windows' battery hasn't been checked on a Mac with a battery

A Windows machine mirrors your Mac's battery and charging. That has only been tested on a Mac without a battery, where Windows sees none.

Workaround: if Windows' battery or charging differs from your Mac's, [send diagnostics](diagnostics.md) with your Mac's model.

## USB devices from your Mac don't reach a machine

A USB device you plug into your Mac, such as a webcam, a microphone or a drive, stays with your Mac. No machine sees it.

No workaround yet.

## WebGPU finds no adapter in Windows

Edge and WebView2 in a Windows machine draw on WARP, Windows' software renderer, which Chromium offers no WebGPU adapter on: `navigator.gpu.requestAdapter()` returns null. WebGL works, in software.

No workaround yet.

## OpenGL programs in Windows get OpenGL 1.1

Windows on Arm has no OpenGL driver for the machine's GPU, so OpenGL programs, x64 and Arm64 alike, get Windows' own OpenGL 1.1 in software.

Workaround: install Microsoft's OpenCL, OpenGL and Vulkan Compatibility Pack from the Microsoft Store in the machine. OpenGL programs then get OpenGL 4.6 on Direct3D 12.

## Games with kernel anti-cheat don't run

Games whose anti-cheat runs in the kernel refuse to run in a virtual machine.

No workaround yet.

## The Windows guest agent isn't signed

`osmates-agent.exe`, the guest agent OSMates installs in Windows machines, isn't signed. With Smart App Control on, Windows blocks it unless Microsoft's cloud service predicts it's safe. Without the guest agent, OSMates can't run commands, copy files or read the screen's controls in that machine.

Workaround: [The Windows guest agent](windows-guest-agent.md) says how to allow it, in a domain or with Intune too.

## Reading a shared file in Windows can fail

A program's read of a share in Windows can fail with "Error performing inpage operation". It happens more often with several reads at once, and while your Mac is busy. The file on your Mac isn't affected. It's a bug in virtio-win's viofs driver, and it stays until virtio-win releases a fix ([issue 1659](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1659)).

`osmates vm copy` of a file, and `osmates vm clipboard read --files`, read again by themselves. A copy of a folder can still fail. From the code alone, a read could rarely return wrong data without an error, though no test has shown it.

Workaround: read the file again, or copy the folder again.

## Deleting a file at a share's top doesn't reach Linux and macOS watchers

On Linux and macOS machines, a file you delete on your Mac right in a share's top folder doesn't reach the guest's file watchers, such as inotify. Deleting one in a folder below it does. Virtualization.framework's shared folder device won't set the time of a share's own folder, which the guest agent needs to tell the watchers. Windows machines aren't affected.

Workaround: keep files a watcher needs in a folder inside the share.

## A busy Windows disk can stall after a snapshot or clone

A snapshot, a clone, `osmates run` or a delete of a busy machine whose disk is in many pieces can stall its disk. Windows rides out a short stall. Past about 40 seconds, Windows fails reads and can end programs. When a critical one ends, Windows stops with bugcheck 0xEF.

Workaround: when `osmates vm info` says the disk is in many pieces, shut the machine down and run `osmates vm compact`. Or shut the machine down before you snapshot, clone or delete it.

## Windows logs TPM attestation errors at each start

Windows logs events 1040 and 1041 of TPM-WMI at every start, saying the TPM can't be attested. The machine's TPM has no endorsement key certificate from a TPM maker that Microsoft trusts. Windows features that need TPM attestation don't work.

No workaround yet.

## Typing at Windows' login screen after a pause can lose the letters

After about 35 seconds without a key, letters typed into the password box of Windows' login screen, as with `osmates vm type`, can all be lost. `osmates vm sign-in` presses a key that types nothing right before the password, so it isn't affected.

Workaround: press a key that types nothing first, such as `osmates vm key <name> control`, or use `osmates vm sign-in`.

## Pasting into a macOS machine can time out

`osmates vm type --method paste` into a macOS machine can run out of time while your Mac swaps.

Workaround: run it again.

## A new Windows machine can miss a first sign-in step

Windows' first sign-in finishes Setup even when one of its steps failed, such as a driver, WinFsp or the guest agent. The machine then joins the library without that step.

Workaround: delete the machine and create it again.

## A Linux machine with a display may save no memory

A Linux machine with a display, or one that started with a disc, saves its memory only while its guest drives the USB controller of the display's keyboard and pointer or of the disc. Without that driver, Suspend shuts the machine down, and snapshots keep its disks only.

Workaround: use an image from the library, whose kernels have the driver, or a kernel with the xHCI driver.

## Some Linux images keep kernel messages off the console log

With cloud-init, OSMates points the kernel's console at the console log on images that set their kernel's options with grubby or update-grub, as Debian, Ubuntu and Fedora do. That takes effect from the second boot. On other images, such as openSUSE and Alpine, `osmates vm logs --source console` has no kernel messages. A kernel panic then doesn't show in `osmates vm info`, and doesn't leave the machine `failed`. It keeps running, or ends `stopped` if the guest restarts.

Workaround: add `console=hvc0 console=tty0`, in that order, to the kernel's options with the image's own boot loader tools, then restart the machine.

## A Linux machine from another app can come up without its network

The machine gets a new network card, and keeps its MAC address only when its old app's settings gave one. Network settings that name the old interface, or match a MAC the machine no longer has, leave the network down. An export brought back with `osmates vm import` gets a new MAC address the same way.

Workaround: the guest agent still answers, so change the guest's network settings to the new interface with `osmates vm exec`, or make the machine anew from its disk with `osmates vm create <name> --image <file>`, where cloud-init sets the network up.

## A machine imported from another app may still run there

OSMates sees a machine that runs on Virtualization.framework in its app, which holds its disk, and refuses it. A machine under QEMU holds no lock OSMates sees, and one saved deeper in its folder than OSMates reads isn't seen as saved.

Workaround: shut the machine down in its app before you import it.

## Controls on a Linux Wayland desktop or in GTK 4 apps have no position

Wayland doesn't tell an app where its windows are, and GTK 4 apps, also on X11, give a control's position within its own window where its position on the screen is asked for. So `screen_elements` and `osmates vm elements` list these controls without boxes. On Wayland the whole read has no positions. Acting by ref works as on X11.

Workaround: act on them by ref, or click the boxes `screen_text` gives.

## Check boxes in GTK 4 apps can't be toggled by ref

GTK 4 gives a check box no accessibility action of its own. `screen_elements` and `osmates vm elements` list GTK 4 check boxes without `toggle`, so `element_action` can't change them.

Workaround: click the check box's label at the box `screen_text` gives.

## Xfce Settings Manager's icons and Thunar's icon view aren't listed

Xfce draws these views with exo, whose accessibility support doesn't load with GTK 3. Their items don't show in `screen_elements` or `osmates vm elements`, so they can't be selected or opened by ref.

Workaround: in Thunar, View > Detailed List lists the files. In Settings Manager, set its search field with `set_value` until one item is left, then press Return with `input_actions`, or click the item's box from `screen_text`.

## An MCP client set to localhost may not reach Remote on this Mac

OSMates listens on `127.0.0.1:7330` and not yet on IPv6's `::1`, which a machine whose network access is Open can still reach. A client that resolves `localhost` to `::1` and doesn't try `127.0.0.1` after it gets no connection.

Workaround: give the client `http://127.0.0.1:7330/mcp` ([Remote](remote.md)).

## A paired Mac isn't listed in Connect to a Mac…

Connect to a Mac…, in Settings > Remote, lists the Macs that announce OSMates on your local network, which needs macOS to let OSMates use the local network on both Macs, This Network on the other Mac, and both on the same network. A VPN doesn't carry these announcements.

Workaround: type the other Mac's name or address, such as the one your VPN gives it, in Connect to a Mac… or `osmates remote pair --to`. If macOS asked and you didn't allow it, turn OSMates on in System Settings > Privacy & Security > Local Network.

## A paired Mac can't reach a host that sleeps or isn't logged in

The host serves its paired Macs from your login session, and doesn't keep the Mac awake for a connection that hasn't come yet.

Workaround: stay logged in on the host, and let one of its running machines keep it awake ([When the Mac sleeps](app.md#when-the-mac-sleeps)).

## This Network waits for your permission to use this Mac's key

The key a Mac pairs with is in your login keychain, which lets the build of OSMates that made it use it without asking. A build of OSMates you build from source, or a Debug build, is signed differently each time you build it, so the keychain asks once after each rebuild. OSMates doesn't wait on that question in the background: This Network stops listening, connections to the Macs this one reaches fail, and Settings > Remote and `osmates remote status` say the key needs your permission, with This Network on or off. Your pairings stay.

An official build updated in place is expected to keep using the key without asking; this is still being checked.

Workaround: in Settings > Remote, click Allow…, then Always Allow in the keychain's dialog, or run `osmates remote key allow`. If the key is gone or you clicked Deny, New Device Key… (`osmates remote key new`) makes a new one, and every paired Mac pairs again.
