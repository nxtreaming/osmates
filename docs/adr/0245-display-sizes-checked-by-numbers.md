---
status: accepted
date: 2026-12-08
---

# ADR-0245: The release soak checks each display's size by numbers, at scale 1 and 2, on three kinds of machine

- Builds on [ADR-0118](0118-windows-overnight-soak-before-release.md), whose points 1, 2, 3 and 16 take the displays
  phase, and on [ADR-0044](0044-display-follows-the-window.md) for what a display's size and scale are.
- Rewrites point 10 of [ADR-0048](0048-the-machine-window.md) for the size a machine window opens at.

## Context

- A machine's display has guest pixels and a scale: its pixels per point of the window (ADR-0044 point 1). The window's
  content in points times that scale is the size the guest should draw at, and on a Retina screen at scale 2 that is
  one guest pixel per screen pixel. A guest that draws fewer pixels is scaled up by the window and looks soft.
- In November 2026 one release of another virtual machine app for the Mac made Retina guests blurry on Windows and
  Linux. Seven people reported it within a day, and the fix shipped about 37 hours later. A display gone soft after a
  resize, and a guest's scale reset at each display change, are reported against other apps as well.
- Several places say what size a display has: the worker's window (its content in points and its screen's backing
  scale), the display the worker shows, `vm info`'s display and configuration, the guest's own mode (Windows' video
  controller, X11's screen), and on Linux the first mode the display's connector lists, which its EDID prefers when the
  display has one. Windows' viogpudo reads the EDID at its start and not after a live change (ADR-0044).
- The worker logged each resize's steps (ADR-0044 point 8), not the window's size.
- A machine window opened at its saved frame, which AppKit saved at every change of the window, also when the window
  followed a size the guest showed by itself (ADR-0044 point 9). The first run of this check, on a clone of a Debian
  Xfce desktop on the engine, found it: the guest's console showed 1280 x 800, and at scale 2 1600 x 900, while it shut
  down, and after the next start the window kept 1280 x 800 or 800 x 450 points while the guest drew 1792 x 1008 or
  3584 x 2016 pixels. A `vm resize` of a stopped machine leaves the saved frame off the display the same way, as it
  changes the display and not the frame.
- The release soak ran Windows on the engine alone, and the tests compare no images (decision of 2026-12-06).
- The soak checks the Release build, which reads none of a Debug build's test hooks
  ([ADR-0170](0170-host-memory-heat-and-displays.md) point 7), so it can't feign a change of the Mac's displays. Since
  2026-12-07 it runs before releases of the default channel only, 1.0.0 first, and betas aren't soaked (ADR-0118
  point 17).

## Decision

1. **The window's line.** A machine's window logs what it shows of its display, in the worker's log, each time that
   changes: `Machine window: 1132 x 748 points on a screen at scale 2, showing 2264 x 1496 pixels at scale 2`
   (`DisplayWindowReading`).
2. **The displays phase.** The release soak has a phase `displays`, one cycle, after the second cold boots and before
   the end checks. It checks three machines one at a time, each with its window on the Mac's screen: the soak's Windows
   clone, a Debian 13 Xfce desktop (`debian-13-desktop`) made from the catalog on the OSMates engine, and the same on
   Apple Virtualization. Each desktop is deleted after its check. The Windows clone goes back to its display and starts
   again without its window for the end checks. A cut cycle deletes the desktops it left before it runs again.
3. **The steps.** On each machine, at scale 1 and then at scale 2:
   - `vm resize` to a size off the standard list: 70% of the Mac's smallest screen in points at scale 1 and 60% at
     scale 2, times the scale, inside the engine's rule for the system (`DisplaySizeCheck.size`), so that the window
     changes too. When that lands on a standard resolution, such as 1440 x 900 or 2880 x 1800, the next narrower width
     is taken.
   - A display change: the machine is stopped and started again with its window, which opens at its saved frame and
     takes the display back. Windows signs in again, and its agent sets the mode.

   After each step the soak waits until the window's last line shows the asked size and nothing changed for 2 seconds,
   60 seconds at most, and then reads every source.
4. **The comparison.** `DisplaySizeCheck.judge` takes the window's content times the step's scale as the expected size.
   The asked size and each source must be within half a point of it, since window sizes are whole points of the
   backing store: the worker's display, `vm info`'s display and configuration, the guest's mode, and on Linux the
   connector's first mode. The window must show the display at the step's scale. Each mismatch is a `displaySize`
   finding that names the source, its size, the window and the size the window makes, and calls a size of the standard
   list a standard resolution. Only numbers are compared.
5. **The record.** Each pair goes into the report and the record that `scripts/release/release-soak.sh record`
   commits: the machine, the step, the scale, the source, the asked size, the window, the expected and the actual size,
   and whether they match.
6. **The fault.** A Debug worker takes `TestWindowScale` from `com.osmates.OSMates.Worker`'s defaults, a dictionary of
   machine identifiers to 1 or 2: that machine's window gives its display that many pixels a point, whatever the
   display's scale, from the next size it takes. With 1, a scale 2 display gets a window twice its size in points,
   which is the soft guest a release must not ship, and the check fails. Release builds don't read it.
7. **On its own.** `IntegrationTests.DisplaySizes` runs the same check without the night. It clones each stopped
   library machine that `OSMATES_DISPLAY_SIZES_MACHINES` names, one at a time, and deletes each clone after;
   `OSMATES_DISPLAY_SIZES_WINDOW_SCALE` sets each clone's `TestWindowScale`.
8. **A window opens at its display's size.** A machine window with a saved frame opens at that place with its
   display's size in points, scaled down only as far as its screen needs, as when it follows a size the guest shows; a
   new window still takes at most 80% of an engine machine's screen (ADR-0044). The display's size is the one the
   machine keeps (ADR-0044 point 10): a person's resize, an agent's, a `vm resize` or a size the signed-in user chose in
   the guest, never one ADR-0044 leaves unrecorded, such as a console's while the guest shuts down. Display windows
   after the first keep ADR-0226's rule: they remember the frame the person gives them and ask for its size.

## Consequences

- A release whose window and guest disagree about the display's size, or whose guest rounds to a standard resolution,
  fails its soak, and so can't be tagged.
- The soak takes longer by the two desktops: up to 15 minutes each to make with the image cached, and their checks. It
  needs the network to install Xfce.
- Each machine's window shows on the Mac's screen during the phase, without taking the focus.
- A change of the Mac's own displays, one plugged in or a lid closed, isn't part of it: a Release build can't feign
  one, and ADR-0170 keeps it a hand check. The display change here is the guest's display going and coming back.
- The guest's scale, Windows' DPI or the desktop's, isn't judged: X11 keeps its one scale (ADR-0136), and Windows takes
  a new scale at a sign-in (ADR-0044 point 7).
- Betas aren't soaked, so the phase first gates 1.0.0. Until then `IntegrationTests.DisplaySizes` runs it, and a Debug
  build with `TestWindowScale` shows it fails.

## Alternatives

- Comparing screenshots with the window: images, which the tests no longer compare.
- Windows' EDID in the guest: viogpudo doesn't read it again after a live change.
- Feigning a change of the Mac's displays with `TestScreenSize` in the soak: a Debug hook, and the soak checks the
  Release build.
- Changing the Mac's screen mode with Quartz Display Services during the phase: a real change, but it changes the
  person's screen for the session, and a window its smaller screen no longer holds scales the guest down by ADR-0170's
  rule, which this comparison would call a failure.
- A Debug build for the whole soak: not what ships (ADR-0118).
- Desktops kept on the release Mac and cloned: they age with their images, and the catalog makes the desktop people
  get.
