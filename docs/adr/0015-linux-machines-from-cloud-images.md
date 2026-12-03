---
status: accepted
date: 2026-10-07
---

# ADR-0015: Linux machines come from vendor cloud images, verified, cloned and configured by cloud-init

## Context

Linux machines need to boot without an installer. Vendors publish arm64 cloud images for this, and
cloud-init configures them from a NoCloud seed. Each vendor's files were checked:

| Vendor | arm64 image | Integrity | Authenticity |
|---|---|---|---|
| Debian 13 | `genericcloud` as `.raw` (3 GiB download), `.qcow2`, `.tar.xz` (207 MiB, the disk as a GNU sparse tar entry) | `SHA512SUMS` | none; Debian's README says to rely on TLS and DNSSEC for cloud.debian.org |
| Ubuntu 26.04 | `.img`, which is qcow2; no RAW disk | `SHA256SUMS` | `SHA256SUMS.gpg`, RSA-4096 |
| Fedora 44 | qcow2; a RAW image only for EC2 | `CHECKSUM` | the `CHECKSUM` file is cleartext-signed with OpenPGP, a new key each release |

Virtualization.framework reads RAW disks. None of the tools verifies OpenPGP signatures. Several distributions
send their kernel console to `ttyAMA0`, which a Virtualization.framework machine does not have.

Checks and the integration test established:

- Debian's `genericcloud` image boots with `VZEFIBootLoader` on virtio-blk in about 4 seconds. cloud-init finds an
  ISO 9660 seed labelled `cidata` that `hdiutil makehybrid` writes, and it grows the root partition to the disk.
- APFS keeps a gap between two writes as a hole only when the gap is large. It fills smaller gaps with zeros on
  disk, so `tar` turns Debian's 3 GiB disk into 2.8 GB on disk. Punching holes (`F_PUNCHHOLE`) where nothing was
  written brings it to 981 MB.
- On this host the NAT gateway refuses DNS. The gateway's DNS proxy is mDNSResponder on 192.168.64.1:53, and it
  starts no IPv4 listener when another process already binds an IPv4 address on port 53. Here that process is
  dnsmasq from Laravel Valet. apple/container#402 describes the same cause.

## Decision

1. **Catalog.** The domain keeps the catalog of images (`GuestImage.catalog`):
   - Debian 13 `genericcloud` as `.tar.xz`, the smallest download that needs no format conversion;
   - Ubuntu 26.04 and Fedora 44 `Generic`, as qcow2.
2. **Verification.** OSMates fetches the vendor's checksum file over HTTPS from the vendor's own host and hashes the
   image while downloading it. A mismatch deletes the download.
   - Where a vendor signs its checksums, OSMates verifies the OpenPGP signature first, with the vendor's public key
     pinned by fingerprint in the catalog (`VendorKey`): Ubuntu's detached `SHA256SUMS.gpg`, and Fedora's
     cleartext-signed `CHECKSUM`.
   - The verifier is OSMates's own and covers what these vendors use: version 4 RSA keys, and signatures with
     SHA-256 to SHA-512. The Security framework checks the RSA signature, so `gpg` is not needed.
   - Debian publishes no signature, so its images rest on HTTPS, as Debian recommends.
3. **Cache.** Base images live in `~/Library/Caches/OSMates/Images/<algorithm>-<digest>/` as a read-only RAW
   `disk.img`, next to a record of where they came from. A partial download resumes with an HTTP range request.
   When the checksum file cannot be fetched, the newest cached image of that catalog entry is used.
4. **Unpacking.** Only blocks that contain data are written, and every other range is punched as a hole.
   - xz is decompressed with the Compression framework, whose LZMA algorithm reads the xz format, and tar is read
     by OSMates, including GNU sparse entries.
   - qcow2 is read by OSMates following QEMU's specification: versions 2 and 3, with plain, zero and
     deflate-compressed clusters, which Compression's zlib algorithm decodes. Images with a backing file,
     encryption, an external data file, zstd compression or subclusters are refused rather than misread. Ubuntu's
     image unpacks in 5.5 seconds, identical to what `qemu-img convert` writes.
5. **Disks.** A machine's root disk is an APFS clone of the cached base, grown to the requested size by truncation.
   The guest grows its partition on first boot. Disks stay RAW: DiskImageKit has no block I/O to fill an ASIF
   image, and a clone of a sparse RAW base costs nothing until it is written. Writable disks use host caching, which
   Linux guests need to keep ext4 intact, with `.full` synchronisation (ADR-0013).
6. **Boot.** A generic platform with the machine's kept identifier, `VZEFIBootLoader` with its variable store
   (ADR-0014), the root disk, the seed as a read-only disk, and a virtio console written to `serial.log`.
7. **Seed.** A NoCloud ISO 9660 volume labelled `cidata`, written with `hdiutil makehybrid`, which every Mac has. It
   contains:
   - `meta-data`: the machine's identifier as `instance-id`, and its name as host name;
   - `user-data`: one account, named after the host user when that is a valid name, with sudo and the SSH keys the
     client passed, and the readiness script;
   - `network-config` (version 2): DHCP on the machine's device, matched by MAC address, plus extra name servers.

   Every string is a double-quoted YAML scalar, so no value can change a document's structure.
8. **Readiness.** Superseded by [ADR-0016](0016-guest-agent.md): a machine is ready when its guest agent answers.
   Before the agent, cloud-init's final step ran a per-boot script that wrote `OSMATES-READY` and the guest's
   addresses to `/dev/hvc0`. A systemd unit was tried for it first, and it failed: ordered after
   `cloud-final.service` and wanted by `multi-user.target`, it forms an ordering cycle, because cloud-final runs
   after `multi-user.target`, and systemd drops the unit on every boot after the first.
9. **DNS.** The seed adds the host's own name servers to the guest's DNS, besides the one DHCP offers. The daemon
   reads them from the system configuration store (`State:/Network/Global/DNS`) and leaves out loopback and
   link-local addresses. Guests then resolve names on hosts where the gateway's proxy does not answer.

## Consequences

- `osmates vm create`, `vm images` and `vm delete`, `vm start <name>`, and the MCP tool `vm_create` create and run
  machines. The first machine from an image downloads 207 MiB. After that, creating a machine takes moments, and
  its agent answers about 4 to 8 seconds after it starts.
- The extra name servers are the ones the host had when the machine was created. If the host moves to another
  network and the gateway's proxy does not answer, the guest loses DNS. A DNS forwarder in the guest agent, over
  vsock, will remove the dependency on both.
- A machine's serial log shows the guest's login prompt and the readiness line, not kernel messages, for images
  whose kernel console is `ttyAMA0`.
- Fedora publishes a new signing key and a new respin name with each release, so a release's catalog entry pins
  both, and a new release needs a catalog change.

## Amendments

- Points 5 and 6 are amended by [ADR-0073](0073-guest-disk-space-and-kernel-faults.md): every disk,
  the seed too, is attached cached, and the seed sets the kernel's console on `hvc0` beside `tty0` from the
  second boot.
- Point 7 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): a new machine's account
  gets the Mac user's ID.
- Point 5 is amended by [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md): a
  stopped machine's disk also grows by truncation after its creation.
- Points 1 and 3 are amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 13: Debian 13 is
  Debian's `generic` image, 286 MiB as `.tar.xz`, whose kernel drives the display, the USB keyboard and
  pointer, which `genericcloud`'s does not; offline, the cache takes only an image of the file the catalog
  names.
- Points 1 to 5 and 7 are amended by [ADR-0090](0090-linux-machines-from-arm-disk-images.md): a machine
  also comes from a disk image the person hands over or names by an https URL with a checksum, every image
  unpacks in a process of its own with every field bounded, a machine's disk is at least its image's size,
  rounded up to a MiB, and the seed joins the person's user-data to OSMates' own.
- Points 1 and 7 are amended by
  [ADR-0136](0136-debian-desktop-creation-with-xfce.md): a catalog template names
  the image it downloads, so `debian-13-desktop` takes Debian's, and a desktop template adds its parts to
  OSMates' part of the seed.
- Points 2 and 3 are amended by [ADR-0156](0156-omarchy-installs-from-its-signed-iso.md): Omarchy's ISO, whose
  vendor signs the image itself, is checked against a SHA-256 the catalog pins, and the cache keeps it as
  downloaded, read-only, never unpacked.
- Points 1 and 7 are amended by [ADR-0162](0162-template-for-agents.md) on 2026-11-09: the catalog's
  `agent-linux` takes `debian-13`'s image, and its creation's seed alone seals the guest and turns it off once
  cloud-init has set it up.
- Point 3 is amended by [ADR-0068](0068-restore-image-lookup-process.md) on 2026-11-10: the image cache is in the
  folder the person chooses, `~/Library/Caches/OSMates/Images` by default, and downloads go to the default folder
  while the chosen one can't be reached.
- Point 9 and its consequence are amended on 2026-11-11: a Linux machine on NAT or a shared network resolves through
  its guest agent once the agent runs. The seed's servers and the DHCP's stay the guest's DNS before that.
  - The worker opens a connection to the agent's port, says `hello` on protocol 2 and sends `dns/open`. From the
    answer the connection carries frames of a kind, a tag and a length in 7 bytes: queries over UDP or TCP from the
    agent, answers under their query's tag and the Mac's search domains from the worker. The worker opens a new one 1
    second after one ends, and 10 seconds after the agent refused it, which it logs once.
  - The agent answers DNS on 127.79.83.53:53 over UDP and TCP and writes
    `/run/systemd/resolved.conf.d/osmates-agent.conf`: `DNS=127.79.83.53` and `Domains=~.` with the Mac's search
    domains, then has systemd reload or restart systemd-resolved. `~.` makes that server preferred for every name over
    the links' servers (resolved.conf(5)), so cloud-init's network configuration and the person's stay as they are. A
    guest whose `systemd-resolved.service` is not active refuses `dns/open` and keeps its servers.
  - The worker answers each query through the run's filter as the filter answers DNS over TCP (ADR-0086 decision 12):
    by the policy, then through `DNSServiceQueryRecord`, so the Mac's VPN, its split DNS and its resolver's routes
    apply. Answers are `reduced`: NXDOMAIN reads as NODATA, and no DNSSEC records come. A direct run's filter has the
    open policy and no port, and answers the same way. A filtered run binds the names it answers to their addresses
    as the network's proxy's answers do.
  - The Mac's search domains are `State:/Network/Global/DNS`'s, read at the open, a second after each change of the
    Mac's paths and every 10 seconds, and sent when they change; only host names go, at most 16 in 1,024 bytes.
    Search domains a split VPN adds only for its own names stay on the Mac.
  - Both sides read the other strictly. The agent takes one question of the Internet class, uncompressed, at most an
    OPT, within 4,096 bytes, and answers anything else itself with FORMERR or NOTIMP; it checks each answer is the
    query's, within 512 bytes without EDNS, the offer up to 1232 bytes with it and 65,535 over TCP, its names
    pointing only back; 64 wait at most, each given up with SERVFAIL after 5 seconds. The worker takes queries of 12
    to 4,096 bytes under tags no waiting query has, 128 at most. Anything else closes the connection. Fuzz targets:
    `agent_dns` and `dns-queries` (ADR-0103).
  - When the connection ends, the agent answers what waits with SERVFAIL and removes its drop-in after 5 seconds
    unless another connection came, as one does after a restore or an update. An agent that starts removes a drop-in
    an earlier one left after the same 5 seconds.
  - A host-only network has nothing the Mac's resolver would name, so its machines keep the DHCP's DNS.
- Amended by [ADR-0187](0187-linux-on-the-engine.md): Debian, Ubuntu and Fedora from their cloud images also run on
  OSMates' own engine when the creation chooses it; the seed's console script then points the kernel at `ttyAMA0`,
  and the guest's DNS goes through its agent over the engine's socket device as well.
- Point 7 is amended by [ADR-0215](0215-linux-account-passwords.md) on 2026-12-02: the account may have a password.
  The creation's first seed gives it the SHA-512-crypt hash in `hashed_passwd`, with `lock_passwd: false` and the
  image's admin group; no start writes a server's first seed again until the guest agent's first answer. Every seed
  written again has `lock_passwd: false` and no hash. The seed sets no `ssh_pwauth`, so SSH keeps the image's
  `PasswordAuthentication no` and takes keys alone.
