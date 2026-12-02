# Requirements

You need macOS 27 or later on a Mac with Apple silicon, plus memory and disk space for each machine.

## Check your Mac

1. Choose **Apple menu > About This Mac** and check that it shows macOS 27 or later.
2. Check the free space on the volume that holds your home folder.

New Machine shows the space a machine needs before you create it. The free-space limits are in [Manage disk space](storage.md#keep-room-on-your-mac).

## What each machine gets

Every machine runs an Arm64 system. New Machine starts at these defaults, and you can lower them to the minimums.

| System | New machine gets | At least |
|---|---|---|
| Debian 13 (trixie) | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Ubuntu 26.04 LTS | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Fedora 44 Cloud | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 5 GiB disk |
| Debian 13 Desktop | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 2 GiB memory, 16 GiB disk |
| Debian 13 for Agents | 2 CPUs, 1 GiB memory, 8 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Omarchy | 4 CPUs, 8 GiB memory, 64 GiB disk | 1 CPU, 4 GiB memory, 32 GiB disk |
| Ubuntu Server 26.04 LTS (ISO) | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 2 GiB memory, 8 GiB disk |
| Fedora Server 44 (ISO) | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 2 GiB memory, 8 GiB disk |
| Fedora Workstation 44 (ISO) | 4 CPUs, 8 GiB memory, 64 GiB disk | 1 CPU, 4 GiB memory, 20 GiB disk |
| CentOS Stream 10 (ISO) | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 2 GiB memory, 10 GiB disk |
| openSUSE Leap 16.0 (ISO) | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 2 GiB memory, 16 GiB disk |
| FreeBSD 15.1 | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 7 GiB disk |
| Linux from a Disk Image | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Linux from an ISO | 4 CPUs, 8 GiB memory, 64 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| macOS | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 32 GiB disk |
| macOS for Xcode | 4 CPUs, 8 GiB memory, 96 GiB disk | 2 CPUs, 8 GiB memory, 64 GiB disk |
| Windows 11 for Arm | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 64 GiB disk |
| Windows from Another App | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 4 GiB disk |
| Linux from Another App | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| macOS from Another App | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 4 GiB disk |

- CPUs and memory can't exceed what your Mac has.
- A macOS restore image can need more than these minimums.
- A Linux disk must be at least as large as its disk image.

`osmates vm images` prints the same defaults.

## Get an installation file

OSMates downloads the Linux, macOS, and FreeBSD systems that New Machine lists. Other systems need a file:

- Windows needs Microsoft's Windows 11 Arm64 ISO and your own license.
- A macOS release other than Apple's newest for your Mac needs its IPSW file.
- Another Linux needs an Arm64 ISO or disk image. A disk image can also come from an HTTPS URL with its checksum.

Next, [install OSMates](install.md).
