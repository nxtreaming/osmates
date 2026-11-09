# Check what you need

Check your Mac, choose resources for each machine and get an installation file.

## Check your Mac

1. Check that you're running macOS 27 or later on a Mac with Apple silicon.
2. Check the free space on the volume that contains your home folder. New Machine shows how much space you need before you click Create.

OSMates uses public Apple APIs. It runs under your account, without root access or a privileged helper.

## See what each machine gets

Every machine runs an Arm64 system. Use the defaults below or choose your own values in New Machine. OSMates refuses values below the minimums.

| System | New machine gets | At least |
|---|---|---|
| Debian 13 (trixie) | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Ubuntu 26.04 LTS | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Fedora 44 Cloud | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 5 GiB disk |
| Debian 13 Desktop | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 2 GiB memory, 16 GiB disk |
| Debian 13 for Agents | 2 CPUs, 1 GiB memory, 8 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| Omarchy | 4 CPUs, 8 GiB memory, 64 GiB disk | 1 CPU, 4 GiB memory, 32 GiB disk |
| Linux from a Disk Image | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| macOS | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 32 GiB disk |
| Windows 11 for Arm | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 64 GiB disk |
| Windows from Another App | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 4 GiB disk |
| Linux from Another App | 4 CPUs, 4 GiB memory, 32 GiB disk | 1 CPU, 512 MiB memory, 4 GiB disk |
| macOS from Another App | 4 CPUs, 8 GiB memory, 64 GiB disk | 2 CPUs, 4 GiB memory, 4 GiB disk |

`osmates vm images` prints the same defaults.

CPUs and memory must also fit within the resources on your Mac. A macOS restore image can require more than the minimums above.

A Linux disk must be at least as large as its disk image. An imported machine keeps its disk size. Its CPU and memory settings come from the original machine, within these limits.

## Get an installation file

- Windows: get the Windows 11 Arm64 ISO from Microsoft and your own license.
- macOS: let OSMates download the newest compatible restore image from Apple, or choose an IPSW file you already have.
- Linux: choose Debian, Ubuntu, Fedora or Omarchy. OSMates downloads the image the first time you use it. You can also use an Arm64 disk image from a file or an HTTPS URL with its checksum.

Next, [install OSMates](install.md) or [create a machine](app.md#create-a-machine).
