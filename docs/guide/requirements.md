# Requirements

OSMates needs macOS 27 or later on a Mac with Apple silicon. This page lists what each kind of machine gets, and the least it runs with.

## Check your Mac

- macOS 27 or later on a Mac with Apple silicon.
- Room on the volume that holds your home folder. The New Machine form shows how much a machine needs before you create it.

OSMates uses public Apple APIs only. It never asks for root and installs no privileged helper.

## See what each machine gets

Every guest is an Arm64 system. A new machine gets the defaults below unless you pick other numbers. OSMates refuses less than the minimums.

| System | New machine gets | At least |
|---|---|---|
| Debian 13 (trixie) | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Ubuntu 26.04 LTS | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Fedora 44 Cloud | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 5 GiB disk |
| Debian 13 Desktop | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 2 GiB memory, 16 GiB disk |
| Linux from a Disk Image | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| macOS | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 32 GiB disk |
| Windows 11 for Arm | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 64 GiB disk |
| Windows from Another App | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 4 GiB disk |
| Linux from Another App | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| macOS from Another App | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 4 GiB disk |

`osmates vm images` prints the same defaults.

A machine's CPUs and memory also stay within what your Mac has. A macOS machine needs at least what its restore image asks for, too. A Linux machine's disk is at least the size of its disk image. A machine from another app keeps its disk's size, and takes its old settings' CPUs and memory within these limits.

## Know what to download

- Windows: the Windows 11 Arm64 ISO from Microsoft, and your own license.
- macOS: nothing. OSMates downloads Apple's newest restore image for your Mac, or installs an IPSW file you have.
- Linux: nothing. The first machine from an image downloads it from Debian, Ubuntu or Fedora. Or bring your own arm64 disk image, as a file or an https URL with its checksum.
