# Fix a known problem

Find your symptom here and follow its workaround, or [report the problem](diagnostics.md) if it isn't listed.

The issues run in this order: macOS, Windows, Linux, devices and files, imported machines, network, agents, and other Macs.

## macOS machine breaks after an update

An update inside a machine to macOS 14.8.9, 15.8, 15.8.1, or 26.7.x can break it. The screen stays black, or memory is capped at about 1.75 GB. The machine window and `osmates vm info` say when memory is capped.

Apple fixed it for machines updated to 26.7.2 or 15.8.2 on a Mac with macOS 27.2 or later. A machine that was never updated can still break once.

Workaround: update your Mac first, and keep a snapshot from before the machine's update.

1. Update your Mac to macOS 27.2 or later.
2. Update the machine with **Machine > Update macOS**, which saves a snapshot first. See [Update macOS inside a machine](macos.md#update-macos-inside-a-machine).
3. If the update breaks the machine, revert to its `Before macOS <version>` snapshot.
4. To use the version that breaks, install a new machine from its restore image.

## Private Relay shows your Mac's IP address

In a macOS 27 machine, iCloud Private Relay is reported to show websites your Mac's IP address. See the [Apple Developer Forums report](https://developer.apple.com/forums/thread/847322).

No workaround yet.

## Smart App Control blocks the Windows guest agent

Smart App Control can block the Windows guest agent, which isn't signed.

Workaround: follow [Allow the Windows guest agent](windows-guest-agent.md). It also covers domain and Intune policies.

## Windows program needs a newer OpenGL

Windows has OpenGL 1.1 by default, and some programs need more.

Workaround: install Microsoft's compatibility pack for OpenGL 4.6, as [Use 3D graphics](windows-use.md#use-3d-graphics) explains.

## Windows stalls around snapshots

A snapshot, clone, `osmates run`, or deletion can stall a busy Windows machine with a fragmented disk. After about 40 seconds, reads fail and programs can end. If a critical program ends, Windows stops with bugcheck `0xEF`.

Workaround: shut the machine down before you snapshot, clone, or delete it. To prevent the stall, compact the disk while the machine is stopped.

1. Run `osmates vm info dev` and look for a fragmented disk.
2. Shut the machine down and run `osmates vm compact dev`.

## Windows logs BitLocker errors 24641 and 24629

Windows encrypts drive C: during setup, then logs BitLocker-Driver event 24641 twice at every start. C: still unlocks. With BitLocker on the TPM, it also logs event 24629 at every start. The machine's firmware doesn't clear its memory when Windows restarts.

No workaround yet.

## Windows loses typed letters at the sign-in screen

After about 35 seconds without input, the Windows sign-in screen goes back to its lock screen. The next letters typed only dismiss the lock screen, `osmates vm type` included.

Workaround: run `osmates vm sign-in dev`, which first sends a key that types nothing. If you type another way, send such a key yourself, such as with `osmates vm key dev control`.

## If a read from a Windows shared folder fails

A read can fail with "Error performing inpage operation", mostly when many reads run at once or your Mac is busy. The file on your Mac is fine. The cause is a [virtio-win viofs driver bug](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1659).

Workaround: read the file again, or repeat the folder copy. `osmates vm copy` and `osmates vm clipboard read --files` retry by themselves, but a folder copy can still fail.

## Program in a Windows shared folder won't run as administrator

**Run as administrator** on a program in a shared folder fails before Windows asks for permission. Windows says "The volume does not contain a recognized file system."

Workaround: copy the program to the machine's disk, such as to your Downloads folder, and run it as administrator from there.

## Linux guest isn't using its USB controller

A Linux machine with a display reports that the guest isn't using its USB controller. The guest's kernel has no xHCI driver.

Workaround: use an image from the library, or install a kernel with xHCI support.

## Linux console log has no kernel messages

Images set up with `grubby` or `update-grub`, such as Debian, Ubuntu, and Fedora, log kernel messages from the second start. Others, such as openSUSE and Alpine, may not. A kernel panic then doesn't show in `osmates vm info` or mark the machine `failed`.

Workaround: in the image's boot loader, add `console=hvc0 console=tty0` to the kernel options, in that order, then restart the machine.

## GNOME or KDE picks the wrong scale

With [3D acceleration](linux-graphics.md) on, a Linux desktop learns the display's size and can pick its own scale from it. GNOME keeps 100% in a window of about 800 by 450 or 800 by 500 points. KDE Plasma picks about 130%, or 225% with Retina on.

Workaround: set the scale in the desktop's display settings, or resize the window.

## A camera or microphone doesn't attach

A Linux machine on Apple Virtualization, or a macOS machine, can refuse a USB camera, microphone, headset, or Bluetooth adapter. The attach fails with the reason.

Workaround: attach the device to a Windows machine, or to a Linux server on the OSMates engine. See [Use USB devices](usb.md) and [What each system supports](engines.md).

## Shared folder doesn't report deleted files

On Linux and macOS, a file deleted at the top of a shared folder doesn't notify guest file watchers, such as inotify. Deletions in subfolders do. Windows isn't affected.

Workaround: keep watched files in a subfolder of the share.

## Imported Linux machine has no network

An imported machine gets a new network card. It keeps its MAC address only if the other app's settings gave one. Network settings tied to the old interface or address leave it disconnected, but the guest agent still works.

Workaround: update the guest's network settings for the new interface with `osmates vm exec`. Or create a new machine from the disk, and cloud-init sets up its network. Replace `<file>` with the disk:

```sh
osmates vm create dev --image <file>
```

## Import doesn't detect a running machine

Import refuses a machine that's running, but can't always tell. Some apps leave no lock, and saved memory deep in subfolders can go unnoticed.

Workaround: shut the machine down in its original app before you import it.

## Machine has no network after macOS stops sharing it

On macOS 27.0, the network sharing service can stop answering unless the firewall's stealth mode is on. A machine then doesn't start.

To start a machine before you fix it, see [Start a machine whose network doesn't start](network.md#start-a-machine-whose-network-doesnt-start).

Workaround: run `sudo pfctl -E` in Terminal, then start the machine again. This turns on the packet filter with no rules until your Mac restarts. To fix it for good, turn on stealth mode:

1. Choose **Apple menu > System Settings**, then click **Network** in the sidebar.
2. Click **Firewall** and turn the firewall on.
3. Click **Options**, turn on **Enable stealth mode**, then restart your Mac.

## Shared network has no connection after a VPN turns on or off

Machines on a shared network keep the route your Mac had when the network started. When a VPN turns on or off while they run, they keep an address but lose their connection beyond your Mac. Machines on their own NAT network reconnect by themselves.

Workaround: shut down every machine on the network, then start them again.

## Connections stall when your Mac's MTU is below 1500

Machines send packets of up to 1500 bytes. If your Mac's connection has a smaller MTU, as some PPPoE connections do at 1492, large packets are lost. Connections stall or reset, and HTTPS from Debian 13 or Arch Linux can fail with "Connection reset by peer".

This affects Linux and macOS machines that started with Open access. To let OSMates handle it for one run, start the machine Blocked, then change it to Open. Speed is lower. Turning on MSS clamping in your router's PPPoE or WAN settings fixes every device behind it.

Workaround: lower the machine's MTU to your Mac's.

1. On your Mac, run `route -n get <server>` for a server the machine can't reach. For IPv6, run `route -n get -inet6 <address>`.
2. Read the `mtu` value. If it's 0, run `ifconfig <interface>` and use its `mtu` value.
3. In a Linux machine, run `sudo ip link set dev <interface> mtu <mtu>`. It lasts until the machine restarts.
4. In a macOS machine, choose **Apple menu > System Settings**, click **Network**, then click **Ethernet**. Click **Details**, click **Hardware**, set **Configure** to **Manually** and **MTU** to **Custom**, then enter the value.

## Credential is refused on a machine with Open access

A [granted credential](credentials.md) fails with a 401 on a machine on the OSMates engine with Open access. The program reached the host directly, with HTTP/3 (QUIC) or its own name lookup, such as DNS over HTTPS. The service got the placeholder.

Workaround: set the machine's network access to **Allowed Destinations Only** and allow the credential's hosts. Programs then fall back to HTTPS.

## Machine can't reach port 49152 on your Mac

While a machine has a [granted credential](credentials.md), connections to port 49152 on your Mac get OSMates' certificate revocation list. A `tcp host:49152` rule doesn't change that.

Workaround: run the service on another port.

## Linux controls have no position

Wayland doesn't expose window positions, and GTK 4 gives positions relative to its window. `screen_elements` and `osmates vm elements` return these controls without boxes. On Wayland, no control has one.

Workaround: act on the returned references with `element_action` or `osmates vm act`. Or find text boxes with `screen_text` and click those coordinates.

## GTK 4 checkbox can't be toggled

GTK 4 checkboxes have no accessibility action. They show without `toggle` in `screen_elements` and `osmates vm elements`.

Workaround: find the checkbox's label with `screen_text` and click its box.

## GTK 3 list checkbox can't be toggled

A checkbox in a GTK 3 list shows without `toggle` in `screen_elements` and `osmates vm elements`. It still shows whether it's checked. The autostart list in Session and Startup is one.

Workaround: focus the checkbox with `element_action` and `focus`, or `osmates vm act dev <ref> focus`. Then press Space with `input_actions`, or `osmates vm key dev space`.

## Xfce Settings Manager and Thunar items are missing

These icon views use exo, whose accessibility support doesn't load with GTK 3. Their items don't appear in `screen_elements` or `osmates vm elements`.

Workaround: in Thunar, choose **View > Detailed List**. In Settings Manager, use `set_value` on the search field until one result is left, then press Return with `input_actions`. Or click the item's text box from `screen_text`.

## MCP client can't connect to localhost

The server doesn't listen on IPv6 `::1`. A client that resolves `localhost` to `::1` can fail without trying IPv4.

Workaround: use `http://127.0.0.1:7330/mcp`. See [Serve MCP over HTTP](mcp-http.md).

## Mac isn't found when pairing

**Connect to a Mac** finds Macs on the local network. Both Macs need local network permission, and the other Mac needs **This Network** on. A VPN doesn't carry the announcements.

Workaround: type the other Mac's name or address in **Connect to a Mac**, or run `osmates remote pair --to <address>`. A VPN address works. If you refused local network access, choose **Apple menu > System Settings**, then click **Privacy & Security**. Click **Local Network**, then turn on **OSMates**.

## Paired Mac is unreachable while asleep

Connections to a paired Mac run in its login session, so a sleeping or logged-out Mac doesn't answer.

Workaround: stay logged in on the Mac with the machines. A running machine can keep it awake. See [Keep a machine running while you're away](power.md#keep-a-machine-running-while-youre-away).

## Keychain asks for the pairing key again

Builds from source and Debug builds get a new signature with each build, so Keychain asks again. Your pairings stay saved.

Workaround: follow [Restore access to this Mac's key](remote.md#restore-access-to-this-macs-key).
