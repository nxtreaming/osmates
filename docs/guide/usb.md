# Use USB devices

Attach a USB drive, a security key or another USB device of your Mac to a running machine.

## Before you start

- The machine runs. macOS gives devices only to a running machine.

## Give a device to OSMates

macOS decides which app gets a USB device. You choose once for each device.

1. Start a machine.
2. Plug the device into your Mac.
3. In the menu bar, open the **Virtual Machine Accessories** menu.
4. Choose the device for OSMates.

The device now shows in the list of every running machine.

## Attach a device

1. Open **Machine Settings… > USB**.
2. Click **Attach** next to the device.

The guest sees the device as if you plugged it in. The machine remembers it and attaches it again whenever it comes back.

In a machine window, choose **I/O > USB Devices**, then choose the device.

In Terminal:

```sh
osmates vm usb list <machine>
osmates vm usb attach <machine> 0781:5581
```

When two devices have the same ID, the list shows each one's serial. Add `--serial <serial>` to pick one.

## Detach a device

A program in the guest that uses the device loses it. Eject a drive in the guest first.

1. Open **Machine Settings… > USB**.
2. Click **Detach** next to the device.

The machine forgets the device. To forget a device that isn't plugged in, click **Forget** under **Remembered**.

In Terminal:

```sh
osmates vm usb detach <machine> 0781:5581
```

## Devices a machine refuses

- A machine set to **Allowed Destinations Only** or **Blocked**, and an agent sandbox, refuse devices that could be a network adapter. These have a communications, CDC data, wireless controller or vendor-specific interface. Many USB Ethernet adapters are vendor-specific.
- Cameras, microphones and other devices with isochronous endpoints show a warning first. Windows machines and Linux machines on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine) refuse them. Other machines may refuse them.
- A Linux machine without a display that doesn't run on OSMates' own engine has a USB controller only when it starts with a disc or a remembered device. Attach the device, then shut the machine down and start it again.

## Limits

- A machine with a USB device attached can't suspend or save its memory in a snapshot. Detach the device first. Automatic snapshots save only the disks.
- A device goes to one machine at a time. Detach it from one machine before you attach it to another.
- A Windows machine or a Linux machine on OSMates' own engine takes up to 8 USB 3 devices and 8 other USB devices at once. Detach one to attach another.
- A memory card in your Mac's own SD slot isn't a USB device. A USB card reader passes through with its card.
