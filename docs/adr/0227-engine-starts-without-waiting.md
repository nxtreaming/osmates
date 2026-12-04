---
status: accepted
date: 2026-12-04
---

# ADR-0227: The engine starts the first boot option at once and gives Linux an entropy device

## Context

- Debian 13 Desktop started to its agent in 13.5 s on the OSMates engine and in 6.1 s on Apple Virtualization, outside
  the 25% that [ADR-0223](0223-linux-desktops-on-the-engine.md) set for desktops on the engine on macOS 27.
- Each phase of a start, from the console's lines stamped with the Mac's time as they arrived and the guest's own clock
  and journal read through the agent after it. Mac mini M4 Pro, macOS 27, Debian 13 Desktop at 4 CPUs and 4 GiB, means
  of 5 starts with the window closed:

  | Phase | OSMates engine | Apple Virtualization |
  |---|---|---|
  | `vm start` to the firmware's first line: the worker and the machine | 1.6 s | 2.4 s in all to the kernel, as its firmware prints nothing |
  | Firmware to its first boot option | 6.3 s | |
  | Boot option to the kernel: shim, GRUB at a 0 s timeout, the kernel's load | 0.4 s | |
  | Kernel to systemd | 0.8 s | 0.7 s |
  | systemd to the agent's unit | 3.6 s | 2.0 s |
  | The agent's unit to the end of `vm start --wait agent` | 0.8 s | 0.9 s |
  | Total | 13.5 s | 6.1 s |

- The firmware waited 5 s for a key. ArmVirtQemu sets its front page timeout at every boot from QEMU's boot menu item
  (`FW_CFG_BOOT_MENU`, 0x000E) and `etc/boot-menu-wait`. With no item it takes `PcdPlatformBootTimeOut`, which reads
  the `Timeout` variable, 5 on a new variable store (`QemuBootOrderLib.c`, `GetFrontPageTimeoutFromQemu`, and
  `ArmVirtQemu.dsc` of edk2 2025.02-8+deb13u1). The guest read `Timeout` as 5.
- The kernel's random pool waited for jitter entropy: "crng init done" at 2.4 s and "KASLR disabled due to lack of
  seed". `cloud-init-main` started only then, and the agent's unit follows it through `sysinit.target`. Apple
  Virtualization gives Linux a virtio entropy device, from which the EFI stub seeds the pool and KASLR before the kernel
  starts, so the pool is ready at 0 s there. The firmware's `VirtioRngDxe` makes `EFI_RNG_PROTOCOL` of any such device.
- The rest of the systemd phase is `systemd-networkd-wait-online`, the same unit on both engines.
- The idle CPU in ADR-0223, 4.6% against 1.9%, counted the guest's vCPUs on the engine, which run in the worker, and
  not on Apple Virtualization, where they run in Virtualization.framework's own process. Counted for both, over 5 idle
  minutes with the window open at 1600 x 900: 2.2% for the engine's worker, and 3.6% on Apple Virtualization, 1.7% in
  the worker and 1.9% in the framework's process.

## Decision

1. **No wait at the boot manager.** The engine's fw_cfg serves the boot menu item as 1 and `etc/boot-menu-wait` as
   0 ms, as QEMU's `-boot menu=on,splash-time=0`, for every guest. The item is on only so that the firmware reads the
   wait: the front page timeout and the `Timeout` variable are 0 at every boot, an existing machine's too.
   `BootManagerWait` holds both, and the file comes after the others in fw_cfg's directory.
2. **A virtio entropy device for Linux** (VIRTIO 1.3, 5.4). PCI `1af4:1044`, class `ff0000` as QEMU's
   `virtio-rng-pci`, with the subsystem `1af4:1101` as every function ([ADR-0057](0057-device-ids.md)), no features of
   its own, and one request queue of 64 entries. Each request is filled when the driver posts it, with up to 64 KiB of
   `arc4random_buf`, so the device holds none and saves only its transport. It takes the slot after the console, so a
   Linux guest on the engine attaches 24 disks at most. The fuzz target `virtio-entropy` covers it. Windows and FreeBSD
   get none: OSMates installs no `viorng`, and FreeBSD's guests have neither the socket device nor the console.

## Consequences

- Measured the same way after both; the host's load was 5 to 18 across the sets:

  | Start to the agent, mean of 5 | Before | After |
  |---|---|---|
  | OSMates engine, macOS 27 | 13.5 s (13.8, 13.8, 13.1, 13.5, 13.5) | 7.1 s (8.1, 6.6, 7.4, 6.8, 6.5) |
  | OSMates engine, simulated 26.4 | 14.7 s (13.8, 19.3, 13.7, 13.6, 13.0; one waited 6 s for DNS) | 7.4 s (7.0, 7.9, 7.1, 7.2, 8.0) |
  | Apple Virtualization, macOS 27 | 6.1 s (6.7, 6.2, 5.7, 6.0, 5.7) | 6.1 s (5.9, 5.9, 5.8, 7.4, 5.5) |

  The engine takes 115% of Apple Virtualization's time. The firmware's phase is 1.2 s, the systemd phase 2.1 s against
  Apple Virtualization's 2.1 s, and the pool is ready at 0 s with KASLR on.
- A second run the same evening, on main with [ADR-0226](0226-displays-extend-one-desktop.md)'s displays, two sets of
  5 starts each in turn at a load of 4 to 6: 6.1 s on the engine (6.2, 6.0, 6.6, 5.9, 5.5, 6.3, 6.5, 5.6, 6.3, 6.4)
  and 5.3 s on Apple Virtualization (5.6, 4.8, 4.7, 5.4, 4.7, 6.6, 5.5, 5.7, 5.1, 5.1), 115% again. The engine's
  phases: its firmware's first line at 0.9 s, the boot option 1.2 s later, the kernel 0.8 s, systemd 0.7 s, the agent's
  unit 2.1 s against Apple Virtualization's 2.2 s. KASLR was on and the pool ready at 0 s at every start on both.
- Idle CPU and glmark2 against Apple Virtualization are in ADR-0223's table, for both runs.
- Windows and FreeBSD boot the same firmware, so their starts lose the same 5 s (inferred, not measured).
- No key opens the firmware's front page from the machine's window, as none is waited for. A guest still opens it at
  its next start through `OsIndications`, which the firmware offers (`OsIndicationsSupported` 0x41): Debian 13 Desktop
  on the engine showed it after `systemctl reboot --firmware-setup`. GRUB's menu and an installer's boot menu take keys
  as before.
- With these, ADR-0223's bounds hold on macOS 27, so desktops run on the engine on every macOS.

## Alternatives

- **`Timeout` set to 0 in `nvram.bin` at staging.** Only new machines, and a guest's `efibootmgr -t` changes it; the
  firmware takes fw_cfg's wait at every boot.
- **EDK2 built with `PcdPlatformBootTimeOut` at 0.** OSMates takes Debian's build ([ADR-0018](0018-hypervisor-engine.md))
  and builds none.
- **Arm's TRNG firmware interface (DEN0098) through the engine's HVC calls.** No device, but Linux takes it only after
  SMCCC 1.1's discovery, which also asks for the Spectre workarounds' calls; Apple Virtualization's device and the
  firmware's `VirtioRngDxe` already fit.
- **The agent's unit before cloud-init's network.** It would start earlier on both engines alike, and the creation's
  set-up expects cloud-init's account and network first.
