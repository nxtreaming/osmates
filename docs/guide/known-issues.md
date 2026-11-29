# Fix a known problem

Find your symptom and follow the workaround. If the problem continues, [collect diagnostics](diagnostics.md) and report it.

## macOS machine breaks after an update

Updating macOS inside a machine to 14.8.9, 15.8, 15.8.1 or 26.7.x can leave a black screen or cap memory at about 1.75 GB. Apple fixed the bug on Macs with macOS 27.2 or later, for machines updated to 26.7.2 or 15.8.2. A machine that was never updated can still break once. When memory is capped, the machine window and `osmates vm info` say so.

Workaround: update your Mac first, and keep a snapshot from before the machine's update.

1. Update your Mac to macOS 27.2 or later.
2. Update the machine with **Machine > Update macOS…** or `osmates vm update-macos <machine>`, which saves the machine first. See [Update macOS inside a machine](macos.md#update-macos-inside-a-machine).
3. If the update breaks it, revert to its `Before macOS <version>` snapshot.
4. To use the affected version, install a new machine from its restore image.

## Private Relay shows your Mac's IP address

In a macOS 27 machine, iCloud Private Relay is reported to expose your Mac's IP address to websites. See the [Apple Developer Forums report](https://developer.apple.com/forums/thread/847322).

No workaround yet.

## Shared network has no connection after a VPN turns on or off

Machines on a shared network keep the route your Mac had when the network started. If you turn a VPN on or off while they run, they keep an address but lose their connection beyond your Mac. Machines on their own NAT network reconnect by themselves.

Workaround: shut down every machine on the network, then start them again.

## Credential is refused on a machine with Open access

A [granted credential](credentials.md) fails with a 401 on a Windows machine, or a Linux machine on OSMates' own engine, set to Open. The program reached the host directly with HTTP/3 (QUIC) or its own name lookup, such as DNS over HTTPS in a browser. The service received the placeholder.

Workaround: set the machine's network access to Allowed Destinations Only and allow the credential's hosts. Programs then fall back to HTTPS.

## Machine can't reach port 49152 on your Mac

While a machine has a [granted credential](credentials.md), connections to port 49152 on your Mac return OSMates' certificate revocation list. A `tcp host:49152` rule doesn't change that.

Workaround: run the service on another port.

## Connections stall when your Mac's MTU is below 1500

Machines send packets up to 1500 bytes. If your Mac's connection has a smaller MTU, as some PPPoE connections do at 1492, large packets are lost. Connections stall or reset. HTTPS from Debian 13 or Arch Linux can fail with "Connection reset by peer".

Workaround: lower the machine's MTU to your Mac's. This applies to Linux and macOS machines that started with Open access.

1. On your Mac, run `route -n get <server>` for a server the machine can't reach. Use `route -n get -inet6 <address>` for IPv6.
2. Read the number in the `mtu` column. If it's 0, run `ifconfig <interface>` and use the `mtu` value.
3. In a Linux machine, run `sudo ip link set dev <interface> mtu <mtu>`. It lasts until the machine restarts.
4. In a macOS machine, open **System Settings > Network > Ethernet > Details > Hardware**. Choose **Manually**, then set **MTU** to **Custom** and enter the value.

You can instead turn on MSS clamping in your router's PPPoE or WAN settings. It fixes every device behind the router.

To let OSMates handle one run, start the machine Blocked, then change it to Open. Speed is lower.

## Machine has no network after macOS stops sharing it

On macOS 27.0, the network sharing service can stop answering unless the firewall's stealth mode is on. A machine then doesn't start.

Workaround: turn on the packet filter, then start the machine again.

1. In Terminal, run `sudo pfctl -E` and enter your password.
2. Start the machine again.

The command loads no filter rules. It lasts until your Mac restarts. To fix the problem for good, turn on stealth mode:

1. Open **System Settings > Network > Firewall** and turn the firewall on.
2. Click **Options** and turn on **Enable stealth mode**.
3. Restart your Mac.

To use a machine before you fix it, see [Start a machine whose network doesn't start](network.md#start-a-machine-whose-network-doesnt-start).

## Linux and macOS machines show no battery

Linux and macOS machines on Virtualization.framework don't see your Mac's battery. Windows mirrors it, but only a Mac without a battery has been tested. On a laptop, [send diagnostics](diagnostics.md) with your Mac's model if Windows shows something else.

Workaround: [run a Linux server on OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine).

## A camera or microphone doesn't attach

macOS machines, and Linux machines that don't run on OSMates' own engine, may refuse USB cameras, microphones, headsets and Bluetooth adapters. The attach fails with the reason.

Workaround: attach the device to a Windows machine, or to a Linux machine on OSMates' own engine, as [Use USB devices](usb.md) shows.

## Windows program needs a newer OpenGL

Windows gets OpenGL 1.1 by default. See [Use 3D graphics](windows-use.md#use-3d-graphics).

Workaround: install Microsoft's OpenCL, OpenGL and Vulkan Compatibility Pack from the Microsoft Store in Windows. It provides OpenGL 4.6.

Games whose kernel anti-cheat refuses virtual machines don't run. There's no workaround for that.

## Smart App Control blocks the Windows guest agent

Smart App Control can block the Windows guest agent because it isn't signed.

Workaround: follow [Allow the Windows guest agent](windows-guest-agent.md). It also covers domain and Intune policies.

## Reading from a Windows shared folder fails

A read can fail with "Error performing inpage operation", mostly during concurrent reads or when your Mac is busy. The file on your Mac is fine. The cause is a [virtio-win viofs driver bug](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1659). A read could also return wrong data without an error. Testing hasn't shown that.

Workaround: read the file again, or repeat the folder copy. `osmates vm copy` and `osmates vm clipboard read --files` retry for you. A folder copy can still fail.

## Program in a Windows shared folder won't run as administrator

**Run as administrator** on a program in a shared folder fails before Windows asks for permission. Windows says "The volume does not contain a recognized file system."

Workaround: copy the program to the machine's disk, for example to your Downloads folder, and run it as administrator from there.

## Windows stalls around snapshots

Snapshots, clones, `osmates run` and deletion can stall a busy Windows machine with a fragmented disk. After about 40 seconds, reads fail and programs can end. If a critical program ends, Windows stops with bugcheck `0xEF`.

Workaround: compact the disk while the machine is stopped.

1. Run `osmates vm info <machine>` and look for a fragmented disk.
2. Shut the machine down and run `osmates vm compact <machine>`.

You can also shut the machine down before you snapshot, clone or delete it.

## Windows logs TPM errors 1040 and 1041

Windows logs TPM-WMI events 1040 and 1041 at every start. The virtual TPM has no endorsement key certificate Microsoft trusts. Features that need TPM attestation don't work.

No workaround yet.

## Windows logs BitLocker errors 24641 and 24629

Windows encrypts drive C: by itself during setup. It then logs BitLocker-Driver event 24641 twice at every start, though C: unlocks normally. With BitLocker turned on with the TPM, Windows also logs event 24629 at every start. The machine's firmware doesn't clear its memory when Windows restarts.

No workaround yet.

## Windows loses typed letters at the sign-in screen

After about 35 seconds without input, the Windows sign-in screen goes back to its lock screen. The letters typed next only dismiss the lock screen and don't reach the password box. This includes `osmates vm type`.

Workaround: run `osmates vm sign-in <machine>`. It sends a non-typing key first. If you type another way, send a key first, for example `osmates vm key <machine> control`.

## Shared folder doesn't report deleted files

On Linux and macOS, deleting a file directly in a shared folder doesn't notify guest file watchers such as inotify. Deletions in subfolders do. Windows isn't affected.

Workaround: keep watched files in a subfolder of the share.

## Linux guest isn't using its USB controller

A Linux machine with a display reports that the guest isn't using its USB controller. The guest kernel has no xHCI driver.

Workaround: use an image from the library, or install a kernel with xHCI support.

## Linux console log has no kernel messages

Images set up with `grubby` or `update-grub`, such as Debian, Ubuntu and Fedora, log kernel messages from the second boot. Other images, such as openSUSE and Alpine, may not. A kernel panic then doesn't show in `vm info` or mark the machine `failed`.

Workaround: add the console to the kernel options.

1. In the image's boot loader, add `console=hvc0 console=tty0` to the kernel options, in that order.
2. Restart the machine.

## Imported Linux machine has no network

An imported machine gets a new network card. It keeps its MAC address only if the source app's settings supplied one. Network settings tied to the old interface or address leave it disconnected. The guest agent still works.

Workaround: use `osmates vm exec` to update the guest's network settings for the new interface. Or create a machine from the disk with `osmates vm create <name> --image <file>`. Then cloud-init sets up networking.

## Import doesn't detect a running machine

Import refuses a machine that is running, but it can't always tell. Some apps leave no lock, and saved memory in deep subfolders can go unnoticed.

Workaround: shut the machine down in its original app before you import.

## Linux controls have no position

Wayland doesn't expose window positions, and GTK 4 reports positions relative to its window. `screen_elements` and `osmates vm elements` return these controls without boxes. On Wayland no control has one.

Workaround: act on the returned references with `element_action` or `osmates vm act`. Or find text boxes with `screen_text` and click those coordinates.

## GTK 4 checkbox can't be toggled

GTK 4 checkboxes have no accessibility action. They show without `toggle` in `screen_elements` and `osmates vm elements`.

Workaround: find the checkbox label with `screen_text` and click its box.

## GTK 3 list checkbox can't be toggled

A checkbox in a GTK 3 list shows without `toggle` in `screen_elements` and `osmates vm elements`. The autostart list in Session and Startup is one. The checkbox still shows whether it's checked.

Workaround: focus the checkbox, then press Space.

- Call `element_action` with `focus` on its reference, or run `osmates vm act <name> <ref> focus`.
- Press Space with `input_actions`, or run `osmates vm key <name> space`.

## Xfce Settings Manager and Thunar items are missing

These icon views use exo, whose accessibility support doesn't load with GTK 3. Their items don't appear in `screen_elements` or `osmates vm elements`.

Workaround: change the view, search, or click the item's text.

- In Thunar, choose **View > Detailed List**.
- In Settings Manager, use `set_value` on the search field until one result is left. Then press Return with `input_actions`.
- Or click the item's text box from `screen_text`.

## GNOME or KDE picks the wrong scale

With [3D acceleration](linux-use.md#use-3d-acceleration) on, a Linux machine tells its desktop the display's size, and desktops that pick their scale from it choose their own. GNOME keeps 100% in a window of about 800 × 450 or 800 × 500 points. KDE Plasma picks about 130%, or 225% with [Retina](linux-use.md#draw-sharp-on-a-retina-screen) on.

Workaround: set the scale in the desktop's display settings, or resize the window.

## MCP client can't connect to localhost

The server doesn't listen on IPv6 `::1`. A client that resolves `localhost` to `::1` can fail without trying IPv4.

Workaround: use `http://127.0.0.1:7330/mcp`. See [Connect clients and other Macs](remote.md).

## Mac isn't found when pairing

**Connect to a Mac…** finds Macs on the local network. Both Macs need local network permission, and the other Mac needs **This Network** on. A VPN doesn't carry the announcements.

Workaround: enter the address yourself and check the permission.

1. In **Connect to a Mac…**, type the other Mac's name or address. In Terminal, run `osmates remote pair --to <address>`. A VPN address works.
2. If you refused local network access, open **System Settings > Privacy & Security > Local Network** and turn on OSMates.

## Paired Mac is unreachable while asleep

Connections to a paired Mac run in its login session. A sleeping or logged-out Mac doesn't answer.

Workaround: stay logged in on the Mac with the machines. A running machine can keep it awake. See [Keep a machine running while you're away](power.md#keep-a-machine-running-while-youre-away).

## Keychain asks for the pairing key again

Builds from source and Debug builds get a new signature on each rebuild, so Keychain asks again. Your pairings stay saved.

Workaround: follow [Restore access to this Mac's key](remote.md#restore-access-to-this-macs-key).
