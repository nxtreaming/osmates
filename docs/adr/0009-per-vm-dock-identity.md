# ADR-0009: A VM's identity in the Dock is its icon and its window, not a generated app

- Status: accepted. Amended by [ADR-0061](0061-app-icon.md): the per-VM icon is the app icon with a name tag.
  Amended by [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md) (2026-11-06, roadmap UI-17): the tile is drawn from system parts, the app icon with the
  machine's initials as SF Symbol letter tiles in a system color the machine's ID picks, still set through
  `NSApp.applicationIconImage` and redrawn when the appearance changes; the capsule, stroke and calibrated hue go.
  Amended on 2026-11-08 (roadmap UI-17, the owner's decision): a running machine's tile is its screen with the app's
  icon over its corner, as the Dock shows a minimized window, and otherwise the app's icon, through
  `NSDockTile.contentView`; the initials, their colors and the clipboard copy's percentage on the tile go. One
  behavior, no setting.
- Date: 2026-10-06
- Evidence: [spike S2](../spikes/2026-10-06-s2-multi-instance-worker.md); `DockTileModelTests`, `DockTileViewTests`,
  `VirtualMachineRunnerTests.theCountedFrameIsTheMachinesWhileItRuns`,
  `theDockTileTakesNoScreenWhileASnapshotHoldsTheGuest` and `theDockTileTakesNoScreenWhilePaused`,
  `DisplayStreamTests.theCountedFrameIsTheStreamsWhileItRuns` and `aCancelledThumbnailLeavesTheNextReadToTry`, the
  tiles `MachineWindowScreenshots.dockTilesOfThreeMachines` draws in light and dark; probes on 2026-11-08 of Debian
  with Xfce and macOS on Virtualization.framework and Windows on the engine, each started without its window: no
  window on screen, no Screen Recording request, no look while paused, the app's icon after the stop, and the tile's
  share of the worker's CPU below 1% of one core on a still screen; timed against `vm wait`, the tile's change came at
  most 660 ms after the screen's on Debian and 1,063 ms on Windows

## Context

Each VM runs in its own instance of `OSMatesWorker.app` (ADR-0005), so each has its own Dock tile. A running
instance can change its icon (`NSApp.applicationIconImage`, `NSDockTile`) but not its name: the Dock shows the
bundle's name for every instance. Writing a separate app bundle per VM at run time and re-signing it would make
the Dock show the VM's name.

The initials tile of 2026-11-06 told two machines apart only by letters and a color. A minimized window in the Dock
shows its picture with its app's icon over the corner, which says both what it is and which one.

## Decision

- Each worker shows its machine in its Dock tile through public AppKit API: while the machine runs and its display
  has a frame, the tile is that screen, fitted in the app icon grid (100 of 1,024 points on each side), with the app's
  icon at a third of the tile over its lower trailing corner, as the Dock shows a minimized window; otherwise it is the
  app's icon. The tile adds no text. The worker titles its windows with the VM's name, and sets
  `VZVirtualMachineConfiguration.label` so system services show the VM's name.
- The tile is `NSDockTile.contentView`, drawn again with `display()` when the screen or the appearance changes.
  `NSApp.applicationIconImage` stays the app's icon, so the app switcher, alerts and the About window show OSMates'
  icon, as they do for any app. Without a content view the system draws the app's icon itself, in every icon style.
- The screen is the thumbnail of [ADR-0047](0047-library-window-and-machine-creator.md) point 7, taken in the worker's
  own process at 256 pixels, the Dock's largest tile on a Retina screen: no window beyond the machine's own and no
  permission. `DockTileModel` looks once a second while the machine runs and nothing holds it: not while it is paused,
  a snapshot holds it, it saves its memory or it stops. The runner answers a look with nothing from the moment it holds
  the guest, a second before a snapshot's report says so (`VirtualMachineRunner.tileScreenshot`); a look the tile
  cancels at a hold asks for no picture after it, and its cancelled capture does not count as macOS not drawing the
  window. A look takes the screen only when the display's counted frame moved (`RunningMachine.countedFrame`): the
  engine counts its framebuffer's changes; Virtualization.framework counts frames only while a stream or captures run
  for a request ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md)), and otherwise each look is one capture of
  the window at that size, which changes the tile only when its pixels did. A held machine keeps its last screen; a
  starting, stopped, failed or suspended machine, and one without a display, shows the app's icon. A look that fails
  keeps the last screen.
- OSMates does not generate, copy or sign app bundles at run time to change the Dock name (ADR-0002).
- The worker's display name is "OSMates" (`INFOPLIST_KEY_CFBundleDisplayName`), so the Dock and the app switcher
  read as the product.

## Consequences

Dock tooltips and the app switcher show the same name and icon for every VM; people tell VMs apart by the screens in
the Dock and by window titles. The Dock shows what the machine's window shows, as it does for any minimized window, so
nothing leaves the Mac that did not before. A running machine on Virtualization.framework costs one capture of its
window at 256 pixels a second while nothing else asks for its display, and a read of the stream's count while
something does; one on the engine a read of its frame count a second and a scale only after a change. Measured with
`sample` over 30 quiet seconds on a Debug build: Debian with Xfce, 0.26% of one core for the tile with nothing else
asking (the whole worker 0.6%) and 0.15% while the stream ran for an input, which was 1.1% before the look read the
stream's count; macOS, 0.19% and 0.04%; Windows at 2,880 by 1,800 on the engine, 0.2% to 0.8% on a still screen, and
2.3% while it installed updates and its screen changed every second, most of it the scale of the framebuffer. Nothing
in the bundle changes after notarization, so code-signing validation and Gatekeeper behave normally.

Considered and rejected:

- `NSApp.applicationIconImage` for the screen: the app switcher, every alert's icon and the About window would show
  the guest's screen too.
- Keeping Virtualization.framework's display stream running to count frames for the tile: a stream or captures five
  times a second for every machine, which ADR-0047 point 7 declined for thumbnails.
- Handing the tile a `CGImage` in place of the thumbnail's PNG: the PNG's encoding is about 40% of a look on
  Virtualization.framework and 20% on the engine, of a tile that costs under 1% of one core on a still screen; on a
  screen that changes every second the engine's scale of its framebuffer costs most.
- A badge on the tile, for the clipboard's copy or anything else: the window's toolbar shows the copy's progress
  ([ADR-0045](0045-clipboard.md) point 5).
