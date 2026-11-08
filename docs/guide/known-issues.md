# Fix a known problem

Find a symptom below and try the steps beside it. If it still happens, [collect diagnostics](diagnostics.md) with the machine's name and what you were doing.

## Recover a macOS machine after an update

Updating inside a macOS machine to 14.8.9, 15.8, 15.8.1 or 26.7.x can leave a black screen. It can also limit usable memory to about 1.75 GB, whatever you assigned. This Apple bug still occurs with a host running macOS 27.2 RC.

1. Take a snapshot before updating macOS inside the machine.
2. If the update breaks it, revert to that snapshot.
3. To use the affected version, install a new machine from its IPSW instead.

## Check Private Relay in a macOS machine

Public reports say iCloud Private Relay in a macOS 27 machine exposes your Mac's IP address to websites. See the [Apple Developer Forums report](https://developer.apple.com/forums/thread/847322).

There's no workaround yet.

## Check NAT when your Mac uses a VPN

A full-tunnel VPN can leave a machine on NAT with an address but no connection beyond your Mac. Public reports say macOS NAT can't route through the VPN tunnel without root access. The machine window and `osmates vm info` report this condition.

There's no workaround yet.

## Restore a machine's network after macOS stops answering

On macOS 27.0, the network sharing service can stop answering unless the firewall's stealth mode is on. A machine then stops instead of waiting, or starts without an address. Once the service stops answering, restarting your Mac is the only way to restore it.

1. Open System Settings > Network > Firewall and turn the firewall on.
2. Choose Options and turn on Enable stealth mode.
3. Restart your Mac.

To use it while networking is unavailable, follow [Start a machine whose network doesn't start](network.md#start-a-machine-whose-network-doesnt-start).

## Check battery reporting

Linux and macOS machines don't see your Mac's battery. There's no workaround yet.

Windows mirrors the Mac's battery and charging state. This has only been checked on a Mac without a battery, where Windows sees none. If it differs on your laptop, [send diagnostics](diagnostics.md) and include your Mac's model.

## Check access to USB devices

Connected USB devices aren't passed through to machines. See [device limits](not-yet.md#check-devices-sound-and-graphics).

## Check Windows graphics support

See [Does Windows get 3D?](faq.md#does-windows-get-3d) for the rendering limits and how to add OpenGL 4.6 support.

Games whose kernel anti-cheat refuses virtual machines won't run. There's no workaround for that restriction.

## Allow the Windows guest agent to run

If Smart App Control blocks the guest agent, follow [Allow the Windows guest agent](windows-guest-agent.md). It covers checks in Windows and policies managed through a domain or Intune.

## Retry a failed read from a Windows shared folder

A read can fail with “Error performing inpage operation”, especially during concurrent reads or when your Mac is busy. The file on your Mac isn't affected. This is a [virtio-win viofs driver bug](https://github.com/virtio-win/kvm-guest-drivers-windows/issues/1659).

Read the file again, or repeat the folder copy. `osmates vm copy` for a file and `osmates vm clipboard read --files` retry automatically. A folder copy can still fail.

Code review also suggests a rare read could return incorrect data without an error, though testing hasn't shown this. A driver fix is still needed.

## Keep watched files inside a shared subfolder

On Linux and macOS, deleting a file directly in a shared folder on your Mac doesn't notify guest file watchers, such as inotify. Deletions in subfolders do reach them. Windows isn't affected.

Keep files that need watching in a subfolder of the share. Apple's shared-folder device can't update the top folder's timestamp, which the guest agent needs to notify watchers.

## Prevent Windows disk stalls around snapshots

Snapshots, clones, `osmates run` and deletion can stall a busy Windows machine whose disk is fragmented. Windows can survive a short stall. After about 40 seconds, reads fail and programs can end. If a critical program ends, Windows stops with bugcheck `0xEF`.

1. Run `osmates vm info <machine>` to check the disk.
2. If it reports many pieces, shut the machine down and run `osmates vm compact <machine>`.

You can also shut the machine down before taking a snapshot, cloning or deleting it.

## Check Windows TPM errors

Windows logs TPM-WMI events 1040 and 1041 at every start. The virtual TPM has no endorsement key certificate from a maker Microsoft trusts, so Windows can't attest it.

Features that require TPM attestation don't work. There's no workaround yet.

## Sign in to Windows after the login screen has been idle

After about 35 seconds without a keypress, Windows can lose all letters typed into its password box. This also affects `osmates vm type`.

Use `osmates vm sign-in <machine>`. It sends a non-typing key before the password. If you're typing another way, first send a key such as `osmates vm key <machine> control`.

## Retry a paste into macOS

`osmates vm type --method paste` can time out while your Mac swaps memory. Run the command again.

## Recreate Windows if initial setup missed a step

Windows' first sign-in can finish Setup even if a driver, WinFsp or the guest agent failed to install. The machine then appears in the library without that component.

Delete the machine and create it again.

## Save memory in a Linux machine with a display

If OSMates says the guest isn't using its USB controller, use an image from the library or install a kernel with xHCI support. That driver controls the USB keyboard, pointer and disc.

See [snapshot requirements](snapshots.md#take-and-revert-snapshots) and [suspend limits](snapshots.md#suspend-a-machine) for how OSMates handles a missing driver.

## Get Linux kernel messages in the console log

OSMates uses cloud-init to set the kernel console on images configured through `grubby` or `update-grub`, including Debian, Ubuntu and Fedora. Messages reach the console log from the second boot.

Other images, such as openSUSE and Alpine, may have no kernel messages in `osmates vm logs --source console`. A kernel panic then won't appear in `vm info` or mark the machine `failed`. It stays running, or becomes `stopped` if the guest restarts.

1. Use the image's boot-loader tools to add `console=hvc0 console=tty0` to the kernel options, in that order.
2. Restart the machine.

## Restore networking in an imported Linux machine

An imported machine gets a new network card. It keeps its MAC address only if the source app's settings supplied one. Network settings tied to the old interface or MAC address may leave it disconnected. Reimporting an exported disk can change the MAC address too.

The guest agent still works without networking. Use `osmates vm exec` to update the guest's settings for its new interface. Or create a machine from the disk with `osmates vm create <name> --image <file>` so cloud-init sets up networking.

## Stop a machine before importing it

Shut the machine down in its original app before importing.

OSMates detects the disk lock of a running machine using Apple's Virtualization framework and refuses to import it. Other engines may leave no lock OSMates can detect. Saved memory deeper in a machine's folder than OSMates reads can also go undetected.

## Use Linux controls that have no position

Wayland doesn't reveal window positions. GTK 4 also reports positions within a window when asked for screen positions, including on X11.

`screen_elements` and `osmates vm elements` therefore return these controls without boxes. On Wayland, the whole read lacks positions.

Act on the returned references with `element_action` or `osmates vm act`. Alternatively, use `screen_text` to find text boxes and click those coordinates.

## Toggle a GTK 4 checkbox

GTK 4 gives checkboxes no accessibility action. They appear without `toggle` in `screen_elements` and `osmates vm elements`, so `element_action` can't toggle them.

Find the checkbox label with `screen_text` and click its box.

## Find items in Xfce Settings Manager and Thunar

These icon views use exo, whose accessibility support doesn't load with GTK 3. Their items don't appear in `screen_elements` or `osmates vm elements` and can't be opened by reference.

- In Thunar, choose View > Detailed List to make files appear.
- In Settings Manager, use `set_value` on its search field until one result remains, then press Return with `input_actions`. Or click the item's text box from `screen_text`.

## Connect an MCP client to this Mac

Use `http://127.0.0.1:7330/mcp` for [Remote](remote.md). OSMates doesn't yet listen on IPv6's `::1`. A client that resolves `localhost` to `::1` may fail without trying IPv4.

A machine with Open network access can still reach services on `::1`, so IPv6 loopback isn't a substitute for this address.

## Find a paired Mac

Connect to a Mac… in Settings > Remote discovers Macs announcing OSMates on the local network. Both Macs need local-network permission, the other Mac needs This Network on and both must be on the same network. A VPN doesn't carry these announcements.

1. Type the other Mac's name or address in Connect to a Mac…, or use `osmates remote pair --to <address>`. A VPN address works too.
2. If you previously refused local-network access, open System Settings > Privacy & Security > Local Network and turn on OSMates.

## Reach a Mac that is asleep or logged out

Connections to paired Macs run in your login session. OSMates doesn't keep a Mac awake while waiting for a connection.

Stay logged in on the Mac with the machines. Let a running machine keep it awake, as described in [Keep a machine running while you're away](app.md#keep-a-machine-running-while-youre-away).

## Let OSMates use the pairing key

Builds from source and Debug builds have a different signature after each rebuild, so the keychain may ask again. Pairings stay saved while access is blocked.

Follow [Restore access to this Mac's key](remote.md#restore-access-to-this-macs-key) to answer the question or replace a missing key.

An official build updated in place is expected to keep using its key without asking. That behavior is still being checked.
