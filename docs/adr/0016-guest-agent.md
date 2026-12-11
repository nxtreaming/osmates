---
status: accepted
date: 2026-10-07
---

# ADR-0016: A Rust guest agent serves JSON-RPC over vsock to the host alone

## Context

Agents need to run programs in a machine and move files in and out of it, not only see its screen. SSH needs
a key on the guest and a TCP connection to its address, and Local Network Privacy can block a process's
connections to guest addresses (`docs/architecture.md`). A memory snapshot also brings back the guest's clock
from when it was taken, and only something inside the guest can set it.

Virtualization.framework gives each machine a virtio socket device (`VZVirtioSocketDevice`): the host connects
to a port in the guest, without a network. The agent uses a Rust core, JSON-RPC 2.0 messages
with a length prefix, and a `hello` that starts every connection. The host does not trust the guest.
Linux lets only root listen on vsock ports below 1024.

## Decision

1. **Agent.** `osmates-agent` is a Rust program in `osmates-agent/`, built as one static arm64 Linux executable
   with the musl C library and Rust's own LLD, so no cross toolchain is needed. Its toolchain is pinned in
   `rust-toolchain.toml` and its dependencies in `Cargo.lock`: `serde`, `serde_json`, `base64` and `libc`.
2. **Channel.** The agent runs as root and listens on vsock port 1023. Only root can listen on a port below
   1024, so a connection to it reaches root. It accepts connections from the host (context 2) only: a process in
   the guest that reaches the port through the loopback transport is closed at once.
3. **Protocol.** Each message is a 4-byte big-endian length and that much JSON, at most 1 MiB. Messages are
   JSON-RPC 2.0. The host sends requests and the agent answers each on a thread of its own, at most 16 at once
   per connection, in the order they finish. The first request is `hello` with the protocol version; the
   agent answers with the version, its own version and the methods it serves:
   - `exec`: runs an argument vector, never through a shell, as root or as a named account (its groups,
     `HOME`, `USER`, `SHELL`), in a clean environment plus the variables the request adds. The program runs in
     its own process group, and the group is killed when the timeout passes, at most an hour. Each output
     stream keeps at most the requested limit, at most 256 KiB, and the rest is read and dropped.
   - `file/read` and `file/write`: one chunk of at most 512 KiB, at an offset. A file's first chunk creates or
     empties it and sets its mode and owning user.
   - `clock/set`: sets `CLOCK_REALTIME`.
   - `guest/info`: the host name, the system's name, the kernel release, and the addresses of every interface
     but loopback, without IPv6 link-local ones.

   Errors are JSON-RPC errors; an operating system error carries its `errno`.
4. **Host.** `OSMatesGuestAgent.GuestAgentClient` implements the `GuestAgent` port over a connection the
   Virtualization adapter opens to the port. It treats the guest as untrusted: a message that is too large,
   answers no request or does not fit its request closes the connection, writes run on a queue of their own, every
   request has a deadline, and the socket raises no `SIGPIPE`. The worker keeps one connection, opens it on the
   first request, retries for up to a minute while the guest boots, and opens another when it closes. After a
   restore from memory it sets the guest's clock.
5. **Surface.** `VirtualMachineService` gains `run`, `readFile`, `writeFile` and `guestInfo`, which wait while a
   machine starts. `osmates vm exec`, `vm copy` and `vm info`, and the MCP tools `vm_exec`, `vm_read_file` and
   `vm_write_file`, use them; whole files move chunk by chunk.
6. **Readiness.** A machine is ready when its agent answers and the guest has an IPv4 address; on later boots
   the agent starts before DHCP has answered. `osmates vm start --wait agent` and `vm_start` with
   `wait_for: agent` return then, or 30 seconds after the agent answers, with the guest's addresses. This replaces the line the seed's readiness script
   wrote to the console (ADR-0015).
7. **Installation.** The app carries the agent as `Contents/Resources/osmates-agent-linux-arm64`, built by a
   build phase of the app target. The library copies it onto every new machine's seed volume. A per-boot script
   from the seed installs it as `/usr/local/bin/osmates-agent`, or replaces it when the volume carries a
   different build, and starts the systemd unit `osmates-agent.service`, which starts it early on later boots.
8. **Updates.** `config.json` keeps the account cloud-init creates. Before each boot, but not before a restore
   from memory, the daemon writes the seed again with the same instance, so cloud-init does not set the machine
   up again and the per-boot script installs the app's current agent.

## Consequences

- An agent drives a Linux machine without SSH, keys or network: commands, files and the clock. On this Mac the
  agent answers about 4 seconds after a Debian machine starts, and moves a 5 MB file each way in a tenth of a
  second.
- The app target's build phase runs `cargo`, so building OSMates needs Rust (rustup) besides Xcode, and the
  phase runs outside Xcode's script sandbox, which would block Cargo's own files.
- Machines created before this change have no agent; their seed volume does not carry it, and their user data has
  no installer.
- Machines created before `config.json` kept the account keep the seed they have.
- Anything that can use `osmatesd` can run programs as root in its machines. That is the same trust as
  controlling the machine's keyboard; a policy layer for agents is planned separately.
- macOS guests get the agent as an installer package (ADR-0019), and Windows guests as a service over a USB serial
  port (ADR-0028).

## Amendments

- The protocol of point 3 is superseded by [ADR-0032](0032-agent-protocol-2.md): version 2 supports processes
  that outlive requests, binary bytes beside JSON, and checked transfers.
- Point 4 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): the worker sets the guest's clock
  at the agent's first answer of every run and after each restart of the guest.
- Point 6 is amended by [ADR-0078](0078-network-start-and-readiness.md): `--wait agent` and `wait_for: agent`
  return once the worker has a verdict on the guest's network, whatever it is, and ssh waits up to 30 seconds
  for the address.
- [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md) adds `disk/grow`, which
  grows the guest's system volume to fill a grown disk.
- Point 7 is amended by [ADR-0090](0090-linux-machines-from-arm-disk-images.md): the per-boot script,
  also on the seed as `osmates-install`, runs the agent under systemd or OpenRC and repairs the account's
  shell, password lock and doas rule first.
- Point 2 is amended by
  [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md): the agent
  also listens inside the guest, on a socket or pipe only it can make, for `osmates-agent host`, and queues
  programs' requests for the host's `host/next`.
- Point 2 is amended by [ADR-0187](0187-linux-on-the-engine.md): a Linux machine on OSMates' own engine answers on
  the same port, through the engine's virtio socket device, so the agent keeps one transport on both engines.
- Points 2 and 4 are amended by [ADR-0250](0250-agent-keeps-its-vsock-port.md): after it listens, the agent checks
  that the kernel still has the port as its listener's and listens again when macOS took it, and on Apple
  Virtualization a connection the guest has not answered within 5 seconds fails and is tried again.
