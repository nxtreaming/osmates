# ADR-0078: A machine's network starts within limits, and its guest's network, names and clock are reported

- Status: accepted. Roadmap NW-03 and NW-04. Amends decision 2 of
  [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md): a daemon that could not make a shared network again keeps the
  adopted machine and makes the network at the worker's next rejoin. Amends point 4 of
  [ADR-0013](0013-live-snapshots.md): a revert to memory on a network of the worker's own detaches the device for 2
  seconds, so that the guest renews its address. Adds `network/check` and the guest's time in `guest/info` to the
  agent's protocol ([ADR-0032](0032-agent-protocol-2.md)). Once the day-0 probe and the macOS guest check select it
  (decision 2), it amends decision 1 of [ADR-0008](0008-vmnet-network-ownership.md) and the consequence of
  [ADR-0026](0026-hypervisor-network.md) on Virtualization.framework's NAT for the guests they cover. Amends point 6 of
  [ADR-0016](0016-guest-agent.md): a machine is ready when the worker has a verdict on the guest's network (decisions 8
  and 10), and ssh alone waits on for an address. Point 12 is amended by
  [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md):
  the known issue is in `docs/guide/known-issues.md`, not the README.
  Point 7 is amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 2 and
  [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) point 10 (2026-10-28): a revert
  or an update that starts a run without its network again from the disk starts it without the network too.
  Point 8's `network/check` is amended on 2026-10-28, after the agent's own tests in a Windows guest in group run 5
  timed out at a closed port of the loopback: Windows answers a refused SYN with a reset and still sends the SYN again
  for about 2 seconds. Readiness never names a loopback target, since its targets are the Mac's name servers routed
  through the internet route's interface, and it checks a guest as before. The agent's connect to a loopback target
  now matches the tunnels of [ADR-0084](0084-port-forwards-through-the-guest-agent.md), with no SYN sent again
  (`SIO_TCP_INITIAL_RTO`), so its test of a closed port holds in Windows; any other target keeps the SYN's
  retransmissions, which a lossy path needs. Evidence: the agent's `network` tests,
  `a_closed_loopback_port_is_refused_at_once` among them, in a Windows guest in the group run on main.
  Decisions 5, 7, 8 and 10 are amended by
  [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): the problem's text no longer says
  to start without a network, which is its action; status, report and job carry an explanation where they carried
  `networkProblem`; osmatesd adds a change of macOS since a machine last had its network; an attachment
  Virtualization.framework disconnects at a start names the host's cause.
  Points 8 and 9 are amended by [ADR-0109](0109-a-machine-pauses-while-the-mac-sleeps-and-may-keep-it-awake.md): after
  a wake a guest that was connected and is not, in two checks 10 s apart while the Mac's own path is steady through a
  route that is not a tunnel, joins its network again once; an attachment dropped after the start window joins again,
  at most once a minute, once the guest runs; the clock is also set after every full wake of the Mac.
  Amended by [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md): a
  start's options also say `basicDisplay` and `installsDrivers`, the person's only.
  Decisions 2, 4, 8 and 10 are amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  on 2026-11-03: a Virtualization.framework run whose policy limits it at its start is filtered through
  `VZFileHandleNetworkDeviceAttachment` on a vmnet network of its worker's own, or the shared network; a run whose
  network is off on purpose keeps its device without an attachment and is `detached`; a restricted run reports
  `restricted` or `detached` instead of running `network/check`; `NetworkLink` is the one owner of the attachment.
  Decisions 8, 10 and 11 are amended by
  [ADR-0148](0148-library-machines-join-host-only-and-shared-networks-by-name.md): a guest with an address
  on a host-only network is `hostOnly`, which does not warn; osmatesd lets a network go once no machine holds it.
- Date: 2026-10-24
- Evidence: `VmnetCallsTests`, `VmnetErrorTests`, `VmnetNetworkProviderTests`, `NetworkSpecTests`
  (`takesAnExternalInterfaceOnASharedNetwork`), `HostNetworkProblemTests`, `GuestReadinessCheckTests`,
  `FrameworkDeadlineTests`, `StopPolicyTests` (`endsWithAMachineItCouldNotLetGo`), `VirtualMachineRunnerNetworkTests`,
  `VirtualMachineSupervisorTests` (in `VirtualMachineSupervisorNetworkTests.swift`, and
  `aCheckInWhoseNetworkCannotBeLeasedFailsTheMachine` in `VirtualMachineSupervisorTests.swift` and
  `waitsForAnAddressAfterTheVerdict` in `VirtualMachineSupervisorSSHTests.swift`), `PCISlotsTests`
  (`aMachineWithoutANetworkKeepsTheOtherSlots`), `JobQueueTests` (in
  `JobQueueNetworkTests.swift`), `GuestAgentClientNetworkTests`, `SystemHostNetworkTests`,
  `NetworkReadinessRenderingTests`, `LibraryModelTests` (in `LibraryModelNetworkTests.swift`), `MachineWindowModelTests`
  (in `MachineWindowModelNetworkTests.swift`), the agent's `network` tests. Not run yet:
  `IntegrationTests.NetworkStart`, with `timesStartsAndRestores` for 20 timed starts per engine and restores of 1 and 4
  GiB, `IntegrationTests.MacOS` with its readiness and revert step, and the guest checks of a library Linux machine on
  both engines and a clone of the Windows suite's base, which run on main after the merge; the owner's day-0 probe
  (`scripts/network-matrix.sh --probe`) and matrix (`scripts/network-matrix.sh`).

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
process made, which spike S3 found works and spike S4 found saves and restores.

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
   makes, through `VZVmnetNetworkDeviceAttachment`, as an engine machine has (`VirtualizationNAT.path(for:)`). The day-0
   probe (`docs/spikes/probes/nw03`, `scripts/network-matrix.sh --probe`) boots the test guest on both in the rows
   stealth on, stealth off, InternetSharing stopped and killed: the worker's network is chosen for a guest when the
   framework's NAT does no better in every row and, for macOS guests, `IntegrationTests.MacOS` passes with readiness and
   a revert. Until then every guest keeps the framework's NAT, whose start has decision 3's limit, and a start past it
   makes a vmnet network once to name the cause. This ADR records the probe's table once it has run.
3. **The framework's start.** `VZVirtualMachine` starts through its completion handler with 15 seconds, and restores
   with 15 seconds plus 15 per GiB of the saved state (spike S4: up to 3.2 seconds per GiB). Over the limit the machine
   fails, with the network's problem when it has one. A machine still starting cannot be stopped, so its worker reports
   that it ends, and ends, window and all; the framework's process ends with it. `osmatesd` takes reports only from a
   machine's current worker, and holds the next start up to 5 seconds until a worker that said it ends is gone.
4. **Restore.** After a restore from memory, a machine on a network of its worker's own detaches its device for 2
   seconds and attaches it to the network again, so the guest takes an address on the new run's network (ADR-0010,
   spike S3b). The engine's device already does this (ADR-0042 point 7, which ADR-0064 extends to restores). Until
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
   - on a host-only network, `unchecked` once the guest has an address, until roadmap NW-02 says what it should reach;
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
   a restore, a snapshot's hold and a restart, and reads it back from `guest/info`'s new `time`, the last thing the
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
    network's external interface, for roadmap NW-04 to try with a WireGuard bed in split, split-DNS and full variants
    (`scripts/network-matrix.sh`), which records what guests on both engines reach, the warnings of `osmates run` and
    `vm_run`, and whether the Mac itself reached the internet meanwhile. That result, recorded here once run, decides
    NW-08.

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
  3 restores of 1 and 4 GiB on this Mac, or this ADR raises it.
- `osmates run` and `vm_run` warn and go on; a command that needs the network fails on its own, under the warning.
- The agent's protocol gains a method and a field; agents of another build are replaced first (ADR-0040).

## The Mac's addresses before a filtered link (2026-11-05)

[ADR-0153](0153-a-guest-never-reaches-the-macs-loopback-and-host-is-the-mac-at-any-other-address.md) point 7: a
filtered run's link waits for a read of the Mac's addresses, tried three times 100 ms apart. A read that keeps failing
is the setup step `readHostAddresses` with getifaddrs' errno, and the start fails as a vmnet failure at that bind
does.
