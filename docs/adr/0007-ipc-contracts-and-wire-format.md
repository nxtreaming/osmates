# ADR-0007: IPC contracts and the XPC wire format

- Status: accepted. The Mach service and the peer requirement are amended by
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md): one service per program, each held to that program's
  signing identifier, and clients hold osmatesd to its own.
  Amended by [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): the envelope carries
  `build`, the sender's signature, instead of `DaemonContract.version`; a message of another build is answered with the
  bootstrap's `otherBuild` before its body is read, and the bootstrap's messages are plain XPC values that stay as they
  are from the first release on.
  Amended by [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): a request carries its
  sender's process identifier under `process` and, inside an agent's MCP request, the tool or method and the request's
  id under `tool`.
- Date: 2026-10-06

## Context

Processes exchange two kinds of data:

- ordinary values such as specifications, assignments, states and errors;
- XPC-native objects, such as the serialised vmnet network from `vmnet_network_copy_serialization`, and later
  file descriptors and endpoints.

The Codable API of `XPCSession` cannot carry an arbitrary `xpc_object_t`; `XPCDictionary` can carry both. A
worker started by one version of OSMates can still be running after an update installs the next.

## Decision

- **Messages.** `OSMatesContracts` defines them as a published language: `DaemonRequest` and `DaemonReply`
  enumerations whose payloads are Domain and Application value types, plus `DaemonContract.version` and the
  daemon's Mach service name.
- **Envelope.** `OSMatesXPC` sends every message as an `XPCDictionary` with three keys:
  - `version`: the contract version. A peer with another version is rejected.
  - `body`: a binary property list of the request or reply.
  - `attachment`: an optional XPC object.
- **Replies.** The daemon replies asynchronously with `XPCDictionary.reply(_:)` once the actor-based use case
  finishes.
- **Authentication.** Both ends require `XPCPeerRequirement.isFromSameTeam()`. The daemon accepts only
  processes signed by its own team, and clients connect only to a daemon signed by their team.
- **Errors.** `ServiceError` crosses the boundary as a value. Transport problems are `XPCTransportError`.

## Consequences

Adding an operation is a compile-checked change to two enumerations and one switch. XPC-native objects
travel without being copied or reinterpreted. Changing the meaning of an existing message means incrementing
`DaemonContract.version`.
