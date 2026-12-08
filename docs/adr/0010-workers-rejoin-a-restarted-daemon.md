---
status: accepted
date: 2026-10-07
---

# ADR-0010: Workers rejoin a restarted daemon and move to its shared networks

- Amends: [ADR-0008](0008-vmnet-network-ownership.md), points 2 and 4.

## Context

`osmatesd` keeps its records in memory, and a shared vmnet network ends with the daemon that created it
(ADR-0008). ADR-0008 kept shared networks out of the UI until machines could recover from a daemon restart.

Daemon restart checks established three facts:

- a worker's XPC session is cancelled when the daemon exits, and the next message starts the daemon again;
- setting `VZNetworkDevice.attachment` to nil makes the guest see its link go down, and attaching another network
  brings it back up, after which the guest renews its address;
- the restarted daemon gives the network a new subnet.

## Decision

1. When its session to the daemon ends, a worker rejoins: it sends its machine's assignment and current state
   (`WorkerCoordinator.rejoin`). It retries with delays of 1, 2, 5 and then every 10 seconds from its check-in, also
   while its machine is made and starts, until the machine stops. The daemon answers each message on its own, so a
   report sent during the rejoin can reach it first and be refused; the worker reports its state again when it changed
   since the rejoin was sent.
2. A daemon that does not know the machine adopts it with the worker's state and process identifier. For a
   machine on a shared network, it leases the network again, creating it if needed. A daemon that still knows the
   machine keeps its record and its lease.
3. When the lease differs from the worker's, the worker moves the machine to the new network: it binds the new
   network, detaches the device for 2 seconds, then attaches it (`RunningMachine.reconnectNetwork`). It reports
   the move in the machine's status detail. A machine made after the rejoin is made on the new network, and one made
   while it was under way is moved to it.
4. Shared networks may be offered in the UI. The UI says that they lose connectivity for a few seconds, and that
   guests get new addresses, when `osmatesd` restarts.

## Consequences

- A daemon crash or update no longer orphans running machines.
- Guests on shared networks are briefly offline and change address. Nothing may rely on a guest's IP address
  staying the same; the guest agent reports the current one.
- The wire contract gains the `rejoin` request. It is additive, so `DaemonContract.version` stays 1 until the
  first release.
- `aSharedNetworkEndsWithTheDaemon` keeps watching the platform behaviour behind this decision.

## Amendments

- Amended by [ADR-0047](0047-library-window-and-machine-creator.md): an install worker that rejoins goes on,
  and its machine joins the library when the guest stops.
- Points 1 and 2 are amended by [ADR-0063](0063-creation-workers-end-with-creation.md) for
  installations: they rejoin only a daemon that still has their creation and end after 60 seconds without one,
  and a restarted daemon force-quits one that keeps a creation's files without rejoining.
- On 2026-10-22, [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md) adds to points 1 and 3 that a worker
  rejoins from its check-in, also before its machine starts, reports a state that changed during the rejoin
  again, and makes or moves a machine made meanwhile on the new network.
- Decision 2 is amended by [ADR-0078](0078-network-start-and-readiness.md): a daemon that cannot make a shared
  network again keeps the adopted machine without a lease and makes the network at the worker's next rejoin.
- Point 2 and the consequence on `DaemonContract.version` are amended by
  [ADR-0093](0093-daemon-updates-restore-running-machines.md): a daemon adopts only a
  worker of its own build, a worker of another build announces itself and serves `end`, and the envelope
  carries the sender's build instead of a contract version.
- Point 3's move and a join after the Mac woke share one task
  ([ADR-0109](0109-machine-sleep-and-wake-behavior.md)).
- Point 4 covers host-only networks too
  ([ADR-0148](0148-named-host-only-and-shared-networks.md)).
- Point 3's move also takes a machine to its shared network made again for the Mac's new uplink, without a restart:
  the worker leaves the network first and joins under a new lease, on the same subnet
  ([ADR-0078](0078-network-start-and-readiness.md), amended 2026-12-08).
