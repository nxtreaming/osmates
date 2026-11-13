---
status: accepted
date: 2026-10-11
---

# ADR-0044: Windows takes its display size from the window and its scale from the machine

## Context

ADR-0030 gives Windows one scanout of the size in the machine's spec for the machine's life. The window keeps that
aspect ratio and its layer scales the frame, so on a Retina screen a 100% desktop is magnified and soft.

- VIRTIO 1.3 (5.7.4): `VIRTIO_GPU_EVENT_DISPLAY` in `events_read`, cleared through `events_clear`, says the
  display configuration changed; the driver then sends `GET_DISPLAY_INFO` and `GET_EDID`. A configuration change
  notification announces it: the configuration MSI-X vector, or ISR bit 1 with INTx.
- `viogpudo` of virtio-win 0.1.302 reads the new size on the configuration interrupt, puts it in the last entry of
  its mode list, clears the event and reports its monitor connected; it neither reads the EDID again nor changes
  Windows' mode. It takes MSI-X message 0 as the configuration interrupt and drops a configuration change with INTx.
  At each start it takes framebuffer memory once, the larger of BAR 0 and its largest mode, refuses larger modes,
  and backs every framebuffer with that whole block, page by page.
- `viogpuap` changes the mode through a driver-private escape. `SetDisplayConfig` fails with `ERROR_ACCESS_DENIED`
  for a caller without the console's current desktop.
- `HKCU\Control Panel\Desktop\Win8DpiScaling` 1 with `LogPixels` 96 or 192 gives every display 100% or 200%, from
  the next sign-in on. Apps expect at least 720 effective lines. No documented API sets one monitor's scale.
- E-EDID 1.4: a detailed timing has at most 4095 pixels a side and a 655.35 MHz clock.
- AppKit tells a view when a live resize starts and ends; `contentResizeIncrements` excludes an aspect ratio.

A probe on the development machine with the build before this change: `SetDisplayConfig` took 15 to 121 ms, a
desktop `vm exec` about 35 ms more than one as LocalSystem, the DPI values applied after signing out and in, the
lock screen took a mode and the elevation prompt refused it, and Windows gave the GPU MSI-X.

## Decision

1. **Size and scale.** `DisplaySpec` gains `scale`, 1 or 2: guest pixels per point of the window, and Windows'
   100% or 200%. One rule, `DisplaySpec.validate(engine:system:)`, serves specs, `vm create`, `vm resize`, the
   window, the sizes the guest shows and `EDID`. On the engine a width is a multiple of 8 from 640 to 4088 and a
   height is 480 to 4095; a Windows display has at least 1024 x 720 points. Virtualization.framework keeps 320 to
   8192 a side at scale 1. The window's requests are brought inside the rule; the CLI's and MCP's are refused. A new
   Windows machine has 2880x1800 at scale 2.
2. **Device.** `VirtioGPU` keeps a preferred size the host changes while the machine runs. `GET_DISPLAY_INFO` and
   `GET_EDID` answer with it. A change sets the display event and, once the driver is ready with MSI-X, notifies.
   The driver acknowledges by clearing the event after `GET_DISPLAY_INFO` answered with the size; a clear without
   that answer fails the change. With INTx, or before `DRIVER_OK`, the size waits for the driver's next start. A
   reset keeps the size. The queues run on a queue of the device's own, as ADR-0042's transport allows. A transfer
   finds a row's pages by a binary search of the backing and changes the resource's pixels in place: with a
   linear scan, a 2880-pixel-wide transfer into a 4088-wide framebuffer of 16,384 pages took 1.1 seconds. Windows
   shows black while it changes the mode: a frame on the old mode, the flush with which `viogpudo` sets the new
   scanout up, and its first present after that. A new scanout counts as drawn from the first flush in which a
   pixel of every eighth row and column has colour; until then, for up to a second, the display keeps the last
   drawn frame and its size, for the window, screenshots, the size shown and `displayChanged`.
3. **Framebuffer memory.** BAR 0 is 64 MiB, so `viogpudo` takes 64 MiB at every start: 4088x4095 needs 63.9 MiB.
4. **EDID.** The preferred timing is CVT reduced blanking at the size, at 60 Hz or else 30 Hz; established and
   standard timings list only modes no larger. `EDID` refuses a size outside the rule.
5. **Mode.** The worker calls the agent's `display/set` with `width`, `height` and `scale`; Linux and macOS answer
   `-32007`. The session helper of ADR-0041 turns the display on with `SetThreadExecutionState`, since a display
   the power plan turned off shows no new mode, then makes the GPU's path the only active one with a source mode of
   the size (`SDC_APPLY | SDC_USE_SUPPLIED_DISPLAY_CONFIG | SDC_SAVE_TO_DATABASE | SDC_ALLOW_CHANGES |
   SDC_FORCE_MODE_ENUMERATION`), reads it back for up to 2 seconds, and writes the scale when it differs. Nobody
   signed in, a secure desktop (`SetDisplayConfig` answers `ERROR_ACCESS_DENIED`), or a desktop Windows cannot yet
   start a program on (`STATUS_DLL_INIT_FAILED`) is `-32008`; the worker logs the agent's message with the tries.
   The reply has the mode, the session's DPI and the scale, which the host checks. Windows' welcome screen keeps
   the secure desktop on the screen for up to about 4 seconds after the agent sees the user, while the session already
   starts programs, so the step that follows a sign-in tries again every 250 ms for 5 seconds before it waits for
   the session's next poll.
6. **Login screen and prompts.** The device step runs at once; with `-32008` the agent step waits in the worker and
   runs at the next sign-in, unlock or closed prompt. A locked screen takes the change at once. A login screen that
   starts after the change, as after a sign-out, may show the size itself, and after a restart the login screen may
   show a mode Windows' display database keeps; the next sign-in sets the machine's size either way. The agent
   reports a login screen only in a console session that still has the console and is not unlocked: a sign-out
   leaves LogonUI in its session for about 0.2 seconds after the user is gone, first unlocked, then disconnected.
7. **Scale.** The host owns the scale, Windows the size it shows. `display/set` runs again at each sign-in, so every
   account gets the machine's scale; the first logon's `osmates-agent display --scale 2` gives the first one. A
   session keeps the DPI it started with, so Windows draws at a scale from the sign-in after the one where
   `display/set` wrote it: the next sign-in for a change on the user's desktop, the second for one made at the login
   screen or on a stopped machine. The replies say so. The login screen stays at 100%. On any screen the window
   shows the display's pixels divided by the scale.
8. **Requests.** `DisplayWindowSizing` decides an engine window's sizes: its content size in points times the scale,
   inside the rule; resize increments of 8/scale by 1 point; a request when a live resize ends, and 250 ms after a
   change of bounds without one, as zoom and full screen make. It opens at the display's size in points, fitted to
   80% of the screen, and asks once for the fitted size. It opens when its view is installed, after its toolbar and
   opening size, taking that size whatever its toolbar did to its content, and no change of its bounds before then
   is a request. `vm resize` and `vm_resize` take a size and a scale. The worker's `DisplayResizing` changes one size
   at a time; a new request replaces one that waits, and one for what is shown is dropped. A change that fails leaves
   the size and scale the machine had. Its steps, each logged with its time: the driver's acknowledgement within 1
   second, `display/set` within 10, the GPU showing the size within 5.
9. **Window.** An engine window has no fixed aspect ratio and a minimum of the rule's smallest size in points. It
   follows a GPU mode no request of its own asked for when the mode passes the rule, keeping its top left corner;
   it letterboxes the last frame during a live resize and keeps its size while the ramfb shows.
10. **Recording.** A size the GPU shows that passes the rule is the machine's when it is the one asked for, or the
    guest's own while a user is signed in and no change works or waits: the worker records `displayChanged`, and the
    supervisor takes it into the status and the configuration. Sizes before the agent answers or while nobody is
    signed in, as the firmware's console's and those of Windows' login screen after a boot or a restart, which can
    come a second after the agent answers, and sizes Windows shows while a change waits, as at the welcome screen,
    are not its choice; neither is recorded. For another size the worker reads `session/state`, and one that does
    not answer in time counts as nobody signed in. `vm resize` that does not fail is kept the same way; of a stopped
    machine it changes the configuration. Its JSON names each reason, as `{"pending": {"reason": ...}}`.
11. **Coordinates.** A point is a pixel of what the display shows when the action runs; the worker checks it, and
    the MCP coordinate spaces scale against it. This amends ADR-0011 point 5 on the engine. Windows moves its pointer
    when its mode changes, so the engine forgets it, and once Windows has the mode the worker moves it back, kept
    inside the size.
12. **Surfaces.** `osmates vm resize <machine> <width>x<height> [--scale 1|2]`, `vm create --display WxH --scale N`,
    `vm_resize` in the operator profile, and `scale` in `vm_create`. `vm info`, `vm_info` and the events show the
    size, the scale and whether Windows uses it. Virtualization.framework machines answer that `vm resize` is not
    available until window resizing is implemented.

## Consequences

- `vm resize` changes Windows' mode, drawn, in about a sixth of a second at a user's desktop, and a drag asks for its
  size when it ends. A scale 2 machine is drawn one guest pixel per Retina pixel.
- At the login screen and the elevation prompt a new size shows once the user's desktop is back, unless Windows
  shows it first. A scale change shows from the next sign-in when it is made on the user's desktop, and from the
  second when it is made at the login screen or on a stopped machine.
- A verified resize means Windows drew the new size, so a screenshot right after it shows the desktop, which
  Windows lays out again for a few hundred milliseconds; `vm_resize` says to wait for a stable screen. While Windows
  draws a new mode's first frame, 40 to 90 ms, the window and screenshots keep the last one.
- After a sign-in Windows refuses the mode until its welcome screen gives way to the user's desktop, so the size
  shows within a second of the desktop, up to about 4 seconds after the `signedIn` event.
- A machine whose display does not fit 80% of the screen opens fitted and keeps the fitted size.
- A resolution chosen in Windows' Settings becomes the machine's size within the rule; a scale chosen there lasts
  until the next sign-in.
- Sizes past 4088x4095 are refused and modes above about 4000x2500 are at 30 Hz; on a 5K or 6K screen the window
  scales the display up. A DisplayID extension can lift both; 120 Hz needs one.
- Every Windows machine gives `viogpudo` 64 MiB of non-paged memory, and live changes depend on MSI-X.
- 2880x1800 has 2.25 times the pixels of 1920x1200, for WARP in the guest and for each frame the host copies.
- An agent that clicks from a screenshot taken before a resize lands in the new layout; `displayChanged` tells it,
  and an action that names its screenshot's frame is refused instead
  ([ADR-0108](0108-input-coordinates-reference-display-frames.md)).
- Snapshots with memory must save the GPU's preferred size and pending event.
- A machine made before this change needs `scale` in its configuration's display, added by hand.
- The behaviour follows `viogpudo` 0.1.302; a driver update that changes its mode list, its framebuffer memory or
  its interrupts needs this ADR revisited.

## Alternatives

a CTA-861 block to raise `viogpudo`'s memory, which its parser misreads; sizes past that memory at the
driver's next start, seconds of a dark screen; a LocalSystem helper on the Winlogon desktop, unproven and
privileged, which needs validation first; an EDID physical size for Windows' own per-monitor scale, an
unpublished formula; a display helper that stays in the session, which the 35 ms start does not call for; writing
the scale into a signed-out user's registry hive from the service, which a sign-in at that moment would find loaded
and give a temporary profile.

## Amendments

- Amends points 1, 2, 3, 4, 6 and 7 of [ADR-0030](0030-virtio-gpu.md) and its consequence that the size is fixed for a
  machine's life; point 5 of [ADR-0011](0011-display-capture-and-input.md) for what input coordinates refer to on the engine; point 1 of
  [ADR-0036](0036-mcp-surface.md) for `vm_resize`; points 4, 9, 12 and 14 of [ADR-0041](0041-programs-on-the-users-desktop.md) for what the session helper serves,
  `-32008`, the agent's message the host keeps with it, and when a login screen shows. Uses the virtio
  transport of [ADR-0042](0042-virtio-net.md).
- [ADR-0046](0046-hypervisor-disk-io.md) point 10 says what a paused machine does with its display.
- Points 1, 5, 8, 9 and 12 are amended by [ADR-0048](0048-the-machine-window.md): a macOS guest takes scale 2 and a Mac display keeps
  its density (1), only a Windows guest gets `display/set` (5), the window's sizing covers both engines and
  asks for nothing on opening, and `displayRequested` goes (8, 9), and Virtualization.framework machines resize
  (12).
- Amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): a restored display keeps its saved size and scale, which the machine's
  configuration takes before the agent answers.
- [ADR-0079](0079-snapshots-and-machine-settings.md) offers the sizes of the display rule that fit the screen in the Settings window.
- Points 2 and 11 and the consequence on input coordinates are amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): while the last drawn
  frame stands in for a new scanout the display is resizing, screenshots wait for it and pointer input that
  names a frame is refused; an agent's points are pixels of the frame it names.
- Amended by [ADR-0114](0114-windows-driver-updates-and-display-recovery.md): a run on the basic display has no display resizing, and `vm resize` says why.
- Point 5 is amended by [ADR-0136](0136-debian-desktop-creation-with-xfce.md): the Linux agent answers `display/set` in an X11 session, applying the
  mode with xrandr and answering with the one shown; Wayland and consoles still answer `-32007`.
- The Settings window's note is amended by [ADR-0155](0155-library-window-and-shared-engine.md) (2026-11-07): Machine Settings > Display offers the
  presets that fit, This Mac's Screen and the machine's own size, and no custom size, which `osmates vm resize <machine> <width>x<height>` and
  `vm_resize` keep. A resize that osmatesd answers as pending or failed shows its reason under the picker:
  the size a stopped machine starts with, a running guest whose agent or desktop has not shown it yet, or
  why it did not change; a resize made elsewhere ends a pending one.
- Points 1 and 4 are amended by [ADR-0157](0157-accelerated-linux-graphics.md) (2026-11-09): a Linux display on
  Virtualization.framework takes scale 2 too, at most 4088 x 4095 and in whole points, and the accelerated GPU's
  EDID gives a Linux display's size at 127 points an inch; the engine's EDID still gives none, as Alternatives says.
- The custom size above is back on 2026-11-10 by [ADR-0155](0155-library-window-and-shared-engine.md) point 17's amendment: Size ends with Custom…, a
  sheet of width and height in the machine's pixels at its scale, within the engine's limits for its system.
- Points 5 and 6 and the consequence on the login screen and the elevation prompt are amended by
  [ADR-0190](0190-display-modes-on-the-winlogon-desktop.md) (2026-11-12): at the login screen, and where Windows refuses
  the user's helper the mode because the Winlogon desktop has the input, ADR-0145's LocalSystem helper on that desktop
  sets the mode; the user's desktop still writes the scale, and the lock screen keeps the user's helper.
- Point 4 is amended by [ADR-0189](0189-120-hz-on-the-engine.md) (2026-11-12): a CTA-861 extension gives the size
  at 120 Hz where its clock fits a detailed timing, the preferred timing stays at 60 Hz, and CVT's blanking lines
  and sync lines follow the standard exactly.
- Points 2, 10 and 11 are amended by [ADR-0188](0188-several-displays-on-the-engine.md) (2026-11-12): each scanout
  has its own preferred size and change, one display event announces them all, and only display 0's size is recorded
  and takes input.
- Points 1, 3 and 4, the consequence on sizes past 4088x4095, and the alternative of an EDID physical size are amended
  by [ADR-0206](0206-retina-and-hdr-displays-for-windows.md) (2026-11-13): a Windows display on the engine goes up to
  8184 pixels a side and 16,777,216 pixels, the 64 MiB BAR 0 still holds, so a 5K screen's 5120 x 2880 fits; past a
  detailed timing the base block prefers the half of the size; and a Windows EDID gives its physical size at 109 points
  an inch, which Microsoft's published default scale formula takes to the machine's scale.

Tests: `EDIDTests`, `VirtioGPUTests`, `MachineDisplayTests`, `USBInputTests`, `DisplayWindowSizingTests`, `DisplayTests`, `InputActionTests`, `MachineConfigurationTests`, `WindowsAnswerFileTests`, `MachineLibraryTests`, `VirtualMachineRunnerDisplayTests`, `VirtualMachineSupervisorTests`, `GuestAgentClientTests`, `MessageEnvelopeTests`, `VirtualMachineToolboxTests`, `ToolSchemaTests`, `set_mode_reads_back_the_source_mode`, `IntegrationTests.HypervisorEngine`, `aResizeInTheFirmwareWaitsForADriver`, `IntegrationTests.DisplayControl`, `resizeIsNotAvailableAndInputFollowsTheShownSize`, `IntegrationTests.Windows`, `osmates-agent tests`, `MachineSettingsModelTests`, `offersTheScreenAndTheMachinesOwnSize`, `showsWhyTheRunningGuestDidNotShowTheSize`, `aStoppedMachineTakesTheSizeForItsNextStart`, `aResizeFromElsewhereEndsAPendingOne`, `MachineSettingsUITests.testDisplayPaneOffersSizesAndCustom`, `CustomDisplaySizeTests`, `MachineSettingsModelTests.aCustomSizeChangesTheDisplay`.
