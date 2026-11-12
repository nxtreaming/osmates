---
status: accepted
date: 2026-10-06
---

# ADR-0008: vmnet network ownership

## Context

On macOS 27.0:

- a worker can use a vmnet network created by `osmatesd`, so VMs in different workers can share a network;
- the network ends when the process that created it exits, and VMs on it lose connectivity without any callback;
- networks with an explicit subnet carry no traffic, which also rules out vmnet DHCP reservations and port
  forwarding rules;
- `osmatesd` keeps no state across a restart.

## Decision

1. A VM's own network is created and owned by its worker (`NetworkOwnership.worker`). A crash affects only that
   VM, and a VM is isolated from other VMs unless the user asks otherwise. This is the default.
2. VMs that must reach each other join a shared network that `osmatesd` owns (`NetworkOwnership.daemon`). Workers
   on a shared network must recover from daemon restarts; until that recovery exists, shared
   networks are not offered in the UI.
3. No explicit subnets, DHCP reservations or vmnet port forwarding rules while the canary in
   `IntegrationTests.NetworkHandoff` reports them broken. A guest's address comes from its guest agent, and
   port forwarding is a userspace proxy owned by the worker.
4. `osmatesd` is treated as restartable. Workers re-report their state when their connection to it is interrupted,
   and the daemon rebuilds its VM list from those reports.

## Consequences

`NetworkSpec` keeps its subnet, reservation and port forwarding fields because they are the right model and
the canary will show when they work, but the product does not set them yet. The worker gains a small
port-forwarding component and a reconnection loop. ADR-0005 is narrowed: the daemon owns shared networks only.

## Amendments

- Points 2 and 4 are amended by [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md): workers rejoin a
  restarted daemon and move to its recreated shared networks, which may be offered in the UI.
- Decision 1 is amended by [ADR-0078](0078-network-start-and-readiness.md) to select a network of the worker's
  own for Virtualization.framework machines on NAT, which it does since 2026-11-11 so that NAT follows the Mac's VPN.
- Point 3 is amended by [ADR-0148](0148-named-host-only-and-shared-networks.md) on 2026-11-11: library machines get
  DHCP reservations, from a record of their network's own.
- Point 3 and its consequence are amended by [ADR-0084](0084-port-forwards-through-the-guest-agent.md): no
  vmnet port forwarding rule, `NetworkSpec` has none, and a forward goes through the guest agent from sockets
  of the worker on the Mac's loopback.
- Decisions 2 and 3 are amended by
  [ADR-0148](0148-named-host-only-and-shared-networks.md): library machines also join
  host-only networks, and decision 3 was rechecked on macOS 27.0.1 with the result ADR-0148 records.

Tests: `IntegrationTests.NetworkHandoff`.
