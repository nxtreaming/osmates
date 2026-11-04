# ADR-0042: The engine's network is a virtio-net device, with virtio-win's NetKVM in Windows

- Status: accepted. Supersedes [ADR-0026](0026-hypervisor-network.md) but for its link (point 5) and Setup without a
  network (point 7), which points 4 and 8 restate. Amends [ADR-0020](0020-hypervisor-devices.md) point 5,
  [ADR-0023](0023-optical-discs.md) point 1, [ADR-0024](0024-windows-machines.md) points 2 and 3,
  [ADR-0028](0028-windows-guest-agent.md) point 1 and [ADR-0030](0030-virtio-gpu.md) points 1 and 2. Point 2 is
  amended by [ADR-0043](0043-shared-folders.md): the file system takes the slot after the network device, and a
  machine has 27 disks at most. Roadmap FX-34 found point 5 right for full frames (`sendsFullFramesWhole`). The
  1500-byte TCP packets a Windows guest lost were lost past the host: the path dropped TCP packets over 1492 bytes
  without sending ICMP, while 1500-byte ICMP echoes got through. The Mac's own TCP failed the same way to a server it
  had no learned path MTU for, and vmnet's NAT does not pass a learned one to guests. Point 7 is amended by part 2 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md): a restored device keeps the receive buffers it held and takes
  this run's link down and up.
  Point 4 is amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  on 2026-11-03: the device's link is a port of the worker's egress filter in front of the vmnet interface, in every
  mode, so every frame of an engine machine crosses the filter.
- Date: 2026-10-10
- Evidence: `VirtqueueTests`, `VirtioPCITests`, `VirtioNetTests`, `PCISlotsTests`, `EthernetFramesTests`,
  `VirtioGPUTests`, `WindowsDriverTests`, `WindowsAnswerFileTests`, `FileMachineStoreTests`,
  `IntegrationTests.HypervisorEngine` (`joinsItsNetworkThroughVirtioNet`,
  `movesToTheNewNetworkAfterTheDaemonRestarts`), `IntegrationTests.Windows`; the catalogs and signatures of
  virtio-win 0.1.302 and the vmnet probe of [spike S8](../spikes/2026-10-09-s8-virtio-win-arm64.md); Windows 11 24H2
  on the development machine binding NetKVM from `pnputil`, taking an address with the spec's MAC, downloading
  4 GiB from a host process at 4 to 23 Gbit/s, by how busy other builds kept the host, and at 1.4 Gbit/s once
  `Set-NetAdapterRsc` turned segment coalescing off through `CTRL_GUEST_OFFLOADS`, uploading at 2.5 Gbit/s (Debug
  build), a random 256 MiB file both ways with matching SHA-256, with coalescing on and off, and `sample` of the
  worker with coalescing off

## Context

The engine gave Windows a USB NCM adapter, announced at 480 Mbit/s and measured at 190 Mbit/s
([ADR-0026](0026-hypervisor-network.md)), because Windows on Arm has no virtio-net driver in the box. WE-05 asks for
3 Gbit/s from host to guest.

Spike S8 found NetKVM, virtio-win's virtio-net driver, for Windows 11 on Arm in release 0.1.302. Its catalog and its
files are signed by Microsoft Windows Hardware Compatibility Publisher with the attestation key usage, from the
dashboard submission of the `viogpudo` the engine already loads ([ADR-0030](0030-virtio-gpu.md)). It is not WHQL.
Microsoft offers attestation "for testing purposes only" and documents that desktop Windows trusts it. That is a
policy risk, not a grey area of [ADR-0002](0002-public-apis-only.md); the project owner chose to rely on it for the
network as for the display, and to remove the NCM adapter rather than keep a second one.

What NetKVM asks of a device, from its source at `mm322`, the tag of build 302:

- Mergeable receive buffers are off by default, and receive segment coalescing on, which makes each receive buffer
  64 KiB. Without indirect descriptors such a buffer is a chain of about 18 descriptors, so a ring of 256 holds 14.
- It changes its guest offloads at run time only through the control queue's `CTRL_GUEST_OFFLOADS`.
- For a coalesced frame without `RSC_EXT` it counts the segments from `gso_size`.

vmnet documents two keys for `vmnet_interface_start_with_network` beside the MAC address and isolation:

- `vmnet_enable_checksum_offload_key`: vmnet computes the checksums of what it is given, verifies those of what it
  delivers and drops a frame that fails, but for IP fragments.
- `vmnet_enable_tso_key`: the interface may deliver TCP frames of up to 64 KiB, and takes them.

S8's probe found that with both an interface takes and gives frames of up to 65550 bytes and coalesces TCP from the
host into frames of up to 58 KiB with complete checksums. A frame written to vmnet has no segment size. vmnet's virtio
header key is not among the keys that call lists, and its headers mark a 58 KiB frame as not segmented and set
`RSC_INFO`, which VIRTIO 1.3 5.1.6.4.1 forbids without `RSC_EXT`.

The transport processed every queue on the vCPU thread that rang the doorbell, with the device's lock held, refused
indirect descriptors and had 256 entries a queue. A network device cannot hold a vCPU while it waits for vmnet, and
work done elsewhere must not write into memory that a driver took back by resetting the device.

## Decision

1. **Transport.** `VirtioPCIFunction` and `Virtqueue` (VIRTIO 1.3, 2.7 and 4.1), for every device:
   - `VIRTIO_F_INDIRECT_DESC` (2.7.5.3): direct descriptors followed by at most one indirect table, which is whole
     descriptors in guest memory, no longer than the queue, and holds no table; a descriptor with `INDIRECT` has no
     `NEXT`. A chain of more buffers than the queue's size is malformed, and so are more chains made available and
     not yet used than that size.
   - `VIRTIO_F_EVENT_IDX` (2.7.7, 2.7.10): after each pass the device writes `avail_event` and reads the ring again,
     so a chain made available meanwhile is not left waiting for a notification. Chains returned together get one
     notification, when the used index passes `used_event`.
   - Chains returned together take one store of the used index, so the driver sees the buffers of a packet
     together (5.1.6.4.1).
   - A size for each queue. A queue is enabled only with its rings in guest memory, and keeps its size and rings
     once enabled (4.1.4.3.2); otherwise the device needs a reset.
   - A count of resets. Work done off the vCPU threads writes guest memory and the used ring only with the device's
     lock held and only if no reset came since it began (`unlessReset`). A doorbell only schedules such work, which
     copies guest buffers into host memory before it reads them and holds no lock across vmnet's calls. `stop`
     ends it before the machine's memory goes.

   WG-02's virtio-fs device builds on these.
2. **Slots.** A PCI device keeps its number whether the devices before it are there or not: the USB controller 1,
   the disks from 2, then the GPU, then the network device. A machine has 28 disks at most, so the network device
   is in slot 31 at most. The GPU has the same slot during installation, which runs without a network, as after
   it. The USB devices are the keyboard, the tablet and the serial port, on ports 1 to 3, and discs from port 4.
3. **Device.** `VirtioNet`, device type 1, PCI class Ethernet (`020000h`), with a receive, a transmit and a control
   queue of 256. It offers `CSUM`, `GUEST_CSUM`, `CTRL_GUEST_OFFLOADS`, `MAC` with the spec's address,
   `GUEST_TSO4`, `GUEST_TSO6`, `HOST_TSO4`, `HOST_TSO6`, `MRG_RXBUF`, `STATUS` and `CTRL_VQ`, beside the transport's.
   Not offered: multiqueue, receive filters, ECN, UDP offloads, `MTU` and `RSC_EXT`. The control queue takes
   `CTRL_GUEST_OFFLOADS_SET` within the guest offloads the driver took and answers anything else with
   `VIRTIO_NET_ERR`. A driver starts with the guest offloads it took. The control queue is answered on the vCPU
   thread that rang its doorbell, as NetKVM spins for the answer with a CPU held.
4. **Link.** As ADR-0026 had it: the composition root gives the machine one link for its whole run, on its own
   network for `nat` or on a named network ([ADR-0008](0008-vmnet-network-ownership.md)), and the frames carry the
   spec's MAC address. Resets of the device or the machine leave the link alone. `VmnetInterface` starts with
   checksum offload and TSO, and takes the frame size and the batch limits from vmnet's parameters. The link's
   contract has standard library types only, so that `OSMatesVmnet` knows nothing of guest memory: a maximum frame
   size, `write` of frames borrowed for the call, `read` into buffers it is given, a callback while frames wait,
   which `nil` stops, and `stop`. `stop` waits for calls in flight.
5. **Sending.** On a queue of its own, the device takes every chain the driver made available, copies each, header
   and frame, into host memory, returns the chains, and then reads only the copies. A frame is dropped unless:
   - its header asks only for what the driver took: `NEEDS_CSUM` with `CSUM`, TCPv4 or TCPv6 segmentation with
     `HOST_TSO4` or `HOST_TSO6` and `NEEDS_CSUM`, never ECN or UDP;
   - the checksum's place is inside the frame, and a frame to cut is TCP over IPv4, or IPv6 without extension
     headers, behind at most one 802.1Q tag, as long as its IP header says, with a `gso_size` whose segments fit
     the MTU of 1500, and 1024 segments at most;
   - it is 65550 bytes at most behind its tag, and without segmentation the MTU at most.

   The device cuts a large send at the driver's `gso_size`, with each segment's IP length, IPv4 identification and
   header checksum, sequence number, flags (CWR on the first only, FIN and PSH on the last only) and TCP checksum.
   It completes a partial checksum from `csum_start` and `csum_offset`, as 0xFFFF when it comes to 0. The link gets
   frames no larger than the MTU, in one write per pass. The device does not hand large sends to vmnet's TSO: a
   frame written to it carries no segment size, and S8 did not see what segment size vmnet uses. Nor does it leave
   checksums to vmnet's checksum offload, which computes the IPv4 header, TCP and UDP checksums of what it is
   given: the link's contract promises none, and a partial checksum may be one vmnet does not compute, such as an
   IP fragment's or one inside a tunnel.
6. **Receiving.** On another queue, when the link has frames and the driver has buffers, the device reads at most
   as many frames as it has buffers, 64 at a time, into host memory. It cuts what goes in segments there, without
   the device's lock, and takes the lock only to copy frames into the buffers, with one notification: a vCPU that
   rings a doorbell meanwhile waits for copies, not for checksums. The device listens to the link only while it
   waits for frames, with buffers and none held, as vmnet calls again and again while frames wait unread; the
   driver's buffers, `DRIVER_OK` and the link coming up start it again, and frames wait in vmnet meanwhile. Each
   frame follows the offloads the driver has when its first part is written, and one prepared before an offload
   command is prepared again:
   - A frame within the MTU goes as it is, with `DATA_VALID` when it is TCP or UDP, not a fragment, and the driver
     has `GUEST_CSUM`, since vmnet verified it.
   - A larger TCP frame, which vmnet coalesced, goes whole to a driver with `GUEST_CSUM` and TSO for its IP version
     when it has no CWR, as `GUEST_ECN` is not offered: `gso_type` TCPv4 or TCPv6, `gso_size` the MTU less its IP
     and TCP headers, `hdr_len`, and `NEEDS_CSUM` with the pseudo-header's sum in the TCP checksum, `csum_start` at
     the TCP header and `csum_offset` 16 (5.1.6.4.1).
   - Otherwise it goes in segments of that size, with complete checksums. Any other larger frame is dropped.
   - Without `MRG_RXBUF` a frame takes one buffer, or is dropped when the buffer cannot hold it; with it, as many as
     it needs, all but the last full, and `num_buffers` counts them.
7. **Link state.** `STATUS` says the link is up. When a daemon restart moves the machine to a new network
   ([ADR-0010](0010-workers-rejoin-a-restarted-daemon.md)), the device says the link is down with a configuration
   change, takes the new link, passes no frames for 2 seconds and says it is up with another change, which makes the
   guest take a new address. The previous link stops once the passes that used it end.
8. **Windows.** `netkvm.inf`, `.cat`, `.sys` and `netkvmp.exe`, which the setup file copies, from
   `NetKVM/w11/ARM64` of virtio-win 0.1.302, are in `ThirdParty/virtio-win/netkvm`, unchanged, with SHA-256 digests
   that a test checks. `WindowsDriver` lists them beside `viogpudo`; the build copies both into the app's
   `WindowsDrivers`, the store puts both on the answer disc, and the first logon adds both to the driver store with
   `pnputil /add-driver /install`. Setup and the first logon still run without a network
   ([ADR-0024](0024-windows-machines.md)); Windows binds NetKVM to the device at the next start. Linux guests use
   their own `virtio_net`.
9. **No NCM.** The USB adapter of ADR-0026 is removed. A machine has one network device.

## Consequences

- Host to guest, TCP arrives in frames of up to 58 KiB that NetKVM passes to Windows' segment coalescing, and Linux
  to its own: 4 to 23 Gbit/s in Windows, where WE-05 asks for 3. Guest to host, the device cuts large sends into
  frames of the MTU in the worker, which costs a copy and a checksum per segment: 2.5 Gbit/s in a Debug build, with
  no target yet. Leaving each segment's TCP checksum to vmnet's offload, with the link's contract saying so, would
  save the checksum. A driver that turns segment coalescing off gets every segment cut by the device: 1.4 Gbit/s
  host to guest in a Debug build, with the receive queue's thread busy throughout, mostly on checksums. With the
  cutting under the device's lock, NetKVM's doorbells held a vCPU for most of the time and that rate was
  0.12 Gbit/s, below NCM's.
- The display and the network rest on attestation signatures, which Microsoft calls testing ones. If Windows
  stopped trusting them, the display would fall back to the ramfb and the network would have no driver.
  `IntegrationTests.Windows` checks the driver's signer and that the adapter is up.
- vmnet does not give the size of the segments it coalesced, so `gso_size` is the largest segment the MTU allows.
  Windows counts coalesced segments from it, and a guest that forwards such frames cuts them at that size.
- There is one queue pair, so one host thread moves each direction. Multiqueue and receive side scaling would come
  after a measurement asks for them.
- virtio-win does not test its Arm64 drivers. A bug of NetKVM's on Arm shows first in OSMates.
- The firmware's `VirtioNetDxe` binds the device too, and adds network boot options. They stay behind Windows Boot
  Manager, which `IntegrationTests.Windows` checks on the firmware's console; a restart took about 20 seconds to an
  address on the development machine.
- A Windows machine installed before this has no NetKVM in its driver store: it is created again, or gets the
  driver with `pnputil` by hand.
- RL-07 has no USB network adapter ID to register, and the serial port is always on port 3.
- vmnet's virtio header mode stays unused while its headers break VIRTIO 1.3; S8's probe shows how to check them.
