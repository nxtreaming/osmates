# ADR-0026: The Hypervisor.framework engine's network adapter is a USB NCM device on a vmnet interface

- Status: superseded by [ADR-0042](0042-virtio-net.md), but for point 5, the link, and point 7, Setup without a network,
  which ADR-0042 restates. Its consequence on Virtualization.framework's NAT is amended by
  [ADR-0078](0078-network-start-and-readiness.md) once its probe selects a network of the worker's own for those
  machines.
- Date: 2026-10-08
- Evidence: `IntegrationTests.HypervisorEngine` (Ubuntu 26.04 takes an address and reaches its gateway),
  `USBNetworkAdapterTests`; Windows 11 with its own driver taking an address, reaching the Internet and
  downloading at 190 Mbit/s

## Context

A machine on the Hypervisor.framework engine had no network. Windows on Arm has no driver in the box for
virtio-net, the device Virtualization gives Linux and macOS guests. It has one for USB adapters of the CDC Network
Control Model (NCM), `UsbNcm`, and Linux has `cdc_ncm`. The engine already has an xHCI controller with bulk and
interrupt endpoints ([ADR-0023](0023-optical-discs.md)).

On the host, vmnet gives a process with the `com.apple.security.virtualization` entitlement an interface on one
of its networks: `vmnet_interface_start_with_network` (macOS 26) returns a handle that `vmnet_read` and
`vmnet_write` exchange Ethernet frames through, without root. A probe took an address from the network's DHCP
server that way, with a MAC address of its own choosing.

The standards are CDC 1.2, ECM 1.2 and NCM 1.0 with its errata, from the USB Implementers Forum.

## Decision

1. **Device.** A high-speed USB device on root hub port 3, after the keyboard and the tablet; optical drives take
   the ports after it. Its two interfaces, communications (02h/0Dh/00h) and data (0Ah/00h/01h), are one function by
   an interface association descriptor, which is what Windows binds its driver to. The data interface has the two
   alternate settings NCM asks for, without endpoints and with the bulk pair.
2. **Transfer blocks.** 16-bit blocks only, of 32768 bytes at most each way, with datagrams on 4-byte boundaries
   and any number of them. A block to the host has its one NDP16 right after the header; a block from the host
   may have its NDP16s anywhere, chained, with or without checksums, which the adapter drops unchecked. What a
   block describes wrongly is not sent, and the endpoint goes on: NCM prescribes nothing for a malformed block.
3. **Requests.** GetNtbParameters, GetNtbInputSize and SetNtbInputSize, which every function has, and
   SetEthernetPacketFilter. The adapter passes every frame of its link unless the filter is empty, which ECM
   allows a function. No statistics, multicast lists, wake patterns, address or datagram size changes.
4. **Link state.** Selecting the data interface's second setting announces the speed, 480 Mbit/s each way, and
   then the connection, in NCM's order. Selecting the first, or a new configuration, returns the function to its
   defaults and flushes what it held.
5. **Link.** The composition root gives the engine a link per machine: frames out, a receiver for frames in, and
   a stop. In the worker it is a `VmnetInterface` on a vmnet network: for `nat`, a shared-mode network of the
   machine's own; for a named network, the worker's or the daemon's, as [ADR-0008](0008-vmnet-network-ownership.md)
   has it. vmnet allocates no address: the frames carry the MAC address of the machine's spec, which the string
   descriptor gives the guest. After a daemon restart the adapter moves to the new network's interface.
6. **Flow.** Frames from the network wait in the adapter, 1024 at most, until the guest reads; more are dropped,
   as a full ring drops them. A frame the guest sends goes to vmnet on the vCPU thread that rang the doorbell.
7. **Windows Setup** runs without the adapter ([ADR-0024](0024-windows-machines.md)), so that it installs what
   the media holds and asks for no account of Microsoft's.
8. **IDs.** pid.codes' test ID `1209:0004`, which may not ship (ADR-0020).

Where the standards are silent: the default packet filter is directed, broadcast and multicast frames; a block
that ends on a packet boundary needs no zero-length packet here, as the controller ends a transfer where the
device's data ends; the sequence number wraps.

## Consequences

- Windows and Linux guests on the engine reach the network with drivers they already have.
- Each block costs a trap, and frames are copied through the worker: slower than virtio-net with offloads, which
  needs a driver Windows lacks.
- Each machine on `nat` has a subnet of its own, where machines on Virtualization's NAT share one.
- The adapter has no checksum or segmentation offload, and vmnet's are off.
