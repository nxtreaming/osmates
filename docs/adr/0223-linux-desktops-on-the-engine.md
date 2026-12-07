---
status: accepted
date: 2026-12-04
---

# ADR-0223: Linux desktops run on the OSMates engine on every macOS, with Apple Virtualization a choice

## Context

- From macOS 26.4 ([ADR-0221](0221-current-and-previous-macos.md)), 3D on Apple Virtualization needs
  `VZCustomVirtioDevice`, which is macOS 27. Debian 13 Desktop, Omarchy and Fedora Workstation ran on Apple
  Virtualization only, so on a Mac on 26 they drew in software.
- The OSMates engine has OpenGL through virgl and Vulkan through Venus on 26.4, with the same renderer and render server
  ([ADR-0157](0157-accelerated-linux-graphics.md), [ADR-0193](0193-accelerated-gpu-on-the-engine.md) point 2), and runs
  Linux servers already ([ADR-0187](0187-linux-on-the-engine.md)).
- What a desktop gets on macOS 27, by engine:

  | | Apple Virtualization | OSMates engine |
  |---|---|---|
  | 3D with OpenGL | Yes | Yes |
  | Vulkan | From Linux 7.2 and Mesa 26.2.4 ([ADR-0166](0166-vulkan-through-venus-on-kosmickrisp.md)) | With any kernel, one before 7.2 from the start after its driver was seen ([ADR-0193](0193-accelerated-gpu-on-the-engine.md) point 7); Debian 13's Mesa without a window |
  | Keys and pointer with 3D on | Once the agent runs ([ADR-0175](0175-accelerated-linux-input-through-the-agent.md)) | USB keyboard and tablet from the firmware on |
  | Capture Pointer | No | Yes |
  | Displays | 1 | Up to 4 ([ADR-0188](0188-several-displays-on-the-engine.md)) |
  | 120 Hz | No | Yes ([ADR-0189](0189-120-hz-on-the-engine.md)) |
  | Viewed from another Mac or a browser | X11 only | Host frames, Wayland too ([ADR-0174](0174-remote-view-and-control.md)) |
  | Microphone switch | At the next start | At once |
  | Camera, security key | No | Yes ([ADR-0198](0198-usb-camera-on-the-engine.md), [ADR-0199](0199-fido-security-key-on-the-engine.md)) |
  | The Mac's battery, back and forward buttons | No | Yes |
  | Network activity and the egress switch while running | No | Yes |
  | Rosetta for x86_64 programs | Yes, off by default ([ADR-0134](0134-optional-rosetta-for-linux-programs.md)) | No |
  | Secure Boot | Yes; Debian 13 Desktop takes it by default ([ADR-0167](0167-secure-boot-for-signed-linux-loaders.md)) | No |
  | Suspend and memory in snapshots with 3D on | No | No |

  Shared folders, the clipboard, every agent feature over vsock, nested virtualization, Retina at scale 2 and no TPM
  for Linux are the same on both.
- Measured on a Mac mini M4 Pro on macOS 27, Debian 13 Desktop at 4 CPUs, 4 GiB and 1600 x 900, one machine at a
  time, with the engine's start of [ADR-0227](0227-engine-starts-without-waiting.md). The bounds for the engine on 27
  were glmark2 within 10%, a start within 25% and idle CPU within 2 points. Two runs on 2026-12-04, the second on main
  with the displays of [ADR-0226](0226-displays-extend-one-desktop.md), on a Mac other work loaded (load 4 to 48):

  | | OSMates engine | Apple Virtualization | Engine against Apple Virtualization |
  |---|---|---|---|
  | Start to the agent, first run, mean of 5 | 7.1 s | 6.1 s | 115% |
  | Start to the agent, second run, mean of 10 | 6.1 s | 5.3 s | 115% |
  | CPU over 5 idle minutes, window open, the worker and Virtualization.framework's process, first run | 2.6% | 3.6% | -1.0 points |
  | The same, second run, two sets | 5.8%, 5.1% | 3.9%, 3.6% | +1.9 and +1.5 points |
  | glmark2-es2, first run, two sets of 3 | 3111, 2068 | 2910, 1930 | 107%, 107% |
  | glmark2-es2, second run, 9 and 8 runs in three sets | 2193 | 2301 | 95% (87%, 81% and 135% by set) |
  | fio, 1 MiB sequential and 4 KiB random reads | 7.7 GB/s, 89,000 IOPS | 15.4 GB/s, 363,000 IOPS, through the Mac's cache | not bounded |

  The start holds with margin. Idle CPU holds when both processes count, as they must: Apple Virtualization runs the
  guest's vCPUs in its own process, about 2% here, and its worker idles at 1.7%. The engine's idle CPU is its four vCPU
  threads, 3.6 of 3.8% when read by thread, which is the guest's idle wakeups. glmark2 varied more than the bound: each
  engine's score ranged over a factor of 2 to 3 within three hours on the same Mac, so its means, 95% to 107%, say only
  that neither engine draws clearly faster. glmark2 on the engine at a simulated 26.4 was 3067.
- The engine lacked what a desktop's creation used: a console at `hvc0`, where set-up lines go, installers run gettys
  and Omarchy's console sign-in types; console input; the root disk's name in installer answers; and EDK2 firmware in
  the set-up and installer staging.
- Apple offers Rosetta for Linux only as `VZLinuxRosettaDirectoryShare`, a Virtualization.framework share.

## Decision

1. **The rule.** A Linux machine made for a desktop runs on the OSMates engine on every macOS: Debian 13 Desktop,
   Omarchy, Fedora Workstation 44 and Linux from an ISO. On 26 it is the only engine with 3D; on 27 it gives the rows
   above that Apple Virtualization lacks, within the measured bounds. The default doesn't depend on the Mac's macOS, so
   a machine made on 26 and one made on 27 are the same, and one set of tests and docs covers both. Servers keep Apple
   Virtualization as their default ([ADR-0187](0187-linux-on-the-engine.md) point 2).
2. **Apple Virtualization stays a choice** for each of them, in New Machine, `vm create --engine`, `vm_create`'s
   `engine`, a draft and a spec file, for Rosetta, or on 27 for Secure Boot. On 26 that choice has no 3D: New Machine
   keeps the switch off with "This Mac doesn't offer 3D acceleration on Apple Virtualization, which needs macOS 27 or
   later. The OSMates engine has it.", `vm create` prints the sentence and "The machine is made without it.", and
   `--3d` there is refused with the sentence and "The OSMates engine has it."
3. **Which templates take the choice.** `takesEngineChoice` is Linux, not a template that becomes a template, and a
   cloud image without an installer, a desktop or an ISO installed by hand. `engines` lists the template's own first.
   Server ISOs, `agent-linux`, disk images and imports keep one engine. `VirtualMachineEngineKind.standard(for:
   .linux)` stays Apple Virtualization, so `config.json` records `chosenEngine` for a desktop on the engine
   ([ADR-0187](0187-linux-on-the-engine.md) point 3). A desktop on Apple Virtualization keeps its sound, virtio-snd
   ([ADR-0144](0144-macos-audio-configuration-at-startup.md) point 10).
4. **A console at hvc0.** The engine gives a Linux guest a virtio console (VIRTIO 1.3, 5.3): PCI `1af4:1043`, class
   07:80:00, in the slot after the socket device, port 0 alone, with none of the device's features. Transmitted bytes
   go to the console log; bytes the host sends wait, bounded at 1 MiB, until the driver posts receive buffers; it saves
   its transport, the buffers it holds and the input that waits. A Linux guest on the engine attaches 25 disks at
   most, and 24 with the entropy device of [ADR-0227](0227-engine-starts-without-waiting.md) after the console. The
   kernel's console stays the PL011, which has the earliest messages and the panics that stop a machine,
   and the engine's kernel arguments give hvc0 a size too ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)).
   The fuzz target `virtio-console` covers the device.
5. **One log, line by line.** The PL011 and hvc0 write one console log. Each keeps its own partial line: a whole line,
   ended by CR or LF or cut at a KiB, goes to the log at once, and a partial one after 100 ms of quiet or at the run's
   end, so that a getty's terminal reset never lands inside a set-up line.
6. **Console input on both engines.** `VirtualMachineSpec.consoleInput` runs on either engine through one type,
   `ConsolePrompts`, which reads the console's own output, not the merged log, so that a prompt without a line end
   matches, and types each reply into a pipe on Apple Virtualization or the console's receive queue on the engine.
7. **The root disk's name and console in the answers.** `LinuxRootDisk(engine:)` is `/dev/vda` on Apple
   Virtualization and `/dev/nvme0n1` on the engine, as the installation boot has the root disk alone. Omarchy's,
   Kickstart's, Autoinstall's and Agama's answers take it; Kickstart's `bootloader --append` takes
   `LinuxConsole(engine:)`.
8. **Firmware in staging.** The set-up, installer and by-hand stagings write EDK2's `firmware.fd` and `nvram.bin` for
   the engine. Limine's fallback loader, archinstall's boot entry and shim's `BOOTAA64.EFI` start the installed system
   on a fresh store.
9. **Facts that know the Mac and the template.** `EngineFacts(template:host:)` says what each engine gives the template
   on this Mac, from `HostCapacity.offers`, the template's sound and whether it takes Secure Boot;
   `distinguishing(for:host:)` keeps what the choice changes. Machine Settings' note takes this Mac's macOS too. On
   26.4 the engine's note reads "With the Mac's battery, back and forward mouse buttons, 3D acceleration, a camera, and
   a security key. Without Rosetta."
10. **Existing desktops on Apple Virtualization never change engine.** On 26 they start on the 2D display, as
    ADR-0221 point 4 has it, and Machine Settings, `vm info` and `vm_info` add "Desktops made on the OSMates engine
    have it." Their clones, throwaway runs and templates keep their engine. A copy onto the other engine is a later
    decision.
11. **Tests.** Unit tests inject `HostMacOS` 26.4 and every feature for the rule, the facts and the words. The desktop
    integration rows run on the engine; `OSMATES_LINUX_DESKTOP_ENGINE=virtualization` runs them on Apple
    Virtualization.

## Consequences

- On macOS 26.4 and later, every desktop OSMates sets up has 3D and sound: Debian 13 Desktop, Omarchy and Fedora
  Workstation start with 3D on.
- On macOS 26, a Linux machine has Rosetta or 3D, not both. On 27, a desktop on Apple Virtualization has both.
- The same template makes the same machine on 26 and 27, and a desktop keeps its engine and its 3D when it moves
  between them.
- Debian 13 Desktop on the engine has no Secure Boot until the engine's firmware gives Linux one.
- Fedora Workstation starts with 3D on ([ADR-0204](0204-more-linux-isos-and-installs-by-hand.md) point 2, amended).
  Its first boot ends as systemd hangs hvc0 up for the serial getty, which could refuse the creation's last console
  line; each line is now written again until hvc0 takes it
  ([ADR-0173](0173-linux-installers-from-an-answer-disc.md)). Made with 3D on, it finished on the engine at a simulated
  26.4 and on macOS 27, and on Apple Virtualization on macOS 27, and GNOME drew with virgl each time.
- A desktop made on Apple Virtualization on a Mac on 27 draws in software on 26, until a new desktop replaces it.
- A Linux guest on the engine has one disk fewer, and one more fewer with ADR-0227's entropy device.
- More machines move between Macs on 26 and 27 on the engine, where a saved state with a macOS 27 register starts from
  its disk (ADR-0221 point 5).

## Alternatives

- **Desktops on Apple Virtualization on macOS 27.** It starts them in 87% of the engine's time and keeps Secure Boot
  on Debian 13 Desktop, but gives up the rows above, and the same template would make different machines on different
  Macs, with every check run twice. Before ADR-0227 the engine took 13.5 s against 6.1 s, and this was the default on
  27.
- **Keep Apple Virtualization for desktops and accept 2D on 26.** A desktop without 3D on most supported Macs.
- **The PL011 for set-up lines and the sign-in.** Omarchy's installed system has a getty on `ttyAMA0` only if its own
  command line makes it a console, and the sign-in comes before OSMates' set-up could change it.
- **`console=hvc0` for the kernel on the engine too.** The earliest messages and panics, which the PL011 has, would be
  lost or doubled.
- **virtio-blk on the engine for Linux.** The same disk name on both engines, for a new storage device with its own
  data-integrity work; NVMe on the engine is measured and serves Linux servers already.
- **Rosetta on the engine.** Apple offers it only as a Virtualization.framework share.

## Amendments

- Point 1 is amended by [ADR-0234](0234-ubuntu-desktop-from-the-cloud-image.md) on 2026-12-06: Ubuntu 26.04 LTS
  Desktop runs on the OSMates engine with 3D and sound too, with Apple Virtualization a choice.
- The table's Vulkan row is amended on 2026-12-07 by ADR-0193's amendment of that date: on the engine a desktop whose
  kernel lacks `BLOB_ALIGNMENT`, Debian 13's Linux 6.12 among them, gets 4 KiB pages once its machine saw that driver,
  which for Debian 13 Desktop is its creation's set-up boot, so Venus runs where Apple Virtualization needs Linux 7.2
  and Mesa 26.2.4. Debian 13's Mesa 25.0.7 offers no swapchain on Venus, so a Vulkan window there draws with lavapipe.
  The pages cost a start of Debian 13 Desktop about 0.4 s, 7.5 s where it took 7.1 s on the same Mac, and a few
  percent of work on the guest's processors. A desktop on Linux 7.2 or later, as Omarchy's 7.3, keeps the Mac's 16 KiB
  pages and pays none of it (ADR-0193 point 7).
