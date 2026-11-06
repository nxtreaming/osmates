# ADR-0009: A VM's identity in the Dock is its icon and its window, not a generated app

- Status: accepted. Amended by [ADR-0061](0061-app-icon.md): the per-VM icon is the app icon with a name tag.
  Amended by [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md) (2026-11-06, roadmap UI-17): the tile is drawn from system parts, the app icon with the
  machine's initials as SF Symbol letter tiles in a system color the machine's ID picks, still set through
  `NSApp.applicationIconImage` and redrawn when the appearance changes; the capsule, stroke and calibrated hue go.
- Date: 2026-10-06
- Evidence: [spike S2](../spikes/2026-10-06-s2-multi-instance-worker.md)

## Context

Each VM runs in its own instance of `OSMatesWorker.app` (ADR-0005), so each has its own Dock tile. A running
instance can change its icon (`NSApp.applicationIconImage`, `NSDockTile`) but not its name: the Dock shows the
bundle's name for every instance. Writing a separate app bundle per VM at run time and re-signing it would make
the Dock show the VM's name.

## Decision

- Each worker sets a per-VM Dock icon and badge through public AppKit API, titles its windows with the VM's name,
  and sets `VZVirtualMachineConfiguration.label` so system services show the VM's name.
- OSMates does not generate, copy or sign app bundles at run time to change the Dock name (ADR-0002).
- The worker's display name is "OSMates" (`INFOPLIST_KEY_CFBundleDisplayName`), so the Dock and the app switcher
  read as the product.

## Consequences

Dock tooltips and the app switcher show the same name for every VM; users tell VMs apart by icon and window
title. Nothing in the bundle changes after notarization, so code-signing validation and Gatekeeper behave
normally.
