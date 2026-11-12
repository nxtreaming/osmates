---
status: proposed
date: 2026-11-01
---

# ADR-0086: Egress is filtered in the worker, and on Virtualization.framework only while a policy limits it

## Context

A per-machine allowlist is needed: names, ranges and ports, checked DNS, protection from DNS rebinding, a JSON
Lines log, presets for package registries, GitHub and model APIs, a mode that blocks everything, and changes while the
machine runs. The agent sandbox and credential proxy are built on it.

What the platforms give:

- OSMates runs without root (ADR-0005), so the host's packet filter is out of reach, and a NetworkExtension filter sees
  the host's sockets, not frames a guest forwards. A machine's traffic is checked in a process of the user's, or not
  at all.
- On the engine every frame already crosses the worker, between the virtio-net device and a vmnet interface with
  checksum offload and TSO (ADR-0042).
- A Virtualization.framework machine on NAT uses `VZNATNetworkDeviceAttachment`, which takes no parameters and gives
  the worker no frames. `VZFileHandleNetworkDeviceAttachment` connects the guest's device to a datagram socket the
  app manages, without an entitlement. Its MTU is 1500 to 65535. Apple asks for `SO_RCVBUF` at least twice `SO_SNDBUF`,
  and four times for best performance.
- The file handle carries bare frames, and the guest gets no checksum or TSO offloads on it, where NAT gives both.
  - On an M4 Pro with macOS 27.0.1, a worker relaying the file handle to a vmnet interface, with no filter, moved
    11.4 Gbit/s from guest to Mac and 12.2 back: 14% and 18% of NAT's 79.9 and 67.8. It took 2.22 and 2.24 s of CPU
    per GiB against 0.25 and 0.35.
  - Larger MTUs, batching and socket buffers did not change that. One datagram hop alone moves about a million
    1514-byte frames a second, and the API gives one socket, so one thread, per direction.
  - On one 465 Mbit/s Wi-Fi uplink, Internet downloads on both attachments fell within each other's run-to-run
    spread. Faster uplinks are unmeasured.
- `VZNetworkDevice.attachment` can be set on a running machine, and setting it is "an attempt to change the network
  device attachment which may fail". No page says which changes a running device takes.
  - Measured on 27.0.1: a NAT machine moved to a file handle was disconnected within 8 ms with "Internal Network
    Error", twice.
  - OSMates already sets nil and then a new attachment of the same kind after a restore, a restart of `osmatesd` and
    a wake (ADR-0078, ADR-0010, ADR-0109).
  - VIRTIO 1.3 2.2: "The only way to renegotiate is to reset the device." A guest keeps the offloads it negotiated, or
    their absence, until its driver resets the device.
- A restore leaves the machine paused and needs a configuration "configured compatibly with the state contained in
  the file". The headers do not define compatible. Memory saved on the file handle restored on a new file handle and
  network, and the guest took the new subnet after a link cycle.
- A virtio-net configuration is "only valid with valid MACAddress and attachment", so a run starts with an attachment.
  It can drop it afterwards: the guest then sees its link go down.
- On 2026-11-03 a macOS 27.2 guest on the file handle at MTU 1500 took its lease in 46 ms, had no checksum or TSO
  offloads, passed `validateSaveRestoreSupport`, moved 4 GiB at 6.08 Gbit/s up and 5.22 down beside other builds, and
  after a restore on a new network took a new lease 8 to 10 seconds after its link came back. macOS machines
  keep Allowed Destinations Only on Virtualization.framework.
- vmnet's DNS proxy keeps NXDOMAIN and NODATA. `DNSServiceQueryRecord` reports both as NoSuchRecord. A process without
  root cannot bind the gateway's port 53. `vmnet_network_configuration_disable_dns_proxy` changes nothing visible on
  27.0.1.
- A vmnet network starts through macOS's network sharing service, which can wait for ever when the firewall's stealth
  mode is off (ADR-0078). Whether the framework's NAT does better there is unmeasured.
- A machine on a shared network shares its link with machines OSMates may not filter, so addresses alone do not say
  where a frame goes.
- ssh and forwards reach a guest through its agent when the guest has no address (ADR-0056, ADR-0084).
- The choices on 2026-11-01 were:
  - the file-handle path only for machines with an allowlist or the agent sandbox;
  - every other Virtualization.framework machine on NAT at full speed;
  - `VZCustomVirtioDevice` out, as a grey area of ADR-0002;
  - engine machines filtered in every mode.

## Decision

1. **Paths.** A run's network has one of two paths, chosen when the run begins:
   - direct: Virtualization.framework's own attachment, `VZNATNetworkDeviceAttachment` on NAT or
     `VZVmnetNetworkDeviceAttachment` on a shared network; no frame reaches the worker;
   - filtered: every frame crosses the worker's `EgressFilter`.
     - On the engine, the filter is a port on the ADR-0042 link, in front of the vmnet interface.
     - On Virtualization.framework, `VZFileHandleNetworkDeviceAttachment` on one end of
       `socketpair(AF_UNIX, SOCK_DGRAM)`, MTU 1500, `SO_SNDBUF` 1 MiB and `SO_RCVBUF` 4 MiB. The worker pumps the other
       end through a filter port to a vmnet interface without offloads, on a shared-mode network of its own for NAT, or
       on the shared network. One pump thread per direction decides each batch of frames inline; everything that waits
       runs on the filter's own queue.

   Engine runs are always filtered. A Virtualization.framework run is filtered when the machine's policy is
   `allowlist` or `blocked` as it starts from its disk, and direct when the policy is `open`. `blocked` is the allowlist
   that allows nothing. The agent sandbox will get an allowlist, so its runs will be filtered. Until then
   `vm clone --preset agent-sandbox` keeps its source's policy unless `--egress` or `--allow` sets another.
2. **One component manages the attachment.** A run keeps its path until it ends. A daemon restart (ADR-0010), a join after a
   wake (ADR-0109) and a restore's link cycle build a new binding of the run's own kind.
   - `NetworkLink` is the only code that sets the device's attachment. It holds whether the run is attached or
     detached, and a generation.
   - A detach cancels pending link cycles and joins. An attach that waited assigns only if the run is still attached
     and the generation unchanged.
   - A restore that resumes detached sets nil before the resume and skips the cycle.
   - While detached, the framework's disconnect callback is not a lost network, and no join runs.
3. **Saved memory** records its path: `direct`, `detached` or `filtered`. Memory is never restored across paths. The
   worker names the path in its reply to the save, and a snapshot with memory fails without it; a suspension's record
   says its own, for a spec file's run too. The field is required: a suspension's record or a snapshot's with memory
   that lacks it does not decode, and memory whose path the worker cannot read is not restored. A suspension then
   stays suspended, a snapshot whose record lacks the path is not listed, and a revert whose saved state has no path
   starts from the disk.

   | Saved | Policy now | Resume |
   |---|---|---|
   | direct | open | as before |
   | direct or detached | blocked or allowlist | direct configuration, detached between the restore and the resume, as shares are set there (ADR-0082) |
   | detached | open | direct configuration, detached, then a link cycle to a new attachment once it runs |
   | filtered | any | filtered configuration, link cycled, the current policy in the filter |

   Probes on macOS 27.0.1: no datagram left between a restore and the resume, a nil attachment
   took the carrier down within half a second, and a detached save resumed with a new attachment got its carrier and
   a lease within 0.6 seconds. So the detached resume ships, and none of the fallbacks the design kept for a failure
   (refusing to narrow a suspended machine, a detached run that cannot suspend, a disk start after a revert) is built.
4. **Changes on a running Virtualization.framework machine.** Engine machines apply every change at once.

   | Change | Effect | When |
   |---|---|---|
   | Open to Blocked | the attachment goes to nil: the guest's link goes down and nothing leaves; ssh and forwards keep working through the guest agent | at once |
   | Open to Allowed Destinations Only | the same detach, and the allowlist applies once OSMates restarts the machine | at once, then at restart |
   | Blocked (detached) to Open | a new attachment of the run's kind; the guest renews on the same subnet | at once |
   | Blocked (detached) to Allowed Destinations Only | stays detached until the restart | at restart |
   | Any edit within a filtered run | applied by the filter; refused flows are reset | at once |
   | Allowed Destinations Only to Open, filtered run | everything passes on the filtered path | at once; full speed from the next start |

   - A run never changes its attachment kind. A NAT run moved to a file handle failed when measured, again on
     2026-11-03 (measured: disconnected 236 ms after the set, and 7 ms after it following nil and 2 s, "Internal Network
     Error"). The guest's offloads change only with a device reset, so a filtered run moved to NAT would not get its
     speed back either.
   - A restart from inside the guest keeps the run, its path and a detach.
   - `blocked` behaves two ways: a machine that starts blocked is filtered and accepts connections the Mac opens; a
     direct run set to blocked has no link, and only its guest agent reaches it.
   - A machine from a spec file that runs on the direct path takes an allowlist only from its spec, since it has no
     restart.
   - A change while the machine starts or stops is refused for the moment. A stopped machine takes its policy at its
     next start.
5. **Restart.** The restart of ADR-0131 point 12 serves the person too: stop, then start with the run's window and
   network choice. It is `osmates vm restart`, Restart in the worker's Machine menu and in the library, and the Restart
   buttons of the alert and the Network pane. MCP has no restart tool: an agent with lifecycle scope calls `vm_stop` and
   `vm_start`.
6. **What the person is told.**
   - Choosing Allowed Destinations Only for a running Linux or macOS machine on the direct path opens an alert,
     "Restart “dev” to limit its network?". The text: "dev’s network turns off now. Allowed Destinations Only takes
     effect when OSMates restarts dev; restarting from inside dev does not apply it. Programs in dev quit as it shuts
     down." The buttons are Restart (default), Restart Later and Cancel.
   - Under the mode picker, for such machines: "Every packet of dev goes through OSMates. Between dev and this Mac that
     is about a sixth of the usual speed, and downloads use more of the Mac’s processor." The fraction is the one
     measured with the filter.
   - A filtered run set to Open says "dev gets its full speed back when it restarts." with a Restart button.
   - A detached allowlist run shows "Network off until you choose Machine > Restart" under its window's title and
     "Network Off Until Restart" in the library. `vm info`, `vm_info`, `osmates run` and `vm_run` say the same through
     the readiness line. `vm egress` and `vm_egress` say the change needs a restart by OSMates.
7. **Enforcement.** A stateful L3/L4 filter in each worker, in front of vmnet's NAT, and no TCP stack of OSMates' own.
   - A divert seam rewrites a chosen TCP flow to a listener of the worker's on the Mac's address on the network, and
     its replies back, so the Mac's TCP ends the flow. Listening and accepting need no Local Network access (TN3179).
     DNS over TCP and port 80 under name rules use it now, credential proxy flows later.
   - The filter starts with nothing allowed and gets the spec's policy before the machine starts.
   - It ends with the run, once the machine stopped: its flows end, its listeners and the connections they relay
     close, and its last records reach the log and the events before the run's end. A stopped window keeps none of it
     (ADR-0048).
     - A stopped filter takes no port, and listeners made while it stops close at once. `NetworkLink` assigns nothing
       once the machine stopped, so a join or a cycle that waited past it activates no port.
     - A lookup of the Mac's resolver that answers after the stop binds no name, queues no reply and adds no record.
       One that answered before has its record in the last ones.
8. **Policy.** Modes `open`, `allowlist` and `blocked`. A rule is `[tcp |udp ]destination[:ports]`.
   - A destination is a name, `*.name`, an address range, `host` or `preset:<name>`.
   - Without ports, a name allows TCP 80 and 443, a range every TCP and UDP port; `host` needs ports.
   - Names are ASCII A-labels; names under `local`, link-local reverse zones and `localhost` are not rules.
   - At most 512 rules, as a set.
   - Presets ship with the app: `packages` (language registries, the Debian and Ubuntu archives), `github` (its web,
     content, package and SSH hosts, not `*.github.io`), `models` (`api.anthropic.com`, `api.openai.com`,
     `generativelanguage.googleapis.com`).
9. **Flows.** The filter decides on a flow's first packet and keeps the decision.
   - In `allowlist` an address counts for a name only if the worker relayed or resolved it, for 5 minutes after the
     worker last answered the name and while flows use it. Otherwise only a range or `host` rule allows an address.
   - ARP, DHCP, router and neighbor discovery and MLD on the link, the replies of allowed flows, the ICMP and ICMPv6
     errors about them (RFC 4890 4.3.1), and connections the Mac opens pass in every mode, within decision 10. On the
     link means: DHCP to the broadcast address or the server and back from it, with a lease only from an ACK for the
     guest's own MAC; neighbor and router discovery to an on-link address with hop limit 255 (RFC 4861 6.1); MLD with
     hop limit 1 from a link-local address and its hop-by-hop Router Alert (RFC 3810 5). Anything else on those ports
     and types is a flow like any other.
   - In `allowlist` and `blocked`, tags, IP options, fragments, other multicast, other EtherTypes and connections from
     other machines without a rule are dropped too.
   - Refusals are fast: a RST to a SYN (RFC 9293 3.10.7.1), a RST at the expected sequence later (RFC 5961 3), ICMP
     administratively prohibited (code 13, ICMPv6 code 1), never for an ICMP error or a multicast (RFC 1122 3.2.2,
     RFC 4443 2.4), at most 100 a second a machine.
   - At most 16,384 flows a machine.
10. **Link layer.** The Mac's MAC on the network is the source of its DHCP server's first reply in the run's port,
    pinned for that port. The design read it from the bridge that holds the network's address, but macOS gives a
    process that is not Apple's `02:00:00:00:00:00` for every bridge's link address (through `getifaddrs` and
    `NET_RT_IFLIST2`, from the shell and from an app); the DHCP server's replies came from the bridge's real MAC in
    every run. A neighbor that answered DHCP first could take that place; frames from off the network then still come
    only from that one MAC.
    - In every mode of a filtered run, a frame from the guest carries the machine's MAC, and an address from its lease,
      its link-local address or the network's prefix.
    - In `allowlist` and `blocked`:
      - a unicast frame from the guest goes only to the Mac's MAC, or to an on-link peer a rule allows;
      - broadcast and multicast carry only ARP, DHCP, neighbor discovery and MLD;
      - ARP and neighbor messages from the guest name only its own addresses;
      - router advertisements, redirects and DHCP server replies from the guest are dropped;
      - frames from off the network come only from the Mac's MAC.
11. **Names on the wire.**
    - On 443 under a name rule, a flow is held at its first data until the ClientHello's `server_name` is allowed for
      443 and resolves, by the worker, to the flow's address. Other bytes, and a hello without a name, are refused. A
      SYN's data and Fast Open option are taken off.
    - On 80 under a name rule, the worker's HTTP relay checks every request on the connection, by the absolute target's
      authority, of any scheme, or `Host` (RFC 9112 3.2). It resets on two Host fields, a Host that differs from the
      target, a target neither origin-form nor absolute, CONNECT, Upgrade, h2c, other codings, Content-Length with
      Transfer-Encoding (RFC 9112 6.3), a bare CR or LF or a NUL in the head, a signed size, or heads over 8 KiB. The
      relay reaches an address that is not globally reachable only under a range or `host` rule for it. A server that
      refuses or resets resets the guest; its close closes the guest's side once the whole response is through. On a
      host-only network nothing is relayed, and the Mac's resolver answers nothing.
    - Other ports and UDP go by the name's addresses. Nothing inside TLS is seen.
12. **DNS on a filtered run.** The worker forwards to the network's DNS proxy.
    - A well-formed UDP QUERY with one question goes on with its EDNS payload size lowered to 1232 (RFC 9715). The
      deviation from RFC 5625 4.4.3 is recorded: fragments are refused, so a larger answer comes back truncated and
      over TCP.
    - In `allowlist` and `blocked`, port 53 to any server is taken to the gateway, and the reply's source rewritten
      back (RFC 5625 3).
    - Answered locally:
      - names the policy refuses, and every name in `blocked`: NXDOMAIN without SOA (RFC 2308 5), EDE 15 only with an
        OPT (RFC 8914, RFC 6891 7);
      - `resolver.arpa` NODATA (RFC 9462 6.4);
      - `.local` and link-local reverse zones;
      - other opcodes and malformed messages.
    - In `allowlist`, answers are bound to the question and its CNAME chain, TTLs capped at 300 s, addresses that IANA
      marks not globally reachable stripped unless a range or `host` rule allows them, and HTTPS and SVCB answered empty.
      A stripped address is logged as a refused `dns` record with reason `rebinding`, which Network Activity offers no
      Allow for. The worker's own lookups, for a held hello's name or a request's Host, go through the same binding and strip.
      An edited answer is written with its names compressed (RFC 1035 4.1.4), and the names in NS, CNAME, SOA, PTR and
      MX data read whole first, so it fits the frame it replaces.
      The proxy drops DO and RRSIGs, and answers past 1232 bytes truncated with TC, which the clamp keeps to one
      size.
    - An IPv6 query in `allowlist` and `blocked` is answered through `DNSServiceQueryRecord`: the proxy serves the
      gateway's IPv4 address.
    - TCP is answered locally in `blocked`. In `allowlist` and `open` it is checked per message and answered through
      `DNSServiceQueryRecord`, marked `reduced` (NoSuchRecord reads as NODATA, RFC 4074 4.2): the network's DNS proxy
      closes a TCP connection with no answer, from the worker's socket and from Apple's `dig` alike, while it
      serves UDP. Its lookups count against the UDP queries' budget, 64 in flight and 200 a second, and past it get
      SERVFAIL.
    - When the proxy does not answer, as when another program holds port 53, the worker answers through
      `DNSServiceQueryRecord` as `reduced`.
    - A direct run's DNS is as before.
13. **Changes.** `MachineSettingChange.egress` (mode, allow, remove or replace) on ADR-0045's path. `osmatesd` checks it,
    the worker applies it and says how (at once, or detached with a restart needed), then `osmatesd` records it.
    - The worker's policy has a revision. A change goes over the revision `osmatesd` last had from the worker, and
      applies nothing on a worker whose revision moved on. A change whose answer does not come, lost with the
      connection or past its deadline, leaves `osmatesd` without a revision.
    - The worker takes changes and settlings one at a time, each from its revision's check until the attachment is on
      or off and the run's state says so. A settling that comes while an attachment is on its way names the policy once
      the run has it, so a change over its revision starts from that run. Nothing in the turn waits for a rejoin's
      answer, a stop or the run's end, and none of them takes it. A detached save resumed as `open` attaches in the
      turn, unless a change during its restore detached it.
    - A worker that rejoins, to a restarted `osmatesd` or to the same one, is settled in the settings turn: it names the
      policy it applies under a new revision, and `osmatesd` records that one. A change sent before and still on its
      way then applies nothing, so the record and the configuration keep what reached the worker. The policy in the
      rejoin's message is not recorded, since a change can overtake it, and the worker keeps its own over an older one
      in the rejoin's answer.
    - A change while `osmatesd` has no revision settles first, and an agent's edit is checked against the settled
      policy.
    - New machines are `open`. Clones and throwaway runs keep their source's policy. Snapshots and reverts leave it.
    - The person widens: the CLI, the Network pane of Machine Settings and the worker's Machine menu.
    - Agents only narrow, through `vm_egress`. Its operation kind is `egress`, which needs scope `network` and the
      machine's lease, and `osmatesd` refuses a wider edit as the person's. A new rule is wider unless the edit also
      steps down from `open`: added under `blocked`, it would apply once the person picks an allowlist.
14. **Readiness.** A filtered run in `allowlist` or `blocked` does not run `network/check`, whose probes the filter
    would answer. Its verdict is `restricted` with the mode, plus `noDNS` or `isolated` from what the filter saw. `blocked`
    warns, so a throwaway run says why its command found no network. A detached allowlist run is `detached` and warns.
15. **Seeing it.**
    - CLI: `osmates vm egress <vm>`, `vm restart`, `vm logs <vm or id> --source egress [--follow]`, `vm info`, and
      `--egress` and `--allow` on `vm create` and `vm clone`.
    - MCP: `vm_egress`, `vm_info`, `vm_logs` with source `egress`, `vm_events`, and `vm_run`'s machine id.
    - App: a Network Access section in the Network pane of Machine Settings, with the mode, the presets, the rules and
      an Add Destination sheet; Restart in the library.
    - Worker: Restart and a Network Access submenu in the Machine menu, without key equivalents, and a Network Activity
      window whose refused rows offer Allow.
16. **Log and events.** Filtered runs in `allowlist` and `blocked` append JSON Lines to
    `~/Library/Application Support/OSMates/Egress/<id>.jsonl`: `dns`, `connection`, `end`, `policy` and `suppressed`
    records, guest strings capped and escaped. The reference publishes a line's schema, one branch for each type.
    - Open filtered runs keep activity in memory. Direct runs have none. Policy changes are written on every path.
    - Four files of 8 MiB; `osmatesd` deletes a log 14 days after its last write, a deleted machine's too, never a
      running machine's.
    - Events `egressBlocked` (coalesced: the first at once, one per destination per 30 s, 20 a minute a machine) and
      `egressChanged`. Both reach the audit trail (ADR-0098). Diagnostics never carry egress records (ADR-0100).
17. **Other ways out.** The policy covers the machine's network device. USB passthrough on a machine whose policy is
    `allowlist` or `blocked`, or on a sandbox, refuses devices with a communications, CDC data, wireless controller or
    vendor-specific interface, since common USB Ethernet chips use the vendor class.

## Consequences

- An allowlist machine reaches the names, ranges and ports listed, over IPv4 and IPv6, and nothing else. Names it is
  not allowed never leave the Mac.
- An open Linux or macOS machine is unchanged: the framework's NAT or its shared network's attachment at full speed,
  and OSMates sees none of its traffic. The host-boundary checks apply on filtered runs. On a direct run the guest reaches what
  macOS's kernel lets through from the network, and on a shared network the other machines there. `vm info` and
  `vm egress` say which a direct run is on.
- A limited Linux or macOS machine runs at the fraction of its unfiltered speed with the Mac that the probe measured,
  about a sixth without the filter, and its downloads cost the Mac more CPU.
- Limiting a running Linux or macOS machine to an allowlist takes a restart by OSMates; one from inside the guest does
  not apply it. Blocking it and opening it again do not.
- A machine started blocked accepts connections the Mac opens; one blocked while it runs on the direct path does not.
- A machine from a spec file that runs on the direct path takes an allowlist only from its spec.
- A filtered Virtualization.framework machine has a /24 of its own, gets a new address when its path changes, and starts
  on a vmnet network as an engine machine does: with the firewall's stealth mode off it can wait as ADR-0078 describes.
- A guest gets frames out only from its own MAC and the address its DHCP lease gave it, so a static address set in the
  guest gets nothing out on a filtered run.
- On a shared network, an unfiltered neighbor that forges the Mac's MAC can still push frames into an allowed flow;
  nothing the guest sends reaches it.
- Name rules apply on shared CDN addresses on 80 and 443 only. HTTP/2 coalescing, domain fronting and ECH keys learned
  elsewhere go unseen. Allowed services that take uploads can carry data out: the policy limits where, not what.
- QUIC is refused unless a rule allows UDP to the address. Windows may report limited connectivity in `allowlist`
  unless its connectivity hosts are allowed. macOS guests in `allowlist` lose Apple services the list leaves out.
- IPv6 egress to the Internet is unverified until a Mac with an IPv6 uplink runs the suite.
- DNS over TCP from an allowlist machine is answered by the Mac's resolver: answers keep their records but lose what
  `DNSServiceQueryRecord` does not give, and NXDOMAIN reads as NODATA.
- Whether the first divert prompts with the firewall and its stealth mode on remains unverified; if it does,
  OSMates is allowed once and the guide says so.
- Shares, the clipboard and files the person pulls are their own settings, outside the policy.

## With macOS sound and the worker's memory budget (2026-11-04)

Egress filtering uses
[ADR-0144](0144-macos-audio-configuration-at-startup.md)'s sound and
[ADR-0149](0149-worker-memory-budget-and-notifications.md)'s memory
budget.

- **Saved memory.** A suspension's record and a memory snapshot's keep `networkPath` beside the run's
  `frameworkSound`, and a resume or a memory revert takes both. The worker reads the path before it makes the machine,
  so a record without one stays suspended, or its revert starts from the disk, with its own reason. The framework
  checks the sink at the restore, which then fails as memory that does not load. Neither check stands in for the
  other, and a revert that ADR-0144 point 8 starts from the disk takes no path.
- **Configurations.** Every configuration the worker builds for a macOS machine has the sound device: its runs and
  set-up boots beside the run's attachment, VZNAT, the shared network's or the file handle through the filter, and
  its install without one. A restore needs the attachment kind and the sink it was saved with.
- **Memory.** The filter's state is the worker's, inside ADR-0149's budget: 512 MiB for a Virtualization.framework
  worker, the machine's memory and 768 MiB on the engine. Its tables are bounded: 16,384 flows, 1,024 held hellos
  within 4 MiB, 65,536 name bindings and 64 DNS lookups in flight, a few tens of MiB when full. The socket pair's
  1 MiB and 4 MiB buffers are the kernel's, outside `phys_footprint`.
  - The port-80 relay read each side again before the other took what it sent, so a server slower than the guest
    left the rest of an upload in the worker. It now holds a request head of at most 8 KiB and one read of at most
    64 KiB each way per connection (`HTTPRelayTests.readsTheGuestNoFasterThanTheServerTakes`).
  - A connection closed both ways fails, Network.framework's "irrecoverably closed", here with POSIX 50, while the
    end of what it received may still wait to be read. The relay reset the guest when the server's connection failed,
    so a guest that closed its side first lost the end of the response. The server's reads now decide: their end
    closes the guest's side, their error resets it, a refused connection's included. The relay ends when the guest's
    connection fails, which a finished exchange makes it do, or when either is cancelled (`HTTPRelayTests`:
    `endsOnceBothSidesClosed`, `aGuestThatClosesFirstGetsTheWholeResponse`, `aServerThatRefusesResetsTheGuest`).
  - A guest that keeps thousands of port-80 connections open to servers that do not read can still take up to about
    2 GiB, 136 KiB for each of the table's 16,384 flows. ADR-0149's check reports it; no cap on relayed connections
    is set.
  - `MemoryBudget` stays: nothing measured a filtered worker yet. The measurement fills the flow table with connection
    storms and reads the filtered worker's footprint and lifetime peak from `vm info --json` once
    the worker's next 30-second read has followed its second and its third storm, and prints the allowance
    ADR-0149 point 2's rule gives; a peak above 256 MiB raises the Virtualization.framework allowance.

## The host boundary (2026-11-05)

[ADR-0153](0153-guest-isolation-from-host-loopback.md) amends:

- **Decision 8.** `host` is the Mac at any of its addresses but loopback, from a live list, decided before ranges
  and names, so a range never reaches the Mac. A range inside `127.0.0.0/8`, `::1/128` or `::ffff:127.0.0.0/104`,
  and one inside `0.0.0.0/8`, `::/128` or `::ffff:0.0.0.0/104`, is not a rule.
- **Decision 9.** In every mode, before the policy: frames to the Mac's loopback and the unspecified addresses are
  dropped as `loopback`, and ICMP errors from the guest pass only whole and only about a packet sent to the guest
  from outside that set. The IPv6 walk goes on past a first fragment's header, and a first fragment's UDP length may
  pass its end, so Open passes UDP in fragments. A flow's key holds whether an IPv6
  link-local remote is the Mac, at every place a key is made, errors from the network and divert replies included.
- **Decision 10.** The order of a guest's frame: its MAC and source in every mode, then the never check, the drop of
  UDP to IPv6 multicast and the ICMP error check in every mode, then allowlist and blocked's tag and destination
  checks; the first failing check names the refusal. Broadcast and multicast carry only the link's own messages by
  the IP destination too, the broadcasts of every address on the network's bridge among them. UDP to IPv6 multicast
  outside interface-local scope is dropped in every mode without a record, DHCPv6 included.
- **Decision 11.** The relay connects through `UpstreamConnector`, which never takes lo0.
- **Decision 12.** A `host` rule keeps the Mac's address in an answer, as this decision said and the code did not;
  a loopback answer is always stripped.
- **Decision 16** and its consequence on direct runs: `loopback` refusals reach the log in every mode, Open included;
  every other Open record stays in memory. A direct run keeps macOS's behaviour, which `vm info` states.

## Alternatives

- `VZCustomVirtioDevice` serving a standard virtio-net: faster for Linux guests, but Apple documents it for custom
  drivers, so it is a grey area of ADR-0002.
- The file-handle path for every Virtualization.framework machine: every open machine would lose about five sixths of
  its speed to the guest and Mac for activity it seldom needs.
- Moving a running machine between NAT and the file handle: it failed when measured, nothing documents it, and the
  guest's offloads change only with a device reset, so neither direction would give the new path its full behaviour.
- Restoring memory on the other path: nothing documents that one attachment kind's state is compatible with the
  other's.
- Two network devices, one detached: every machine's hardware and the guest's routes would change for a mechanism of
  OSMates' own.
- Keeping a narrowed NAT run unfiltered until it restarts: the policy would say more than the machine does. Restarting
  it at once without asking would end the guest's work unannounced.
- MTU 65535 with vmnet's offloads on the relay: the guest sees the MTU, IPv6 stays at 1500, and Internet frames stay
  small, so only transfers with the Mac gain.
- Reading the Mac's MAC from the bridge that holds the network's address: macOS masks it for a process that is not
  Apple's.
- A TCP/IP stack in the worker for every flow, an explicit proxy set in guests, a NetworkExtension filter, `pf`, and
  the worker as a router behind `VZVmnetNetworkDeviceAttachment`, as assessed in the egress-filtering research.
- TCP DNS relayed over UDP, reading QUIC's Initial, DNSSEC in the forwarder.

## Amendments

- 2026-11-08: Points 9 and 10 allow validated client DHCP messages to the network's server or broadcast before
  ordinary flow checks. The IPv4 source and ciaddr must both be zero or both equal the validated lease; a new
  network permits only bootstrap DHCP from zero. Until the gateway MAC is validated, DHCP must use Ethernet
  broadcast; afterward unicast DHCP may go only to that MAC. Guest DHCP must have zero giaddr and hops and no
  relay-agent information option. These client checks apply in every policy mode. Only a server ACK for the guest's
  MAC and a pending validated request's transaction ID grants an address and pins the server MAC. An ACK or NAK
  consumes the request; unsolicited and replayed ACKs cannot learn identity. DHCP fields must fit inside the UDP
  payload. An attachment replacement keeps the validated identity only while the same retained
  network object, guest MAC, subnet, gateways, prefixes and mode match. A new network learns again; a guest's first
  ordinary packet never grants an address. Point 12 starts DNS fallback after one second, checked every 250 ms,
  with four seconds for the resolver and six seconds for the guest's lookup. Policy checks still apply.
- 2026-11-09: Point 7. In every mode of a filtered run, the filter clamps the MSS option of a TCP SYN or SYN-ACK between
  the guest and a remote off the guest's link that is not the Mac to the MTU of the Mac's route toward that remote, less
  40 for IPv4 and 60 for IPv6 (RFC 6691 2), as routers clamp it on PPPoE links. It never raises an MSS, leaves a SYN
  without the option, a fragment and options that do not parse as they came, and updates the TCP checksum for the change
  (RFC 1624 3). A frame the filter rewrote is read again, so a divert's SYN to the Mac keeps its MSS. The MTU is the
  route's from an RTM_GET (route(4)), or its interface's from `getifaddrs` when the route sets none. The worker keeps a
  reading until Network.framework's path monitor reports a change, and for at most 10 s, since an interface's MTU can
  change without one. A reading taken across a change is taken again, at most three times, and is never kept. The pumps
  never wait for a lookup: a SYN whose route is not known yet waits off the pump, at most 64 a machine, while one lookup
  a remote runs off the filter's lock. A SYN sent again while it waits, or one past the 64, is dropped and its sender
  tries again. A waiting SYN leaves only while its flow is still allowed or held, or, without a flow, while the run is
  still open; its guest must still own its address, and its remote must not have become one the Mac never lets through.
  A route that does not exist, or a lookup that has not answered within 500 ms, under the 1 s before a guest sends its
  SYN again (RFC 6298 2), leaves the SYN as it came. The guest run of 2026-11-09 found a Mac whose uplink had MTU 1492
  (PPPoE): a Debian 13 guest at MTU 1500 offered MSS 1460, the first segment of its 1551-byte ClientHello with
  X25519MLKEM768 was a 1500-byte packet with DF that never left the Mac, and 1.1.1.1 reset at once. The guest's link
  cannot be made smaller, since a file handle's MTU is at least 1500. A direct run keeps the guest's MSS: Apple
  documents no path MTU behaviour for `VZNATNetworkDeviceAttachment`, and the run's capture, limited to the server's
  address, could not show an ICMP error from the gateway. The guide's known issues give the workaround.

- 2026-11-09, [ADR-0160](0160-proxy-credentials.md): points 7 and 11. While a machine has credential routes, the divert
  seam takes a SYN to an address the worker's DNS answered for a granted host, on that host's port, before the hold of
  point 11, and a SYN to the gateway's port 49152, where the worker serves the authority's revocation list. A
  `host:49152` rule, or Open access to that port, then reaches the worker instead of the Mac; port 80 stays the Mac's.
  The relay reads the ClientHello, at most 16 KiB: a granted host's goes to `osmatesd`'s listener on 127.0.0.1 once
  `osmatesd` admitted the relay's source port; another name goes on to where the guest connected, under point 11's
  checks of a held hello for a flow a name rule allowed on 443. The worker's DNS answers a granted host's HTTPS and
  SVCB queries empty in every mode, as an allowlist answers every name's.

- 2026-11-09: Point 8's `github` preset also allows the OCSP, CRL and issuer hosts that the certificate chains of
  github.com, api.github.com, codeload.github.com, objects.githubusercontent.com and raw.githubusercontent.com name:
  `ocsp.sectigo.com`, `crl.sectigo.com`, `crt.sectigo.com`, `ocsp.usertrust.com`, `crl.usertrust.com`,
  `yr1.c.lencr.org`, `yr1.i.lencr.org`, `yr.c.lencr.org`, `yr.i.lencr.org`, `x1.c.lencr.org` and `x1.i.lencr.org`.
  It also allows `ctldl.windowsupdate.com`, where Windows fetches a trusted root that it does not hold yet. Windows'
  Schannel checks revocation, so `curl https://github.com` failed with `CRYPT_E_REVOCATION_OFFLINE` while these
  were refused. The list follows the chains GitHub serves and changes with releases; a renewal from another
  intermediate names other hosts.

- 2026-11-10: Point 2. On the engine, a join after a wake or a restart of `osmatesd` keeps the run's vmnet network
  object while its lease stays: always for a network of the worker's own (NAT and a worker vmnet network), and for
  `osmatesd`'s network until its lease changes. The join starts a new interface and filter port on it, as a restore's
  cycle does for a file handle, so the 2026-11-08 identity check holds and a renewal from the validated lease passes.
  It takes a new network only for a new lease, or when the kept one starts no interface; the worker logs that case.
  The guest run of 2026-11-09 found a filtered Windows guest on NAT with no IPv4 default route after a wake: the join
  had made a new network, and Windows renewed with 192.168.65.2 as source and ciaddr, which a new network refuses.
  A guest that does land on a new network gets an address once it asks from 0.0.0.0 (RFC 2131 4.4); one that
  renews from the address it held stays refused until it starts over, at the latest when its lease ends. RFC 2131
  4.3.2 has a server answer such a request with DHCPNAK, which sends the client back to INIT, but the filter is not
  the network's DHCP server: it passes DHCP to vmnet's server and learns only from that server's ACKs, and on a new
  network it does not know the server's MAC before the server's first reply (point 10), so a NAK of its own would
  be a frame the network never sent. The filter sends none, and renewal from ciaddr stays closed on a new network
  in every mode. Virtualization.framework runs still bind a new network for a join.

- [ADR-0042](0042-virtio-net.md) point 4: the engine's link is a port of the worker's filter in front of the vmnet interface;
- [ADR-0078](0078-network-start-and-readiness.md) decisions 2, 4, 8 and 10: a Virtualization.framework machine on a filtered path has a vmnet
  network of its worker's own, a detached run keeps its device without an attachment, and restricted runs
  report `restricted` or `detached` instead of running `network/check`;
- [ADR-0079](0079-snapshots-and-machine-settings.md) point 2: memory takes the network path it was saved on;
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) point 16: a suspension records its network path, which its resume takes;
- [ADR-0033](0033-clones-and-runs.md) point 3: clones and runs keep their source's policy;
- [ADR-0035](0035-frames-events-and-input.md): the events `egressBlocked` and `egressChanged`, and the log source `egress`;
- [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) point 2: `egressBlocked` and `egressChanged` are recorded events;
- [ADR-0036](0036-mcp-surface.md) and [ADR-0120](0120-mcp-tool-list-size-budget.md): `vm_egress`, 41 tools within the same budget;
- [ADR-0045](0045-clipboard.md): the live setting `egress`;
- [ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 5: the operation kind `egress`, scope `network`;
- [ADR-0109](0109-machine-sleep-and-wake-behavior.md) point 8: a run whose network is detached on purpose is not joined again, and its detach is not
  a lost network;
- [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md) point 12: the person can ask for the same restart;
- [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md) point 7: the four egress fuzz targets;
- [ADR-0047](0047-library-window-and-machine-creator.md) point 6: Restart in the library;
- [ADR-0048](0048-the-machine-window.md) points 2 and 3: Restart and Network Access in the worker's Machine menu, and the subtitle of a
  run whose network is off;
- [ADR-0130](0130-api-versioning-and-published-json-schemas.md): `api.json` lists the files OSMates writes for people to read, the egress log first, and
  `schemas/<major>/files/egress-log.json` holds the schema of its lines; `vm_run`'s result names the clone's identifier in
  `machine`;
- Decisions 1, 2 and 14 are amended by [ADR-0148](0148-named-host-only-and-shared-networks.md): the network a direct or filtered run is on by name is
  shared or host-only, and `NetworkBinder` resolves it before the attachment; a run whose link is detached keeps
  its network's lease; `restricted` comes before `hostOnly`. [ADR-0015](0015-linux-machines-from-cloud-images.md) point 9 stays: an open Linux
  machine on Virtualization.framework keeps the host's name servers in its seed.
- [ADR-0149](0149-worker-memory-budget-and-notifications.md)'s context: a worker holds its machine's filter, within the same budgets (2026-11-04).
- Decisions 6 and 15 are amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07). Decision 6: the question's words are
  `ConfirmationWords.networkRestart`, shared by Machine Settings and the window: "Restart “dev” to limit its network?" with "Its
  network is off until OSMates restarts it. Programs in it quit.", and Restart, Restart Later and Cancel; the
  cost in speed is the Network Access picker's help tag, not a note under it. Machine Settings restarts the
  machine only once osmatesd took the allowlist, and the window never limits a run's network without asking:
  while another sheet shows, the item is off and changes nothing. Since 2026-11-08 neither the Machine
  Settings alert nor the worker's `NSAlert` has a default button, so Return does not restart: programs in
  the machine quit. Escape cancels. The window's subtitle and the library say "Network Off Until Restart"
  alike. Decision 15: the window's Network Access submenu, with Open, Allowed Destinations Only, Blocked, Edit
  Allowed Destinations… and Show Network Activity, moves to the I/O menu; Restart stays in Machine. Network
  Activity, "dev Network Activity", is a `Table` of Time, Destination, Port, Result and Reason, whose
  columns are kept, and its frame per machine, shown All or Refused. Result is Allowed, Refused or Unknown,
  and a selection goes with its row. Allow…, on a refused row's context menu or with Return, opens a sheet
  that names the rule ("Allow TCP 443 to api.example.com?") and says it applies while Network Access is
  Allowed Destinations Only; Allow is not the default button, and a rule osmatesd refuses keeps the sheet with
  why.
- 2026-11-09: Decision 1's agent sandbox has its allowlist, as [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 12 is amended: `vm clone --preset
  agent-sandbox` gives an open source's clone the three presets and a limited one's its rules without `host` and
  local ranges, never `open`. Decision 13: the person widens a sandbox with rules only; osmatesd refuses `open` on
  it from anyone, and an agent's clone of it narrows the sandbox's policy, not the source's.

- 2026-11-11, [ADR-0078](0078-network-start-and-readiness.md) points 2 and 12: decision 1's direct path on NAT is
  `VZVmnetNetworkDeviceAttachment` on a shared-mode vmnet network of the worker's own, not
  `VZNATNetworkDeviceAttachment`, so the network can follow the Mac's VPN. Decision 3's `direct` saved memory
  restores on that attachment. The consequence that an open machine is unchanged now means unfiltered on that
  network. A network made for a new uplink is a new network for the filter, which learns the guest again.
- Decision 16 is amended by [ADR-0169](0169-api-shapes-before-version-one.md) on 2026-11-10: the egress log's keys are
  camelCase (`queryType`, `nameSource`, `bytesOut`, `bytesIn`) and an `end` line's `duration` is `Milliseconds`.
- Decision 12 is amended by [ADR-0015](0015-linux-machines-from-cloud-images.md) on 2026-11-11: a Linux guest's
  queries also come through its agent's DNS connection, on a direct run as on a filtered one. The filter answers each
  as it answers DNS over TCP, within 512 bytes without EDNS and the offer up to 1232 with it for a query the guest
  sent over UDP, and binds the names it answers. A direct run's DNS through the network is as before.
- Decision 17 is implemented by [ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md) (2026-11-12): the
  classes count on the device, an interface association and every interface of every alternate setting, a device that
  is not configured is refused too, and a policy change to allowlist or blocked takes such attached devices out. The
  engine also judges every configuration a device has ([ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) point
  13); Virtualization.framework sees only the one macOS reports. A device whose detach fails turns the machine off.

Tests: `EgressRuleTests`, `DomainPatternTests`, `AddressRangeTests`, `EgressPolicyTests`, `EgressEditTests`, `EgressRecordTests`, `EgressPathTests`, `EgressSettingTests`, `FrameParserTests`, `LinkGuardTests`, `JoinedNetworkTests`, `JoinedNetworkFilterTests`, `FlowTableTests`, `DNSMessageTests`, `DNSForwarderTests`, `GuestDNSAnswerTests`, `TLSHoldTests`, `HTTPRequestStreamTests`, `HTTPRelayTests`, `DivertTests`, `ReplyFramesTests`, `EgressFilterTests`, `EgressFuzzTests`, `SystemNameResolverTests`, `FrameSocketPairTests`, `NetworkLinkTests`, `FileEgressLogTests`, `RunnerEgressTests`, `VirtualMachineRunnerSuspendTests`, `EgressActivityTests`, `SupervisorEgressTests`, `VirtualMachineSupervisorFrameworkSoundTests`, `VirtualMachineEventTests.auditsLifecycleLeasesWorkspacesAndNetworkOnly`, `AgentGateTests`, `PeerRoleTests`, `DiagnosticsCollectorTests`, `EgressAllowingRuleTests`, `LogTailFollowerTests`, `MachineSettingsModelTests`, `EgressToolTests`, `VirtualMachineToolboxTests`, `runNamesItsMachine`, `JobQueueTests`, `aRunNamesItsClonesIdentifier`, `MCPStaticSurfaceTests`, `MessageEnvelopeTests`, `DomainSchemasTests`, `APICompatibilityTests`, `IntegrationTests.Egress`, `NetworkAccessUITests`, `keepsItsThroughput`, `NetworkAccessUITests.testReturnLeavesTheRestartQuestionUnanswered`, `aRestartFollowsOnlyAPolicyOsmatesdTook`, `aRestartWaitsOnlyForADetachedRun`, `MachineSettingsNetworkWordsTests`, `notesNameTheMachineInQuotesAndKeepTheRatioForTheHelpTag`, `aNetworkOffUntilRestartReadsAlikeEverywhere`, `NetworkActivityModelTests`, `showsNamesAndFlowsNewestFirstWithAThirdResult`, `onlyARefusalHasARule`, `refusedShowsOnlyRefusals`, `eachEmptyTableSaysWhy`, `allowAsksBeforeItAdds`, `aRefusedRuleKeepsTheSheetWithWhy`, `theSelectionGoesWithItsRow`, `MachineWindowMenusTests.eachResultHasItsWordAndSymbol`, `NetworkAccessUITests.testAnAllowlistOnARunningMachineAsksFirstAndCancelChangesNothing`, `NetworkActivityUITests`, `testAllowShowsTheRuleAndAddsItOnlyWhenAsked`, `testTheRefusedFilterClearsAHiddenSelection`, `testAnAllowlistFromTheIOMenuAsksAndRestartLaterTurnsTheNetworkOff`, `SegmentSizeTests`, `SystemRouteMTUTests`.
