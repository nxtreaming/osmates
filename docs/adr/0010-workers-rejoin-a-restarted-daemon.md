# ADR-0010: Workers rejoin a restarted daemon and move to its shared networks

- Status: accepted. Amends ADR-0008, points 2 and 4. Amended by [ADR-0047](0047-library-window-and-machine-creator.md):
  an install worker that rejoins goes on, and its machine joins the library when the guest stops. Points 1 and 2 are
  amended by [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md) for installations: they rejoin only a daemon
  that still has their creation and end after 60 seconds without one, and a restarted daemon force-quits one that holds
  a creation's files without rejoining.
- Date: 2026-10-07
- Evidence: [spike S3b](../spikes/2026-10-07-s3b-daemon-restart.md), `IntegrationTests.DaemonRestart`

## Context

`osmatesd` keeps its records in memory, and a shared vmnet network ends with the daemon that created it
(ADR-0008). ADR-0008 kept shared networks out of the UI until machines could recover from a daemon restart.

Spike S3b established three facts:

- a worker's XPC session is cancelled when the daemon exits, and the next message starts the daemon again;
- setting `VZNetworkDevice.attachment` to nil makes the guest see its link go down, and attaching another network
  brings it back up, after which the guest renews its address;
- the restarted daemon gives the network a new subnet.

## Decision

1. When its session to the daemon ends, a worker rejoins: it sends its machine's assignment and current state
   (`WorkerCoordinator.rejoin`). It retries with delays of 1, 2, 5 and then every 10 seconds for as long as the
   machine runs.
2. A daemon that does not know the machine adopts it with the worker's state and process identifier. For a
   machine on a shared network, it leases the network again, creating it if needed. A daemon that still knows the
   machine keeps its record and its lease.
3. When the lease differs from the worker's, the worker moves the machine to the new network: it binds the new
   network, detaches the device for 2 seconds, then attaches it (`RunningMachine.reconnectNetwork`). It reports
   the move in the machine's status detail.
4. Shared networks may be offered in the UI. The UI says that they lose connectivity for a few seconds, and that
   guests get new addresses, when `osmatesd` restarts.

## Consequences

- A daemon crash or update no longer orphans running machines.
- Guests on shared networks are briefly offline and change address. Nothing may rely on a guest's IP address
  staying the same; the guest agent reports the current one.
- The wire contract gains the `rejoin` request. It is additive, so `DaemonContract.version` stays 1 until the
  first release.
- `aSharedNetworkEndsWithTheDaemon` keeps watching the platform behaviour behind this decision.
