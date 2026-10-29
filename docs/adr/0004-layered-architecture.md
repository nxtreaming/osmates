# ADR-0004: Layered architecture with ports and adapters

- Status: accepted. The adapter rule is refined by [ADR-0011](0011-display-capture-and-input.md): an adapter
  covers one technology area.
  The table is amended by [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): the domain
  imports Apple's pure frameworks Compression ([ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md)) and
  CryptoKit besides Foundation; and by [ADR-0101](0101-an-agents-session-is-recorded-beside-the-audit-trail.md):
  `OSMatesVideo` is the adapter for AVFoundation's HEVC writer and the frameworks it takes (CoreMedia, CoreVideo,
  VideoToolbox), one technology area, which the worker hands both engines.
- Date: 2026-10-06
- Evidence: a survey of the architecture of open-source macOS apps (2026-10-06)

## Context

OSMates runs code in four processes (app, daemon, worker, CLI). It talks to system frameworks that change
every year (Virtualization, vmnet, XPC, ServiceManagement), and a second virtualization engine is planned
(Hypervisor.framework, for Windows). The business rules must stay testable without a VM, survive a change of
engine, and live in one place rather than once per process.

Clean Architecture (Martin), Hexagonal / Ports and Adapters (Cockburn) and Onion (Palermo) agree on five rules:

- a technology-free core;
- source dependencies point inward;
- the core owns the interfaces that the outside implements;
- plain data crosses boundaries;
- everything is wired at each application's entry point (the composition root; Seemann).

## Decision

The shared code is one local Swift package, `Packages/OSMatesKit`, with these modules:

| Layer | Module | May import |
|---|---|---|
| Domain | `OSMatesDomain` | Foundation |
| Application | `OSMatesApplication`: use cases and the ports they own | Domain |
| Published language | `OSMatesContracts`: messages between processes | Application, Domain |
| Adapters | `OSMatesXPC`, `OSMatesVmnet`, `OSMatesVirtualization`, `OSMatesPlatform`, `OSMatesVideo` | Application, Domain, Contracts (XPC only), one Apple technology each |
| Test support | `OSMatesTesting`: a fake for every port | Application, Domain |

The four Xcode targets are composition roots. They wire adapters into use cases and own the process's
lifetime.

Rules:

1. Domain and Application never import Virtualization, vmnet, XPC, AppKit, SwiftUI or ServiceManagement.
2. An adapter never imports another adapter. Where two have to meet, the composition root connects them; for
   example the worker passes a vmnet network to the Virtualization engine through a closure.
3. A port exists only if at least two implementations exist, and a fake used by tests counts as one (Seemann,
   "Reused Abstractions"). A system API used in one place stays behind a plain type in its adapter.
4. Public APIs across module boundaries use untyped `throws` (SE-0413), and their errors are enumerations.
5. Package modules use default (nonisolated) actor isolation. The app, the worker and the CLI default to
   `MainActor` (SE-0466).

## Consequences

Use cases are unit-tested with fakes in milliseconds, and the behaviour that needs real VMs is covered by
integration tests. Adding the Hypervisor.framework engine means adding one adapter module and one line in the
worker's composition root; use cases and messages do not change. The cost is a few small protocols and the
discipline not to add more of them than rule 3 allows.
