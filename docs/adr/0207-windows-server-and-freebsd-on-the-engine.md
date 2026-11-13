---
status: proposed
date: 2026-11-13
---

# ADR-0207: A Windows Server ISO is refused as Windows Server until Microsoft publishes Windows Server for Arm, and FreeBSD runs on the engine from its cloud image without the guest agent

## Context

### Windows Server: what Microsoft publishes

Every page below was read on 2026-11-13.

- Windows Server 2025's hardware requirements ask for a processor "Compatible with x64 instruction set"
  (learn.microsoft.com, "Hardware Requirements for Windows Server", updated 2026-08-10). Arm64 is not named.
- The Evaluation Center offers Windows Server 2025 as an ISO and a VHD, each a "64-bit edition", which "expires in
  180 days" (microsoft.com/evalcenter/download-windows-server-2025).
- The Windows Server Insider preview, build 29683 (Windows Server Insiders forum, 2026-10-12), offers the Long-Term
  Servicing Channel preview "in ISO format in 18 languages, and in VHDX format in English only", and Datacenter: Azure
  Edition as an ISO and a VHDX. No processor is named and Arm64 is not mentioned. It is "pre-release software", "not
  supported in production environments", under the Insider Terms of Use, and expires on 2027-10-15. Its download page
  opens only to a signed-in Insider.
- Asked for Windows Server on Arm64, a Microsoft employee answered in the Windows Server Insiders forum on 2026-02-13:
  "Windows Server 2025 is not available for ARM64, and there are currently no plans for that", and pointed to
  Windows 11 for Arm.
- People who run an Arm64 build of the Insider previews describe Windows Update files assembled into an ISO by tools
  outside Microsoft. Microsoft's own download pages list no Arm64 Windows Server.

### Windows Server: what its media holds

- `26100.1742.240906-0331.ge_release_svc_refresh_SERVER_EVAL_x64FRE_en-us.iso`, 6,014,152,704 bytes, the file the
  Evaluation Center's link gives, was read on 2026-11-13 over HTTP ranges without downloading it whole. Its
  `sources/install.wim` lists four images, all of architecture 9 (x64) and build 26100.1742:

  | Index | `EDITIONID` | `INSTALLATIONTYPE` |
  | --- | --- | --- |
  | 1 | `ServerStandardEval` | `Server Core` |
  | 2 | `ServerStandardEval` | `Server` |
  | 3 | `ServerDatacenterEval` | `Server Core` |
  | 4 | `ServerDatacenterEval` | `Server` |

- Server Core and the Desktop Experience share an edition ID, so an image is told apart by its installation type.
  [ADR-0115](0115-windows-installation-media-and-regional-settings.md) chooses an image by edition ID alone.
- Microsoft names the retail editions `ServerStandard` and `ServerDatacenter`, and an evaluation's edition name
  "includes `Eval`" (learn.microsoft.com, "Convert Windows Server editions and license types", 2026-03-23).
  Windows Enterprise multi-session's edition ID, `ServerRdsh`, also starts with `Server`, on a client image.
- ADR-0115's reader keeps an installation type only as plain letters, digits and hyphens. `Server Core` has a space,
  so it refused every Windows Server ISO as an image list it cannot read.

### Windows Server: what would differ from Windows 11 on the engine

- **Answer file.** Setup takes the same passes and components. Microsoft publishes KMS client setup keys for Windows
  Server 2025 Standard, Datacenter and Datacenter: Azure Edition (learn.microsoft.com, "Key Management Services (KMS)
  client activation and product keys", 2026-04-02). The Insider preview gives keys valid for preview builds only.
- **Server Core.** It has no desktop shell. The first logon's display and keyboard steps, and the agent's window and
  accessibility tools, would have only a console window to work on.
- **TPM and Secure Boot.** Windows Server requires neither: TPM 2.0 and Secure Boot are needed for features such as
  BitLocker and Secured-core server. The engine gives both, so nothing changes.
- **Size.** Windows Server 2025 needs 2 GB of memory, 4 GB recommended for the Desktop Experience, and 32 GB of disk.
  A virtual machine with 1 core and 1,024 MB fails to install. The engine's Windows minimums, 2 processors, 4 GiB and
  64 GiB, cover these.
- **Drivers.** The engine's NVMe disk and xHCI controller take Windows' own drivers. The virtio GPU, network and file
  system drivers OSMates carries are virtio-win's Arm64 builds in `ThirdParty/virtio-win`, signed by Microsoft's
  attestation ([ADR-0042](0042-virtio-net.md)). Microsoft: "Windows Server 2016 and greater only
  loads dashboard signed drivers that successfully pass the HLK tests", and attestation signing "only works on Windows
  10 Desktop and later" (learn.microsoft.com, "Driver Signing Options", 2026-03-23). On Windows Server these three
  would not load: no display driver beyond the firmware's framebuffer, no network and no shares.

### FreeBSD: the image

Every page and file below was read on 2026-11-13.

- `download.freebsd.org/releases/VM-IMAGES/` lists 14.4, 14.5, 15.0 and 15.1 releases and 15.2-BETA1. FreeBSD
  15.1 is the newest release.
- `15.1-RELEASE/aarch64/Latest/` has the arm64 VM images, UFS and ZFS, as qcow2, RAW, VHD and VMDK, each in xz, and
  `BASIC-CLOUDINIT` images, UFS and ZFS, in qcow2 and RAW.
- `www.freebsd.org/releases/15.1R/signatures/` links `CHECKSUM.SHA512-FreeBSD-15.1-RELEASE-arm64-aarch64-vm.asc`. It
  is cleartext-signed: a version 4 RSA signature over SHA-512 by key `8256 3B84 D062 0EDC 0DFB 8641 3897 F2E2 2E65
  AD3F`, Colin Percival's, the 15.1 release engineer, which `docs.freebsd.org/pgpkeys/pgpkeys.txt` publishes. GnuPG
  verified it. The `CHECKSUM.SHA512` beside the images lists the same digests, unsigned.
- `FreeBSD-15.1-RELEASE-arm64-aarch64-BASIC-CLOUDINIT-ufs.raw.xz`, 595,324,072 bytes, has SHA-512 `bd815da7…139db9`
  there, which the download matched. It holds a GPT disk of 6,477,624,832 bytes, 2.14 GiB of it written: an EFI
  system partition, 1 GiB of swap, an empty 1 MiB `config-drive` partition and a 5 GiB UFS root, last.
- `release/tools/basic-cloudinit.conf` and `vmimage.subr` on `releng/15.1` build it: `nuageinit`, `growfs`, `sshd`
  and `firstboot_pkg_upgrade` from the `FreeBSD-base` repository are on, `ifconfig_DEFAULT="SYNCDHCP accept_rtadv"`,
  sshd has `PasswordAuthentication yes` and `UsePAM no`, and the loader boots at once on `comconsole,vidconsole`.
  Root's password is empty, as `etc/master.passwd` has it; sshd keeps `PermitRootLogin no` and
  `PermitEmptyPasswords no`. The disk has `/firstboot`.
- `firstboot_pkg_upgrade` (the `sysutils/firstboot-pkg-upgrade` port) runs once the network is up, upgrades the base
  packages from pkg.FreeBSD.org and asks for a reboot when anything changed. Without the network it fails and the boot
  goes on.

### FreeBSD: its first boot

- nuageinit(7) on 15.1 runs at the first boot alone (rc's `firstboot` keyword). It reads a NoCloud volume of cd9660
  or msdosfs labelled `cidata`, found by its GEOM label in any case, and takes the host name from `meta-data`'s
  `local-hostname`.
- Its user-data is one `#cloud-config` document, or a script; there are no MIME parts. It reads `users` (`name`,
  `groups`, `shell`, `passwd`, `locked`, `ssh_authorized_keys`, `sudo`, `doas`), `ssh_pwauth`, `write_files`,
  `packages`, `runcmd`, `timezone` and `network`. It has no locale or keyboard.
- `users` without `default` makes no `freebsd` account, whose password is `freebsd`. The `nuageinit` script writes the
  files before the network starts; `nuageinit_post_net` installs packages, then makes the accounts.
- nuageinit's `adduser` runs `pw useradd -w none`, an empty password, then `-H 0` with `passwd`. `locked` runs
  `pw lock`, which writes `*LOCKED*`. FreeBSD's sshd without PAM refuses every login to a password that starts with
  `*LOCKED*` (`platform_locked_account`, and `LOCKED_PASSWD_PREFIX` in its `config.h`). `*` alone is no password and
  not locked.
- sudo and doas are packages. nuageinit installs them only through `packages`, which needs the network. su lets a
  member of `wheel` become root (`pam_group` in `/etc/pam.d/su`), and `pam_unix`'s `nullok` takes root's empty
  password without asking.
- resolvconf.conf(5): `name_servers` go before the servers DHCP gives.
- bsdinstall(8) scripts an installation from `/etc/installerconfig` on the installer's own medium. The VM image is
  installed already, and the installer would need its ISO changed.

### FreeBSD: the engine's devices

- EDK2 hands FreeBSD the engine's ACPI tables, as it does Windows and Linux
  ([ADR-0021](0021-hypervisor-acpi.md)).
- `sys/arm64/conf` on `releng/15.1`: GENERIC has `acpi`, `acpi_ged`, `pl011`, `nvme` with `nda`, `virtio_pci`,
  `vtnet`, `virtio_gpu`, `vt_efifb`, `xhci`, `usbhid`, `hkbd`, `efirtc` and `EFIRT`. `hms`, `umodem` and `snd_uaudio`
  are modules devmatch(8) loads; `acpi_button` and `acpi_cmbat` come with `acpi`. `hms` reads 16 buttons and absolute
  axes.
- `uart_dev_pl011` attaches `ARMH0011`, and `uart_cpu_acpi` takes the console from the SPCR: the PL011 the engine
  writes to `serial.log`.
- `gic_v3_acpi` adds an ITS from the MADT and no GICv2m frame, which `gic_acpi` reads for GICv2 alone. The engine's MSI
  frame goes unused, and its PCI functions interrupt through the `_PRT`'s links.
- The clock is EDK2's RTC through EFI runtime services, which `efirtc` reads and the engine's PL031 backs.
- The GED's `PWRB` is a control method power button, whose press `acpi_button` turns into a shutdown.
- FreeBSD's `virtio_console` registers no kernel console. On Virtualization.framework, whose serial port is a virtio
  console, FreeBSD's console would reach only the display.

### FreeBSD: the guest agent

- `sys/dev/virtio` on `releng/15.1` and on `main` has balloon, block, console, gpu, mmio, network, p9fs, pci, random,
  scmi and scsi: no socket device. `sys/sys/socket.h` has `AF_HYPERV`, Hyper-V's sockets, and no `AF_VSOCK`.
- Rust 1.98.1, which `osmates-agent` pins, lists `aarch64-unknown-freebsd` at tier 2 with host tools, so rustup has
  its standard library. A link on the Mac needs FreeBSD's libc and crt files, from `base.txz`, and an LLD.
- The agent's Unix transport is vsock ([ADR-0016](0016-guest-agent.md)). Its serial transport, with the DTR and DCD
  handshake, is Windows' (`src/serial.rs`, [ADR-0028](0028-windows-guest-agent.md)). 215 `target_os = "linux"` points
  in 34 of its files hold Linux's services: systemd and OpenRC units, `/proc`, AT-SPI, X11 capture and others.
- umodem(4) binds the engine's USB serial port, of the CDC Abstract Control Model, as `/dev/cuaU0`, and ucom(4)
  carries its DTR and DCD.

## Decision

### Windows Server

1. OSMates installs no Windows Server. Microsoft publishes no Windows Server for Arm64 that a person can get as an
   ISO or VHDX, and says it has no plans to. There is no catalog entry, creator choice or answer file for it.
2. The creator reads a Windows Server ISO the person hands like any Windows ISO, before its copy, and refuses it as
   Windows Server when nothing in it installs and every image is a server's:
   - An image is a server's when its edition ID starts with `Server`, without case, and its installation type is
     not `Client`. `ServerRdsh` stays a client.
   - The reader keeps `Server Core`, the one installation type with a space, and still refuses any other text with
     one.
   - For x64, the reason says it is Windows Server for x64 PCs, or its evaluation, that Microsoft publishes Windows
     Server for x64 only, and that a Mac runs Windows for Arm.
   - For Arm, the reason says OSMates installs Windows Server once Microsoft publishes it for Arm, and Windows 11
     until then.
   - Both offer Microsoft's Windows 11 for Arm64 page, as every refused Windows ISO does.
3. Windows Server is told apart before the processor, build and edition checks, whatever its build.
4. When Microsoft publishes Windows Server for Arm64, this ADR is amended with what the media holds. These points
   stand from what is known now:
   - The edition choice keys on the edition ID and the installation type, with Server Core and the Desktop
     Experience as separate choices.
   - The answer file takes the Server editions' KMS client setup keys, or the preview's keys.
   - The first logon's display and keyboard steps run only on the Desktop Experience.
   - The virtio drivers need HLK-tested Arm64 builds signed for Windows Server, since Server loads no
     attestation-signed driver.

### FreeBSD

5. **The image.** `freebsd-15.1`, "FreeBSD 15.1", is the UFS `BASIC-CLOUDINIT` image, RAW in xz. Its digest comes at
   each download from the signed `CHECKSUM.SHA512` on www.freebsd.org, checked with the release engineer's key, pinned
   as `VendorKey.freeBSD15`. `ImageFormat.xz` names RAW in xz for the unpacker, which read it before only by its
   content. `GuestImage.system` says which system an image holds.
6. **A fourth system.** `GuestOperatingSystem.freeBSD`. OSMates' own engine is its only engine, the one with a PL011
   console. It has NVMe, virtio-net, the virtio GPU, xHCI's keyboard, tablet and mouse, the USB audio device, the
   battery and memory snapshots. It has no Rosetta, Secure Boot, 3D acceleration or TPM. Usage statistics count its
   machines as `freeBSD`, with no image ([ADR-0126](0126-optional-crash-reports-and-usage-statistics.md) point 7).
7. **The template.** 4 CPUs, 4 GiB and 32 GiB, and a 1280x800 display for its console. At least 1 CPU, 512 MiB, as
   for Linux's cloud images, and 7 GiB, the image's disk. It takes the person's SSH keys, and no password, locale,
   user-data or engine. Its machine boots the engine's EDK2 from its bundle as a Linux machine on the engine does
   ([ADR-0187](0187-linux-on-the-engine.md) point 4), with its root disk and a read-only seed disk.
8. **The first boot.** The creation downloads, checks and unpacks the image, grows the disk, writes the seed and boots
   nothing. `NuageinitSeed` is the cidata disc: `meta-data` with the instance and host name, and one `#cloud-config`
   user-data:
   - the account, with the request's name, `/bin/sh`, `wheel`, the password `*` and the person's keys;
   - `ssh_pwauth: false`;
   - `/etc/resolvconf.conf` with the Mac's DNS servers, as the Linux seed has them.

   It has no network-config, so the image's DHCP on every interface stays, and no packages. A clone gets a seed of its
   own, which only a disk that never started reads.
9. **No guest agent.** `GuestOperatingSystem.hasGuestAgent` is false for FreeBSD. The worker never connects to one.
   Guest requests, waits for the agent, `vm exec`, files, the clipboard and the diagnostics' guest log end at once
   with the reason. `osmates ssh` and the app's Open in Terminal refuse with the account and where its address
   shows. Shares, port forwards, the watchdog, a password and a sign-in are refused. The engine gives FreeBSD no
   virtio socket device, as for Windows: the USB serial port every engine machine has is the transport an agent
   would take there.
10. **What works.** The window, the screen and input tools, the serial console in `vm logs`, ssh with the person's keys
    to the address DHCP gave, which the console prints after "bound to", Shut Down through the power button,
    snapshots, suspend and clones. A grown disk says to run `service growfs onestart`.

## Consequences

### Windows Server

- A Windows Server ISO gets a reason that names it. Before, Microsoft's ISO was refused as an image list OSMates
  cannot read, an Arm64 build with only Desktop Experience images as holding no Windows 11 edition, and an x64
  evaluation as Windows 11 Enterprise's evaluation.
- An edition ID that starts with `Server` on an image that is not a client reads as Windows Server. A future client
  edition named that way would need its installation type to be `Client`, as `ServerRdsh`'s is.
- The reader's line carries the new reason with its processor bounded, as for the other reasons.

### FreeBSD

- A FreeBSD 15.1 machine is made in one step without a question. Its first start upgrades FreeBSD's base packages
  when the network reaches pkg.FreeBSD.org, and restarts once when it did.
- Without the agent: no `vm exec`, file copies, clipboard, shares, port forwards, workspaces or CI runners, and no
  `osmates ssh`. Agents drive it through its screen and input.
- A FreeBSD machine restored from saved memory keeps the clock it was saved with, since no agent sets it.
- A clone keeps its source's host name and SSH host keys: nuageinit runs once, at the first boot.
- Root's empty password signs in at the console, as FreeBSD's image ships it. sshd refuses root and empty passwords.
- The machine types on US, with no agent to say its layout.
- A new FreeBSD release changes the catalog's URLs and key.
- A usage report names `freeBSD` as a system. The site refuses a system it does not list, so `SYSTEMS` in the
  osmates.com repository's `worker/reports/schema.ts` gains `"freeBSD"` before an app with FreeBSD ships; until then
  a Mac with a FreeBSD machine has its usage reports refused.
- `GuestOperatingSystem` names `freeBSD` in the published output schemas that have it. `tools/list` stays as it was:
  full's is 62,234 of [ADR-0120](0120-mcp-tool-list-size-budget.md)'s 64,000 bytes, with the same digest.

## Alternatives

### Windows Server

- **Install an Arm64 Insider build from Windows Update files assembled by another tool.** Not media Microsoft
  publishes; the build is pre-release, not for production, and expires; and the virtio drivers would not load.
- **Run x64 Windows Server.** The engine runs Arm64 guests on Hypervisor.framework and emulates no x64 processor.
- **Keep the old refusal.** It told the person their ISO was unreadable or the wrong Windows 11, not what to get.

### FreeBSD

- **The installer ISO with bsdinstall's `installerconfig`:** the script goes on the installer's own medium, so the ISO
  FreeBSD signed would change, for the system the VM image already is.
- **The ZFS image:** ZFS's cache takes more memory; UFS grows the same way with growfs.
- **qcow2 in xz:** the same disk in a second container.
- **Virtualization.framework too:** FreeBSD's console would reach no serial log there, and OSMates has not run it
  there. The capability table and `choices(for:)` let a later change add it.
- **Building the agent for FreeBSD now:** it needs a serial transport for FreeBSD, an rc.d service and FreeBSD's side
  of the agent's Linux modules, none of it run in a guest yet. The engine already gives the transport it would take.
- **sudo or doas from `packages`:** they need pkg.FreeBSD.org at the first boot. su through `wheel` needs nothing.
- **Locking root's password:** with no sudo, root would have no way in.
- **`osmates ssh` without the agent:** the address from the DHCP lease the egress filter sees, a host key the seed
  carries and the machine's key in the account would do it. That is a change of its own.

Tests: `WindowsImageFileTests.readsWindowsServersList`, `WindowsImageFileTests.refusesWindowsServer`,
`WindowsImageFileTests.tellsWindowsServerFromAClientByItsEditionID`,
`WindowsImageFileTests.keepsServerCoreAloneOfSpacedTypes`, `WindowsImageFileTests.saysWhyMediaCannotInstall`,
`WindowsImageFileTests.aChildGivesOnlyTheReadersReasons`, `WindowsMediaTests.windowsServerSaysWhatMicrosoftPublishes`,
`WindowsMediaTests.holdsWindows`, `ExplanationTextTests.aRefusalBeforeTheCopyHasNoResume`,
`MachineCreatorOpenedFileTests.showsAWrongWindowsISOOnTheWindowsForm`,
`IntegrationTests.Library.refusesWindowsMediaItCannotInstall`, `NuageinitSeedTests`, `FreeBSDImageChecksumTests`,
`MachineTemplateTests.theFreeBSDTemplateRunsItsCloudImageOnTheEngine`,
`MachineTemplateTests.listsTheCloudImagesADiskImageMacOSAndWindows`, `MachineLibraryFreeBSDTests`,
`ImageUnpackerTests.takesTheCatalogsRawInXZ`, `ClipboardTests.sharingDirections`,
`UsageDayTests.countsFreeBSDMachinesUnderTheirOwnSystem`,
`FileMachineStoreTests.putsNoGuestAgentOnANuageinitSeed`,
`IntegrationTests.FreeBSDOnTheEngine`.
