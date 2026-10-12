# Spike S8: virtio-win's Arm64 drivers and vmnet's offloads

- Date: 2026-10-09
- Host: macOS 27.0 (26A428), Apple M4 Pro with 24 GB, Xcode 27.1 with the macOS 27.0 SDK
- Inputs:
  - virtio-win 0.1.302: `virtio-win-0.1.302.iso` (877,373,440 bytes, SHA-256
    `303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d`) from
    `fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/`. This is the
    release and the digest that [`ThirdParty/virtio-win`](../../ThirdParty/virtio-win/README.md) pins for
    `viogpudo`. The `stable-virtio` and `latest-virtio` directories both hold 0.1.302, dated 2026-08-27.
  - `attestation-virtio-win-prewhql-0.1-302.zip` (94,998,453 bytes, SHA-256
    `c0cae75460430509e129eeaa6a430abdff4fe99c5525aadc59d5c99204036d2b`), which the release `mm322` of
    `virtio-win/kvm-guest-drivers-windows` links as its "Untested binary". No published digest to compare with.
  - WinFsp 2.1 (release "WinFsp 2025"): `winfsp-2.1.25156.msi` (2,191,360 bytes, SHA-256
    `073a70e00f77423e34bed98b86e600def93393ba5822204fac57a29324db9f7a`) from the GitHub release `v2.1`. The digest
    equals the one GitHub lists for the asset.
  - Microsoft Learn, read on 2026-10-09:
    [Driver signing options](https://learn.microsoft.com/en-us/windows-hardware/drivers/dashboard/driver-signing-offerings)
    (ms.date 2026-03-23),
    [Attestation sign Windows drivers](https://learn.microsoft.com/en-us/windows-hardware/drivers/dashboard/code-signing-attestation)
    (ms.date 2025-07-15) and
    [Driver Signing Policy](https://learn.microsoft.com/en-us/windows-hardware/drivers/install/kernel-mode-code-signing-policy--windows-vista-and-later-)
    (ms.date 2024-08-19).
  - VIRTIO 1.2 (Committee Specification 01) and `vmnet.h` of the macOS 27.0 SDK.
- Repeatable check: the vmnet probe and the signature commands in [`probes/s8`](probes/s8). There is no automated
  test: nothing ran in a Windows guest during this spike.
- Decision: [ADR-0042](../adr/0042-virtio-net.md) for the network, [ADR-0043](../adr/0043-shared-folders.md) for the
  shares of WG-02.

## Question

WE-05 asks for 3 Gbit/s from host to guest. The engine gives Windows a USB NCM adapter, measured at 190 Mbit/s,
because Windows on Arm has no driver in the box for virtio-net ([ADR-0026](../adr/0026-hypervisor-network.md)).
WG-02 asks for shared folders over virtio-fs. Both items start with the same spike:

- Which Arm64 drivers does virtio-win ship? NetKVM (virtio-net) and viofs (virtio-fs) first.
- How are they signed, and what does that mean for loading them on Windows 11 on Arm with Secure Boot on?
- viofs' service runs on WinFsp. How is WinFsp's Arm64 driver signed?
- A virtio-net device on vmnet wants large frames and no checksum work. What does vmnet do with its checksum offload
  and TSO keys, and can its virtio header mode stand in for the device's own header?

## Method

- **virtio-win.**
  - Checked the ISO's SHA-256 against the repo's pin and extracted it.
  - Read `data/info.json`, and the `DriverVer`, class and models of each `w11/ARM64` INF.
  - Read each `w11/ARM64` catalog: signer chain and key usages with `openssl pkcs7`, attributes and RFC 3161
    timestamps with a small ASN.1 reader.
  - Took the embedded signature of every `.sys`, `.exe` and `.dll` in those folders with `pe-signature.py`.
  - Compared the twelve catalogs byte for byte with the `Win11/ARM64` ones in the attestation zip, and the repo's
    `viogpudo` files with the ISO's.
- **WinFsp.** Took `winfsp_a64.sys` out of the MSI's `files.cab` and read its embedded signature the same way.
- **Policy.** Read the three Microsoft pages, virtio-win's packaging README, and the maintainers' answers in
  `kvm-guest-drivers-windows` issue 1337.
- **vmnet.** `vmnet-offloads.swift`, ad hoc signed with the virtualization entitlement and run without root:
  - starts an interface with each of seven key mixes on one shared-mode network, and reads its parameters;
  - in five of those modes, takes an address by DHCP and talks to `echo-server.py` on the host:
    - UDP with only the pseudo-header sum in its checksum field, then with a full checksum;
    - two TCP connections, announcing MSS 536 and 1460 in the SYN. On each it writes one 20,054-byte frame whose
      checksum holds only the pseudo-header sum, then reads and acknowledges the 200,000 bytes the server sends.
      With the virtio header, the frame's header asks for `NEEDS_CSUM` and segmentation at the MSS.

  Like OSMates' `VmnetInterface`, it sets `vmnet_allocate_mac_address_key` to false. It ran twice, the second time
  from the copy in `probes/s8`, with the same results.

## Results

### virtio-win 0.1.302 for Arm64

The release has no Arm64 installer: its files are the ISO, the RPMs, x64 and x86 MSIs and
`virtio-win-guest-tools.exe`. The ISO has Arm64 folders for `w10` and `w11`, and for `2k25` except viofs. Only
`w11/ARM64` was examined. There, every INF has `DriverVer = 07/22/2026,100.103.104.30200`, the version
`data/info.json` gives, and models for `NTARM64.10.0...16299`:

| Folder | INF class | PCI IDs in the catalog |
|---|---|---|
| `NetKVM` | Net | `1AF4:1000`, `1AF4:1041` |
| `viofs` | System | `1AF4:105A` |
| `viostor` | SCSIAdapter | `1AF4:1001`, `1AF4:1042` |
| `vioscsi` | SCSIAdapter | `1AF4:1004`, `1AF4:1048` |
| `Balloon` | System | `1AF4:1002`, `1AF4:1045` |
| `vioinput` | HIDClass | `1AF4:1052` |
| `viogpudo` | Display | `1AF4:1050` |
| `vioserial` | System | `1AF4:1003`, `1AF4:1043` |
| `viorng` | System | `1AF4:1005`, `1AF4:1044` |
| `viosock` | System | `1AF4:1012`, `1AF4:1053` |
| `viomem` | MTD | `1AF4:1058` |
| `pvpanic` | System | `1B36:0011` (and `ACPI\QEMU0001`) |

The two packages WE-05 and WG-02 need:

- **NetKVM.** The catalog covers `netkvm.inf`, `netkvm.sys` and `netkvmp.exe`. The INF turns receive segment
  coalescing on by default for IPv4 and IPv6, and mergeable receive buffers off.
- **viofs.** The INF installs only the kernel driver, as the demand-start service `VirtioFsDrv`. `virtiofs.exe`, the
  service that serves the share to Windows, is in neither the INF nor the catalog, and it imports `winfsp-a64.dll`.
  So a share needs WinFsp installed and the service set up apart from the driver.

Upstream:

- "Currently, we don't test ARM64 drivers at all" (a maintainer in issue 1337, 2025-04-01).
- An Arm64 installer waits for a rewrite of the installer from WiX3 to WiX5, since WiX3 has no Arm64 (same issue,
  2025-04-20).
- viofs for Arm64 entered the packaging with build 285 (`virtio-win-pkg-scripts` commit `fe58e15c`, 2025-09-15).

### Signatures of virtio-win

All twelve `w11/ARM64` catalogs have:

- the signer Microsoft Windows Hardware Compatibility Publisher, valid 2026-05-13 to 2027-05-11, issued by
  Microsoft Windows Third Party Component CA 2014, under Microsoft Root Certificate Authority 2010;
- the key usages `1.3.6.1.4.1.311.10.3.5` (Windows Hardware Driver Verification), `1.3.6.1.4.1.311.10.3.5.1`
  (Windows Hardware Driver Attested Verification) and Code Signing, and not `1.3.6.1.4.1.311.10.3.39` (Windows
  Hardware Driver Extended Verification);
- "Red Hat, Inc." as the program name;
- an RFC 3161 timestamp from Microsoft's time-stamp service on 2026-07-22;
- the OS list `_v100_ARM64_22H2,_v100_ARM64_24H2` and one dashboard submission ID,
  `30097770_13792139675829900_1152921505701470219`.

Every `.sys` file, and the user-mode `netkvmp.exe`, `virtiofs.exe`, `blnsvr.exe`, `vgpusrv.exe`, `viogpuap.exe`,
`viorngum.dll` and viosock's programs, carry one embedded signature with the same certificate. `netkvmco.exe` and
`viogpures.exe` are the exceptions: a self-issued "Red Hat Inc." certificate signs them, and their catalogs do not
list them.

The twelve catalogs equal the attestation zip's, and the repo's three `viogpudo` files equal the ISO's. So NetKVM,
viofs and the `viogpudo` that OSMates already ships come from one submission and one certificate.

The Attested Verification usage fits virtio-win's packaging README, which is also the source for "not WHQL":
"Windows 10+ drivers are signed with Microsoft attestation signature. However they are not signed with Microsoft's
WHQL signature. WHQL signed builds are only available with a paid RHEL subscription." The spike had no WHQL-signed
catalog to compare key usages with.

### What attestation means under Secure Boot

From Microsoft's pages:

- **Driver Signing Policy.** From Windows 10, version 1607, Windows does not load new kernel-mode drivers that the
  Dev Portal did not sign. "For testing on Windows 10 client only systems, you can submit your drivers for
  attestation signing, which does not require HLK testing." With Secure Boot on, a signature is required, embedded
  or in a catalog. Cross-signed drivers still load when Secure Boot is off.
- **Driver signing options.**
  - "For testing purposes only, you can submit your drivers for attestation signing, which doesn't require HLK
    testing."
  - "Attestation signing only works on Windows 10 Desktop and later versions of Windows", for kernel and user mode
    drivers. Such drivers cannot go to Windows Update for retail audiences.
  - "When a driver receives attestation signing, it's not Windows Certified. An attestation signature from
    Microsoft indicates that Windows trusts the driver."
  - Windows Server 2016 and later loads only drivers that passed the HLK tests.
  - With Device Guard on, it depends on the configuration. A WDAC policy can require "at least an attestation signed
    driver".
  - Of preproduction signing, the page says HVCI and kernel mode code integrity "remain supported, similar to retail
    and attestation trusted configurations".
- None of the three pages names Arm64 or Windows 11. They speak of Windows 10 desktop and later.

In OSMates:

- `viogpudo`, from the same submission, binds on Windows 11 build 26300 on the engine. `IntegrationTests.Windows`
  checks the desktop at 1920x1200 on the virtio GPU ([ADR-0030](../adr/0030-virtio-gpu.md), roadmap).
- Secure Boot enforcement inside OSMates' Windows machines is not confirmed. The spike did not run
  `Confirm-SecureBootUEFI` there, and WE-11, which asks for it, is open. [S6](2026-10-07-s6-windows-on-qemu-hvf.md)
  saw `True` on QEMU, where no virtio-win driver was loaded.

### WinFsp 2.1

- `winfsp_a64.sys` (an Arm64 PE, SHA-256 `bf3b1bf90a7c070d456fc43c8552ccf8be85cdddef4f3b19091b4a64ae4e686c`)
  has one embedded signature: Microsoft Windows Hardware Compatibility Publisher under the same CA and root, with
  the same three key usages, and "Navimatics LLC" as the program name. It is attestation-signed like virtio-win's
  drivers.
- Its signing certificate was valid from 2024-10-10 to 2025-10-08. The RFC 3161 timestamp, 2025-06-05, is inside
  that range. Whether Windows loads the driver today was not checked.
- WinFsp is GPLv3 with an exception for free and open source software: it may link WinFsp's DLL and hand on the
  unmodified installer if it shows "WinFsp - Windows File System Proxy, Copyright (C) Bill Zissimopoulos" with a
  link to the repository in its UI and user-facing documentation, and is not linked or distributed with
  proprietary software.

### vmnet's keys

Every mix started, with `vmnet_mtu` 1500 and 256 frames at most per read and write:

| Keys | `vmnet_max_packet_size` |
|---|---|
| none | 1514 |
| virtio header | 1514 |
| virtio header, TSO | 65550 |
| checksum offload | 1514 |
| checksum offload, TSO | 65550 |
| TSO | 65550 |
| virtio header, checksum offload | 1514 |

`vmnet.h` says the virtio header key "must not be specified" together with checksum offload. The call accepted
that mix anyway.

Sending, from the probe to the host:

- The UDP datagram with only the pseudo-header sum reached the echo server with checksum offload, and with a virtio
  header asking for `NEEDS_CSUM`. Without either, it never arrived.
- The 20,054-byte TCP frame got `VMNET_PACKET_TOO_BIG` without TSO. With TSO, vmnet took it and the server read all
  20,000 bytes, with a virtio header giving `gso_size`, and with checksum offload and no header at all. In the
  second case vmnet had no segment size; what it sent to the host's stack was not recorded.

Receiving, 200,000 bytes from the host on each connection:

- Without TSO, one segment per frame: 373 of 536 bytes and one of 72, or 136 of 1460 and one of 1440. The largest
  frame was 1514 bytes.
- With TSO, vmnet coalesced: 10 data frames at MSS 536, up to 42,880 bytes (80 segments), and 6 at MSS 1460, up to
  58,400 bytes (40 segments). Sizes were whole multiples of the MSS, but for the remainder of 72 or 1440 bytes. The
  largest frame was 58,454 bytes. Checksum offload and the virtio header gave the same sizes.
- Every frame the probe logged had a valid IPv4 header checksum and a complete TCP or UDP checksum, in every mode,
  with TSO but no checksum offload too. The probe logs only the first frames of each connection.

With the virtio header and TSO, the coalesced TCP frames came with:

- `gso_type` 0 (`NONE`), `gso_size` 0, `hdr_len` 0 and `csum_offset` 0;
- `flags` 6, which is `DATA_VALID` and `RSC_INFO`;
- `csum_start` 24 on each one logged at MSS 536 (10 to 60 segments), and 180 on each one at MSS 1460 (10 to 40
  segments). It is neither an offset nor a segment count.

Single-segment TCP frames had `flags` 0. The UDP echoes and some other UDP frames from the host had `flags` 6 too,
with or without TSO. The DHCP replies had 0.

### Why the virtio header mode is not used

- VIRTIO 1.2, 5.1.6.4.1: "If VIRTIO_NET_F_RSC_EXT was not negotiated, the device MUST not set
  VIRTIO_NET_HDR_F_RSC_INFO bit in flags." vmnet sets it on every coalesced frame, and it cannot know what the
  guest's driver negotiated. When `RSC_EXT` is negotiated, the same section wants `csum_start` to hold the number of
  coalesced segments, which vmnet's values are not. VIRTIO 1.3 (csd01) has the same rule in the same section.
- A 58 KiB frame comes marked as not segmented, so the header gives a driver no segment size to count or cut by.
- `vmnet.h` lists four keys for `vmnet_interface_start_with_network`, and the virtio header key is not one of them.

A device would have to rewrite every header anyway. Checksum offload and TSO give the same frames, with complete
checksums and no header.

### Not checked

- No driver from this release but `viogpudo` has been installed in an OSMates machine. No Code Integrity log was
  read, and HVCI was not tried.
- Secure Boot enforcement inside OSMates' Windows machines (WE-11).
- Whether Windows loads WinFsp's driver now that its certificate has expired.
- The `w10/ARM64` and `2k25/ARM64` folders.
- What segment size vmnet uses for a TSO frame written without a virtio header, and whether it holds for traffic
  NATed past the host. `vmnet.h` has no key for a segment size, and the probe reached only the host's own stack.
- vmnet dropping frames with bad checksums on input, which `vmnet.h` documents. IPv6 TCP. IP fragments, which
  `vmnet.h` says checksum offload does not handle.
- Throughput.

## What it means

The results answer the spike questions of WE-05 and WG-02. They decide nothing:

- **Drivers exist.** NetKVM and viofs exist for Windows 11 on Arm, signed by Microsoft through attestation, not
  WHQL. They come from the submission and certificate of the `viogpudo` that OSMates already ships, so they add no
  new signer.
- **One policy for three features.** The display, the network and the shares would all rest on attestation. If
  desktop Windows stopped trusting it, all three would fail together. Microsoft labels attestation "for testing
  purposes only" and documents that desktop Windows trusts it. It names neither Arm64 nor Windows 11, so the working
  `viogpudo` on build 26300 is the only evidence on OSMates' platform, and Secure Boot enforcement there is still
  unconfirmed.
- **No upstream safety net.** Upstream does not test its Arm64 drivers and ships no Arm64 installer. The drivers
  would go in with `pnputil`, as `viogpudo` does ([ADR-0030](../adr/0030-virtio-gpu.md)). For viofs, virtio-win's
  wiki also installs WinFsp and creates the `virtiofs.exe` service with `sc create`, by hand.
- **WinFsp.** Its Arm64 driver is attestation-signed too, by a certificate that has expired, with a timestamp from
  inside its validity. Its license exception sets conditions on how OSMates may ship it.
- **vmnet.** The documented checksum offload and TSO keys raise `vmnet_max_packet_size` to 65,550 bytes, complete
  checksums on the way out, and coalesce host TCP into frames of up to 58 KiB with complete checksums. A virtio-net
  device would write its own headers for those frames: vmnet's virtio header cannot go to a driver as it is.
  OSMates' `VmnetInterface` sets neither key today.

The designs of WE-05 and WG-02 wait on decisions by the project owner:

- relying on attestation-signed drivers for the network and shares, as for the display;
- removing the NCM adapter, or keeping it as a fallback;
- how WinFsp reaches the guest;
- shares on Virtualization.framework machines, which run the Linux and macOS guests.
