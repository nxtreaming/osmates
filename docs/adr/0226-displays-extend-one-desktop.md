---
status: accepted
date: 2026-12-05
---

# ADR-0226: A Linux machine's displays extend one desktop across their windows and the Mac's screens, with the pointer on each through the layout its agent reports

## Context

- The engine's GPUs have up to 4 scanouts, each with a window of its own
  ([ADR-0188](0188-several-displays-on-the-engine.md), [ADR-0193](0193-accelerated-gpu-on-the-engine.md)). Windows
  after the first took no input: their view passed nothing, input named no display, the tablet spanned display 0's
  size, and the keyboard was the machine window's alone.
- The one absolute tablet means the area the guest maps it to. X.Org, mutter, KWin and Hyprland spread an unmapped
  absolute pointer over the bounding box of every output (X.Org `dix/getevents.c`, mutter `meta-seat-impl.c`,
  Hyprland `PointerManager.cpp`). Where each output sits is the desktop's choice: Linux's `virtio_gpu` reads no
  position from `GET_DISPLAY_INFO`. So display 0's pointer already landed wrong on an extended desktop.
- Linux's `virtio_gpu` makes a connector per scanout, connected while `pmodes[i].enabled` is set, re-reads display
  information on `VIRTIO_GPU_EVENT_DISPLAY`, and has a cursor plane per output whose updates name their scanout. QEMU
  keeps a cursor per scanout. The device kept one cursor that moved between scanouts, so a guest that set one output's
  cursor plane and then turned another's off hid the only cursor.
- Virtualization.framework: a virtio GPU has one scanout, a view shows only the first device, a Mac GPU has one
  display, and `validate()` refuses a second. Linux with 3D runs on OSMates' own `VZCustomVirtioDevice` GPU
  ([ADR-0157](0157-accelerated-linux-graphics.md)), whose input is the agent's uinput tablet
  ([ADR-0175](0175-accelerated-linux-input-through-the-agent.md)) and whose scanout count is OSMates' choice.
- AppKit: full screen is per window, each in a Space of its own on its own screen while "Displays have separate
  Spaces" is on (`NSScreen.screensHaveSeparateSpaces`); a window goes full screen on the screen that holds it, through
  `toggleFullScreen(_:)`. The Human Interface Guidelines ask apps to let people choose full screen and to avoid a menu
  of window modes. `NSTrackingArea` delivers moves and cursor updates in the active app's windows that aren't key with
  `activeInActiveApp`.

## Decision

1. **Which machines.** Linux on the OSMates engine, 2D and 3D, and Linux with 3D on Apple Virtualization (macOS 27)
   have up to 4 displays that extend one desktop. A macOS machine has one: Apple Virtualization allows one. Linux on
   Apple Virtualization without 3D, or on macOS 26, has one: the framework's GPU has one scanout. Windows and FreeBSD
   keep one: their display drivers draw one. `displayCountAvailability(on:)` of a machine says which and why from its
   engine, its system, its 3D acceleration and this Mac's `HostMacOS`; osmatesd puts the reason in `MachineInfo`, and
   Machine Settings (Displays 1 with the reason as its footer), `vm info`, `vm_info`, the refusal of `vm set
   --displays` and the guide take its words. A Linux display on Apple Virtualization keeps its count with 3D off or on
   macOS 26, for when its run has 3D; `vm set --displays` refuses more than 1 there. On the engine Windows still takes
   a count for a clone that tries another driver (ADR-0188).
2. **Ports.** Where the guest draws every scanout, the GPU has 4 scanouts for the run, on the engine's 2D and
   accelerated GPUs and on Apple Virtualization's accelerated one. A port is connected while its `pmodes[i].enabled`
   is set; a change raises `VIRTIO_GPU_EVENT_DISPLAY` once for the burst, none while an earlier one waits to be
   cleared. Port 0 is always connected and keeps the ramfb and the machine's recorded size. In window mode ports 0 to
   `displayCount - 1` are connected, and a new count applies at once to a running machine
   (`RunningMachine.setConnectedDisplays`, `MachineSettingChange.timing(for:on:)`, which on Apple Virtualization needs
   macOS 27). A port without a monitor shows nothing: screenshots, display states, waits and resizes of it are refused
   with the displays the machine shows (`DisplayError.notConnected`). `pmodes` carry the place the host wants, which
   no guest reads yet. The 2D GPU's pixels may take 64 MiB a port and 64 MiB more, 320 MiB. Its saved state keeps each
   port's connection, place, size and cursor; a restore refuses another port count, and the run's own connections
   apply once the guest runs again.
3. **Identity.** Each port's EDID has serial number `port + 1` and a display product serial descriptor of the same
   number in place of a dummy descriptor.
4. **A cursor per port.** Each port keeps its cursor's shape, position and hot spot; resource 0 hides that port's
   alone, and a move changes that port's alone.
5. **The guest's layout.** The agent answers `display/layout`, `display/watch` (`after`, `waitMs` up to 10 seconds) and
   `display/arrange`. A layout lists each output matched to a port, by the EDID serial the agent reads from
   `/sys/class/drm` and the connector name, with its rectangle in the space the desktop spreads the pointer over
   (`logical` on Wayland, `pixels` on X11), its scale, its transform and whether it is primary. It also lists the
   rectangles of up to 8 outputs on no port, which that space takes in too. All rectangles are moved so that their top
   left is the origin. X.Org is read through RandR and GNOME through `org.gnome.Mutter.DisplayConfig`, in
   `session display` as the desktop's user, each waiting for its own change notices; Plasma through `kscreen-doctor`,
   read again each second while a watch waits; Hyprland through `hyprctl` and its event socket. A greeter or a desktop
   still starting is -32008, a Wayland session among them until its compositor puts its socket in the session, as
   right after a sign-in; another desktop, and Windows and macOS guests, answer -32007 with the four it reads. The
   runner's `DisplayLayoutWatch` keeps one watch per agent connection, checks each report against the connected ports,
   keeps the last good one, falls back to the engine's guess at a greeter, gives a new connection's first answer to the
   machine, and stops at -32007 with its words, which `vm info` shows.
6. **Who arranges.** In window mode, the guest: the host only reads, except that a display it connected in this run
   whose first rectangle overlaps another is placed once to the right of the rightmost, top-aligned
   (`FirstSightPlacement`). X.Org's one screen holds every output and Linux's `virtio_gpu` allows it 8192 pixels each
   way, so in pixels a display that would end past that starts a row below, from the left: four Retina displays of
   2560 make a row of three and one below. In full screen on all displays, the Mac: the host pushes its arrangement
   on entry and at each change, pushes again once when a report differs, and again when the displays' sizes move the
   places it asks for (point 10). Input always maps by the report.
7. **The pointer.** A point names its display (`DisplayPoint.display`, 0 to 3, absent for 0). `DesktopLayout` maps it
   onto the layout's bounding box, 0 to 32,767, for the engine's USB tablet and the agent's uinput tablet alike, and
   maps a desktop point back. Before a report, display 0 alone takes the pointer on the engine, through the device's
   guess: the rectangles of one shared resource, else the set-up ports side by side; displays 1 to 3 show the Mac's
   arrow, pass nothing, and say once a run "The pointer works on Display 1 until the guest agent runs.", or on a
   desktop the agent can't read that the pointer works on Display 1 only. Agents' points on them are refused until
   then. With a frame, a call's points are on the frame's display, the first point's, a drag's end aside. Apple
   Virtualization with 3D takes no input before the agent, as before. On X11, AT-SPI's root frames go to the display
   under each element's centre, which `vm elements` and `screen_elements` name.
8. **The windows.** Every display window takes the person's pointer: moves while the app is active, the first click
   when another of the machine's windows was key, and a drag that leaves its window continues in the sibling under
   it (`DisplayHitTest`), or clamps to its own edge. The keyboard follows whichever of the machine's windows is key,
   with one router and one release chord; capture ends when none is. The menu bar and the Dock hide while captured in
   any of them in full screen. The agent's pointer shows over the display the action names.
9. **Size and scale.** Each display window after the machine's asks for its own size as the machine window does
   (`DisplayWindowSizing` and `ScreenChangeFollower` through the worker's `DisplayWindowSizer`): at the end of a live
   resize, and once a zoom, a full-screen change or a move to a screen of another scale settles. Its scale is its
   screen's backing scale with Retina on and 1 with it off, and the machine's where the agent's layout is in pixels, as
   X11 has one scale for the desktop. Display 1 keeps the machine's scale, which Machine Settings' Retina sets and the
   machine records. `RunningMachine.resizeDisplay(_:to:)` reaches the display's scanout while its port has a monitor,
   also one plugged in after the start; the runner keeps a `DisplayResizing` for each connected display, and only
   display 0's size is the machine's. `display/set` takes a `display`, whose output takes the mode: on X11 through
   `xrandr`, on GNOME through `ApplyMonitorsConfig` with the temporary method, on KDE Plasma through `kscreen-doctor`,
   on Hyprland through `hyprctl`, with the display's scale but on X11. The outputs right of its left edge in its row
   move together until the nearest touches its new right edge, and likewise down its column, so that a row or a column
   of displays keeps touching: Plasma takes a connector's new preferred mode by itself before the agent reads, so the
   old size can't be read back. Plasma may also apply what it keeps for the connector's new EDID after the agent's
   change, which the agent then makes once more. On Hyprland every other monitor gets its place too, where it is or
   where the row moves it: Hyprland places a monitor without one (`auto`) again at each change, which put display 0 past
   display 2 when display 1 grew. A window remembers the frame the person gives it, not one it takes from a size the
   guest shows by itself, as the guest's console does while it starts or shuts down, and asks for that frame's size once
   when its display first shows. It remembers its screen by UUID (`CGDisplayCreateUUIDFromDisplayID` of
   `NSScreen.cgDirectDisplayID`) beside its frame, opens there when the screen is there, and goes back to it when the
   screen returns, unless the person moved it since; a move AppKit makes while the screens differ from those of the last
   settled change is not the person's. A screen removed in window mode moves windows and asks the guest for nothing.
10. **Full Screen on All Displays.** View > Enter Full Screen on All Displays follows Enter Full Screen and reads Exit
    Full Screen on All Displays while it lasts. It has no key equivalent: ⌃⌘F, the green button and Enter Full Screen
    stay per window. Customize Toolbar offers an All Displays item, not in the default set, on a machine that shows more
    than one display. Both are dimmed, with the reason as their help, for a machine of one display (point 1's words) or
    a Mac of one screen. With "Displays have separate Spaces" off (`NSScreen.screensHaveSeparateSpaces`), choosing it
    shows an alert that the setting takes effect after a log out, with Open Desktop & Dock Settings. `HostScreens` gives
    each screen's UUID, frame, visible frame, camera housing inset and backing scale, the menu bar screen first
    (`SystemHostScreens` from `NSScreen`), and whether screens have separate Spaces. `ScreenOrder` puts Display 1 on the
    menu bar screen and the others left to right, then top to bottom, up to 4; the screens past them stay the Mac's.
    `AllDisplaysFullScreen` connects a port for each screen through the runner, which keeps that set while `vm set
    --displays` waits for the mode's end. It opens again the window of a display the person closed, places each window
    inside its screen's visible frame and calls `toggleFullScreen(_:)`, one window at a time, as AppKit runs one
    transition at a time; a window already in full screen on another screen leaves it first, and a display the guest has
    yet to set up enters when its window opens. Each window asks for its size in full screen at its screen's scale
    (point 9). Once those requests settled, the guest takes the Mac's arrangement through `display/arrange` with Display
    1 primary: `MacArrangement` puts each display at its screen's place below the camera housing, y down, the layout's
    top left at the origin, in points on Wayland and in points times the machine's scale on X11, so that every edge
    still meets. A display smaller than its screen, as a 5K screen's at 2 is past Linux's 4088 pixels, starts where the
    display of the screen it touches on the left or above ends, at the sizes the desktop reports. A report that differs
    gets the arrangement once more, and displays that took other sizes since, as a window that left full screen by
    itself, get the places those sizes make in the same way. A desktop that refuses it, as X11 does past its 8192
    pixels, gets its displays in rows from display 0 at the origin, a row below where X11's screen would end, so that
    none covers another. While the mode lasts, a settled change of the screens connects the lowest free port for a
    screen plugged in, takes the window of a screen unplugged out of full screen and then disconnects its port, and
    pushes the arrangement again; the menu bar moving to another screen takes every window out and back in, in the new
    order. A window that leaves full screen by itself leaves alone. The last one out, or the command, ends the mode: the
    ports go back to the window-mode count, the guest arranges its displays again from the layout it has, and each
    window gets back the frame the mode moved it from unless the person moved it since. The next start opens in windows.
11. **The cursor.** The Mac pointer wears the guest's cursor: `GuestCursorShapes` keeps the latest shape set on any
    port while one shows, and none while none does. The 2D GPU makes the shape's image at `UPDATE_CURSOR`, with a
    format's padding byte as the alpha, since Linux fills a B8G8R8X8 cursor buffer with ARGB, as QEMU reads it; the
    accelerated GPU reads the cursor's resource once per `UPDATE_CURSOR` through `GPURenderer.read`, at its size and at
    most 64 x 64, and moves read nothing. Each display's view sets `NSCursor(image:hotSpot:)` from its
    `.cursorUpdate` tracking area in the active app, at the shape's pixels over the view's guest pixels a point, so the
    pointer is the size of the guest's cursor in the picture. The window leaves the cursor out of the frames it
    presents while the Mac pointer wears it over the picture (`VirtioGPU.image(of:cursor:)`, and the `cursor` flag of
    `ScanoutSource.present`, which leaves `draw_cursor` out); it draws it in while Capture Pointer holds the pointer,
    while an agent drives and the arrow shows, where the guest takes no pointer through the display, and while the
    Mac's pointer is elsewhere. Without a shape, as when the guest draws its own cursor, the Mac's pointer hides over
    the picture. Screenshots, waits, frame counts, remote views and videos keep the cursor drawn in.
12. **Apple Virtualization.** The accelerated GPU writes `num_scanouts` 4 into its fixed configuration space and
    builds `VirglGPU` with the 4 ports, each with its serial in its EDID, the machine's count connected. A connection
    or a port's new size goes to the renderer first, then raises `VIRTIO_GPU_EVENT_DISPLAY` through the configuration
    update its resizes use, once until the driver reads the display information. Displays 2 to 4 are
    `DisplayWindowSource`s of a `ScanoutView` over `VirglScanout` N above an `AcceleratedInputView` of index N, which
    takes the focus, the person's pointer and the cursor rules of points 8 and 11 as the engine's views do. Screenshots,
    waits and display states of a connected display read a stream of its own scanout at the size the guest set it up
    at; resizes reach its port, and `vm set --displays` connects ports at once while the machine runs. The agent's
    uinput tablet takes each display's points through `TabletMap`, which the engine's USB tablet shares, on the agent's
    layout or the device's guess. No display takes the pointer before the agent opened its tablet (ADR-0175), and
    displays 2 to 4 take it once the agent also reported the layout; until the tablet opens they say once a run "The
    pointer works once the guest agent runs.", since Display 1 takes none either. Videos and remote views stay on
    display 0. A run without 3D, or on a Mac before macOS 27, has the framework's display, one of them.
13. **Surfaces.** `vm move`, `click`, `drag` and `scroll` and their `osmates agent` forms take `--display`, a drag
    `--to-display`; MCP `input_actions` takes `display` for the call and on each action, and `to_display` on a drag;
    `vm resize` and `vm_resize` a display; `vm info` and `vm_info` list each display's connection, size, scale, place,
    primary and the guest's cursor on it, and the layout's source. Remote views and session videos stay on display 0.
    No command for full screen.
14. **Tests.** Unit tests through `HostScreens`, a fake agent and the devices. A Debug worker takes `TestScreens`, a
    machine's fake screens as `x,y,WxH@scale` in points with the menu bar screen first, which decide the ports, the
    sizes, the scales and the layout while the windows go full screen on the real screens, and `TestSeparateSpaces`;
    its `TestCursorLog` writes each shape a view puts on the Mac's pointer. Guest checks run Xfce, GNOME, Plasma and
    Hyprland on the engine and two desktops on Apple Virtualization at 2 and 4 displays, and full screen on two real
    screens. Fuzz targets `display-layout` and `agent_display_layout`.

## Consequences

- A person types and points in every display of a Linux machine and drags windows between them; display 1's pointer
  lands right on an extended desktop.
- Before the agent, at a greeter the agent can't read, or on another desktop, only display 1 takes the pointer.
- A layout change made in the guest during full screen on all displays is pushed back once.
- A display shorter or narrower than its screen, under the toolbar in full screen or past Linux's 4088 pixels, still
  touches the displays beside it, so the guest's layout is the Mac's arrangement squeezed to the displays' sizes.
- An X11 desktop at Retina on three screens or more passes its 8192 pixels in the Mac's arrangement and gets its
  displays in rows instead.
- Xfce keeps one scale, so a display on a screen of another scale shows scaled. Display 1 keeps the machine's scale on
  a screen of another, as before this decision.
- A display window after the first with a frame of its own asks the guest for that size at each start, since the
  machine keeps no size but display 0's. A size the guest's settings or `vm resize` give such a display lasts for the
  run.
- GNOME and KDE Plasma take the machine's scale from the agent at each sign-in and each change of a display, with or
  without 3D acceleration, also when the sign-in comes before the compositor's socket (point 5); before this decision
  GNOME without it and Plasma kept scales of their own. Mutter before 50.2 offers a scale only where the display keeps
  at least 800 x 480 logical pixels of area at it (`MINIMUM_LOGICAL_AREA`; 600 x 600 from 50.2), so a window of 800 x
  450 points with Retina on stayed at 100% on Ubuntu 26.04 in December 2026.
- The guest's cursor moves with the Mac pointer at once; a guest that warps its cursor doesn't move the Mac pointer
  unless Capture Pointer holds it.
- The GPU's saved state, `DisplayPoint`, `ElementBox` and the agent's display methods change format, which nothing
  released reads.
- A Linux guest on either engine lists 4 connectors, of which the unconnected show as disconnected.
- A Linux guest on the engine has one output per display: its GPU is VGA, so `virtio_gpu` takes the firmware's
  framebuffer over as it starts ([ADR-0057](0057-device-ids.md)), and a click at a sign-in screen, before the agent
  reports, lands under the pointer on every display.
- Mirroring one display on two screens, syncing Spaces, a subset of screens in full screen, and remote views of
  displays after the first are not done.

## Alternatives

- **One window of all displays side by side:** rejected in ADR-0188; macOS gives each window its own screen, Space and
  full screen.
- **Full screen on several screens only, with one window in window mode:** loses the window per display that machines
  already have.
- **A mode picker for full screen:** the guidelines ask for the system's full screen and no menu of modes.
- **A tablet per display, bound to its output:** only Hyprland binds a plain absolute pointer to an output.
- **The suggested-offset properties in Linux's `virtio_gpu`:** mutter alone reads them, and distributions would need
  a new kernel.
- **The guest drawing its cursor, the Mac pointer hidden:** the pointer lags the person's hand by a round trip through
  the guest.
- **A second Virtualization.framework GPU for Linux without 3D:** the guest gets a monitor no view can show; choosing
  the view's display needs private interfaces ([ADR-0002](0002-public-apis-only.md)).
- **-32000 for a desktop the agent can't read:** a failed read is -32000 too, and the watch would end for the run on
  one; -32007 is the agent's word for what a system doesn't have, as `display/set` uses it.

## Amendments to earlier ADRs

- ADR-0188 points 1, 2, 3 and 5 and the consequence that a person types and points only in the machine's window.
- ADR-0044 point 5 (`display/set` takes a display) and point 8 (Display N windows size themselves).
- ADR-0048 points 5, 8 and 12 (capture across the machine's windows, the first click between them, presentation in
  any display window).
- ADR-0175 points 1 and 4 (the tablet maps through the layout, a view per display, the Mac pointer wears the guest's
  cursor) and ADR-0157 points 2, 3 and 5 (4 ports on Virtualization.framework, each display read from its scanout).
- ADR-0193 point 2's scanouts become ports.
- ADR-0085 point 8 (the agent's pointer on the named display), ADR-0113 (the window draws the cursor while held),
  ADR-0170 point 5 (Display N windows follow screen changes).
