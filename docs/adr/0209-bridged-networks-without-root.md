---
status: proposed
date: 2026-11-19
---

# ADR-0209: A bridged machine is on a vmnet interface its worker opens in bridged mode, without root; a root helper is the fallback

## Context

A bridged machine is a device of its own on the Mac's network: an address from that network's DHCP, reachable from
other devices there, as a PC on the same switch. Library machines have NAT, shared and host-only networks
([ADR-0148](0148-named-host-only-and-shared-networks.md) point 7 left bridged out). This spike decides whether
OSMates can offer bridged without an entitlement Apple must grant, and how.

What the platform documents, as of the macOS 27.0 SDK and Apple's pages on 2026-11-19:

- `VZBridgedNetworkDeviceAttachment` (macOS 11): "Using a VZBridgedNetworkDeviceAttachment requires the app to have
  the "com.apple.vm.networking" entitlement"; without it the configuration is invalid. The entitlement "is restricted
  to developers of virtualization software. To request this entitlement, contact your Apple representative." An answer
  on Apple's developer forums says it is a managed capability, requested through a DTS code-level support request. OSMates
  asks for none ([ADR-0002](0002-public-apis-only.md)).
- `VZFileHandleNetworkDeviceAttachment` (macOS 11): a connected datagram socket that carries frames; "This attachment
  doesn't require your app to have the com.apple.vm.networking entitlement." Its `maximumTransmissionUnit` (macOS 13)
  is 1500 to 65535, and `SO_RCVBUF` should be at least twice `SO_SNDBUF`, four times for best performance. Filtered
  runs use it ([ADR-0086](0086-worker-enforces-network-egress-policy.md)).
- `vmnet.h`: `VMNET_BRIDGED_MODE` (macOS 10.15) "Bridges the vmnet interface with a physical network interface", named
  in `vmnet_shared_interface_name_key` (macOS 10.15); `vmnet_copy_shared_interface_list` (macOS 10.15) returns the
  interfaces bridged mode can use, since "not every network interface on the system can be used with bridged mode"; an
  MTU in a bridged interface's description is an error. Bridged mode exists only on `vmnet_start_interface`
  (macOS 10.10): `vmnet_network_configuration_create` (macOS 26) takes "Shared mode or host-only mode", so a bridged
  interface has no `vmnet_network_ref`, no serialization another process can rebuild, and no
  `VZVmnetNetworkDeviceAttachment` (macOS 26). The header says nothing about root or entitlements; it has
  `VMNET_NOT_AUTHORIZED`.
- Apple's vmnet page: "A sandboxed user space process must have the com.apple.vm.networking entitlement in order to use
  the vmnet API." The entitlement's page calls it "whether the app manages virtual network interfaces without
  escalating privileges to the root user" and "required to use the vmnet APIs". OSMates is not sandboxed, and
  `osmatesd` and the worker already make shared and host-only networks with `com.apple.security.virtualization` alone
  (ADR-0148, [ADR-0026](0026-hypervisor-network.md)).
- `SMAppService.daemon(plistName:)` (macOS 13) registers a launch daemon whose property list is in the app's
  `Contents/Library/LaunchDaemons`, with `BundleProgram` relative to the bundle. "The system won't bootstrap the
  LaunchDaemon until an admin approves the LaunchDaemon", and `status` is `requiresApproval` until then. The switch is
  in System Settings > General > Login Items & Extensions (the pane's name on 27.0.1) and asks for an administrator.
  Apple's forum guidance is that the app and the helper are signed by the same Apple-issued identity; ad hoc signing
  fails.
- An `XPCListener` made with a `requirement`, an `XPCPeerRequirement` (both macOS 26), takes only peers that match it,
  such as `isFromSameTeam(andMatchesSigningIdentifier:)`.
- [ADR-0005](0005-process-model.md) point 5: nothing runs as root and there is no privileged helper.

## Measurements

On 2026-11-19, macOS 27.0.1 (26A434), a Mac mini with Ethernet (en0, no link) and Wi-Fi (en1, set to MTU 1492),
load 9 to 57 from other builds, by `scripts/probes/bridged-helper` as the signed-in user: no `sudo`, no daemon
registered, no network setting changed.

| Row | Result |
|---|---|
| `vmnet_copy_shared_interface_list` | en0 and en1 |
| bridged start, ad hoc, no entitlement | `VMNET_FAILURE` within 2 to 18 ms on en0 and en1 |
| bridged start, ad hoc, `com.apple.security.virtualization` only | `VMNET_SUCCESS` within 31 to 2669 ms on both, over 642 ms only at load 57; en1: MTU 1492, packets up to 1506 bytes; en0: 1500 and 1514; 256 packets a read and a write |
| the same with vmnet choosing the MAC | a locally administered MAC, another at each start |
| the same with checksum offload and TSO | `VMNET_SUCCESS`, packets up to 65550 bytes |
| bridged start on en5, which the list leaves out | `VMNET_SUCCESS` |
| bridged start on bridge0 (Thunderbolt Bridge), which the list leaves out | no answer within 8 s |
| stop | `VMNET_SUCCESS` within 27 to 829 ms |
| frames on en1 through the probe's relay, its own MAC | the client's ARP probe from 0.0.0.0 (RFC 5227): the Mac answered it, the router left it unanswered, in 6 of 6 runs with either MAC; the network's DHCP server offered at the second DISCOVER and leased within 3.3 s; then the router answered ARP and 3/3 echoes, 3/3 in 1506-byte frames, and the Mac answered ARP and 3/3 echoes, every reply addressed to the client's MAC; 1514-byte frames and 10 frames from another MAC dropped by the relay |
| the same with vmnet's MAC | the same, the lease within 6.2 s |
| two clients at once on en1 | each its own lease, router and Mac reachable from both |
| an AF_UNIX datagram socket whose peer closed first | `shutdown(2)` fails with `ENOTCONN`, and a `recv` blocked on it was still blocked after 2 s |

Not measured, since each needs a guest, root, an Apple-issued identity or a change to the Mac's network:

- a Virtualization.framework guest on the relay, its throughput against NAT, and a connection into it from the Mac or
  from another device;
- an engine guest;
- which MAC the network sees for a client bridged on Wi-Fi: replies reached the client after vmnet and the bridge
  handled them, and the router's silence on the ARP probe fits a bridge that puts the Mac's MAC on the client's frames;
- Ethernet with a link, a change of Wi-Fi network, or a move between Wi-Fi and Ethernet while bridged;
- a network with 802.1X or port security;
- the root helper: its registration and approval, its run as root, its XPC peer requirement, the descriptor it hands
  over, and the probe's `refusals` and `frames --helper` rows. Only `bridged-helper check` ran, offline. The rest needs
  an Apple-issued identity, `sudo` and an approval, which the probe's README leaves to an administrator;
- root without the entitlement.

## Decision

1. **The worker opens the bridged interface.** vmnet starts a bridged interface for a process that has
   `com.apple.security.virtualization`, which the worker has, without root and without `com.apple.vm.networking`. It
   is the access OSMates already depends on for shared and host-only networks, measured rather than documented for a
   process outside App Sandbox. So no helper runs, nothing runs as root, the person approves nothing, and ADR-0005
   point 5 stands.
2. **Each engine's path.** A bridged interface belongs to its worker, since vmnet gives no network object to hand over.
   - Virtualization.framework: the machine's device is on `VZFileHandleNetworkDeviceAttachment`, and the worker relays
     its frames to the bridged interface without offloads, as a filtered run relays to a vmnet network
     (ADR-0086 decision 1). Open runs take the relay too: without the entitlement there is no framework attachment for
     bridged.
   - The engine: its virtio-net device on the bridged interface behind the filter's port, as every engine run is. The
     interface takes checksum offload (`vmnet_enable_checksum_offload_key`, macOS 12) and TSO (`vmnet_enable_tso_key`,
     macOS 11) in bridged mode.
3. **What the relay checks.** The guest is untrusted, and on a bridged network it reaches every device on the Mac's
   network:
   - an interface from `vmnet_copy_shared_interface_list` only, read when the machine starts: vmnet started an
     interface its list leaves out and never answered for another;
   - a frame to the network from the machine's MAC only, a whole header and at most the interface's packet size;
   - a frame to the guest only for the machine's MAC or a group address;
   - the MSS of a TCP SYN in either direction clamped to the interface's packet size (RFC 6691, RFC 1624), since the
     file handle's MTU is 1500 at least and a link can be less;
   - each `vmnet_*` call through `VmnetCalls` with its limits ([ADR-0078](0078-network-start-and-readiness.md));
   - a receive on the relay's socket that wakes on its own, every 250 ms in the probe, since `shutdown(2)` did not end
     a blocked one within 2 s once the peer had closed.
4. **A canary.** A guest check starts a bridged interface with the worker's signature on the first listed interface
   and fails when vmnet refuses it, so a macOS that asks for root or the entitlement fails a check before a person.
5. **The fallback is a root helper.** If the canary fails, bridged comes through a launch daemon in the app, registered
   with `SMAppService.daemon(plistName:)` and approved once in Login Items & Extensions. The probe holds it:
   - it starts on demand from its Mach service and exits 30 s after its last session. It keeps root while it runs:
     nothing in the probe drops it, and whether vmnet keeps working after a drop is not measured;
   - its listener takes only OSMates' team and one signing identifier, osmatesd's in the product
     (`XPCPeerRequirement.isFromSameTeam(andMatchesSigningIdentifier:)`, macOS 26), so the worker sends root no
     request;
   - a request is at most three strings: `open`, an interface from vmnet's list, and a unicast, locally administered
     MAC that no other session holds; or `stats`. Any other key, type, length or value is refused by name;
   - it opens bridged mode only, at most 8 sessions with one interface each, and hands back the other end of a datagram
     socket, which osmatesd passes to the worker as it passes other descriptors
     ([ADR-0007](0007-ipc-contracts-and-wire-format.md)); the session's end stops the interface;
   - that socket is the part of root the worker reaches: every frame the guest sends crosses it into the helper. So
     root reads a frame's length and source MAC on the way out and its destination MAC on the way in, and nothing
     more. The MSS clamp is a fix for the link's MTU, not a check, so it runs on the worker's side of the socket.

   That path needs root and an approval, so its rows in the probe's README are for an administrator, and it amends
   ADR-0005 point 5 if it is built.
6. **Go, on the guest run.** Bridged goes ahead with point 1 if a Debian 13 guest on Virtualization.framework, on the
   relay to a bridged interface: takes a lease from the Mac's network's DHCP, accepts a connection from the Mac and from
   another device on that network, and moves to that device at least 90% of what the same guest moves on NAT, each way,
   by the medians of `throughput.sh`. If it fails, bridged is dropped and the known issues page names host-only
   networks with port forwards ([ADR-0084](0084-port-forwards-through-the-guest-agent.md)) instead.

## Consequences

- No root process, no approval, no new trust boundary on the Mac, while macOS keeps today's behavior.
- A bridged guest is a device on the person's network, reachable from every device there, behind no NAT of the Mac's.
  Its own firewall matters, and a network with 802.1X, a MAC limit per port or a captive portal may refuse it. On the
  measured Mac, Wi-Fi bridged too: replies came back addressed to the client's MAC. Which MAC the network sees for a
  guest bridged on Wi-Fi, the guest's or the Mac's, is not measured, so neither is how 802.1X or a MAC limit treats it.
- Every frame of a bridged Virtualization.framework run crosses the worker, with no offloads: ADR-0086 measured that
  relay at 11.4 Gbit/s from guest to Mac and 12.2 back, above the Mac's links, at about 2.2 s of CPU per GiB.
- The bridged interface is the worker's. It does not depend on osmatesd, survives a restart of osmatesd, and ends with
  the worker. Two bridged machines each have their own interface; the probe found two leases on one Wi-Fi at once.
- A guest whose MTU is above the link's loses any frame past the interface's packet size, as on a wire: the clamp
  covers TCP, not UDP or ICMP. The guest run checks what this costs.
- vmnet chooses a new MAC at each start when asked to, so the machine keeps its own MAC, which its DHCP requests carry.
- Egress policy on a bridged run, a bridged choice in the Network pane and the CLI, and a new interface after a move
  between Wi-Fi and Ethernet are the build's own design, under ADR-0086 and ADR-0148.
- OSMates relies on measured behavior for bridged as it does for shared and host-only networks; the canary watches it.
- If the fallback is built, root takes more than bridged vmnet asks of the worker: the helper keeps root while it runs,
  and the frame socket is a surface of root that a guest which escapes into the worker reaches, with every frame it
  sends. Root's work on a frame stays at its length and MAC addresses.

## Alternatives

- `VZBridgedNetworkDeviceAttachment` with `com.apple.vm.networking`: needs Apple's grant, which OSMates does not ask
  for, and the engine would still need vmnet.
- The root helper first, as planned: a root daemon, an administrator's approval, and a root process that takes requests
  from the person's session and reads every frame a guest sends, for what vmnet gives the worker without them. It is
  kept as the fallback.
- Host-only networks with port forwards: no presence on the Mac's network; the known issue if bridged is dropped.

Tests: `scripts/probes/bridged-helper` (`bridged-helper check`, `bridged-probe try`, `bridged-probe frames`); the guest
rows are in its README.
