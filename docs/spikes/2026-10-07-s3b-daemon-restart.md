# Spike S3b: machines survive an osmatesd restart

- Date: 2026-10-07
- Host: macOS 27.0 (26A428), Apple M4 Pro, Xcode 27.1
- Build: Debug, signed with Apple Development (team D7HJ5TFYCU), hardened runtime
- Repeatable check: `IntegrationTests.DaemonRestart` in `Packages/OSMatesKit/Tests/OSMatesIntegrationTests`,
  run by `make integration`
- Decision: [ADR-0010](../adr/0010-workers-rejoin-a-restarted-daemon.md)

## Question

Spike S3 left two problems when `osmatesd` exits while machines run:

- the restarted daemon knows no machines, so `osmates vm stop` cannot reach them;
- a shared network ends with the daemon that created it, without any callback to the workers.

Can workers detect the daemon's exit, register their machines with the next daemon, and move machines on a
shared network to a new network that the guest picks up without a guest agent?

## Method

Two platform questions were probed first, then the design below was built and tested end to end.

1. **Detecting the exit.** The `xpc_session` header says a session is invalidated when either end disconnects,
   and the system "will make no attempt to reestablish the connection or relaunch the service". The worker's
   session's cancellation handler is therefore the signal, and a new session started for the next message makes
   launchd start the daemon again.
2. **Moving a running machine to another network.** A probe started the test guest on one vmnet network, then
   replaced `VZNetworkDevice.attachment` at run time with an attachment to a second network.

## Results

### Moving a running machine to another network

| Change at run time | Guest sees | Guest's address |
|---|---|---|
| `attachment` = attachment to network B | nothing | still the old network's; unreachable |
| `attachment` = nil, 3 s later attachment to network B | `link=down`, then `link=up` | renewed by DHCP on network B (192.168.64.10 → 192.168.65.8) |

`virtualMachine(_:networkDevice:attachmentWasDisconnectedWithError:)` was not called in either case.

### End to end, with the worker rejoining

| Check | Result |
|---|---|
| `kill -9` of `osmatesd` | Every worker's session is cancelled within a few milliseconds |
| Next message from a worker | launchd starts a new `osmatesd` at once. If the previous start was less than 10 s earlier, launchd waits until 10 s have passed |
| Rejoin of a machine on a worker-owned network | The new daemon lists it as `running`, with the same worker process; `osmates vm stop` shuts it down |
| Rejoin of two machines on a shared network | The new daemon creates the network again. Both workers detach their device, wait 2 s, attach to the new network. Both guests renew their address on the new subnet and answer HTTP |
| Time from `kill -9` to the guest answering HTTP again, 3 runs | 4.2–5.2 s. Of that, 2 s is the detach interval, and up to 2 s is the test guest checking its link once a second |
| Daemon unregistered with machines running | Workers keep retrying, with delays of 1, 2, 5, then every 10 s. The machines keep running, without a shared network. After the daemon is registered again, they rejoin and reconnect |

Every restart gave the shared network a new subnet (192.168.65, .66, .67), so a guest's address changes each
time `osmatesd` restarts.

## Conclusions

1. **Go: machines survive a daemon restart.** Running machines rejoin the next daemon, which adopts them. The
   restart costs a machine on a shared network about 4 s of connectivity and its address. A machine on its own
   network is not affected.
2. **The guest needs no agent for the network move.** A link that goes down and comes back up is what network
   managers already react to by renewing their lease: systemd-networkd and NetworkManager do on Linux, and macOS
   and Windows renew on link changes too (not yet measured, see below). The guest agent is still the way to
   report the new address to the host.
3. **Addresses are not stable across daemon restarts.** Anything that refers to a guest by IP address must look
   it up again: the guest agent's report, or a name the product resolves.
4. **The daemon's exit stays a canary.** `aSharedNetworkEndsWithTheDaemon` keeps the daemon away by unregistering
   it, and shows that a shared network ends with its creator. If Apple changes that, the canary fails and the
   detach and reattach can be dropped.

## Follow-up work

- Report the new address to the host from the guest agent (phase 1), and show the detail "Joined a new shared
  network after osmatesd restarted." in the app.
- Measure how quickly systemd-networkd, NetworkManager, macOS and Windows guests renew after the link comes back.
  The 2 s detach interval may then be shortened.
- File Feedback with Apple: networks should outlive their creator while other processes hold references, or end
  with a callback.
