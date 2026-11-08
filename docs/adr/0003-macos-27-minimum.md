---
status: accepted
date: 2026-10-06
---

# ADR-0003: Require macOS 27 on Apple silicon

## Context

macOS 27 adds the public APIs that most of the product depends on:

- DiskImageKit (copy-on-write disk layers);
- AccessoryAccess USB passthrough;
- `VZMacGuestProvisioningOptions` (unattended macOS guest setup);
- EFI Secure Boot databases and `VZCustomVirtioDevice`;
- vmnet port forwarding from the host's loopback interface.

Every Mac that runs macOS 26 also runs macOS 27, so the requirement excludes users who have not upgraded but
no hardware. Supporting macOS 26 as well would double the code paths for snapshots, USB and provisioning,
and the test matrix with them.

## Decision

The deployment target of every target and module is macOS 27.0 (`Configs/Shared.xcconfig` and
`Package.swift`). Only Apple silicon is supported.

## Consequences

Code may use macOS 27 APIs without availability checks. If beta feedback shows that too many users are
still on macOS 26, a reduced build is considered in a new ADR rather than by adding `#available` branches
throughout the code.
