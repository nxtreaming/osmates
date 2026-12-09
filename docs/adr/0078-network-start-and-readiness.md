---
status: accepted
date: 2026-10-24
---

# ADR-0078: A machine's network starts within limits, and its guest's network, names and clock are reported

## Context

Users of other virtual machine apps on macOS 27.0.x report machines that hang at start: a vmnet interface start that
never completes, a machine that stays at Starting until the InternetSharing process is killed, and a throwaway machine
that ran with no network and a wrong clock and said nothing. One mechanism is public: while nothing holds pf's
reference, as with the firewall's stealth mode off, the default, `pfd` exits without answering, InternetSharing stalls
and `vmnet_network_create` waits for ever, until the Mac restarts. Turning the firewall on with stealth mode on avoids
it; stealth mode is set in the firewall's Options, which only a firewall that is on offers.

OSMates waited on that service without a limit:

- `VmnetInterface` waited on a semaphore for the block of `vmnet_interface_start_with_network`, and its `stop` for
  the block of `vmnet_stop_interface`.
- `vmnet_network_create` ran on a Swift concurrency thread, in `osmatesd` under the network provider's lock.
- `VZVirtualMachine.start()` had no limit. Its async form cannot be cancelled, a task group that races it waits for it
  anyway, and the framework stops only a running or paused machine.
- A worker whose window stays on screen kept a machine that was still starting, and a new start launched another
  worker for the same disk.
- A machine whose network never came stayed `starting`, and jobs waited up to 180 seconds for it.
- A check-in whose shared network failed left the machine to the sweep for exited workers, which lost the cause.
- `readyGuest` returned when its time was up whether the guest had an address or not, and nothing checked that names
  resolve or that the clock the worker set held.

vmnet documents no time limit and no way to cancel a call. A shared network's external interface defaults to the
routing table's default interface, and `vmnet_network_configuration_set_external_interface` names another.
Virtualization.framework's NAT takes no parameters; `VZVmnetNetworkDeviceAttachment` takes a vmnet network its own
process made, which was verified to work, save and restore.

With a full-tunnel VPN the Mac routes a guest's traffic into a tunnel interface (`utun`), and by public reports macOS's
NAT for virtual machines does not translate it there: the guest has an address and a DNS proxy, and nothing past the
Mac answers. A `pf` NAT rule fixes it, which needs root.

## Decision

1. **Limits.** Every vmnet call runs through `VmnetCalls`, on a concurrent queue of its own, never on a Swift
   concurrency thread:
   - creating or rebuilding a network: 8 seconds;
   - starting an interface, until its block: 8 seconds;
   - stopping one, until its block: 5 seconds, which no caller and no deinit waits for.

   Healthy calls run side by side. A call over its limit throws, naming the step and the limit, and its late answer is
   let go: a network is released, an interface stopped. While it has not answered, later calls in that process throw at
   once with how long it has waited. Once it is 60 seconds old, one call at a time tries again, and any answer ends the
   wait; at four unanswered calls a process fails every call without trying until one of them answers. A call that fails
   at once with `VMNET_FAILURE` is tried once more after 1 second. A start whose block has not run is never stopped,
   which vmnet does not document.
2. **Virtualization.framework's NAT.** A machine on NAT takes the framework's NAT or a shared vmnet network its worker
   makes, through `VZVmnetNetworkDeviceAttachment`, as an engine machine has (`VirtualizationNAT.path(for:)`).
   The network check (`scripts/test/network-matrix.sh --probe`) boots the test guest on both in the rows
   stealth on, stealth off, InternetSharing stopped and killed: the worker's network is chosen for a guest when the
   framework's NAT does no better in every row and, for macOS guests, `IntegrationTests.MacOS` passes with readiness and
   a revert. Until then every guest keeps the framework's NAT, whose start has decision 3's limit, and a start past it
   makes a vmnet network once to name the cause. This ADR records the probe's table once it has run.
3. **The framework's start.** `VZVirtualMachine` starts through its completion handler with 15 seconds, and restores
   with 15 seconds plus 15 per GiB of the saved state (measured at up to 3.2 seconds per GiB). Over the limit the machine
   fails, with the network's problem when it has one. A machine still starting cannot be stopped, so its worker reports
   that it ends, and ends, window and all; the framework's process ends with it. `osmatesd` takes reports only from a
   machine's current worker, and holds the next start up to 5 seconds until a worker that said it ends is gone.
4. **Restore.** After a restore from memory, a machine on a network of its worker's own detaches its device for 2
   seconds and attaches it to the network again, so the guest takes an address on the new run's network
   (ADR-0010). The engine's device already does this (ADR-0042 point 7, which ADR-0064 extends to restores).
   Until
   the guest has renewed its address it may still list the saved run's, so after a restore or a network move decision
   8's check starts the address window again, from the agent's answer on its new connection or from the move, and
   within it checks `isolated` and `noDNS` again a second later instead of recording them.
5. **The cause.** A failure to give a machine its network is a `HostNetworkProblem`: the step (shared network, create,
   rebuild, interface start or machine start), the cause (no answer within the limit, an earlier call unanswered for so
   long, or vmnet's status and its meaning), what `socketfilterfw --getglobalstate --getstealthmode` printed within 2
   seconds (socketfilterfw(8)), shown as printed, and the interface the Mac reaches the internet through, found by a
   routing-socket lookup toward a documentation address (RFC 5737, route(4)) that sends nothing; a point-to-point
   interface is named a tunnel. Its text names macOS's network sharing service when vmnet did not answer and says what
   to do: with the firewall off, turn it on and Enable stealth mode in its Options, and with only stealth mode off, turn
   that on, then restart the Mac; otherwise restart the Mac; either way, or start the machine without a network. Stealth
   mode counts as on only while the firewall is on. OSMates never changes the firewall.
6. **No network at start.** The machine fails, with the problem in its status, its event and its job, and nothing falls
   back to another network. When one call hangs that is under 30 seconds from the start request: about 2 to launch
   and check in, the longest limit on the path (create 9 with its retry, interface 8, the framework's start 15 and, on
   the framework's NAT, a create of 9 to name the cause), and up to 2 to read the firewall's state. A start from saved
   memory has the restore's limit.
7. **Start without a network.** A start may ask for no network for that run only, in `StartOptions` beside ADR-0071's
   window choice: `vm start --no-network`, `vm_start` with `network: false`, Start Without Network beside the failure in
   the library, and on the window's start-failure alert. The machine has no network device, as a PC with its card out;
   the engine's PCI slots do not move (ADR-0042 point 2), and the configuration keeps the network. Memory saved from
   such a run records it and is restored the same way. `vm_run` does not offer it. The design also refused a start
   without a network that restores memory saved with one; nothing starts a named machine from saved memory yet, so it
   is not built, and the suspend of [ADR-0064](0064-hypervisor-memory-and-suspend.md) adds the refusal.
8. **Readiness.** Once the guest agent answers in a run, the worker checks the guest's network, off its event loop:
   - `off` without a network device, which the window and the library show from the start;
   - `guest/info` every second for an IPv4 address outside 127/8 and 169.254/16, for 20 seconds from the agent's
     answer on a new connection, then `noAddress` and every 5 seconds;
   - on a host-only network, `unchecked` once the guest has an address, until host-only readiness defines what it should reach;
   - then `network/check`: TCP to port 53 of up to three of the Mac's name servers whose route leaves through the
     interface of the Mac's internet route, 3 seconds each, at once, closed without data (RFC 7766 makes TCP part of
     every name server), and one query for the root zone's name servers over UDP to up to three of the guest's own
     (RFC 1035; resolv.conf(5), and the adapters' DNS servers on Windows);
   - every target silent or unreachable is `isolated`, naming the interface, a tunnel such as a VPN when it is
     point-to-point; no route is `isolated` too; no lookup answered is `noDNS`; no target behind a tunnel is
     `tunnelUnchecked`, and no target otherwise `unchecked`; else `connected`; a lost attachment is `lost` until the
     next check.

   It checks again after a network move, a restore, a resume, a lost attachment, and every 30 seconds while the guest is
   not connected, and waits while the machine is paused, a snapshot holds it or the agent is silent (ADR-0071), asking
   again what was in flight. A connected guest is not probed again. A restart of the guest, or a new connection of its
   agent, as after a restart Virtualization.framework does not report, drops the verdict and starts the check over,
   since the agent can start before DHCP answers; an event records only a verdict that differs from the last one
   recorded. The guest is untrusted: the host refuses a reply that answers for other targets, out of order, with more
   than three lookups, a server that is not an address or an unknown outcome; a lying guest only misreports its own
   readiness.
9. **Clock.** The worker sets the guest's clock at the agent's first answer of every run (ADR-0065) and after a resume,
   a restore, a snapshot's pause and a restart, and reads it back from `guest/info`'s new `time`, the last thing the
   agent reads. Within 1 second of the Mac's clock, beyond what half the round trip leaves uncertain, is `synced`;
   otherwise `drifted`, with the offset and why. A clock not read, as from an older agent, is `unchecked` and does not
   warn; the design warned for any clock not synced, which would warn on every machine with an older agent. The host
   refuses nanoseconds of a second or more and a time more than 100 years from the Mac's before it converts either.
10. **Where it shows.** The events `networkChanged` and `clockChanged` when a verdict changes; `vm info` and `vm_info`;
    `vm start --wait agent` and `vm_start` with `wait_for: agent`, which wait for the agent as ADR-0071 says and then
    return as soon as there is a verdict, waiting for one at least 25 seconds, the worker's 20 for an address and a
    3-second check; ssh then waits for an IPv4 address up to 30 seconds from its request. `osmates run` and `vm_run` run
    the command anyway and add one line starting "Warning:" with the reason when the network is `noAddress`, `noDNS`,
    `isolated`, `tunnelUnchecked` or `lost`, or the clock drifted: `osmates run` on standard error after the command,
    `vm_run` first in its text with `network` and `clock` in its structured content. For the same set the window's
    subtitle says No Internet Connection and the library shows the reason; `off` shows as No Network.
11. **Shared networks.** `osmatesd` makes them through `VmnetCalls` without holding its lock across the call, and
    requests for one name share one call. A check-in whose network fails marks the machine failed with the problem
    before it answers. A rejoin whose network fails keeps the adopted machine without a lease, the worker reports the
    network `lost` and rejoins on its retry delays, and the next rejoin makes the network.
12. **Tunnels.** Without root, OSMates does not change macOS's NAT rules. It detects the case through decision 8 and
    says so; the README lists it as a known issue. `NetworkSpec.externalInterface`, from a spec file, sets a shared
    network's external interface, to check with a WireGuard setup in split, split-DNS and full variants
    (`scripts/test/network-matrix.sh`), which records what guests on both engines reach, the warnings of `osmates run` and
    `vm_run`, and whether the Mac itself reached the internet meanwhile. That result determines how NAT can reach
    a Mac tunnel without root.

## Consequences

- No start waits on macOS's network sharing service without end, and a failed one says which step failed and what the
  Mac reported. A service that does not answer still needs the Mac restarted, which OSMates cannot do for it.
- A Virtualization.framework start that does not finish costs its worker and its window; the library, the CLI and MCP
  keep the reason.
- Until the probe selects the worker's network, machines on Virtualization.framework's NAT still share one subnet and
  reach each other; after, each has a subnet of its own (ADR-0008 decision 1), and a revert to memory costs about 2
  seconds of link and a new address.
- Each run makes one TCP connection from the guest to the Mac's name servers and one UDP query to its own, more only
  while the guest is not connected. A guest learns the addresses of the Mac's name servers, which may be a company
  network's.
- A guest that resolves names another way than the servers it lists, as through DNS over HTTPS, may read `noDNS`
  falsely; the reason names the servers tried. Readiness needs the agent: a machine without one has none.
- A machine started without a network has none until its next start.
- Each limit is at least four times the longest time `timesStartsAndRestores` measures over 20 starts per engine and
  3 restores of 1 and 4 GiB, or this ADR raises it.
- `osmates run` and `vm_run` warn and go on; a command that needs the network fails on its own, under the warning.
- The agent's protocol gains a method and a field; agents of another build are replaced first (ADR-0040).

## Amendments

- 2026-11-18: Point 5 and the first consequence. A hung service no longer needs the Mac restarted: `sudo pfctl -E`
  turns on the packet filter and takes a reference on it without loading rules (pfctl(8)), which holds until the Mac
  restarts. While the firewall or its stealth mode is off or unread, the suggestion names that command in Terminal
  first, then stealth mode and a restart as the fix that lasts; with both on it still says to restart. OSMates runs
  neither. A start whose block comes after point 1's limit is let go as before, and now has a test: the interface's
  calls go through `VmnetInterfaceFunctions`, whose stand-ins answer a start late; a late success is stopped and its
  network released once the stop answers, a late failure stops nothing, and either ends the wait that held the
  process's other calls.

- 2026-11-11: Points 2 and 12. NAT follows the Mac's VPN without root: a shared network's external interface is the
  tunnel the Mac's internet route enters, and a network is made again when that route changes. The other way, TCP
  and UDP ended at the worker's sockets as the divert seam of
  [ADR-0086](0086-worker-enforces-network-egress-policy.md) ends some TCP, was not taken, for these reasons:
  - vmnet documents `vmnet_network_configuration_set_external_interface` for this choice, and point 12's
    `externalInterface` already names a tunnel from a spec file.
  - An open Linux or macOS machine on Virtualization.framework gives the worker no frames, so diverting would cover
    only filtered runs. Covering every flow would also put the guest's TCP on the Mac's stack and its UDP on sockets
    of the worker, with no ICMP, where ADR-0086 decision 7 keeps no TCP stack of OSMates' own.
  - Point 2's choice is made: every Virtualization.framework machine on NAT takes a shared-mode vmnet network of its
    worker's own through `VZVmnetNetworkDeviceAttachment`, and `VirtualizationNAT` goes. The framework's NAT takes
    no external interface, and a run never changes its attachment kind (ADR-0086 decision 4); a move between two
    vmnet networks does (ADR-0010). Each such machine gets a /24 of its own, as ADR-0008 decision 1 wanted.
  - That sets point 2's gate aside: its `--probe` rows have not run. What it gives up: while the network sharing
    service hangs, a Linux or macOS start on NAT stops at the network's create after point 1's 8 seconds, with
    `NetworkSetupError` naming the step, where the framework's NAT started the machine without an address. Point 6
    already takes that for every other network, and an engine start stops the same way: the start ends with its
    reason well within 30 seconds of the request, which is what a start whose network does not come must do, and
    point 7 still starts it once without a network. The matrix's `stealth-off`, `sharing-killed` and `sharing-hung`
    rows check it on real guests.
  - A machine that carries the Mac's own tunnel, as a VPN server the Mac connects to, must not be on a network that
    follows the uplink: its network would follow the tunnel it carries, and send its own traffic into that tunnel; on
    NAT it would also take a new /24, which leaves the Mac's endpoint stale. It goes on a shared network that names the
    Mac's interface, at a fixed address (amended 2026-12-08).

  How it works:
  - The uplink is the interface of point 5's route lookup when it is point-to-point, else the routing table's default
    (`NetworkUplink`). The worker reads it as it makes a network of its own, NAT or a spec's shared network that names
    no interface, and gives that network the tunnel as its external interface.
  - The runner reads it again 1 s after each change Network.framework's path monitor reports, as a VPN adds routes
    after its interface, and every 10 s besides. A new uplink is a join (`NetworkJoin.uplinkChanged`): on
    Virtualization.framework a new network and attachment after point 4's 2-second detach, on the engine a new
    network and interface behind the filter's port, whose link goes down and up (`JoinedNetwork` keys on the
    uplink). The guest asks for a lease again and has the network back well within 30 s. A detached run joins
    nothing; host-only networks and a spec's network that names an interface keep theirs.
  - MTU: vmnet's NAT sends a guest no ICMP fragmentation-needed, so a guest at 1500 behind a smaller uplink loses
    every full-size packet it sends out. A direct Virtualization.framework run's network of its own therefore carries
    the MTU of the Mac's internet route whenever it is below 1500, a VPN's tunnel and a PPPoE link's 1492 alike, raised
    to 1280 at least, through `vmnet_network_configuration_set_mtu`, so the guest's link takes it at its start. The MTU
    is the route's from an RTM_GET, or its interface's when the route sets none, as ADR-0086's clamp reads it. Later
    networks of the run keep the first one's MTU, since a link takes its MTU only as it starts, and a new MTU on the
    same route is no new uplink. A restored guest's link keeps the MTU it was saved with, which differs from its
    network's when the route's MTU changed in between. An engine's device and a filtered run's file handle stay at
    1500, and the filter clamps TCP to the route's MTU (ADR-0086, 2026-11-09). osmatesd's shared networks stay at
    1500 too: machines of both engines share them, and an engine's device sends 1500-byte frames. `NetworkSpec.mtu`
    is the worker's alone and never encoded: a spec file, a lease and a listing carry no MTU.
  - DNS: the guest asks the network's DNS proxy, which answers through the Mac's resolver and so takes the VPN's
    name servers and split DNS.
  - osmatesd makes its shared networks with the uplink's tunnel too, while their spec names no interface, and makes
    them again when the uplink changes (amended 2026-12-08); the spec it compares leases with stays the one asked.
  - Point 8's `tunnelUnchecked` now says the Mac has no name server behind the tunnel to check.
  - Measured on 2026-12-08, on a Mac whose Wi-Fi route has MTU 1492: a Debian 13 guest and a macOS 27.2.1 guest on
    Virtualization.framework, Open, start with their links at 1492, and Debian's cannot be raised past it. Each
    reaches 1.1.1.1 over TLS, Debian with curl's default X25519MLKEM768 hello, which a Debian guest at 1500 on the
    same Mac fails (curl exits 35). A restart starts at 1492 again. Not measured yet, for the guest checks: that a
    macOS guest passes `IntegrationTests.MacOS` on the worker's network, and a restore onto a route whose MTU differs
    from the one the guest's link was saved with. vmnet's translation into `utun` is measured in the 2026-12-08
    amendment's last point.

- 2026-12-08: The 2026-11-11 amendment's shared networks. osmatesd's shared networks follow the Mac's uplink as a
  run's own network does, and keep their subnet, so their machines keep their addresses.
  - osmatesd reads the uplink when the runner does, 1 s after each path change and every 10 s (`HostPathReads`, which
    the runner's watch and the guest DNS's search domains take too).
  - A running shared network whose spec names no interface, made for another uplink, is made again for the new one.
    osmatesd asks the worker of each machine on it to leave it (`leaveSharedNetwork`), each within `quickAnswer`: the
    device's link goes down and the run lets go of the network, Virtualization.framework's attachment with the link's
    binding, the engine's interface with the network it joined. osmatesd then lets its network go, waits up to 2 s for
    vmnet's release of it, and makes the network again with the new uplink's interface, the subnet the old one had and
    the record's reservations. Each machine gets a lease of the new network, which the worker request
    `joinSharedNetwork` carries with the network's serialisation, and joins it as after a restart of osmatesd
    ([ADR-0010](0010-workers-rejoin-a-restarted-daemon.md)): down 2 s, then the new attachment, and the guest renews
    its lease on the same subnet. The machine's detail and event say "Joined lab again, which now goes out through
    utun4, a tunnel."
  - Why the machines leave first, measured on macOS 27.0.1 without a guest: vmnet refuses a second network on a subnet
    (`VMNET_FAILURE`) while an interface runs on the first, also after the process that made the first let it go; a
    network rebuilt from a serialisation without an interface holds nothing; once the last interface stopped, the
    subnet is taken at once.
  - A worker that does not leave keeps its interface and the subnet with it. vmnet then refuses the subnet once more
    after `VmnetCalls`' second, and osmatesd lets vmnet pick one: the detail adds that the guest takes a new address. A
    network vmnet does not make again at all leaves its machines `lost` with the reason, which each reports once, and
    osmatesd tries again at each read of the route.
  - A shared network that names an interface keeps it. A library network names one in its record, which
    [ADR-0148](0148-named-host-only-and-shared-networks.md)'s fixed addresses already have:
    `vm set <machine> --network shared:<name> --interface en0`, and `--interface auto` follows the route again. It is
    the network's, so it applies to every machine on it, and changes only while no machine runs on it, with
    `fixedAddressRefused`'s `networkRuns` otherwise. `vm info`, `vm_info` (`networkInterface`) and `vm list` show it.
    A record keeps a subnet only while it has a fixed address. A host-only network has no uplink and stays.
  - A Debug osmatesd takes the interface its default `TestUplinkInterface` names as a tunnel the Mac's internet route
    enters, so the move runs on real guests without a VPN; a release build reads the route only.
  - Measured on 2026-12-08 with that default naming the Wi-Fi interface, on macOS 27.0.1, a Debian 13 guest on each
    engine on a shared network, there and back: each kept its IPv4 and IPv6 addresses, and one HTTPS request a move
    failed, with requests every 6 s. The engine's link was down about 2.3 s. Virtualization.framework's was down about
    3 s: vmnet refused the subnet 1 ms after that worker left, as the framework stops the old interface on its own
    time, and took it at `VmnetCalls`' retry a second later. A network that names the interface did not move.
  - Measured on 2026-12-09, on macOS 27.0.1, with the Mac's WireGuard tunnel up as `utun13` to a server in a library
    machine whose shared network named en1: vmnet gave a shared network that followed the uplink `nat on utun13`, and
    TCP from its two Debian 13 guests to the server's tunnel address left `utun13` from the Mac's tunnel address,
    10.99.0.2, and the server answered it, with a reset as nothing listened on the port. The server's own network kept
    en1. That setup is not run again: it routed the Mac's own traffic and its name service through a machine on the
    same Mac, and left the Mac without name service once the tunnel went down (amendment of 2026-12-09).

- 2026-12-09: The network matrix keeps only rows that leave the Mac's routes and name servers as they are, besides the
  person's own VPN, which they turn on and off themselves. Its WireGuard bed, a server in a library machine with the
  Mac's `wg-quick` as its peer in split, split-DNS and full rows, is removed: on 2026-12-09 the full row set every
  network service's name server to the server's tunnel address, `wg-quick` did not put all of them back when the
  tunnel went down, and the Mac's own lookups failed for the rest of the check. Point 12's check of a shared network's
  external interface rests on the `vpn` row and on the measurement in the 2026-12-08 amendment.
- 2026-11-11: IPv6 on NAT. A network of the worker's own keeps vmnet's defaults: NAT66 on, router advertisements of
  the network's ULA prefix, M 0, O 1 and A 1 as [ADR-0153](0153-guest-isolation-from-host-loopback.md) measured, so
  open guests on Virtualization.framework and on the engine take SLAAC addresses in that prefix. Names resolve
  through the DNS proxy at the gateway's IPv4 address, AAAA records included. A filtered run, which every engine run
  is, keeps ADR-0086 and ADR-0153's IPv6 checks in every mode: a source from the lease, the link-local address or the
  network's prefix, the never set, the host boundary, the worker answering DNS at the gateway's IPv6 address, and
  DHCPv6 dropped. A network made for a new uplink has a prefix of its own, and the filter takes no source from the
  old one. IPv6 to the internet is checked only on a Mac with an IPv6 uplink.

- 2026-11-08: Point 8 gives the network check six seconds per concurrent probe and lookup. This includes the
  filtered DNS path's one-second upstream wait, at most 250 ms until its timer runs, and four-second resolver
  budget. The outer agent request also includes the heartbeat allowance. The guest uses one absolute deadline
  for sending and receiving; unrelated replies do not restart it. Unavailable DNS still produces a bounded failure.

- Amends decision 2 of [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md): a daemon that could not make a shared network again keeps the adopted
  machine and makes the network at the worker's next rejoin.
- Amends point 4 of [ADR-0013](0013-live-snapshots.md): a revert to memory on a network of the worker's own detaches the device for
  2 seconds, so that the guest renews its address.
- Adds `network/check` and the guest's time in `guest/info` to the agent's protocol ([ADR-0032](0032-agent-protocol-2.md)). Once the
  probe and the macOS guest check select it (decision 2), it amends decision 1 of [ADR-0008](0008-vmnet-network-ownership.md) and the
  consequence of [ADR-0026](0026-hypervisor-network.md) on Virtualization.framework's NAT for the guests they cover.
- Amends point 6 of [ADR-0016](0016-guest-agent.md): a machine is ready when the worker has a verdict on the guest's network
  (decisions 8 and 10), and ssh alone waits on for an address.
- Point 12 is amended by [ADR-0092](0092-publishing-docs-with-each-release.md): the known issue is in `docs/guide/known-issues.md`, not the README.
- Point 7 is amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 2 and [ADR-0093](0093-daemon-updates-restore-running-machines.md) point 10 (2026-10-28): a revert or an update
  that starts a run without its network again from the disk starts it without the network too.
- Point 8's `network/check` is amended on 2026-10-28, after the agent's own tests in a Windows guest in guest
  checks timed out at a closed port of the loopback: Windows answers a refused SYN with a reset and still
  sends the SYN again for about 2 seconds. Readiness never names a loopback target, since its targets are the
  Mac's name servers routed through the internet route's interface, and it checks a guest as before. The
  agent's connect to a loopback target now matches the tunnels of [ADR-0084](0084-port-forwards-through-the-guest-agent.md), with no SYN sent again
  (`SIO_TCP_INITIAL_RTO`), so its test of a closed port holds in Windows; any other target keeps the SYN's
  retransmissions, which a lossy path needs.
- Decisions 5, 7, 8 and 10 are amended by [ADR-0104](0104-shared-errors-and-recovery-actions.md): the problem's text no longer says to start without a
  network, which is its action; status, report and job carry an explanation where they carried `networkProblem`;
  osmatesd adds a change of macOS since a machine last had its network; an attachment Virtualization.framework
  disconnects at a start names the host's cause.
- Points 8 and 9 are amended by [ADR-0109](0109-machine-sleep-and-wake-behavior.md): after a wake a guest that was connected and is not, in two
  checks 10 s apart while the Mac's own path is steady through a route that is not a tunnel, joins its network
  again once; an attachment dropped after the start window joins again, at most once a minute, once the guest
  runs; the clock is also set after every full wake of the Mac.
- Amended by [ADR-0114](0114-windows-driver-updates-and-display-recovery.md): a start's options also say `basicDisplay` and `installsDrivers`, the person's only.
- Decisions 8, 10 and 11 are amended by [ADR-0148](0148-named-host-only-and-shared-networks.md): a guest with an address on a host-only network is
  `hostOnly`, which does not warn; osmatesd lets a network go once no machine holds it.
- Decisions 2, 4, 8 and 10 are amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) on 2026-11-03: a Virtualization.framework run whose
  policy limits it at its start is filtered through `VZFileHandleNetworkDeviceAttachment` on a vmnet network of its worker's own, or
  the shared network; a run whose network is off on purpose keeps its device without an attachment and is
  `detached`; a restricted run reports `restricted` or `detached` instead of running `network/check`;
  `NetworkLink` alone manages the attachment.
- Amended by [ADR-0153](0153-guest-isolation-from-host-loopback.md) point 7 on 2026-11-05: a filtered run's link waits
  for a read of the Mac's addresses, tried three times 100 ms apart. A read that keeps failing is the setup step
  `readHostAddresses` with getifaddrs' errno, and the start fails as a vmnet failure at that bind does.
