---
status: accepted
date: 2026-12-11
---

# ADR-0250: The agent listens again when macOS takes its vsock port, and a host connection waits 5 seconds for an answer

- Amends [ADR-0016](0016-guest-agent.md) points 2 and 4.

## Context

- On one Mac, 6 of 83 boots of a macOS machine on Apple Virtualization never got the guest agent within 10 minutes,
  after forced stops and after a clean shutdown alike. In such a boot the agent listened on vsock port 1023 and waited
  in `accept`, every connection from the worker ended with "Connection reset by peer", and Apple's own vsock
  connection of `remoted` (protocol `vsockp`) stayed up. The next boot was fine, and so was a clone of the disk. A
  worker that connected only from 15 seconds after the start got the agent in 6 of 6 boots, too few to tell.
- XNU's vsock (`bsd/kern/vsock_domain.c`, xnu-12377 of macOS 26) hands a request to the socket bound to its port. A
  socket that is bound but neither listening nor connected is reset: the kernel takes it off its bound list and marks
  it disconnected, and the reset goes nowhere, as the socket has no peer, so the request gets no answer. `listen`
  checks neither, so the socket then listens on a port the kernel no longer routes to: `lsof` shows `*:1023 (LISTEN)`,
  `accept` waits, and each later request finds no socket and is reset. Linux answers such a request with a reset and
  leaves the socket as it was (`virtio_transport_recv_pkt`), and its guests do not have the fault. macOS 27's source
  is not published; the guest behaves as macOS 26's code says.
- The worker tries the agent every 100 ms from the start ([ADR-0162](0162-template-for-agents.md) point 7, amended),
  and the agent binds and listens about 5 seconds into a macOS boot, while launchd starts the rest of the system. One
  request between the two calls is enough.
- Virtualization's connect answers through a completion handler, and the worker waited for it without a limit. A
  request the guest never answers would hold the worker's connect loop for the rest of the run. That fits the boot in
  which the guest restarted the agent at 75 seconds and the worker still did not connect. The OSMates engine's connect
  already gives up after 5 seconds ([ADR-0187](0187-linux-on-the-engine.md)).

## Decision

1. **The agent keeps its port.** After `listen`, the agent binds a second vsock socket to the same port and closes it.
   `EADDRINUSE` means the kernel still has the port as the listener's; once a socket listens, a request no longer
   takes its port. A bind that works means the port was taken: the agent closes the listener and binds and listens
   again, at most 10 times, then serves on the last listener. A check that fails in another way serves too, as every
   listener did before. Every Unix build does it, for port 1023 and for the set-up agent's port 1024
   ([ADR-0080](0080-macos-creation-installs-guest-agent.md)); on Linux the second bind always fails with
   `EADDRINUSE`.
2. **A connection waits 5 seconds.** On Apple Virtualization, each connection the worker opens to the guest, the
   agent's and its capture, input and DNS connections, fails when the guest has not answered within 5 seconds, as on
   the OSMates engine. A connection the framework hands over after that is closed. The runner keeps trying every 100
   ms.
3. **The host still connects.** On both engines the agent listens and the host connects, as ADR-0016 and ADR-0187
   say.

## Consequences

- A request that meets the agent between its bind and its listen costs the guest another bind and listen, and the
  worker 5 seconds before it tries again.
- An agent of an earlier build keeps the fault until the worker reaches it and updates it
  ([ADR-0040](0040-guest-agent-updates-itself.md)), so a macOS machine can still miss its agent for a boot until then.
- A guest too busy to answer a request within 5 seconds is tried again instead of waited for.
- The host has no vsock transport, so unit tests drive the agent's check with listeners that keep or lose their port
  and the worker's limit with connections that are never answered, answered late, answered in time or reset; the
  kernel's side is checked only in a guest.

## Alternatives

- **The guest connects to the host** through a `VZVirtioSocketListener`, so no request reaches a socket that does not
  listen yet. The capture, input and DNS connections, which the host opens when it needs them, would each need a way
  to be asked for; the OSMates engine's device would need connections from the guest (ADR-0187 point 6); and agents
  of earlier builds only listen, so the host would keep connecting to them.
- **Waiting for a sign that the guest is ready, or backing off.** The request that takes the port comes while the
  agent starts, after the guest's vsock already answers, so no sign the host can see comes before it. A slower
  cadence makes it rarer and every start slower, which ADR-0162 measured for Linux runs. A fixed wait such as 15
  seconds only moves the race.
- **A connection through the kernel's loopback** to the listener, as XNU's own tests make, tells the same. The agent
  would have to accept its own connection with a timeout, while a host connection may come first.
- **The socket's state from `proc_pidfdinfo`.** `libproc.h` calls its interfaces private and subject to change
  ([ADR-0002](0002-public-apis-only.md)).
