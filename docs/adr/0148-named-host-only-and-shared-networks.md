---
status: proposed
date: 2026-11-02
---

# ADR-0148: Library machines join host-only and shared networks by name, and a network lives while a machine uses it

## Context

- vmnet's host mode "allows the vmnet interface to communicate with other vmnet interfaces that are in host mode and
  also with the native host" (`vmnet.h`, macOS 27.0 SDK). `vmnet_network_configuration_create` takes "shared mode or
  host-only mode", with DHCP, the DNS proxy and router advertisements on and a /24 under 192.168/16 by default. A
  network's reservation lives as long as its `vmnet_network_ref`, and "modifying reservation is not allowed while a
  network is active."
- `VZVmnetNetworkDeviceAttachment` "allows multiple virtual machines to appear on the same network and connect with
  each other". It takes a network, not interface keys, so `vmnet_enable_isolation_key` is not OSMates' to set for these
  machines, and the engine's interface does not set it. Its header says a machine uses only a network its own process
  made; Earlier measurements found that processes of one team share one, which [ADR-0008](0008-vmnet-network-ownership.md) builds
  on.
- Apple's vmnet page asks a sandboxed process for `com.apple.vm.networking`. OSMates is not sandboxed: `osmatesd` and
  the worker make shared networks with `com.apple.security.virtualization` alone (earlier measurements,
  [ADR-0026](0026-hypervisor-network.md)). No earlier check had made a host-mode network. The same page says the
  system drops a guest's IPv4 packets from an address other than the one its DHCP gave.
- A library machine had NAT or a shared network by name, which `osmatesd` made, leased at the check-in and never let
  go until it exited. The Network pane listed only networks that ran. A stopped network kept its name, so a name could
  not change kind until osmatesd restarted, and a network no machine ran was forgotten by the pane.
- Readiness called a host-only guest `unchecked`, until this item said what it should reach (ADR-0078 decision 8).
- Explicit subnets carried no traffic on 27.0 in earlier measurements. On 27.0.1 the canary `explicitSubnetCarriesTraffic` still
  failed on 2026-10-22, and the guestless vmnet check on 2026-10-26 had `vmnet_interface_start_with_network`
  answer `VMNET_FAILURE` for 192.168.201.0/24 to 192.168.204.0/24. Both used shared mode; host mode was never tried.
  The canary gave its guest a static address, which the rule above may drop whatever the subnet does.
- The guestless vmnet check also found that a shared network with NAT44 off gives no DHCP offer and no address on the Mac's bridge, and that
  turning the DNS proxy off changed nothing visible.
- The engine's network is a `VmnetInterface` on the machine's network ([ADR-0042](0042-virtio-net.md)), behind the
  worker's filter
  ([ADR-0086](0086-worker-enforces-network-egress-policy.md)).
- Tests run one guest at a time ([ADR-0055](0055-windows-suite-on-a-base-install.md) point 11); a test that needs two
  runs only with `OSMATES_TWO_GUESTS=1`. Integration tests run in `swift test`, which has no vmnet entitlement.

## Decision

1. **Three kinds.** A library machine's network is Private (NAT), Shared or Host-only. `NetworkChoice` gains
   `hostOnly(name:)`: `.vmnet(NetworkSpec(name: name, mode: .hostOnly), .daemon, macAddress)`, a `VMNET_HOST_MODE`
   network that osmatesd makes through `VmnetCalls` and hands to workers as it hands shared ones. A host-only machine
   reaches this Mac and the machines on its network, and by the route its lease gives not the internet (decision 6); a
   shared one also reaches the internet through vmnet's NAT. The machine keeps its MAC address. Virtualization.framework
   machines join through `VZVmnetNetworkDeviceAttachment` and engine machines through their `VmnetInterface`, so
   machines of both engines share one network. The network changes only while the machine is shut down (ADR-0079 point
   6). Clones and throwaway runs keep their source's network with a MAC address of their own, as before. `NetworkChoice`
   parses and prints `nat`, `shared:<name>` and `host-only:<name>`.
2. **One name, one kind.** Both kinds share one space of names, as osmatesd keeps vmnet networks by name. A change to a
   name that another library machine's configuration, or a running network, has with another spec is refused with
   `networkNameTaken`: `wrongInput`, naming the network's kind and the machines on it, or the spec file's settings, and
   suggesting that kind or another name. A start that meets such a network fails with it too, from the port's
   `NetworkNameTaken`, instead of `invalidSpecification`, and the machine's status carries its explanation. Two changes
   to different machines at once can still record one name with both kinds, as the check reads the library before it
   records; the second machine's start then refuses.
3. **Where a network is kept.** In the configuration of each machine on it: `config.json`'s `network` already holds its
   name and kind. There is no file of networks: vmnet keeps nothing, and a library network's only settings are its name
   and kind, which a second record could contradict. Every library listing carries the library's networks,
   `LibraryListing.networks`: a `KnownNetwork` per spec with the library machines that name it and whether it runs, from
   the configurations the listing reads anyway and the networks that run. A network no machine names and none runs
   leaves the list. When static addresses come (point 8), a network gets a record of its own, since vmnet fixes
   reservations while a network runs.
4. **A network lives while a machine uses it.** osmatesd leases a machine's network at its check-in, as before, and
   releases the lease when the machine's record turns stopped, failed or suspended, when a new lease replaces it, and at
   once when the lease comes after its run ended or another run took the record. A macOS start the framework refused
   that goes back to the front of the line lets go of its lease too, and leases again at its turn (ADR-0104 point 10).
   Each record is a run of its own, which a check-in that waited for its network is checked against, so a late one
   leaves the next run's record, lease and state as they are. The provider takes a lease in the same lock section that
   finds or stores the network, counts the requests that wait on a network's creation from the moment they join it, and
   lets the network go once it has neither leases nor waiting requests (`NetworkLeaseBook`). A `VmnetNetwork` hands
   vmnet's release to `VmnetCalls`' queue from its deinit, wherever its last reference goes, and no caller waits for it.
   The next start makes the network again, maybe on another /24: nothing relies on a guest's address (ADR-0010), and a
   restore from memory cycles the link on any vmnet network (ADR-0078 point 4). A name can then change kind once its
   machines stop.
5. **Readiness on a host-only network.** Once the guest has an IPv4 address the verdict is `hostOnly(network:)`,
   "host-only on <name>: reaches this Mac and the machines on that network, not the internet", in place of
   `unchecked`. It does not warn: the window, the library, `osmates run` and `vm_run`'s text say nothing, and `vm info`,
   `vm_info`, `vm start --wait agent` and `vm_run`'s structured `network` carry it. No `network/check` runs: its targets
   are the Mac's name servers on the internet's path, and a lease from vmnet's DHCP on the network shows the link.
   Without an address after 20 seconds it is `noAddress`, which warns, as on any network. A filtered run in allowlist or
   blocked stays `restricted`, which comes first.
6. **Names.** Host mode's DHCP names no name server, and the Mac's address on the network refuses UDP and TCP 53 at
   once, with or without `vmnet_network_configuration_disable_dns_proxy` (measured below). So host-only networks keep vmnet's
   defaults, and a host-only guest resolves no names through the Mac; one with name servers of its own off the network,
   as a library Linux machine's seed lists the Mac's ([ADR-0015](0015-linux-machines-from-cloud-images.md) point 9),
   waits on them for nothing. Host-only is not a filter. Its DHCP names the guest itself as its router, so by its
   lease's route a guest sends nothing off the network: the test guest reached neither 1.1.1.1 by echo nor 1.1.1.1:443. A
   guest routed through the Mac's address on purpose can: with `net.inet.ip.forwarding` 1 on the test Mac, the
   Mac forwarded the test client's 20 echoes to 1.1.1.1 out its own route without NAT (the host measurements below). 1.1.1.1 answered none, which shows
   that the Mac does not translate them, not that no destination can answer: one with a route back to the network's
   subnet, as a router or host on the Mac's LAN can have, may. An allowlist or Blocked is the control for packets out.
7. **Windows and the engine.** Engine machines join through the link they have now; no engine code changes. Windows puts
   a network it has not seen before in the Public profile by default, and applies its firewall rules by profile: what
   reaches the guest, as echo or file sharing, depends on the profile it is on and those rules, not on whether the
   network has an internet path. OSMates changes neither, as with OpenSSH Server. Windows Update and activation need the
   internet. The worker sets the guest's clock as on any network. Out of scope: bridged networks, IPv6, static addresses (point 8), the guest's firewall and network profile, a network choice in the creator.
8. **Explicit subnets, rechecked.** vmnet takes and reports a subnet by the Mac's address on it, the subnet's second:
   `vmnet_network_get_ipv4_subnet` reports a network it chose as 192.168.128.1, and
   `vmnet_network_configuration_set_ipv4_subnet` given 192.168.209.0 makes a network on which no interface starts
   (`VMNET_FAILURE`), while given 192.168.209.1 it carries DHCP, a reservation and traffic, in both modes and on three
   ranges (subnet measurements below). That was the "no traffic" on 27.0, and of the canary and guestless check on 27.0.1.
   `VmnetNetwork` now sets a spec's subnet by its host address and reads one back masked to its network , which also gives the egress filter the Mac's address on the network where it took the next one.
   `explicitSubnetCarriesTraffic` and its host-only twin take their guest's address from DHCP and expect it inside the
   subnet and its HTTP reply; vmnet did not drop an address a client chose without a lease either (the static-address measurements below). Spec
   files' subnets and reservations work in both modes, so ADR-0008 decision 3 holds them back no more. Library
   machines take none here: their static addresses need a separate decision, since a network then needs a record of
   its own and is made again whenever a reservation changes.
9. **The network and the path apart.** Which network a machine is on is this ADR's; how its frames reach it is the
   attachment's. `NetworkBinder` resolves the named network first and the attachment second, as
   [ADR-0086](0086-worker-enforces-network-egress-policy.md) left it,
   so its filtered path changes the attachment and not the network: a filtered Virtualization.framework run relays to a
   `VmnetInterface` on the same named network, shared or host-only, and a run whose link is detached keeps its record
   live and so its lease. Its open-network choices stay as decided: open runs stay direct, network changes stay
   while-stopped, and host-only support adds no path out.
10. **Surfaces.** `vm set --network nat|shared:<name>|host-only:<name>`. `vm list` ends with the library's networks,
    as `Networks: lab (host-only: dev, web; running), ci (shared: runner)`, and `vm list --json` carries them.
    `osmates status` and Settings > General list the networks that run, with their kind
    (`ServiceStatus.runningNetworks`, which replaces `sharedNetworks`). The Network pane offers Private (NAT), Shared
    with other machines and Host-only, a picker of the library's networks of that kind with plain specs, New Network…,
    a line on what the kind reaches, and the note on a restart of osmatesd for both kinds. A kind picked with none of
    the library's networks takes the kind's name, or the first `<kind>-<n>` that no other machine and no running
    network holds, so a name the other kind has never blocks the pick. MCP gets no tool; settings stay the person's
    (ADR-0079 point 9).
11. **Checks with one guest at a time.** Machine to machine at vmnet's level is checked with two interfaces of the probe's own
    on one host-mode network. A Virtualization.framework guest beside another interface is checked with the test guest and the
    probe's own DHCP client on one network, the kind of interface an engine machine's link is. Two guests on one
    host-only network are checked manually, with `OSMATES_TWO_GUESTS=1`.
12. **Host mode works.** The guestless check made host-mode networks and started interfaces with `com.apple.security.virtualization`
    alone, and their DHCP leased at once, so the fallback the design kept, shared networks only with host-only left
    open, was not taken.

## Network measurements

Run on 2026-11-04 on macOS 27.0.1 (26A434), at load 33 to 52 with other builds, by a test program signed ad hoc
with `com.apple.security.virtualization` only, with no OSMates machine running. Each client is an interface of the
probe's own without offloads, the kind an engine machine's link starts, that runs DHCP and answers ARP and echo. The initial measurements that name the Mac's address are invalid: the test program took the reported subnet's address plus one.

Without a guest:

| Row | Result |
|---|---|
| host | configuration and network answer `VMNET_SUCCESS` within 10 ms, the first interface starts in 2.0 s and the second in 0.24 s; the subnet reads 192.168.128.1/24; DHCP leases .2 and .3 within 4.5 s from server .1 for 3600 s, with the client's own address as its router and no name server |
| host, inside | client to client 3/3 both ways; a client to the Mac's .1 3/3; the Mac's `ping` to a client 3/3; TCP 22 on .1 answers SYN-ACK |
| host, outside | `net.inet.ip.forwarding` 1; 20 echoes to 1.1.1.1 sent to the Mac's MAC: none answered, and `netstat -s -p ip` counted 20 more packets forwarded, in all four runs |
| host, names | UDP 53 on .1: ICMP port unreachable at once; TCP 53: reset at once |
| host-nodns | the same as host, with `vmnet_network_configuration_disable_dns_proxy` |
| static | a client sending from .200 without a lease, on a default host and a default shared network: the Mac's `ping` 3/3, client to client 3/3 both ways, to the Mac 3/3 |
| two-host, host-shared, two-shared | a client on each of two networks: 0/3 both ways, 0/3 to the Mac's address on the other network, no packet forwarded |
| handoff | a host-mode network rebuilt from its serialization in the same process: the same subnet, a lease, 3/3 to a client on the first |
| subnet, by the network's address | host and shared mode on 192.168.209.0, 10.77.0.0 and 172.30.77.0, /24, alone and with a reservation of .10: setting the subnet, the reservation and making the network answer `VMNET_SUCCESS`, starting an interface `VMNET_FAILURE`, in all 12 |
| subnet, by the Mac's address | the same on .1 of each range: all 12 start; alone the client leases .2, with the reservation .10; to the Mac 3/3 and the Mac's `ping` 3/3 |

With one guest, the 512 MiB test guest on `VZVmnetNetworkDeviceAttachment` over a host-mode network beside a client C:

| Run | Result |
|---|---|
| peer | the guest's address within 0.4 s of its start; C to the guest 3/3; the Mac's `ping` 3/3 and HTTP to its port 8080; the guest's `ping` to C reachable; its TCP to a listener on the Mac's .1 reached; `nslookup example.com` none |
| outside | the same address and reach from C and the Mac; the guest's `ping` to 1.1.1.1 unreachable, TCP to 1.1.1.1:443 not reached, lookup none |

So machines of both engines reach each other and the Mac on one host-only network, and two networks don't reach each
other. By its lease's route the guest reached neither 1.1.1.1 by echo nor 1.1.1.1:443; the client that sent through
the Mac's address had its echoes forwarded and not answered, which shows that the Mac does not translate them, not that
no destination can answer. Two Virtualization.framework guests on one network rely on the earlier two-interface measurements and the one-guest measurements above until a manual two-guest check.

## Consequences

- Library machines of both engines get a network without the internet, shared by name, from the app and the CLI.
- A network made again after its machines stopped may have another subnet, and its guests take new addresses, as after
  a restart of osmatesd.
- A name changes kind only once no other library machine names it with the old one.
- Clones and throwaway runs of a host-only machine reach its neighbors, as those of a shared machine do.
- Host-only guests reach the Mac's services that listen on every address, through the Mac's address on the network,
  as NAT guests do through their gateway.
- Readiness gains `hostOnly`, `ServiceError` gains `networkNameTaken`, `LibraryListing` gains `networks` and
  `ServiceStatus` renames its networks; the schemas change with them
  ([ADR-0130](0130-api-versioning-and-published-json-schemas.md)).
- Spec files' explicit subnets and reservations work in both modes; library machines get static addresses in an item of
  their own.
- The egress filter takes the Mac's address on a network as vmnet reports it.
- Host-only is not a filter: a guest that routes through the Mac's address sends packets out the Mac's route without
  NAT while the Mac forwards IP, and a destination with a route back can answer. Blocked or an allowlist stops them.

## Considered

- A file of networks in Application Support: a second record of each machine's network, which can disagree with
  `config.json`, for one setting.
- Host-only as a shared network with NAT44 off: no DHCP offer and no address on the Mac's bridge on 27.0.1 (the guestless vmnet check).
- Host-only as an egress rule on a shared network that allows only the Mac: it needs the egress filter, puts every
  such Virtualization.framework machine on the relay at about a sixth of its speed to the Mac, and sends its DNS through
  the worker.
- vmnet's isolation key: it applies only to interfaces a process starts itself.
- Changing a running machine's network: a move between networks of one kind works (ADR-0010), but saved memory records
  the network, and a change across kinds is an attempt the framework says may fail.
- A TCP check from the guest to a listener of the worker on the Mac's address: a listener for what the lease already
  shows.
- Keeping every network until osmatesd exits: a name nobody uses could not change kind, and the pane would offer
  networks by what ran, not by what the library names.

## Amendments

- 2026-11-11: Points 3, 8 and 10. Library machines get fixed addresses through vmnet's DHCP reservations, which point
  8's subnet measurements showed lease in both modes.
  - **Record.** A network with fixed addresses has a record of its own, `NetworkRecord` in `networks.json` in
    OSMates' Application Support folder: its name, kind, subnet and each address by machine and MAC address.
    `config.json` still names only the network and its kind, so no machine's file holds another's address.
  - **Surfaces.** `vm set --network host-only:<name> --address <ip>`, or `shared:<name>`, is one change
    (`MachineSettingChange.network(_:address:)`) while the machine is shut down. `--network` without `--address` takes
    the address away. The first address gives the record the address's /24. A later one must lie inside it, past the
    Mac's `.1` and before the broadcast. Only RFC 1918 addresses are taken, as a network on another range would hide
    that part of the internet from the Mac. A /24 another record has is refused, and so is one the Mac reaches through a
    route of its own, a /8 or narrower, from `NET_RT_DUMP`: its local network's, a VPN's or a running network's
    (`subnetRouted`, naming the interface). Wider routes, the default and a full tunnel's 0/1 and 128/1, do not count.
    `vm info` and `vm_info` carry `fixedAddress`, and `vm list` carries the record's subnet and reservations. MCP gets
    no tool to set one, as an agent's session changes no setting
    ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 11).
  - **Made again.** vmnet takes reservations only as it makes a network, so osmatesd makes a library network from its
    record, and the record changes only while the network does not run. A new or changed address on a network that runs
    is refused with `fixedAddressRefused`, naming the machines on it with a shut-down action for each. Two machines
    never hold one address. A network still being made for a machine's start runs already: osmatesd's record of that
    start names it before vmnet lists it. A network change writes the record and then `config.json` in one turn, which
    other network changes and the starts that read the record wait for, so neither reads the other's half. An address
    that goes while its network runs stays in the record. When osmatesd next makes the network, it drops the addresses
    of machines that deleted, moved or changed their MAC address. While a network runs, every lease of it takes the spec
    it was made with.
  - **Clones** keep their source's network with a MAC address of their own, so they take an address from the
    network's pool.

  Tests: `NetworkRecordTests`, `KnownNetworkTests.aNetworkWithFixedAddressesIsListedWithItsRecord`,
  `VirtualMachineSupervisorTests.aFixedAddressIsTheNetworksRecordsAndItsStartMakesTheNetworkWithIt`,
  `anAddressAnotherMachineHoldsIsRefused`, `aNewAddressWaitsUntilNoOtherMachineRunsOnTheNetwork`,
  `anAddressThatGoesWhileItsNetworkRunsGoesWhenTheNetworkIsMadeAgain`,
  `aNetworkChangeWithoutAnAddressTakesTheAddressAway`, `natTakesNoFixedAddress`,
  `aRecordThatCannotBeWrittenChangesNothing`, `aNewAddressWaitsWhileItsNetworkIsBeingMade`,
  `twoChangesAtOnceAgreeOnWhoHoldsTheAddress`, `aSubnetTheMacReachesIsRefused`,
  `SystemHostNetworkTests.findsTheRoutesOfItsOwnIntoASubnet`, `AuditDetailTests`, `ServiceErrorCodesTests`.
- This decision changes decisions 2 and 3 of [ADR-0008](0008-vmnet-network-ownership.md): library machines also join host-only networks,
  and decision 3 is rechecked on macOS 27.0.1 (point 8);
- This decision changes point 4 of [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md): its note on a restart of osmatesd covers
  host-only networks;
- This decision changes decisions 8, 10 and 11 of [ADR-0078](0078-network-start-and-readiness.md): a guest with an address on a host-only
  network is `hostOnly`, which does not warn, and osmatesd lets a network go once no machine holds it;
- This decision changes points 6, 8 and 9 of [ADR-0079](0079-snapshots-and-machine-settings.md): the network setting gains host-only, the
  Network pane a third choice and `vm set --network` its `host-only:<name>`; a name another library machine uses
  with the other kind is refused;
- This decision changes decisions 1, 2 and 14 of
  [ADR-0086](0086-worker-enforces-network-egress-policy.md): the
  network a run is on by name is shared or host-only, `NetworkBinder` resolves it before the attachment, a run whose
  link is detached keeps its network's lease, and `restricted` comes before `hostOnly`.

Tests: `NetworkChoiceTests`, `KnownNetworkTests`, `MachineSettingChangeTests.hostOnlyChangesWhileStopped`, `AuditDetailTests`, `DaemonRequestAuditTests`, `NetworkLeaseBookTests`, `VmnetNetworkProviderTests`, `VmnetNetworkReleaseTests.theLastReferenceReleasesOnTheQueue`, `VmnetNetworkSubnetTests`, `VirtualMachineSupervisorTests`, `VirtualMachineSupervisorMacOSQueueTests`, `VirtualMachineRunnerNetworkTests`, `NetworkReadinessRenderingTests.hostOnlyDoesNotWarn`, `MachineSettingsModelTests`, `ExplanationTextTests`, `ServiceErrorCodesTests`, `ServiceWordsScanTests`, `MachineSettingsUITests.testHostOnlySaysItHasNoInternet`, `IntegrationTests.MachineSettings.aHostOnlyNetworkReachesTheMacAndNotTheInternet`, `IntegrationTests.NetworkHandoff.aHostOnlyNetworkOfTheDaemonReachesTheMacAndNotTheInternet`, `NetworkLeaseBookTests.releasesANetworkOnceItsLastLeaseEnds`, `NetworkLeaseBookTests.keepsANetworkWhileAnotherLeaseHoldsIt`, `NetworkLeaseBookTests.aRequestWaitingOnTheCreationKeepsTheNetwork`, `NetworkLeaseBookTests.aWaitThatEndsWithoutALeaseFreesTheName`, `NetworkLeaseBookTests.aReleasedNameIsFreeForTheOtherKind`, `VmnetNetworkProviderTests.aTakenNameNamesTheRunningSpec`, `VmnetNetworkProviderTests.releasingAnUnknownLeaseChangesNothing`, `VmnetNetworkProviderTests.keepsANetworkWhileAnotherLeaseHoldsIt`, `VmnetNetworkProviderTests.aRequestWaitingOnTheCreateKeepsTheNetwork`, `VmnetNetworkProviderTests.aNameTakesTheOtherKindOnceItsLastLeaseEnds`, `VmnetNetworkSubnetTests.aChosenSubnetReportedByTheMacsAddressIsItsNetwork`, `VmnetNetworkSubnetTests.aSetSubnetIsReportedByTheAddressItWasSetBy`, `VirtualMachineSupervisorMacOSQueueTests.theFrameworksRefusalPutsTheHeadBackOrSaysAnotherAppHoldsThePlaces`, `VirtualMachineSupervisorMacOSQueueTests.aRefusedStartThatIsCancelledHoldsNoNetwork`, `VirtualMachineRunnerNetworkTests.aHostOnlyGuestWithAnAddressIsHostOnly`, `VirtualMachineRunnerNetworkTests.aHostOnlyGuestWithoutAnAddressWarns`, `MachineSettingsModelTests.offersTheLibrarysNetworksOfEachKind`, `MachineSettingsModelTests.pickingAKindSkipsANameHeldOtherwise`, `MachineSettingsModelTests.pickingAKindKeepsTheMachinesOwnName`, `MachineSettingsModelTests.setsAHostOnlyNetwork`, `ExplanationTextTests.aTakenNetworkNameSaysItsKindAndMachines`, `ExplanationTextTests.kindsSayWhetherToTryAgainOrHandOverAnotherFile`, `refusesANameAnotherMachineUsesWithTheOtherKind`, `refusesANameARunningSpecFileNetworkHolds`, `acceptsTheMachinesOwnNetworkInAnotherKind`, `releasesTheLeaseWhenTheMachineStops`, `releasesTheLeaseWhenTheMachineFailsOrSuspends`, `releasesALeaseThatCameAfterTheMachineEnded`, `listsTheLibrarysNetworksThatDoNotRun`, `refusesJoiningANetworkMadeWithOtherSettings`, `explicitSubnetCarriesTraffic`, `explicitSubnetCarriesTrafficOnAHostOnlyNetwork`, `aNewLeaseReleasesTheOldOne`, `aLeaseForARunThatEndedLeavesTheNextRunAlone`, `aNetworkFailureOfARunThatEndedLeavesTheNextRunAlone`, `aRejoinOfAStoppedMachineHoldsNoLease`, `aStartThatMeetsATakenNameIsNetworkNameTaken`, `NetworkHandoff.machinesOnAHostOnlyNetworkReachEachOther`.
