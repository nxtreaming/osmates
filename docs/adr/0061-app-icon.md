# ADR-0061: One Icon Composer icon for the app and the worker; a machine's Dock icon is it with a name tag

- Status: accepted. Point 3 is amended on 2026-11-08 by [ADR-0009](0009-per-vm-dock-identity.md) (roadmap UI-17): a
  running machine's Dock tile is its screen with this icon over its corner, and otherwise this icon; no name tag.
- Date: 2026-10-18
- Evidence: renders of `Icon/OSMates.icon` in all six appearances and at 16 to 1024 px with Icon Composer's `ictool`

## Context

The first icon was two overlapping windows and an orange pointer on the default blue gradient. Its title bar was a
16 point slit that vanished below 64 px, the pointer turned grey in the tinted and clear appearances, and the worker
had no icon at all, so Finder, Activity Monitor and permission prompts showed the generic app icon for it. Each
running machine drew its own Dock icon by hand: initials on a coloured rounded square, a shape that matched no other
icon on the Mac and ignored light and dark (ADR-0009).

## Decision

1. **Icon.** `Icon/OSMates.icon` is an Icon Composer document: three machine windows stacked up and to the right
   with the pointer on the front one, on blue `#1E6CF2`. Flat SVG layers in four groups; the glass, rims and
   shadows come from the system renderer, nothing is baked into the layers. Every layer has a `dark` fill and a
   `tinted` fill, so the windows stay white and the pointer stays dark in every appearance.
2. **One file, two targets.** `Icon/` is a synchronized folder in the `OSMates` and `OSMatesWorker` targets, and both
   set `ASSETCATALOG_COMPILER_APPICON_NAME = OSMates`.
3. **A machine in the Dock.** The worker keeps one Dock tile per machine (ADR-0009). While the machine runs and its
   display has a frame, the tile is its screen with the worker's own compiled icon (`NSWorkspace.icon(forFile:)`) at a
   third of the tile over its lower trailing corner, drawn again when the appearance changes; otherwise the tile is
   this icon as the system draws it, in every icon style.
4. **Artwork outside the app** (the website, the social card, the flat logo) is rendered from the same document with
   `ictool`; the wordmark is set in an OFL typeface, not SF Pro, whose license covers interface mock-ups only.

## Consequences

The app, every worker and the stopped-machine view show the same mark. Two running machines are told apart by their
screens in the Dock and by their window titles. The `.osmate` document icon comes with the package
type in ST-02.
