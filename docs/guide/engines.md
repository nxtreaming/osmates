# What each system supports

What a machine can do depends on its system and on the engine that runs it.

OSMates has two engines. The OSMates engine is OSMates' own virtual machine monitor. Apple Virtualization is the one built into macOS.

## Which engine runs a machine

- Windows and FreeBSD run on the OSMates engine.
- macOS runs on Apple Virtualization.
- Linux runs on Apple Virtualization. A Debian, Ubuntu, or Fedora server made from a library image can run on the OSMates engine instead.

Linux desktops, Omarchy, the image for agents, the server ISOs, disk images, and imported machines run on Apple Virtualization only. To put a server on the OSMates engine, choose it when you [create the server](linux.md#run-a-server-on-the-osmates-engine). You can't change a machine's engine later.

## Features by system

| Feature | Windows | Linux server, OSMates engine | Linux, Apple Virtualization | macOS | FreeBSD |
|---|---|---|---|---|---|
| Sound | Yes | Yes | Debian 13 Desktop, Omarchy, and Fedora Workstation | Yes | Yes |
| Microphone switch takes effect | At once | At once | At the next start | At the next start | At once |
| [Your Mac's camera](camera.md) | Yes | Yes | No | No | No |
| [Security key](security-key.md) | Yes | Yes | No | No | No |
| [USB devices](usb.md) | 8 USB 3 and 8 others at once | 8 USB 3 and 8 others at once | With a display, or after a restart | Yes | 8 USB 3 and 8 others at once |
| USB cameras, microphones, and Bluetooth adapters | Yes | Yes | Can be refused | Can be refused | Not tested |
| Your Mac's battery | Yes | Yes | No | No | Yes |
| Back and forward mouse buttons | Yes | Yes | No | No | Yes |
| Processor Name setting | Yes | Yes | No | No | Yes |
| Secure Boot | Always on | No | Yes, a setting | Not applicable | No |
| TPM 2.0 | Yes | No | No | No | No |
| Rosetta for x86_64 programs | Not applicable | No | Yes, a setting | Not applicable | No |
| 3D acceleration | No, drawn in software | Yes, with a display | Yes, with a display | Metal | No |
| Suspend, and memory in snapshots | Yes | Yes, with 3D off | Yes, with 3D off | Yes | Yes |
| Displays | 1 | Up to 4 | 1 | 1 | 1 |
| Nested virtualization, M3 or later | Yes | Yes | Yes | No | No |
| Network activity with Open access | Shown | Shown | Not shown | Not shown | Shown |
| [Credentials](credentials.md) with Open access | Yes | Yes | No | No | No credentials |
| Viewed from another Mac or a browser | Yes | Yes, Wayland too | Yes, except Wayland | Yes | Yes |
| Clipboard with your Mac | Text, images, and files | Plain text | Plain text | Text, images, and files | No |
| Files dragged to or from the window | Yes | No | No | Yes | No |
| Shared folders | Yes | Yes | Yes | Yes | No |

No machine can suspend or keep memory in a snapshot while a USB device from your Mac is attached. A Windows machine also can't on its basic display.

## Other differences

- The OSMates engine sends every key. Apple Virtualization without 3D acceleration sends only the keys an Apple keyboard has.
- On the OSMates engine, a machine's window can capture the pointer.
- On the OSMates engine, a disc goes in or out while the machine runs. On Apple Virtualization, only a macOS machine, one with a display, or one that started with a disc can do that.
- Switch a running machine on Apple Virtualization from Open to Allowed Destinations Only, and it has no network until it restarts. See [Limit what a machine reaches](egress.md).
