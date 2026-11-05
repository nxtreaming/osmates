# ADR-0084: Port forwards listen on the Mac's loopback and reach the guest through its agent

- Status: accepted. Roadmap DV-01.
  - Amends point 3 of [ADR-0008](0008-vmnet-network-ownership.md) and its consequence. There is no vmnet port
    forwarding rule, `NetworkSpec` has none, and a forward goes through the guest agent rather than to the guest's
    address.
  - Adds `tunnel/*` to [ADR-0032](0032-agent-protocol-2.md), in the style of
    [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md).
  - Amends point 5 of [ADR-0056](0056-ssh.md). ssh reaches a machine through its agent when the dial cannot, and no
    longer waits for Local Network.
  - Uses scope `network` of [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for forwards, adds `forward` to
    the operator profile, and asks the person for each request of an agent that adds one.
  - Adds `forwards` after `ssh` to point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md).
  - Amends point 2 of [ADR-0014](0014-machine-bundles.md): `config.json` has `forwards`.
  - Amends points 3 and 7 of [ADR-0033](0033-clones-and-runs.md): a clone and a throwaway run get no forwards.
  - Adds `vm_forward` to point 1 of [ADR-0036](0036-mcp-surface.md): 35 tools.
  - Adds `forward` and `unforward` to the `MachineSettingChange` of [ADR-0045](0045-clipboard.md).
  - Amends point 6 of [ADR-0079](0079-snapshots-and-machine-settings.md): `forward` and `unforward` are live setting
    changes, and the Network pane lists the forwards.
  - Roadmap FX-75, 2026-11-02: in group runs 6 and 8 a Mac client of a forward to a closed Windows guest port read the
    end instead of a reset, 3 times in 4 in run 8. `DescriptorStream.close(reset:)` set `SO_LINGER` 0 in a block on
    the stream's queue only while the stream was open, and the forward released the stream at once, so its deinit
    marked it closed before the block ran. On the Mac, with that close, a client of a stream closed with a reset and
    released at once read the end 200 times in 200, in each of two runs. The first close now records under the
    stream's lock whether to reset, and the cancel handler that closes the socket sets `SO_LINGER` 0 first. Point 6 is
    unchanged.
  Point 10 is amended by [ADR-0151](0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md) on 2026-11-04: a socket also goes from `osmates-remoted` through `osmatesd` to the
  CLI or the app, for a paired Mac's events, a pairing or `osmates mcp --mac`, refused unless it is a socket.
- Date: 2026-10-26
- Evidence:
  - Unit tests: `PortForwardTests`, `IPv6AddressTests`, `GuestTunnelFramesTests`, `GuestTextTests`,
    `MachineSettingChangeTests` (`addsReplacesAndRemovesForwards`, `forwardsChangeLiveAndSayWhatTheyDo`),
    `MachineConfigurationTests` (`writesForwardsOnlyWhenThereAreSome`), `VirtualMachineSpecTests`
    (`aSpecFileMayForwardPorts`), `AgentOperationTests` (`forwardsNeedNetworkAndAskForEachAddition`),
    `PortForwardingTests`, `LoopbackListenersTests`, `DescriptorStreamTests`, `GuestAgentClientTunnelTests`,
    `VirtualMachineRunnerTests` (in `VirtualMachineRunnerForwardTests.swift`), `VirtualMachineSupervisorTests` (in
    `VirtualMachineSupervisorForwardTests.swift`, `changesASpecFileMachineOnlyWhileItRuns` and
    `clonesAndThrowawayRunsGetNoForwards` among them, and `answersAtOnceForAMachineWithoutANetworkDevice` and
    `answersAGuestWithoutAnIPv4AddressWithNone` in `VirtualMachineSupervisorSSHTests.swift`), `AgentGateTests`
    (`anAdditionNeedsNetworkAndAsksEachTime`, `aReadOnlySessionCannotForward`), `MessageEnvelopeTests`
    (`carriesASocketInAReply`, `refusesADescriptorThatIsNoSocket`), `PeerRoleTests`, `VirtualMachineToolboxTests` (in
    `VirtualMachineToolboxForwardTests.swift`), `MCPApprovalTests.vmForwardAsksThePersonForEachAddition`,
    `SSHDialerTests.aDeniedLocalNetworkEndsTheDialAtOnce`, `SSHProxyRouteTests`,
    `MachineSettingsModelTests.listsForwardsAndWhatTheWorkerServes`, `WindowsSuitePlanTests`, and the agent's `stream`
    and `tunnel` tests.
  - Not run yet: `IntegrationTests.PortForwards` on a library Debian 13 machine (Virtualization.framework), the Windows
    suite's `ssh` and `forwards` steps on a clone of a base (the engine), and `IntegrationTests.MacOSForwards`, which
    run on main after the merge. The throughput of 1 GiB through a TCP forward on Debian and of 256 MiB on Windows is
    recorded here then, with how long a forward to a service on Windows' ::1 alone takes to answer.
  - Probes on macOS 27.0.1 (26A434), loopback only, on 2026-10-24:
    - Two `NWListener`s in one process cannot hold 127.0.0.1:P and [::1]:P: the second fails with `EADDRINUSE`, in
      either order, for TCP and UDP. Two BSD sockets can.
    - bind(2) as a user to 127.0.0.1 or ::1 at port 80 or 1023 gives `EACCES`. An `NWListener` on 127.0.0.1:80 becomes
      ready.
    - After a connection the listening side closed first, a bind without `SO_REUSEADDR` fails with `EADDRINUSE`, a
      connect is refused, and a bind with `SO_REUSEADDR` succeeds.
    - A same-user bind of *:P with `SO_REUSEADDR` after the forward's binds succeeds, and loopback clients still reach
      the forward.
    - UDP: the default send buffer stops at 9216 bytes; with a 65,535-byte buffer the limit is 65,507 bytes to
      127.0.0.1.
  - `LoopbackListenersTests` repeats the probes that bear on the product: `rebindsOverTimeWait`,
    `aLaterWildcardServiceLosesLoopbackClients`, `refusesAPortAListenerHoldsOnEveryAddress`,
    `refusesAPortBoundButNotListening`, `mapsEACCESToDenied` and `udpCarries65507Bytes`.
  - `followups-1-rebind.sh` on a library Debian 13 machine, main `e11e29d`, 2026-10-28: 20/20 one-command re-adds of
    18002 after a server-first close bound at once.
  - DV-01's final check found that a listener's stop closed its sockets later, on its Dispatch queue: an addition of
    the same port in the same request could bind first, have its probe accepted by the old socket and fail as in use.
    The stop now returns once both sockets are closed (point 3).
    `LoopbackListenersTests.aStopReturnsOnceItsSocketsAreClosed` reads the process's descriptors,
    `LoopbackListenersTests.aStopReturnsWhileReadsNeverRunDry` stops a socket that reads at once every time, and
    `PortForwardingTests.aRemovalReturnsOnceItsSocketsAreClosed` holds the close. A bind right after the close is no
    test of it, since a process spawned meanwhile holds every descriptor until its exec: in the probe
    [`docs/spikes/probes/dv01`](../spikes/probes/dv01) on 2026-10-26, 45 to 111 of 20,000 binds right after closing a
    listener failed in each of four runs while another thread started `/usr/bin/true` in a loop, through `posix_spawn`
    and through `Process`, the listener close-on-exec, and none failed without.
  - XNU's `in_pcb.c`, `in6_pcb.c` and `ip6_input.c`, the vmnet header of the macOS 27 SDK, spike S3, the vmnet probes of
    the 2026-10-06 research, and Apple's forum thread 847642.

## Context

A developer runs a server in a guest and wants to reach it from the Mac at `localhost:<port>`, from a browser, a test
runner or an agent. Such servers often listen on the guest's own loopback only. The Mac side must stay on the Mac's
loopback.

macOS offers vmnet port forwarding rules. A rule forwards "traffic destined to an external port", the port "on the
outside network", to an address and port inside a vmnet network. Since macOS 27 a rule also takes connections made
over loopback (release note 64203273). OSMates cannot use them:

- A rule set with the network's configuration needs the guest's address before the network exists. That takes an
  explicit subnet, which carries no traffic on 27.0 (spike S3, ADR-0008).
- Rules added to a running interface fail on interfaces started on a network (FB24895264), and Virtualization.framework
  does not expose its interface.
- A network drops its rules when its last interface stops (FB24895271). The device is detached after a memory restore
  (ADR-0078), and the egress filter rebinds its interface.
- Virtualization.framework's NAT, which library machines use, has no rules.
- A rule reaches the guest's address, not its loopback, and the guest's firewall stands in its way. Windows puts
  OSMates' network in the Public profile, which drops inbound connections (ADR-0056).

The guest agent already reaches every guest: over vsock on Virtualization.framework, and over the USB serial port on
the engine. Linux on the engine has no agent, so on the engine this means Windows. The agent's protocol has offsets
and ids that can be sent again (ADR-0071), and at most 64 requests in progress on a connection.

On the Mac:

- Network framework sockets get their port from a system reservation that holds the port for both families, so one
  process cannot listen on 127.0.0.1:P and [::1]:P with them. The same sockets skip the reserved-port check.
- For BSD sockets, macOS lets only root bind a port below 1024 to a specific address.
- A bind without `SO_REUSEADDR` fails while anything is bound to the port's wildcard address, or while any connection
  uses the address and port, TIME_WAIT included. TIME_WAIT lasts 30 s here, and a forward enters it whenever the
  guest's server closes first.
- With `SO_REUSEADDR`, a bind to 127.0.0.1 succeeds over the same user's wildcard listener and takes its loopback
  clients.
- XNU takes IPv6 addressed to ::1 from any interface, so a guest's datagram can reach a socket on [::1] until the
  loopback filter of the egress work (SF-12) drops such frames.

`localhost` is both 127.0.0.1 and ::1, and clients try both. Listening on loopback needs no Local Network permission
(TN3179).

## Decision

1. **One path.** A forward is two sockets in the machine's worker, on 127.0.0.1 and ::1 at the Mac port, both or
   neither. Each TCP connection and each UDP peer goes through a tunnel the guest agent opens to the guest itself. The
   target is `localhost` (127.0.0.1, then ::1 for TCP), an address in 127.0.0.0/8, ::1, or an address the guest has on
   its own interfaces. The same code serves both engines, forwards at start, and changes while the machine runs. No
   vmnet rule is used: `NetworkSpec` loses its rules, and keeps its subnet and reservations.
2. **Rules.** The form is `<mac-port>[:[<guest-address>:]<guest-port>][/tcp|/udp]`, IPv6 in brackets:
   - The Mac port is 1024 to 65535, and the guest port 1 to 65535; the guest port defaults to the Mac port.
   - A guest address is not unspecified, broadcast, multicast or IPv6 link-local.
   - A machine has one forward per transport and Mac port, and 32 at most.
   - A Mac port below 1024 is refused: "macOS lets only root bind ports below 1024 to 127.0.0.1 and ::1, and OSMates
     listens on no other address."
3. **Mac sockets.** They are BSD sockets with Dispatch read sources, since Network framework cannot hold both
   addresses at one port (TN3151 keeps BSD Sockets for such needs).
   - The first bind sets no `SO_REUSEADDR`, so a forward never takes the clients of a Mac service already bound to
     every address.
   - On `EADDRINUSE` for TCP, the worker connects to the address once, within a second. A refusal means only
     connections hold the port, such as TIME_WAIT, and the worker binds again with `SO_REUSEADDR`. Anything else is in
     use.
   - A forward whose port is in use at start retries while the machine runs, after 1, 2, 4, 8 and 16 seconds and then
     every 30, without the probe. A change while running fails at once, naming the address and how to find its
     holder.
   - Replacing a forward's target keeps its sockets. A removal and a stop reset their connections, and return once
     the sockets are closed, so that a removal and an addition of the same port in one request bind again.
   - A listener takes at most 64 connections or datagrams a pass. The close waits for the pass under way, so a flood
     cannot hold a removal, and every connection accepted before the close is reset.
4. **Peers.** A connection or datagram whose peer is not on the Mac's loopback is dropped before it takes a slot, and
   counted.
5. **Agent.**
   - `tunnel/open` takes an id the host picks and `again`, and opens nothing twice; an `again` for an id it does not
     hold is `-32013`.
   - `tunnel/send` takes bytes at an offset, never waits, and answers `taken` and the send queue's room.
   - `tunnel/read` reads at an offset, reports `taken`, the send queue's room and the datagrams it dropped, and with
     `room` also wakes when the queue has 256 KiB free. It ends with eof, reset, refused or failed.
   - `tunnel/close` takes `reset`, which closes with `SO_LINGER` 0.
   - Codes: `-32012` for a connect that failed, with its reason (refused, timedOut, unreachable, notThisGuest);
     `-32013` for no such tunnel.
   - UDP tunnels carry length-prefixed datagrams, up to 65,507 bytes. A refusal is `ECONNREFUSED` on Linux and macOS
     and `WSAECONNRESET` on Windows.
   - Limits: 64 tunnels per agent, 1 MiB held each way per tunnel. A tunnel nothing asks about for 2 minutes closes,
     which bounds how long a connection rides out a silent agent and clears tunnels a memory restore brings back.
   - Each tunnel has one thread that polls its non-blocking socket and a waker, so a request never waits for the
     guest's side and a close resets at once.
   - Tunnels outlive a connection, and end with the agent's process. The buffers are FX-36's, now `stream::Held` and
     `stream::Queue`, which programs and tunnels share.
   - Targets are the guest itself only, checked at each open against the addresses `guest/info` reads.
   - `localhost` is refused when either address refuses, also where the guest's ::1 is unusable. Windows sends a SYN
     again after a reset refused it, for about 2 s, even on loopback. The agent's TCP sockets there set
     `SIO_TCP_INITIAL_RTO` to send none again, as libuv and the JDK do for loopback, so a refusal, and a service on
     ::1 alone, answer at once.
6. **Worker.** A machine has 24 open tunnels at most. In flight there are one read per tunnel, 4 sends and closes, and 4
   opens, so forwards use at most 32 of the agent's 64 requests.
   - A connection waits up to 10 s for a slot, and up to 10 s of the guest's running time for the agent; a pause does
     not count. Otherwise it is reset.
   - A refused connection resets the Mac connection and records `forwardRefused`, at most once per forward in 30 s.
   - TCP closes each half on its own (RFC 9293), and a reset becomes a reset.
   - A send carries no more than the room the agent's last answer left. One the full queue stops waits for a read
     that shows room, or asks again with an empty send within 250 ms, backing off while the queue stays full.
   - An established tunnel's reads and sends are sent again across a silent agent and a new connection, for 2 minutes.
     When the agent no longer has the tunnel, the connection is reset with that reason.
   - A UDP peer is a flow, and replies go back to that peer only. A flow idle for 2 minutes closes (RFC 4787), and the
     least recently used flow closes first at the cap.
   - An open given up on, as for a flow the cap or a removal ends, may still go through in the agent: once it settles
     it is closed, rather than held for 2 minutes. Such an end records no refusal.
   - The agent's answers are checked like any other: a read of a TCP tunnel reports no dropped datagrams, and a count
     above what the worker counts breaks the protocol.
7. **Lifetime.** Forwards listen from the engine's start until the machine stops, also while the agent is away. A
   daemon restart leaves them alone. An agent restart or update ends the tunnels, not the sockets. A revert or memory
   restore starts a new worker, whose forwards listen again once the engine runs.
8. **Storage and changes.** `forwards` lives in `config.json` and in spec files, absent when there are none. One
   request, `changeForwards`, serves the app, the CLI and agents, removals first, and each change takes the
   setting-change path of ADR-0045:
   - osmatesd checks the whole request first, in the machine's turn, so that a request queued behind another meets
     what that one left: the domain's rules, a Mac port named twice, and a Mac port another running machine forwards,
     which it names. Then the worker binds, and only then is the change recorded. A change the worker refuses stops
     the request, and the error names the changes that went in.
   - osmatesd waits 11 s for a change, the bind's probe of up to a second and 10 s more, 10 s for the listing, and
     23 s for ssh's stream, the agent's wait, its 3 s connect and 10 s more
     ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 14).
   - Clones and throwaway runs get no forwards, and `vm clone` says so. Snapshots and reverts leave them as they are.
   - A spec file's machine takes changes through its worker while it runs. Stopped, it is no machine osmatesd knows,
     and its forwards change in the spec file.
9. **Surfaces.**
   - CLI: `osmates vm set --forward` and `--unforward`, and `vm info`.
   - MCP: `vm_forward` and `vm_info`. An agent needs scope `network`, which the sheet now shows as "Forward this Mac's
     ports to it, and change its network", and the person answers each request that adds, since a forward puts
     guest-controlled code on a localhost port that Mac programs may trust. A listing needs `observe`, a removal
     `network` and the lease. A setting change of an agent stays the person's.
   - The app: the Network pane of a machine's settings lists its forwards and their states, read only.
   - The `forwardUnavailable` and `forwardRefused` events. Text from the guest is escaped and cut to 200 characters.
10. **ssh.** `sshEndpoint` answers with no addresses instead of failing: at once for a machine without a network device,
    and otherwise after its wait for an address. When there is none, the dial fails, or macOS denies the local network,
    `osmates ssh-proxy` asks `osmatesd` for a guest stream. The worker pumps one end of a socket pair through a tunnel
    to the guest's `localhost:<port>`, and the other end comes back as a descriptor over XPC, worker to osmatesd to the
    CLI, each copy closed once handed on. ssh-proxy hands it to ssh as before, and says on standard error that it went
    through the guest agent and why. A refusal through the agent too keeps ADR-0056's refusal message. An agent's
    session cannot ask for a stream. `SSHProxyRoute` makes the choice and its messages.
11. **The guest's view of the Mac** is unchanged. For a guest, the worker connects to nothing on the Mac; its only
    connection there is the one probe of a port the person names. The agent connects only to the guest itself. Bytes
    flow only in connections from the Mac's loopback. There is no reverse forward. Forwards cross no guest network
    device, so egress modes and a start without a network keep them.
12. **Built on main.** The design was written while FX-36, SF-01 to SF-04 and NW-03 were in flight:
    - The tunnel calls follow ADR-0071's ids, `again`, offsets and `taken`, and ADR-0077's `AgentGate`,
      `AgentOperation` and `AgentProfile`.
    - Every session of `osmates mcp` is an agent's (ADR-0077), so `IntegrationTests.PortForwards` answers an
      addition in the sheet through Accessibility, and leaves it to the person otherwise.
    - ssh keeps NW-03's wait for an address after a verdict of no address (`waitsForAnAddressAfterTheVerdict`), up to
      its 30 seconds, and then goes through the agent.
    - `sshGoesThroughTheAgent` moves the guest's sshd to `ListenAddress 127.0.0.1` and `::1` instead of the design's
      nft drop of port 22. W1's ssh step covers the firewall-drop path on Windows.
13. **The owner's decisions** took the design's defaults: every forward goes through the agent on both engines, with
    no vmnet rule; a clone and a throwaway run get none, and `vm clone` says so; an agent adds a forward with the
    operator profile, scope `network` and the person's answer each time, removes one with `network` and lists with
    `observe`; and the item has its full scope, ssh's path through the agent included.

## Consequences

- A server bound to the guest's loopback is at `localhost:<port>` on the Mac, on both engines. No guest firewall rule,
  guest address or Local Network permission is needed.
- Nothing of a forward is reachable from the LAN. Someone who wants that runs their own relay, such as `ssh -g -L`.
- A Mac program that binds the same port on every address after the forward, with `SO_REUSEADDR` as most servers set
  it, starts fine but gets no localhost clients while the forward listens.
- A forward's throughput is the agent channel's, shared with the guest's other requests: about what `vm copy` gets,
  and less on Windows' serial port. Bulk data belongs in shares or copies.
- A connection to a guest port where nothing listens is accepted on the Mac and then reset, so a client sees a reset,
  not a refusal. A UDP peer gets no ICMP.
- More than 24 open connections to one machine wait for a slot, then are reset.
- Until the loopback filter of the egress work lands, a guest can send SYNs to another machine's forward on [::1].
  They never complete, but they take listen-queue entries until they time out.
- A packaged Windows app that listens in an AppContainer refuses loopback connections from the agent unless exempted.
- A browser on the Mac gives a forwarded guest service the `localhost` name, and cookies do not isolate by port
  (RFC 6265 8.5). Forward only services you would run on the Mac. The same holds for OAuth loopback redirects
  (RFC 8252), which is why agents ask.
- A guest without an agent has sockets that reset every connection, and the events say why.
- A removal and an addition of one port in one request can still fail as in use if the worker starts a program, such
  as `tar` for a copy or a drop, at that moment: the new process holds the closed sockets for microseconds, until its
  exec.
- ssh through the agent takes the agent channel's speed, and no longer waits 30 seconds for the person to allow the
  local network.
- If Apple fixes FB24895264 and FB24895271, and a probe shows that a vmnet rule stays on loopback for both families,
  rules can come back as a faster path to the guest's own address, behind the same model.

## After SF-12 (2026-11-05)

The context's last point holds for direct runs only: a filtered run drops a guest's frames to `::1` in every mode
([ADR-0153](0153-a-guest-never-reaches-the-macs-loopback-and-host-is-the-mac-at-any-other-address.md)). The peer
check stays, for open Linux and macOS machines on Virtualization.framework's own path.
