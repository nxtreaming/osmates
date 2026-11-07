# ADR-0090: Linux machines come from any arm64 UEFI disk image, by file or URL, with the person's user-data

- Status: accepted. Roadmap LX-01.
  - Amends points 1 to 5 and 7 of [ADR-0015](0015-linux-machines-from-cloud-images.md): besides the catalog, a
    machine comes from a disk image the person hands over or names by an https URL, verified by a checksum the person
    gives, with no vendor host and no pinned key; such images share the catalog's cache; every image unpacks in
    `osmatesd --unpack-image`, a process of its own; the qcow2 reader takes extended L2 entries, and the qcow2, tar and
    xz readers bound every field; a machine's disk is at least its image's size, rounded up to a MiB; the seed carries
    `osmates-install` and joins the person's user-data to OSMates' in a MIME multi-part document.
  - Amends point 7 of [ADR-0016](0016-guest-agent.md): the per-boot script installs the agent as a systemd unit or
    an OpenRC service, writes the unit itself, and repairs the account's shell, password lock and admin rule.
  - Amends point 6 of [ADR-0040](0040-guest-agent-updates-itself.md): under OpenRC, supervise-daemon starts the new
    agent.
  - Adds `checksum` and `user_data` to `vm_create`, and paths and URLs to its `image`, in point 1 of
    [ADR-0036](0036-mcp-surface.md); no tool is added.
  - Adds a choice to the creator of [ADR-0047](0047-library-window-and-machine-creator.md) point 10, and a handed
    disk image to its point 11.
  - Adds `osmatesd --unpack-image` beside the lookup process of
    [ADR-0068](0068-the-newest-restore-image-is-looked-up-in-a-process-of-its-own.md).
  - Amends the Accounts paragraph of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): where an image has
    doas, the account also gets a doas rule.
  - Point 10 was amended on 2026-10-27, after group run 4, where Fedora 44 kept the machine's name for its host name
    under the person's `hostname`: where cloud-init prefers the FQDN, the person sets it, or turns the preference
    off.
  - Point 11 was amended on 2026-10-27: Debian 13 nocloud's first boot asks systemd-firstboot's questions before its
    login prompt.
  - Point 11 was amended on 2026-10-28, after group run 5: Return at systemd-firstboot's root password question, as at
    the others, sets none and locks root, whom the image otherwise lets in without one, so the login then asks for a
    password that does not exist. A person gives root a password there, as `runsAnImageWithoutCloudInit` now does.
  - Point 7 is amended by
    [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md):
    osmatesd's executable has a third child, `--read-windows-media`.
  - Amended by
    [ADR-0134](0134-a-linux-machine-runs-x86-64-programs-through-rosetta-when-the-person-turns-it-on.md):
    the per-boot script also writes and enables `osmates-rosetta.service` on a systemd guest, which runs
    `osmates-agent rosetta` at each boot before `sysinit.target`.
  - Points 7 and 8 are amended by [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md):
    `osmatesd --import-machine` is a child beside `--unpack-image`, the three image children start through one runner
    with only the descriptors they read, and the boot check reads long names and finds the Windows Boot Manager; a file
    inside the library is no disk image to start from.
  - Point 10 is amended by [ADR-0136](0136-a-desktop-machine-is-debian-with-xfce-set-up-in-its-creation.md): a desktop
    template's parts join OSMates' part of the seed after the person's, and the desktop's set-up runs after their
    `runcmd`.
  - Points 8 and 11 are amended by
    [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
    on 2026-11-03: an imported Linux disk passes the same boot check, its boot entry only refused with the command to
    add the removable loader; `osmates-install` also runs from the OSMATES disc, finds its files beside itself when run
    by that name, and without an account name touches no account.
  - Point 12's App line is amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 part 7): Linux from a Disk Image takes a file, chosen or dropped, and no URL; the
    checksum's Use button and the User Data row are cut from the app for the first beta, each a "bring back" task in the
    roadmap. The CLI's `--image <URL> --checksum` and `--user-data` and MCP's `image`, `checksum` and `user_data` keep
    them. Evidence: `MachineCreatorModelTests.noChoiceSendsAURLOrUserData`.
- Date: 2026-10-27
- Evidence:
  - Unit tests: `DiskImageFormatTests`, `EFIBootCheckTests` (disks built in memory: GPT, MBR, hybrid MBR, logical
    partitions and a bare FAT volume, FAT12, FAT16 and FAT32, the entries EDK2 drops, a header whose backup lies past
    the image, a stale GPT header over an MBR, volumes EDK2's FAT driver does not mount, a looping directory, and each
    refusal), `ImageChecksumTests`, `GuestUserDataTests`, `CloudInitSeedTests`, `QCOW2ReaderTests` (fixtures for
    extended L2 entries, zstd, an external data file, internal snapshots, 4 KiB compressed clusters and a resized
    image, each equal to `qemu-img convert -O raw` of it; encryption, the corrupt bit and subcluster bitmaps set in a
    copy; crafted headers and tables), `TarReaderTests`, the `qcow2`, `tar` and `xz` fuzz targets of
    [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md), with the same 10,000, 5,000 and 5,000
    seeded mutations in `make test` and their seeds in `Packages/OSMatesKit/Fuzz`,
    `ImageUnpackerTests` (also the child, `OSMatesUnpackerProbe`, through its parent: its line and status, and a
    cancel that ends it and the `diskutil` it runs), `ASIFImageTests` (diskutil only, no machine), `ImageCacheTests`,
    `ImageDownloadTests`, `MachineRequestValidationTests`,
    `MachineCreationTests`, `MachineTemplateTests`, `MachineLibraryDiskImageTests`, `FileMachineStoreTests`,
    `VirtualMachineSupervisorTests`, `JobQueueTests`, `AgentGateTests`, `VirtualMachineToolboxDiskImageTests`,
    `ToolSchemaTests`, `MachineCreatorModelTests`.
  - `VendorImageTests` on 2026-10-27, on the host with no machine: Fedora 44's, Alpine 3.24.3's and openSUSE Leap
    16.0's qcow2 unpacked to the same bytes as `qemu-img convert -O raw` (22.9 s, 0.3 s and 7.1 s), and an ASIF image
    `diskutil` made from Debian 13's genericcloud RAW unpacked to that RAW (110 s); the boot check found
    `\EFI\BOOT\BOOTAA64.EFI` on each. Through the catalog's path, Ubuntu 26.04's compressed qcow2 `.img` and Debian
    13's genericcloud GNU sparse tar.xz unpacked to the same bytes as `qemu-img convert -O raw` and `tar -xS` (6.6 s
    and 9.8 s).
  - Written, not run yet: `IntegrationTests.CustomImages`. Its results are recorded here after the merge.
  - Point 11's amendment of 2026-10-28: `CustomImages.runsAnImageWithoutCloudInit`, run in the group run on main.
  - A probe on 2026-10-27 on main's build (c91aecb), a Fedora 44 machine from `CustomImages`' URL with its MIME
    user-data (cloud-init 25.3, NetworkManager 1.56.0, systemd 259.5): `hostname`, `hostnamectl --static` and
    `/etc/hostname` held the machine's name, not person-host, 60 s after the first boot too; the merged cloud-config
    held `hostname: person-host`, cloud-init's `set-hostname` record the machine's name as `fqdn` and person-host as
    `hostname`, and `distros/rhel.py` sets `prefer_fqdn = True`, which `_select_hostname` takes over a `hostname`. The
    seed held the name in `meta-data`'s `local-hostname` only. `cloud-init status` said `degraded done` for the local
    stage's `hostnamectl`, which failed without D-Bus before the network stage's took. NetworkManager, at its default
    hostname mode, left the static name alone. With `prefer_fqdn_over_hostname: false` added to the same user-data, a
    second machine was person-host.
  - Probes of 2026-10-26 and 2026-10-27 on macOS 27: range reads of ten vendor images (Context); a 256 MiB RAW turned
    into ASIF and back with `diskutil image create from` kept its SHA-256; no volume mounted and no disk node appeared
    while an ASIF was converted; an encrypted image starts with `encrcdsa`, and `--stdinpassphrase` with empty input
    fails at once instead of prompting; a shadow file converts alone. Alpine 3.24.3's cloudinit qcow2 and openSUSE Leap
    16.0's Minimal-VM Cloud qcow2, as RAW, booted from `\EFI\BOOT\BOOTAA64.EFI` with an empty variable store; cloud-init
    applied a MIME seed with the person's part first and OSMates' last with `merge_how`, both users present; the
    install script ran from the seed by hand and under OpenRC, where supervise-daemon started the agent again 2.5 s
    after a `kill -9`; Alpine's sshd refused the account's key until its `!` password became `*`; a rule in
    `/etc/doas.d` and one in `/etc/doas.conf` both worked; Alpine's ENI renderer dropped network-config's name servers;
    neither image wrote the kernel's messages to `serial.log`.
  - QEMU's `docs/interop/qcow2.rst`, `block/qcow2.h` and `block/qcow2-cluster.c`; EDK2's `UefiSpec.h`, `PeImage.h`,
    `Mbr.h`, PartitionDxe's `Gpt.c` and `Mbr.c`, and `BmBoot.c`; Microsoft's FAT specification and PE format;
    cloud-init's `handlers/cloud_config.py`, `mergers/m_dict.py`, `mergers/m_list.py`, `user_data.py`,
    `handlers/__init__.py`, `distros/ug_util.py`, `distros/__init__.py` and `config/cloud.cfg.tmpl`; OpenRC's
    `supervise-daemon.c`; Alpine's doas and cloud image configurations; shadow's `useradd.c`; OpenSSH's `auth.c`;
    `diskutil(8)` and `hdiutil(1)` of macOS 27; the macOS 27 SDK's Virtualization, DiskImageKit, Foundation and
    Compression interfaces.

## Context

The catalog has Debian 13, Ubuntu 26.04 and Fedora 44 (ADR-0015). People bring other images: another distribution,
a release the catalog lacks, an image they built. Ten vendor images read on 2026-10-26:

| Image | Format | Virtual size | Boot |
|---|---|---|---|
| Ubuntu 26.04 `server-cloudimg-arm64.img` | qcow2 v3, 64 KiB clusters, deflate-compressed | 3.5 GiB | GPT, FAT32 ESP |
| Fedora 44 Cloud Base Generic | qcow2 v3, compressed | 5 GiB | GPT, FAT16 ESP, also `BOOTX64.EFI` |
| Debian 13 `genericcloud-arm64` | qcow2 v3 compressed, and `.raw` | 3 GiB | GPT, FAT16 ESP |
| Alpine 3.24.3 `aarch64-cloudinit` | qcow2 v3, not compressed | 516 MiB | GPT, FAT32 ESP, Limine |
| openSUSE Leap 16.0 and Tumbleweed Minimal-VM Cloud | qcow2 v3, compressed | 1.5 and 2 GiB | GPT, FAT16 ESP |
| Rocky 10, AlmaLinux 10, CentOS Stream 10 GenericCloud | qcow2 v3, compressed | 10 GiB | GPT, FAT16 ESP |

None has a backing file, encryption, an internal snapshot or an incompatible feature, and all compress with deflate.
Each ESP holds `\EFI\BOOT\BOOTAA64.EFI`, a PE image for machine `0xAA64`. Debian's amd64 image has only
`BOOTX64.EFI`. Arch Linux ARM publishes root file system archives, no disk image. Checksums come as `SHA256SUMS`,
`SHA512SUMS`, `CHECKSUM` (BSD or GNU lines), or a file named after the image: openSUSE's `.sha256` has a GNU line,
Alpine's `.sha512` the digest alone. Fedora names its `CHECKSUM` after the release.

What macOS 27 gives:

- `VZDiskImageStorageDeviceAttachment(url:)` takes RAW only, a multiple of 512 bytes.
- `diskutil image create from --format RAW` writes an ASIF's contents as RAW, keeping holes where the ASIF has no
  chunk. `--stdinpassphrase` reads a passphrase from standard input instead of prompting. `diskutil image info`
  attaches the image it describes. `hdiutil` is deprecated in macOS 27 and does not read ASIF.
- DiskImageKit opens ASIF images and tells layers apart, but has no block I/O and no encryption property.
- Compression and Foundation decode raw DEFLATE and LZMA (xz); nothing on the system decodes zstd.
- A new machine's variable store has no boot entry, and Virtualization.framework offers no way to add one. The
  firmware then tries the removable-media path, `\EFI\BOOT\BOOTAA64.EFI` on AArch64, on each file system of each
  disk, as EDK2's boot manager does; the catalog images, Alpine's and openSUSE's boot that way. EDK2 takes a hybrid
  MBR, follows MBR extended partitions, and reads a backup GPT only at the device's last block.

cloud-init reads a NoCloud seed's user-data as cloud-config, a script (`#!`), `#include`, `#cloud-boothook`, a Jinja
template, a cloud-config archive, a part handler, a JSON patch, gzip, or a MIME multi-part document. A gzip part
inside a MIME document is typed by its first line after decompression, so a gzipped MIME document nested there is
dropped. cloud-init merges cloud-config parts in order, each into the earlier ones by its own `merge_how`, by default
`dict(replace)+list()+str()`. Two `users` entries with one name merge, the earlier one's keys winning.

The guest agent runs as a systemd service. Alpine uses OpenRC, whose `supervise-daemon` starts a service again after
any exit, ten times in its life unless `respawn_max` says otherwise. Alpine's cloud images have neither bash nor sudo,
but doas, which reads `/etc/doas.d` and `/etc/doas.conf`. cloud-init creates a user whose shell is missing with a
warning, and OpenSSH refuses such a user. Alpine's sshd also refuses a key for an account whose password is locked
with `!`, as `lock_passwd` leaves it.

An image is untrusted input on the Mac before it is a guest's disk: its tables decide what OSMates reads, allocates
and writes. The readers of ADR-0015 trusted the vendors' images. The qcow2 reader read an L1 table of any size the
header gave and computed guest offsets that could overflow and trap; the tar reader read names and sparse maps of any
size; and both ran in `osmatesd`, which resumes download creations when it starts, so a trap would recur at every
start. The checksum fetch read whole responses of any size and followed any redirect.

## Decision

1. **Sources.** `vm create --image` takes a catalog name, a path, or an https URL. A path has a slash or starts with
   `~`; a catalog name wins over a file of the same name in the folder. Paths and URLs make the `linux` template,
   "Linux from a Disk Image": Virtualization.framework, 4 CPUs, 4 GiB, 32 GiB, headless unless `--display` asks for a
   screen. A URL with a user name or password is refused.
2. **Downloads.**
   - HTTPS only: other schemes, and a redirect to anything but https, are refused, for the image and for the small
     files around it.
   - A checksum is required: `--checksum` takes `sha256:<hex>`, `sha512:<hex>`, a bare 64 or 128 hex digest, or the
     https URL of a checksum file with GNU or BSD lines, or, for a file named after the image, the digest alone.
     Without one nothing is downloaded. OSMates then looks beside the image for `<file>.sha256`, `<file>.sha512`,
     `<file>.SHA256SUM`, `SHA256SUMS`, `SHA512SUMS` and `CHECKSUM`, and offers the first that lists the file; the
     person passes it. Fedora's release-named file is not found that way. No signature is checked: no key is pinned
     for an image OSMates does not know.
   - Checksum files, the files looked for and HEAD requests are read up to 1 MiB. The digest found is recorded in the
     creation, so a resumed creation does not fetch the checksum file again.
   - The download resumes with a range request into the catalog's cache: `url-<algorithm>-<digest>.download`, then
     `<algorithm>-<digest>/`. A delete takes the partial file with it unless another creation fetches the same; a
     cancel keeps it. Offline, a recorded or given digest finds its entry, and a checksum file that does not answer
     falls back to the newest entry recorded for the same URL; one that answers with an error status does not.
   - The server's size counts in the creation's space check, and a download larger than the room left is stopped. A
     resumed download counts only what it adds to the partial file the room was measured with.
3. **Files.** The client hands the file as a descriptor (ADR-0047). `osmatesd` reads through it only, without cloning
   it, which would make macOS ask for the folder. Its SHA-256 is its cache entry, so a second machine from the same
   file is a clone. A file that changes while it is read is refused. A restart of `osmatesd` before the entry is
   complete, or an entry that left the cache before the machine was made, leaves the creation interrupted until the
   file is handed again.
4. **Formats, by content, never by name.**
   - qcow2 versions 2 and 3: plain, zero and deflate-compressed clusters, extended L2 entries, a set dirty bit, any
     internal snapshots (the active table is read), and the bitmaps extension.
   - RAW, a multiple of 512 bytes.
   - ASIF (`shdw`).
   - xz, around a RAW disk or a tar archive whose one regular file, or `disk.raw`, is the disk, GNU sparse entries too.
     Files before `disk.raw` are passed over, and so are the AppleDouble `._` entries macOS's tar writes for a file's
     extended attributes. What the stream holds is told by its content, as a file's format is.
   - Refused, with what the file is and what to do: a qcow2 backing file, external data file, encryption, zstd
     compression or set corrupt bit; VMDK, VHD, VHDX, UDIF, encrypted Apple disk images, ISO 9660, gzip, zstd and
     bzip2 files, and any of them or a qcow2 image inside xz, which `unxz` takes out. A qcow2 image with zstd is
     refused rather than decoded: macOS has no zstd decoder, none of the images read uses it, and
     `qemu-img convert -O qcow2 -c -o compression_type=zlib` or `-O raw` fixes it.
5. **Bounds.**
   - qcow2: the virtual size is 512 bytes to 2 TiB, the largest machine disk, and a multiple of 512. Cluster bits
     are 9 to 21, at least 14 with extended L2 entries. The L1 table covers the virtual size and is at most 32 MiB,
     QEMU's limit; only the entries that cover the virtual size are read. Every table and data cluster is cluster
     aligned and inside the file, and every compressed run inside the file. A plain cluster that starts before the
     file's end and runs past it reads zeros there, as QEMU reads it; one that starts past the end is an error.
     Overlapping clusters are not refused: they change only what the guest reads, and `qemu-img resize` moves a grown
     L1 table to the file's end. Refcounts are not read: a reader needs none.
   - tar: names up to 4 KiB, PAX headers up to 64 KiB, sparse maps of at most 65,536 sorted, disjoint regions inside
     the entry that add up to what is stored; the disk entry is at most 2 TiB and a multiple of 512. PAX sparse
     entries are refused: GNU's format is read.
   - xz: the decompressed disk stops at 2 TiB and is a multiple of 512.
   - Arithmetic on offsets reports overflow instead of trapping. What the disk will allocate is counted before it is
     written where the format allows, and writing stops at the room the creation may use. A download stays on the
     volume until its unpack ends, so the unpack has the room the download left.
6. **ASIF.** The image is copied into the cache entry's staging folder, where `diskutil` reads it, and
   `diskutil image --stdinpassphrase create from --format RAW`, with standard input empty, writes the RAW disk, so an
   encrypted image fails instead of asking. The disk is at most 2 TiB and a multiple of 512. Zero blocks the
   conversion allocated are punched out. diskutil writes what a file system it knows uses: free FAT clusters and
   bytes outside every partition come back as zeros. An overlay layer alone converts into its own blocks; the boot
   check refuses it.
7. **A process of its own.** Every image, the catalog's too, unpacks in `osmatesd --unpack-image --output <folder>
   --limit <bytes> [--format <catalog format>] [--check]`. Its standard input is the downloaded or handed file. It
   detects the format, counts what the disk will allocate, refuses more than `--limit`, writes `disk.img` sparse,
   checks it (point 8), and prints one JSON line: format, sizes and loader. It says what failed on standard error and
   exits 1, as ADR-0068's lookup does. A cancel ends it and the `diskutil` it runs, also a cancel that comes before
   the child runs. A trap in it fails one creation.
   `--check` reads a handed file without writing it, which the creator shows; for xz and ASIF it names the format
   only.
8. **Images that boot.** The disk is refused only when a new machine's firmware cannot find an arm64 loader on it:
   - Partitions are read as EDK2's PartitionDxe reads them from 512-byte sectors. A GPT is read only under an MBR
     record of type 0xEE that starts at LBA 1, hybrid MBRs too. Its primary header is taken as
     `PartitionValidGptTable` takes it: signature, revision, size, checksum, its own block, the entries' count and
     size, and the array's checksum, with neither its backup nor its usable blocks placed inside the image. Its
     entries are kept as `PartitionCheckGptEntry` keeps them: used, inside the usable blocks, not overlapping
     another, and without attribute bit 1. Without a valid GPT, an MBR's records and their logical partitions are
     read, and without those a FAT volume with no table. Disk growth keeps ADR-0088's strict parser.
   - Every FAT12, FAT16 or FAT32 volume EDK2's FAT driver mounts is searched, EFI system partitions first, for
     `\EFI\BOOT\BOOTAA64.EFI` by 8.3 names without regard to case. A volume without a 16-bit FAT size is FAT32, with
     its FATs mirrored and version 0; the media byte is one EDK2 takes. A cluster chain is read a cluster at a time
     as far as what is read needs: a directory's 65,536 entries, a loader's first 4 KiB, and never more steps than
     the volume has clusters.
   - The loader's first 4 KiB hold a PE header for machine `0xAA64`.

   The errors name what was found: no partition table, a GPT laid out for 4096-byte sectors, a damaged primary GPT
   (the firmware reads the backup at the disk's last block, and a machine's disk grows past the image's end), no FAT
   volume, an x86_64 image (`BOOTX64.EFI` and no `BOOTAA64.EFI`), an image that boots only from a boot entry its
   installer wrote (its first eight folders and how many more), a loader for another machine.
9. **Disk size.** A machine's disk is the requested size, or the image's rounded up to a MiB when that is larger.
   Before anything is staged the space check runs again for the room the first boot writes, which the larger disk
   does not change: a sparse clone takes room only as the guest writes. The machine's source records the image's
   size, so the CLI and `vm_create`'s result say when the disk took it, and the creator warns once it knows it.
10. **User-data.** `--user-data <file>` for any Linux machine from an image, the catalog's too.
    - At most 1 MiB. A MIME document (cloud-init's own test: `mime-version:` in its first 4096 bytes), or UTF-8 text
      that starts, after white space and in any case, with a prefix cloud-init knows. Gzip is decompressed on the Mac,
      one member whose length and CRC-32 match its trailer, stopping at 1 MiB whatever the trailer says, and its
      content judged the same way. Anything else is refused, since cloud-init would ignore it. A file larger than
      1 MiB and 64 KiB, more than a gzip of 1 MiB takes, is refused before it is read.
    - It is kept in the bundle as `user-data`, mode 0600, never in the creation's record. A clone does not keep it: a
      clone is a new instance, and cloud-init would run the person's part again on a disk that already ran it.
    - With user-data the seed's `user-data` is a MIME multi-part document: the person's part first, text as
      `text/plain` for cloud-init to type by its first line, in base64, a MIME document nested as it is, under a
      boundary absent from it. OSMates' cloud-config comes last with
      `merge_how: [{name: list, settings: [append]}, {name: dict, settings: [no_replace, recurse_list]}]`.
    - So lists join: the person's users and OSMates' account, the person's files and OSMates' (written after, so
      OSMates' paths hold OSMates' content). On anything else both set, such as `hostname`, the person's value wins.
      Where cloud-init prefers the FQDN, as for Fedora and the rest of RHEL's family, FreeBSD, Photon and Mariner, a
      `hostname` alone gives way to the FQDN cloud-init takes from `meta-data`'s `local-hostname`, the machine's name;
      the person sets `fqdn`, or `prefer_fqdn_over_hostname: false`, as `cc_set_hostname`'s documentation says.
      OSMates does not set either for them, since every NoCloud datasource gives a `local-hostname` and the choice is
      the distribution's.
      A user of OSMates' account's name keeps the person's settings and gains the keys OSMates sets that it lacks.
      A `users` written as a string or a map, which cloud-init also reads, is kept alone, without OSMates' account.
      The instance, host name and network stay in `meta-data` and `network-config`, which the person does not
      supply. User-data that turns off cloud-init's users or per-boot scripts leaves the machine without the account
      or the agent.
    - Without user-data the seed's `user-data` is OSMates' cloud-config alone, as before.
11. **The agent and the account.**
    - The per-boot script and `osmates-install` on the seed are one script. It finds the seed with `blkid -L` or
      `findfs`, installs `/usr/local/bin/osmates-agent` when the seed's differs, and runs it under systemd when
      `/run/systemd/system` exists, or under OpenRC with `supervisor=supervise-daemon`, `respawn_delay=2`,
      `respawn_max=0` and `vmw_vsock_virtio_transport` loaded in `start_pre`. Otherwise it says on the console that
      the agent needs systemd or OpenRC. It writes the unit or the init script itself, so it works without cloud-init.
    - Before it starts the agent it gives OSMates' account `/bin/sh` when the account's shell does not exist, `*` in
      place of a password locked with `!`, which keeps password logins impossible and lets sshd without PAM take its
      key, and, where the image has doas, the rule `permit nopass` for it in `/etc/doas.d/osmates.conf` when that
      folder exists, else in `/etc/doas.conf`. A shell the person's user-data sets stays.
    - Without cloud-init a machine still starts, stops with the power button, shows its screen and takes keys and
      pointer when it has a display, keeps its serial log, takes snapshots, clones and disk growth. Without the agent
      there is no exec, file copy, address, `osmates ssh`, share, clipboard, port forward or partition growth.
    - An image may ask questions before its login prompt: Debian 13 nocloud's first boot runs systemd-firstboot, and
      Return skips each question.
    - The first time the agent answers is recorded in `config.json`, in the machine's settings turn as a setting
      change is, also an answer that `vm info` finds and `osmatesd` did not hear. A Linux machine whose agent never
      answered, once a wait for it ended or it has run three minutes without it, gets, in `vm info`, the app and the
      error of `vm start --wait agent`: "Its guest agent has never answered: the image may lack cloud-init, or
      systemd and OpenRC. As root in the guest: `d=$(findfs LABEL=cidata || findfs LABEL=CIDATA) && mount -o ro "$d"
      /mnt && sh /mnt/osmates-install; umount /mnt`."
12. **Surfaces.**
    - CLI: `vm create <name> --image <name, path or URL> [--checksum ...] [--user-data <file>]`; `--resume --image
      <path>` hands the file again; `vm images` lists `linux`.
    - MCP: `vm_create`'s `image` takes a catalog name, an absolute path, which asks the person each time as a host
      file does (ADR-0077 point 3), or an https URL with `checksum`; `user_data` is text. A missing checksum's error
      names the one offered. The checksum file offered and a storage estimate for a URL need the grant to create
      machines, as the creation does: the Mac fetches an agent's URL, and only a bootable disk image that matches its
      checksum reaches a machine.
    - App: "Linux from a Disk Image…" with a file (Choose… or a drop) or a URL and checksum with the offered file's
      Use button; a User Data row for every Linux choice, which shows the type it found.
13. **What is kept of a URL.** Machine records, cache records, `vm info`, job summaries and the creations clients
    see hold the URL without query and fragment, where a presigned URL keeps its credentials. Only the creation's own
    record keeps it whole, to resume, until the creation ends.
14. **Machine disks stay RAW.** The cache holds RAW, and a machine's disk is its APFS clone, as for the catalog.
    Attaching ASIF disks is ST-03's choice.

## Consequences

- Any arm64 cloud image that boots by the removable-media path and runs cloud-init becomes a machine with the
  account, keys and agent of a catalog machine, and the person's own setup on top.
- An image without cloud-init boots and is used through its screen until the person installs the agent.
- Downloads need a checksum, one more step for an image no catalog entry describes, offered when the vendor
  publishes one beside the image.
- A qcow2 image with zstd, a backing file or an external data file needs `qemu-img convert` first.
- Unpacking costs a process start, a fraction of a second beside the image's read. A crafted image can still make the
  unpacker inflate up to 2 TiB of zeros, which a cancel ends.
- An ASIF image is copied once before it is converted; the room check counts the copy.
- The cache grows by every image used; listing and removing entries is ST-06's.
- An agent's URL is fetched by the Mac, so no guest network rule applies to it; the digest and boot checks keep
  anything but a bootable disk image that matches its checksum out of the machine. A rule for the URLs agents name
  would be SF-05's.
- The kernel console script knows grubby and update-grub only, so on openSUSE and Alpine `serial.log` lacks the
  kernel's messages. Alpine's cloud-init renders network-config with ENI, which drops the Mac's name servers: the
  guest takes the ones DHCP gives.
- An account's password locked with `!` becomes `*` on every image, which changes nothing for password logins.
- The domain imports Compression for the gzip decoder that stops at 1 MiB; Foundation's writes all a stream holds.
- A 64 KiB-page kernel cannot boot on Apple silicon, and the host cannot see the page size: the machine shows no
  console and its agent never answers.

## Not taken

- Attaching ASIF images through `VZDiskImageStorageDeviceAttachment(diskImage:)`: snapshots, clones, disk growth,
  trims, compaction and the engine all read and write RAW. ST-03 decides on ASIF disks.
- Checking an ASIF with DiskImageKit or `diskutil image info` first: DiskImageKit has no encryption property and was
  not tried on an image, `info` attaches the image so the kernel reads its partition table, and an encrypted image is
  told by its first bytes.
- Reading an ASIF through `diskutil image attach --readOnly --noMount` and its `/dev/rdisk`: 57 MB/s against 0.2 s
  for 256 MiB with `create from`, and the kernel probes the image's partition table.
- A zstd decoder, vendored or written: no image read uses it, and a conversion fixes the rest.
- Refusing overlapping qcow2 clusters: it protects nothing the reader does and refuses resized images.
- Merging the person's cloud-config with OSMates' on the host: it needs a YAML parser, and cloud-init already merges
  parts by a documented rule.
- Putting the person's part last: its default `dict(replace)` would replace OSMates' account and files.
- cloud-init's `doas` key for the account: the script's rule also reaches a guest the person set up by hand.
- An optional checksum: an unverified image of several GB could be a truncated or swapped file.
- Writing a boot entry into the variable store for images without the removable-media loader: Virtualization.framework
  has no API for it.
- Installing the agent into a guest file system from the host: it needs writers for ext4, xfs and btrfs.
- Telling formats by file name: names lie, contents do not.
- A sandbox for the unpacker: `sandbox_init` is deprecated and its named profiles cannot allow one folder, custom
  profiles are not public API, and an App Sandbox helper would pass its sandbox to `diskutil`. The unpacker reads its
  standard input and writes its staging folder only.
