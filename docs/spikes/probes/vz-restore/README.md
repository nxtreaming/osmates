# Probe: saved memory of a Linux machine with a display

A single-file program that saves and restores a Debian 13 guest on Virtualization.framework with each set of display
and input devices a Linux machine could have, for point 13 of
[ADR-0079](../../../adr/0079-snapshots-and-machine-settings.md). It is evidence, not product code, and is kept as it
was run on 2026-10-26 and 2026-10-27 (M4 Pro, macOS 27.0.1).

Build it with `swiftc -O -o .build/vz-restore-probe docs/spikes/probes/vz-restore/vz-restore.swift` and sign it with
`codesign --force --sign - --entitlements docs/spikes/probes/vz-restore/ent.plist .build/vz-restore-probe`.

| Arguments | Does |
|---|---|
| `validate` | `validate()` and `validateSaveRestoreSupport()` of every variant's configuration |
| `prepare <work> <disk.img> [kernel arguments]` | clones a cloud image's disk and boots it once with a NoCloud seed that installs a heartbeat on `hvc0`, then powers off |
| `save <work> <variant> [WxH]` | boots the variant, resizes its scanout first if asked, saves, and restores in the same process |
| `restore <work> <variant> <WxH> [start] [as=<variant>] [dir=<folder>]` | restores the save in a new process into a configuration with a scanout of that size; with `start`, boots the disk when the restore is refused |
| `cold <work> <variant> <seconds>` | boots the variant's saved disk and waits for the heartbeat |
| `inspect <work> <disk> <tag>` | boots the prepared disk with another disk read-only beside it and prints what `debugfs` reads there without replaying the journal, as GRUB reads it |

Variants: `none`, `gpu`, `usb` (USB keyboard and pointer), `usb-keyboard`, `usb-pointer`, `both` (`gpu` and `usb`),
`both-xhci`, `usb-xhci`, `xhci` (an xHCI controller alone), `gpu-mac` (Mac keyboard and trackpad), `usbdisk`,
`vinput` (virtio-input through `VZCustomVirtioDevice`), `gpu-vinput`, and for
[ADR-0134](../../../adr/0134-a-linux-machine-runs-x86-64-programs-through-rosetta-when-the-person-turns-it-on.md)
`rosetta` and `both-rosetta`, which add Rosetta for Linux's share after the virtio-fs device as the worker does. The
group run's `validate` with these two answers whether the framework saves a machine with the share; what a guest does
across a save is measured with OSMates itself on a library Debian 13 machine.

The heartbeat prints a marker kept in `/dev/shm`, the boot's identifier, the uptime, the display's mode, the USB and
input devices and the bytes each input device read, so the first line after a resume tells a restored guest from one
that booted, and shows whether keys and pointer moves reached it.

Disks used: the library's `debian-13` image as Debian's `genericcloud` (kernel 6.12.113+deb13-cloud-arm64) and as its
`generic` (6.12.113+deb13-arm64), the latter also with `module_blacklist=xhci_pci,xhci_hcd`, and the library's
`ubuntu-26.04` and `fedora-44`. What they showed is in the ADR.
