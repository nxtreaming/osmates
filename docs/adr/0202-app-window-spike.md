---
status: proposed
date: 2026-11-13
---

# ADR-0202: A Debug worker shows one Windows app in a Mac window of its own, cut from the display by the frames its agent sends, to decide on seamless app windows

## Context

- A Windows machine on the engine has one display per virtio GPU scanout. viogpudo has one child and one view, and
  each present sends one flush of the union of its dirty rectangles. Every guest window is in that one framebuffer,
  and the pointer is drawn into each image ([ADR-0030](0030-virtio-gpu.md), [ADR-0188](0188-several-displays-on-the-engine.md)).
- The worker's display view draws the newest frame once per display refresh while its window is visible, and the
  person's keys reach the guest only through the machine window's router ([ADR-0048](0048-the-machine-window.md),
  [ADR-0054](0054-keyboard-shortcuts-and-layouts.md)).
- A worker is one process per machine with one Dock tile; macOS has no public API to rename one running instance
  ([ADR-0009](0009-per-vm-dock-identity.md)).
- The resident session helper runs in the user's session, per-monitor DPI aware v2, and pumps messages
  ([ADR-0058](0058-windows-accessibility-tree.md)). The GetTopWindow chain gives the z-order; DWM's extended frame
  bounds give a window's frame without its resize borders, in physical pixels. Out-of-context WinEvent hooks call back
  on a thread with a message loop when windows move, show, hide, cloak, rename, change z-order or take the foreground.
- Showing each guest app in a Mac window of its own (seamless app windows) is a large piece of work. Before it is
  planned, a spike has to show that one app can live in its own Mac window: typed and clicked, timed from input to
  frame, also while the window moves and after a minimise, without black frames, and how that compares with the other
  way to show an app.
- AppKit's mouse-down hit testing skips a window's transparent pixels (`NSWindow.windowNumber(at:belowWindowWithWindowNumber:)`).
  Windows 11 draws Mica from the desktop's wallpaper unless transparency effects are off.

## Decision

1. **A spike in the product, behind a Debug switch.** The code merges, and only a Debug worker runs it: the
   `SpikeAppWindow` default of `com.osmates.OSMates.Worker`, a dictionary by machine id whose value is
   `<sequence> <command> <arguments>`. The worker acts on each new sequence once and writes one JSON line per result
   to the file `open` names. A Release worker has no spike, no default and no window of its kind. Nothing in the
   guide describes it.
2. **The agent's method `windows/watch`.** Params, unknown fields refused: exactly one of `process` (an image name of
   1 to 260 characters without a folder, compared without case) or `pid`, `after` (a generation) and `waitMs` up to
   10,000. The Windows agent checks the unlocked user desktop as `accessibility/tree` does and asks the resident
   helper; the Linux and macOS agents answer -32007. The answer: `generation`, `woke` (`now`, `hook`, `poll` or
   `time`), `display` (the GPU source's position, size and effective DPI, absent while only the firmware's framebuffer
   shows), `foreground`, `windows` (the app's visible and minimised top-level windows, at most 64: handle, process, app,
   title cut to 256 UTF-16 units with `titleCut`, DWM's extended frame bounds, z in the whole chain, DPI, monitor
   `gpu`, `firmware` or `other`, state, cloaked, owner, kind `main`, `owned`, `popup` or `tool`, topmost) and `above`
   (other programs' visible, uncloaked windows higher in the chain whose frame crosses one of the app's shown windows,
   at most 64, without titles). A window without a frame or a DPI is left out.
3. **Generation and the wait.** At the first `windows` request the helper sets six out-of-context hooks on its main
   thread, `WINEVENT_SKIPOWNPROCESS`, for 0x0003, 0x000A to 0x000B, 0x0016 to 0x0017, 0x8000 to 0x8004, 0x800B to
   0x800C and 0x8017 to 0x8018. The callback moves the generation only for a root window's own event (`OBJID_WINDOW`,
   `CHILDID_SELF`) or a reorder of the desktop, so the caret, the cursor and child windows do not count. A call whose
   `after` is the helper's generation parks, at most 8: it is answered when a read after a hook or a read every
   100 ms differs from the windows it parked with, or at its wait. Parked calls keep the helper from idling, and the
   hooks go with the helper.
4. **What the host trusts.** `GuestAgentClient.watchWindows`, on the concrete client only, refuses as a protocol
   violation only an answer no Windows gives: a frame turned inside out, a coordinate past 32767 either way, a DPI
   outside 96 to 480, a title or name past its length, a display past those bounds, more than 64 windows or covers.
   `AppWindowList.placement` takes a frame relative to the GPU source's origin and cuts it to the size of the image
   the host shows, never the size the guest names: `onDisplay`, `partlyOff` with its visible part, or `offDisplay`,
   which keeps the last crop. A lying origin only shows other pixels of the same display. `agent-replies` fuzzes the
   reply and the cut.
5. **Way one, the app window.** `HypervisorDisplayView.companion(_:)` makes another `FramebufferView` on the same
   `MachineDisplay` and the same window input, without drops, drags or Capture Pointer. With `.crop`, its layer shows
   the display's image with `contentsRect` set to the crop over the image's size (the unit space's y grows up from
   the image's bottom in a layer that is not flipped), and its points map to the crop's pixels: the crop's origin
   plus the point times the crop over the view. `MachineDisplay` wakes each companion once per frame it has not taken,
   and while companions exist every view shares one image per frame. The spike's app window is titled, closable and
   minimisable, never key, on every Space, `ignoresMouseEvents`, at the screen's top right, sized to the visible
   crop over the backing scale; its title is the guest's title escaped and cut to 128 bytes, its subtitle the
   machine's name. The crop follows the main window's frame from the agent; the Mac window stays where it is.
6. **Way two, the keyed display.** The guest's desktop is magenta for the session (`SetSysColors(COLOR_DESKTOP)` and
   `SPI_SETDESKWALLPAPER` with no picture), and a companion with `.keyed` shows the whole display in a borderless,
   clear, shadowless window: three vImage passes over B, G, R, A bytes, a matrix that puts 510 - R - B + G in the
   alpha byte (zero only at the key), a table that makes every other alpha opaque, and premultiplication, which
   clears the key's colour. The matrix is in 256ths with a rounding half in its post bias: given a post bias and a
   divisor of 1, `vImageMatrixMultiply_ARGB8888` gave one less on every channel (measured on macOS 27 on
   2026-11-13), which made a colour one step from the key clear. The taskbar shows. A click through the key colour is tested with AppKit's mouse-down
   hit test, the spike's windows taking the mouse for that one query.
7. **Input, as the person's.** The spike's `type` builds key events naming the measured window and routes them
   through a `KeyRouter` built as the window's capture builds its own, to the engine's person keys. Its `click` puts
   the pointer on the pixel through the view's mapping, waits 500 ms, and hands a press and a release to the view's
   handlers, as `ButtonRelease` does, so the press reaches the USB tablet at the matching guest pixel. Nothing posts
   events, moves the Mac's pointer or calls `NSWindow.sendEvent`. A real event that reaches a spike window, or a key
   while the worker is active, voids the trial it falls in.
8. **Timing in code.** `InputLatency` times each input from when the worker hands it to the machine to the first
   frame the measured view puts in its layer, plus the display link's target offset, whose change since the input
   in Notepad's frame is at least 9 pixels wide (`FrameDifference`, rows by memcmp): a caret's blink is at most 4
   pixels at 200 %. An input without one within 2 seconds, or that the next input comes before, is missed. The
   `report` command prints, per trial, inputs, missed, median, p95 and maximum, and the frames shown in the app
   window with how many were black (90 % of a 16 by 16 grid of the crop under 24 in every colour), each restore's
   time to its first frame, the crop's lag after the agent's answer, the image and keying time per frame, what woke
   the agent's answers, and the trials voided. The clock is injected, so tests time on a manual clock.
9. **What the guest run measures.** The Windows suite's `app-window` step, run only when named, on a clone of the
   current Windows base: Notepad opened and its spell check off; way one with trials `machine` (the machine window),
   `app` (the app window alone), `both` (both shown), `moving` (the worker moves the app window each refresh, as a
   drag would), `minimised` (5 minimises with 3 keys each, a ScreenCaptureKit image of the window after each
   restore), `drags` (10 guest-side drags of Notepad's title bar by 300 by 200 pixels and back) and `focus` (a click
   on Notepad's document through the app window, then keys); way two with trial `key` and hit tests on Notepad, the
   desktop and the taskbar. Every key reads back exact from Notepad's document, each click on File opens its menu,
   the crop follows each drag, no trial is voided and no app window frame or restore is black.
10. **The decision on seamless app windows.** It goes ahead with way one, after 1.0, if the guest run shows: every key
    and click reached Notepad through each window; the app window's median and p95 are at most the machine
    window's plus one refresh of the Mac's screen, alone, beside the machine window and while moving; no black frame,
    and each restore shows a frame within 2 refreshes; the crop follows every guest-side drag within 250 ms at p95
    after the agent's answer. Way two is chosen only if way one fails on its cut and way two passes. Otherwise the
    work does not go ahead, and the report gives the failing numbers.

## Consequences

- The window list, its checks and the cut live in `OSMatesDomain` and the concrete client; no port, fake or runner
  has them. Seamless app windows would move them behind the guest agent port with their own tests.
- One app window on one display is measured. Several windows at once, overlap, popups and menus outside the frame,
  focus between Mac windows, keyboard capture per app window, a Mac-side move or resize of the guest window, and a
  Dock tile or Cmd-Tab entry per guest app are seamless app windows' own design: every spike window belongs to the
  machine's worker.
- Guest windows that overlap show each other's pixels in an app window; `above` says when.
- The keyed window lets the guest paint anywhere over the Mac's desktop without OSMates' chrome, which way one does
  not.
- An accelerated GPU's scanout is presented on a Metal layer; a companion draws the display's image only, so the
  spike covers the 2D GPU that Windows machines use.
- The timing runs in a Debug build: the image copy and the comparison are Debug Swift, the keying is vImage's.

## Alternatives

- A branch that never merges: the switch keeps the code out of Release builds, and the spike stays buildable as main
  moves.
- Signposts read by a script after the run: the worker sees both ends of the interval, so it times them itself and
  prints the report.
- Each window captured in the guest (Windows.Graphics.Capture or PrintWindow): the framebuffer already holds every
  window's pixels, and a guest copy costs guest CPU each frame and a channel, 7.7 MB a frame for a 1600 by 1200
  window. It is the documented way to a covered window's own pixels, which seamless app windows may want.
- A monitor per app: viogpudo has one child, and another display needs a display driver OSMates would write and have
  signed; OSMates ships only upstream drivers Microsoft signed.
- Real events from a UI test or `CGEventPost`: they would move the person's pointer and take the keyboard during the
  run.

## Amendments

- Point 6 is amended on 2026-11-19: in the Windows suite's runs of 2026-11-15 and 2026-11-18, AppKit's hit test
  answered the keyed window on Notepad, on the desktop's magenta and on the taskbar. Neither run read the keyed
  window's alpha at the desktop's point, so the cause is unproven: AppKit going by the window's frame, the query's
  explicit `ignoresMouseEvents = false`, or the magenta not keyed clear there, which would make `key` the right
  answer. The hit test keeps AppKit's call for which window's frame holds the point, and on the keyed window reads
  that window's own pixel there from a ScreenCaptureKit capture of it: alpha 0 answers `through`, any other `key`,
  and the answer carries the alpha. `through` says the keyed window's pixel there is clear; it is not a measured
  click through. The context's line on AppKit's hit testing stands until the next `app-window` run prints the
  desktop's alpha: at 0, it does not hold for this query.
- Point 1 is amended on 2026-12-01: a Release build compiles none of the spike's host-side support either. `#if DEBUG`
  holds `InputLatency`, `KeyColour`, `FrameDifference`, `WindowPixel`, `DisplayCut`, `ShownFrame`,
  `DisplayCompanionView` and `HypervisorDisplayView.companion(_:)`; a companion's cut, key, timing and wakes in
  `FramebufferView` and `MachineDisplay`; `DisplayMapping.crop`; `AppWindowList` and `AppWindowApp`; and
  `GuestAgentClient.watchWindows`. `DisplayRect` stays in every build, as the machine window's mapping uses it. The
  tests of that code and the `windows/watch` call of `agent-replies` sit behind the same condition, and
  `AppWindowSpikeSwitchTests` checks that these names appear only on Debug lines. The agent's `windows/watch`
  (point 2) stays in every build.

Tests: `AppWindowListTests`, `AppWindowWatchTests`, `FramebufferCropTests`, `KeyColourTests`, `WindowPixelTests`, `FrameDifferenceTests`, `InputLatencyTests`, `MachineDisplayTests.twoObserversEachWakeOnce`, `MachineDisplayTests.sharesOneImagePerFrame`, `AppWindowSpikeSwitchTests`, `GuestAgentFuzzTests`, `WindowsSuitePlanTests.runsTheAppWindowSpikeOnlyWhenNamed`, `app_windows::tests`, `app_windows::list::tests`, `IntegrationTests.Windows`, `app-window`.
