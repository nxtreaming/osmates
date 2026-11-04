# Probe NW-02, day 0

A single-file program that measures host-mode vmnet networks for library machines
([ADR-0148](../../../adr/0148-library-machines-join-host-only-and-shared-networks-by-name.md)). It is evidence, not
product code.

Build it with `swiftc -O -o .build/nw02-probe docs/spikes/probes/nw02/vmnet-host-only.swift` and sign it with
`codesign --force --sign - --entitlements docs/spikes/probes/nw02/ent.plist .build/nw02-probe`, which gives it
`com.apple.security.virtualization` only. `run.sh` runs the rows from the repository root.

| Arguments | Prints |
|---|---|
| `--vmnet host` | two DHCP clients of the probe's own on a host-mode network: leases and their options, client to client, client to the Mac's address, the Mac's ping to a client, 20 echoes to 1.1.1.1 through the gateway around the Mac's IP forwarding count, DNS over UDP and TCP 53 to the server DHCP names, TCP 22 to the Mac, the bridge's ifconfig |
| `--vmnet host-nodns` | the same on a network made with `vmnet_network_configuration_disable_dns_proxy` |
| `--vmnet static` | on a default host and a default shared network, a client with a lease and one sending from an address it chose without one: the Mac's ping, client to client both ways, client to the Mac |
| `--vmnet two-host`, `host-shared`, `two-shared` | a client on each of two networks, echo from one to the other through its gateway both ways, and to the Mac's address on the other network |
| `--vmnet handoff` | a host-mode network rebuilt from its serialization in the same process: a lease on it and echo to a client on the first |
| `--vmnet subnet` | host and shared mode on 192.168.209.0/24, 10.77.0.0/24 and 172.30.77.0/24, each set by its network's address and by the Mac's (.1), alone and with a reservation of .10 for the client: every call's status, the lease, echo to the Mac and the Mac's ping |
| `<test guest> <work dir> peer` | the test guest on `VZVmnetNetworkDeviceAttachment` over a host-mode network beside a client of the probe's own and a listener on the Mac's address: the guest's ping to the client, its TCP to the listener and its lookup of example.com; the client's echo to the guest, the Mac's ping and HTTP to it |
| `<test guest> <work dir> outside` | the same with the guest's ping to 1.1.1.1 and TCP to 1.1.1.1:443 |

Every vmnet call has a 10 s limit and prints its status and time; each run prints the load average first. The rows
make vmnet networks, which macOS's network sharing service serves for running machines too, so they run with no
machine running. The guest is `.cache/guest-images/test-guest` (`scripts/make-test-guest.sh`), one boot at a time.

The Mac's address on a network is its subnet's second: vmnet reports a subnet it chose by that address, so the probe
masks it first. Its tables are in ADR-0148.
