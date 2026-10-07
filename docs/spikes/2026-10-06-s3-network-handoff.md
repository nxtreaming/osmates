# Spike S3: vmnet network hand-off from osmatesd to workers

- Date: 2026-10-06
- Host: macOS 27.0 (26A428), Apple M4 Pro, Xcode 27.1
- Build: Debug, signed with Apple Development (team D7HJ5TFYCU), hardened runtime
- Repeatable check: `IntegrationTests.NetworkHandoff` in `Packages/OSMatesKit/Tests/OSMatesIntegrationTests`,
  run by `make integration`
- Decision: [ADR-0008](../adr/0008-vmnet-network-ownership.md)

## Question

ADR-0005 makes `osmatesd` own vmnet networks and hand them to workers in serialised form. The header of
`VZVmnetNetworkDeviceAttachment` says that "a VM can only use the `network` that is created by the same
application process", and the research could not tell what an "application process" is. Can a VM in
`OSMatesWorker.app` (bundle `com.osmates.OSMates.Worker`) use a network created by `osmatesd` (signing
identifier `com.osmates.OSMates.Daemon`), both signed by the same team?

## Method

1. `OSMates.app --register-daemon` registers `osmatesd` with `SMAppService.agent(plistName:)`. launchd starts it
   on the first XPC message.
2. `osmates vm start <spec>` asks `osmatesd`, which launches a new worker instance with `NSWorkspace`
   (`createsNewApplicationInstance`).
3. The worker checks in, receives `vmnet_network_copy_serialization()` as an XPC attachment,
   rebuilds it with `vmnet_network_create_with_serialization()` and starts the VM with
   `VZVmnetNetworkDeviceAttachment`.
4. The test guest is Alpine Linux 3.24.2, built by `scripts/make-test-guest.sh`. It runs DHCP or takes a static
   address, then answers HTTP on port 8080 and can ping a peer.

Each variant was also run with the worker creating the network itself, to separate cross-process effects
from network configuration effects.

## Results

| # | Network | Owner | Result |
|---|---|---|---|
| 1 | default subnet | osmatesd | **Works.** DHCP lease, host reaches guest |
| 2 | default subnet, second worker | osmatesd | **Works.** Guests in two workers reach each other |
| 3 | default subnet | worker | Works |
| 4 | VZ NAT (baseline) | n/a | Works |
| 5 | explicit subnet (`vmnet_network_configuration_set_ipv4_subnet`) | worker | VM starts, no traffic: no DHCP, no host interface for the subnet, static address unreachable |
| 6 | explicit subnet + DHCP reservation, or + port forwarding rule | worker | Same as 5 |
| 7 | explicit subnet + reservation + port forwarding | osmatesd | VM starts; `attachmentWasDisconnectedWithError`: "Internal Virtualization error. Internal Network Error." |
| 8 | default subnet, then `osmatesd` killed (SIGKILL) | osmatesd | Running VMs lose the network at once. The host bridge disappears and the workers get **no** delegate callback |
| 9 | after 8, osmatesd relaunched on demand | osmatesd | The daemon starts with no networks and no VM list. Asking for the same network name creates a new network on a new subnet (192.168.64.0/24 became 192.168.65.0/24); old VMs cannot reach new ones |

A probe confirmed that the subnet is passed correctly: `vmnet_network_get_ipv4_subnet` returns the
configured `192.168.206.0/24`, and a subnet with host bits set is rejected with status 1001.

## Conclusions

1. **Go: hand-off across processes works.** For vmnet, "application process" evidently does not mean the same
   process or bundle. Processes signed by the same team (here, the daemon and an embedded helper app of the same
   app) can share a network. ADR-0005 stands.
2. **The network lives exactly as long as its creating process.** A worker's rebuilt reference does not keep the
   network alive, and Virtualization does not report the loss. The owner of a shared network is therefore a
   single point of failure for every VM on it, and recovery has to be built: a worker must notice that the
   daemon went away, ask for the network again and swap its device attachment. This is spike S3b.
3. **Explicit subnets do not work on macOS 27.0 (26A428).** DHCP reservations and port forwarding rules need an
   explicit subnet, so they are unusable too. Stable addresses come from the guest agent reporting its lease;
   port forwarding uses a userspace proxy, as the research recommended. The integration test keeps a canary
   on this.
4. **The daemon's state must survive a restart.** After a restart osmatesd neither knew the running VMs nor
   could `osmates vm stop` reach them. Workers must re-report when the connection to the daemon is
   interrupted.

## Findings from the test harness

Porting the checks to Swift Testing surfaced two more facts:

- **Local Network Privacy.** `URLSession` in the test process failed with "Local network prohibited" when it
  connected to a guest address, while `/usr/bin/curl` started from the same process succeeded. Any OSMates
  process that talks TCP to a guest can hit the same prompt or refusal. That is one more reason for the host to
  control guests through a vsock guest agent rather than through the guest's IP address.
- **Serial console line endings.** The guest's console output ends lines with CRLF, so host code that parses it
  has to split on any newline.

## Follow-up work

- S3b: worker reconnection. Detect daemon loss through XPC session cancellation, re-acquire the network, replace
  `VZNetworkDevice.attachment` at runtime, have the guest renew DHCP, and re-report state.
- File Feedback with Apple for results 5–8. Include the probe and the integration test.
- Keep the canaries (`explicitSubnetCarriesTraffic`, `machinesKeepTheirNetworkWhenTheDaemonExits`) and run
  `make integration` on every macOS beta.
