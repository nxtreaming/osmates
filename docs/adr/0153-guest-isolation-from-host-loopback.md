---
status: proposed
date: 2026-11-05
---

# ADR-0153: A guest never reaches the Mac's loopback, and host is the Mac at any other address

## Context

A service that listens only on the Mac's loopback trusts that nothing off the Mac reaches it. Before this, guests
did, by path:

- A direct Virtualization.framework run (an open Linux or macOS machine) never reaches the worker. Measurements on
  macOS 27.0.1 (below) show that XNU drops `127.0.0.0/8`, `::ffff:127.0.0.1`, `::` and interface-local multicast from the
  wire, but takes `::1` from any interface, hands UDP to an IPv6 group the bridge holds to every socket on the port,
  `[::1]`-bound ones included, and hands an ICMPv4 error quoting a `127.0.0.1` pair to that UDP socket. By
  xnu-12377.121.6's source, not by direct-run measurements, XNU also takes any `lo0` alias outside `127/8` and `fe80::/10` like any of the
  Mac's addresses: adding an alias needs root, so no integration check tests one end to end, and unit tests with
  injected address lists cover the filter's side.
- A filtered run in Open checked only sources and passed broadcast and multicast, so all of the above passed too, and
  the IPv6 walk stopped at a Fragment header, so an ICMPv6 error behind an atomic Fragment and Destination Options
  passed whatever it quoted.
- In an allowlist a broad range (`[::/0]`, `10.0.0.0/8`) passed `::1` or a `lo0` alias; `host` meant the gateway only,
  so a LAN range reached the Mac's LAN address; broadcast and multicast were held by the Ethernet destination only;
  DNS answers kept a private address only under a range; the port-80 relay connected to the guest's original address
  with no interface restriction, which XNU turns into loopback for `0.0.0.0`, `::` and the Mac's own addresses.
- Blocked reached nothing.

vmnet offers nothing that keeps a guest from the host (vmnet.h, host and shared modes "communicate with the native
host"); pf, sysctls and a Network Extension need root or a registration (ADR-0002, ADR-0086). RFC 1122 3.2.1.3,
RFC 4291 2.5.2, 2.5.3 and 2.7 and RFC 6890 keep loopback, unspecified and interface-local addresses off every link.
The decision of 2026-11-03 is that an open Linux or macOS machine stays on the framework's NAT and relies on macOS,
and that `host` is the Mac at any of its addresses but loopback.

What the probes measured, on macOS 27.0.1 (26A434), xnu-12377.121.6 being the newest published source:

- A direct Debian 13 run on NAT and on a host-only network, raw frames to the Mac's MAC: `127.0.0.1`,
  `127.0.0.2`, `::ffff:127.0.0.1`, `::7f00:1`, `ff01::1` and `fe80::1` reach nothing; `0.0.0.0` reaches only wildcard
  UDP; UDP to `[::1]` reaches the `::1` socket and the IPv6 wildcard; a SYN to `[::1]` sits in the listener's incomplete
  queue (`netstat -anL`: 1/1/16) and never completes, so TCP to `::1` never answers; UDP to `ff02::1`, `ff02::1:2` and
  `ff02::fb`, in group frames and at the Mac's MAC, reaches a socket bound to `[::1]` alone; an ICMPv4 port
  unreachable quoting a `127.0.0.1` pair sets `ECONNREFUSED` on the Mac's socket connected that way; the Mac's router
  advertisement has M 0, O 1 and its prefix's A 1, so guests take SLAAC addresses and need no DHCPv6 for them.
- Network.framework on the Mac: plain TCP to `127.0.0.1`, `::1`, the network's `.1` and the Mac's LAN address is
  ready over lo0; with `prohibitedInterfaceTypes = [.loopback]` each fails with "Network is down"; `0.0.0.0` and `::`
  fail as invalid either way; `1.1.1.1:443` is ready over the Wi-Fi interface either way.
- The same machine with the earlier filter: under an allowlist of `[::/0]` and `0.0.0.0/0`, UDP to `::1`, `0.0.0.0`, the
  Mac's `.1` and LAN address, the subnet broadcast, `255.255.255.255` and `224.0.0.1` at the Mac's MAC, and the three
  IPv6 groups at the Mac's MAC reached the Mac's services, the `[::1]`-only socket among them; a SYN to `::1` sat in its
  queue. Blocked reached nothing. Set Open live, group frames reached the `[::1]` socket and the ICMPv4 quote set
  `ECONNREFUSED`. A fragmented ICMPv6 error set no error on the bridge's socket on any path.
- The filter's cost a frame against the earlier filter, with the checks in: within the runs' spread, at most about 20 ns, under
  1% of the relay's 3.1 us a frame.
- A Windows clone in Open on the engine for 4 minutes through NCSI, an update scan and a download: nothing to the
  never set, no ICMP error, no fragment; its only UDP to an IPv6 group was mDNS to `ff02::fb`; its IPv6 addresses came
  from the router advertisement.

## Decision

1. **Where.** One check in `EgressFilter`, on every filtered run of both engines, every network and every
   mode, Open included. It is basic safety: no plan gate covers it.
2. **Direct runs.** An open Linux or macOS machine on Virtualization.framework stays on the framework's attachment.
   Point 11 states its residual exposure. Starting it Blocked and then setting Open keeps the filtered path, with these
   checks, until it stops; the next start under Open is direct again.
3. **Order of a guest's frame**, each check refusing with its own reason, so the first failing one names it:
   `LinkGuard.checkOrigin` in every mode (the guest's MAC, ARP's sender, the IP source); the never check; UDP to IPv6
   multicast; the ICMP error check; in allowlist and blocked `LinkGuard.checkDestination` (tags, DHCP server replies and
   router messages, neighbor checks, group destinations by the Ethernet or the IP destination, unicast to the Mac's MAC
   or an allowed peer, other EtherTypes); then the link's own traffic, the worker's endpoints (UDP and TCP 53), known
   flows by key, the host boundary on a new flow's destination and the rules. A tagged frame from another source
   records `spoofed`, where it recorded `link`.
4. **Never.** A destination in `0.0.0.0/8`, `127.0.0.0/8`, `::/127`, `::ffff:0:0/96`, interface-local multicast
   (`ffX1::/16`), or any address of a loopback interface outside `fe80::/10` from the live list is dropped silently
   with reason `loopback`, no reset or ICMP. The static part needs no list.
5. **ICMP errors from the guest** (ICMPv4 3, 4, 11, 12; ICMPv6 1 to 4), every mode. The IPv6 walk goes on past a
   Fragment header with offset 0 through Hop-by-Hop, Routing and Destination Options, within the frame and 8 headers; a
   second Fragment header, or a chain past the frame, makes the frame unparseable and dropped. A UDP length is the whole
   datagram's (RFC 768), so a first fragment's may pass the frame's end, while an atomic fragment's and a whole
   packet's may not. An error in an IPv4 first
   fragment or behind any IPv6 Fragment header is dropped `not_inspectable` (RFC 4443 2.4(c), RFC 1812 4.3.2.3 and
   RFC 8021: none is made on a 1500-byte link). A whole error passes on only when the quoted packet's addresses, at
   their fixed offsets, lie inside the frame, its destination is the guest's own and its source is not in the never
   set; otherwise `not_inspectable`, `spoofed` or `loopback`.
6. **`host`** is the Mac at any of its addresses but loopback: every address of a non-loopback interface outside IPv6
   link-local, IPv4 link-local included, and the network's gateways. An IPv6 link-local destination is the Mac's only in
   a frame to the Mac's MAC, since XNU scopes it by the arrival interface and the same bits on another link are another
   node (RFC 4007 5). `FlowKey.remoteIsMac` holds that class at every place a key is made: a guest's frame by its
   Ethernet destination, the network's by its source, a quoted error's by the error's sender, a divert's reply by its
   entry. A decision for a peer is never reused toward the Mac or the other way, and a policy change or a new list
   decides a flow again by its class. A new flow's destination is decided never, host or elsewhere before ranges and
   names: Open passes host, allowlist only through a `host` rule for its transport and port (echo through any) and
   otherwise refuses with reason `host`, blocked refuses. A range never covers the Mac.
7. **The live list.** `HostAddressMonitor` in `OSMatesPlatform` reads getifaddrs, with each IPv4 broadcast address it
   reports and IPv6 link-local zone bytes cleared; a failed read is an error with its errno, never an empty list. A
   filtered link waits for a read (three tries, 100 ms apart) before the filter's port exists, else the setup step
   `readHostAddresses` fails the start. While the run lasts it reads again on configd's notices for
   `State:/Network/Interface/[^/]+/IPv[46]` and every 10 seconds; a changed read rebuilds the host set and the
   bridge's broadcasts and decides live flows again, and a failed one keeps the last list. The monitor reads one at a
   time and numbers each read that succeeded (`HostAddressRead`); a snapshot counts as its last list, and the filter
   takes a read, a port's or the watch's, only over an older one, so a notice that lands between a link's snapshot and
   its port is kept.
8. **Rules.** A range inside `127.0.0.0/8`, `::1/128` or `::ffff:127.0.0.0/104` is refused: "a guest never reaches
   the Mac's loopback; have the service listen on another address and allow host:<port>"; one inside `0.0.0.0/8`,
   `::/128` or `::ffff:0.0.0.0/104` "is not a destination". Wider ranges stay rules; the checks win.
9. **Connections OSMates opens for a guest.** The relay connects through `UpstreamConnector.guarded`:
   `prohibitedInterfaceTypes = [.loopback]`, which measurements showed refuses every address of the Mac, and an address check of
   the never set and `fe80::/10` only. A refusal resets the guest before its first byte is read. The HTTPS relay upstream takes
   the same connector.
10. **What stays.** DNS through the Mac, port forwards, ssh, readiness, Remote (7330 on 127.0.0.1 alone, 7331 behind
    `DevicePeerFilter`), the divert listeners, vmnet's configuration, and IPv4 broadcast and multicast in Open, which
    XNU gives no loopback-bound socket.
11. **What people see.** `MacReach` (`allButLoopback`, `onlyHostRules`, `none`, `kernel`) and
    `EgressStatus.macReach(atNextStart:)` decide one sentence for `vm info`, `vm_info`, `vm egress`, `vm_egress` and the
    Network pane: a running machine's by its run (a filtered run by its mode, a direct run `kernel`, a detached one
    `none`), then "After a restart: " and the next start's when that differs; a stopped machine's "When it starts: "
    and the next start's, by `pathFollowsPolicy`, which `osmatesd` now fills from the machine's engine. The direct
    sentence, from direct-run measurements and, for other loopback addresses, the source: "macOS drops its packets to 127.0.0.0/8, but
    services on ::1 can receive its datagrams and services on other loopback addresses its connections." The
    networking guide says which rule keeps which answer and that no rule reaches loopback.
12. **Records.** `EgressReason` gains `loopback` and `host`. A `loopback` refusal reaches the egress log in every mode;
    every other Open record stays in memory. Network Activity's Allow offers `<transport> host:<port>` for a `host`
    row and nothing for a `loopback` one.
13. **Cost.** The never check is bit tests a frame and an emptiness test of the set of `lo0`'s other addresses; the
    group check two comparisons and a scan of the bridge's few broadcasts; host classification one set lookup a new
    flow. Measured within the spread of the earlier filter's figures, under 1% of a relayed frame, so it stays per frame.
14. **Placement.** `HostBoundary` and `HostAddresses` in `OSMatesDomain`; `CompiledHosts` keeps the sets as the
    filter's own address values, so a frame allocates nothing; `HostAddressMonitor` in `OSMatesPlatform`; the worker's
    `NetworkBinder` reads it before each filtered link and starts its watch, and `VmnetNetwork.hostAddresses(in:)` takes
    the same read. No new port.
15. **Not built.** An IPv4 source-route check, a Routing-header check, a walk through AH, refusing direct connections to
    the divert listener, a check of other interfaces' directed broadcasts, a monitor in `osmatesd`.
16. **Downstream.** A decision on listening at `[::1]:7330` depends on the direct-run measurements: a guest's SYN to `::1` never completes on a direct run,
    while its datagrams and multicast do land. The HTTPS relay registers its endpoints before the boundary and connects upstream
    through the connector.
17. **DNS answers in allowlist.** `CompiledPolicy.keepsAnswer`: a never address is stripped whatever the rules, a Mac
    address is kept under any `host` rule, any other address not globally reachable under a range; one path for
    forwarded replies, answers through the Mac's resolver and the worker's own lookups.
18. **Broadcast and multicast by IP destination.** In allowlist and blocked a frame whose IP destination is
    `255.255.255.255`, `224.0.0.0/4`, `ff00::/8` or a broadcast of the network's bridge carries only the link's own
    messages (DHCP from the client, ND, RS, MLD), whatever MAC it goes to. The bridge's broadcasts are, for every IPv4
    address of every interface holding the gateway and for the configured subnet, the reported broadcast,
    address | ~mask, the classful network's broadcast with XNU's mask and both all-zeros forms, less every address the
    Mac holds. In every mode, UDP to IPv6 multicast outside interface-local scope is dropped without a record, DHCPv6
    included: XNU hands it to `[::1]`-bound sockets by port alone.

## Consequences

- Filtered runs never reach loopback-only services, whatever the mode or the rules.
- Direct runs keep their residual, which `vm info` states: one-way datagrams to `::1` and to `[::1]`-bound sockets
  through IPv6 groups and ICMPv4 errors that set `ECONNREFUSED` on loopback UDP sockets, as measured above, and
  connections to `lo0` aliases outside `127/8`, which the source shows. A person closes it for one run by starting
  Blocked and setting Open; that route exists while Blocked remains free.
- A person who reached the Mac through a LAN range writes `host:<port>`; Allow offers it. Nothing is released, so no
  stored policy needs care beyond the parser's refusal of loopback ranges.
- Filtered guests lose UDP to IPv6 multicast (mDNS, LLMNR, SSDP and WS-Discovery over IPv6, and DHCPv6, which vmnet's
  advertisement does not ask for addresses); IPv4 carries the same discovery.
- Allowlist ranges no longer carry broadcast or multicast to the Mac.
- Fragmented ICMP errors from a guest are dropped, and errors about packets not sent to it.
- Open passes UDP in fragments both ways, Destination Options after the Fragment header included; the parser had
  refused a first fragment whose datagram went on past it.
- An Open machine's egress log gains its `loopback` refusals, at most the filter's 200 records a second, coalesced.
- An address added to a `lo0` or the bridge needs root; until the next read, at most 10 s, only that address is
  unguarded, never the static set.
- A refusal that failed several checks now names the first: a tagged frame from another source says `spoofed`, and
  IPv6 multicast UDP leaves no `link` record.
- The Network pane's six new strings, which `OSMatesPresentation` makes, are entries of `OSMates/Localizable.xcstrings`
  marked `manual`, since Xcode extracts only the app target's strings.

## Alternatives

- A filter for direct runs: no public API filters Virtualization.framework's NAT, and the decision keeps it.
- pf, sysctls or a Network Extension: root or a registration.
- Excepting DHCPv6 or any IPv6 group: udp6_input picks sockets by port alone, so a pass for `ff02::1:2` port 547
  would reach a socket bound to `[::1]:547` too.
- Deciding the relay's upstream by the Mac's address list: the connection parameters refuse every address of the Mac
  by its route over lo0 (measured above), and the list would lag a new address by up to 10 s.

## Amendments

- 2026-11-11: Point 2, the context's decision of 2026-11-03 and the first alternative. An open Linux or macOS machine
  on NAT runs on a shared-mode vmnet network of its worker's own through `VZVmnetNetworkDeviceAttachment`, not on the
  framework's NAT ([ADR-0078](0078-network-start-and-readiness.md)'s amendment of 2026-11-11). That attachment gives
  OSMates no frames either, so the run stays direct and point 11's residual exposure and its sentence now apply to it.
  The direct-run measurements above were taken on the framework's NAT; `IntegrationTests.HostLoopback`'s direct-run
  check, `aDirectRunIsWhatVmInfoSays`, measures them again on the worker's network in the group run.
- This decision changes [ADR-0086](0086-worker-enforces-network-egress-policy.md)
  decisions 8, 9, 10, 11, 12 and 16, and its consequence on direct runs (its dated section of 2026-11-05);
- This decision changes [ADR-0078](0078-network-start-and-readiness.md): the setup step `readHostAddresses`;
- This decision changes [ADR-0084](0084-port-forwards-through-the-guest-agent.md): the context's point on `::1` holds for direct runs;
- This decision changes [ADR-0150](0150-local-mcp-over-authenticated-http.md) point 4: whether `[::1]:7330` joins depends on the direct-run measurements and a remote-access decision.

Tests: `IntegrationTests.HostLoopback`, `HostBoundaryTests`, `MacReachTests`, `EgressRecordTests.aHostRefusalOffersAHostRule`, `EgressRecordTests.aLoopbackRefusalOffersNothing`, `EgressFilterTests`, `LinkGuardTests.holdsTheBroadcastsItIsGiven`, `FrameParserTests.readsQuotedAddresses`, `FrameParserTests.walksPastAFirstFragment`, `HTTPRelayTests.theGuardedConnectorRefusesTheMac`, `HTTPRelayTests.prohibitsTheLoopbackInterface`, `DNSForwarderTests.keepsTheMacsAddressUnderAHostRule`, `HostAddressMonitorTests`, `RunnerEgressTests.logsLoopbackRefusalsInEveryMode`, `SupervisorEgressTests.aStoppedMachineSaysWhichPathItTakes`, `EgressToolTests.saysWhatTheGuestReachesOfTheMac`, `MachineSettingsModelTests.theFooterFollowsTheRunNotThePolicy`, `egress-frames`, `dropsLoopbackInEveryMode`, `hostIsEveryMacAddressButLoopback`, `rangesNeverReachTheMac`, `followsAKeptAnswerByItsPorts`, `followsTheMacsAddresses`, `dropsErrorsThatQuoteLoopbackOrAnotherDestination`, `dropsFragmentedErrors`, `passesFragmentedDatagramsInOpen`, `holdsGroupDestinationsByTheirIPAddress`, `dropsIPv6MulticastDatagramsInEveryMode`, `theFirstFailingStageNamesTheRefusal`, `answersItsOwnEndpointsBeforeTheBoundary`, `anErrorFindsItsFlowByTheSendersClass`, `holdsTheBridgeAliasesBroadcasts`, `aPeerSharingAMacLinkLocalIsAPeer`, `aNameAtTheMacIsDecidedByHostRules`, `aPortsSnapshotNeverUndoesALaterRead`, `aLinkLocalFlowKeepsItsClassAcrossPolicyChanges`, `aPeersTupleIsNotReusedTowardTheMac`, `aDivertedReplyFindsTheGuestsFlow`.
