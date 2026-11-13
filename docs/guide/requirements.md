# Requirements

OSMates needs macOS 27 or later on a Mac with Apple silicon. Each machine needs its own memory and disk space.

## Check your Mac

1. Choose **Apple menu > About This Mac** and confirm macOS 27 or later.
2. Check the free space on the volume that holds your home folder.

**New Machine** shows the space a machine needs before you click **Create**. The free-space limits are in [Manage disk space](storage.md#keep-room-on-your-mac).

## What each machine gets

Every machine runs an Arm64 system. Change the defaults in **New Machine**, down to the minimums.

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
- A macOS restore image can ask for more than the minimum.
- A Linux disk must be at least as large as its disk image.
- An imported machine keeps its disk size. Its CPUs and memory come from the original machine.

`osmates vm images` prints the same defaults.

## Get an installation file

- **Windows:** download the Windows 11 Arm64 ISO from Microsoft. You need your own license.
- **macOS:** let OSMates download Apple's newest restore image, or choose an IPSW file you already have.
- **Linux:** pick Debian, Ubuntu, Fedora or Omarchy. The image downloads the first time you use it. Or use an Arm64 disk image from a file, or from an HTTPS URL with its checksum.

Next, [install OSMates](install.md).
