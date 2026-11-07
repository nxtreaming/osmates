# ADR-0113: Engine wheels turn by parts of a notch, Control-click is the secondary click, and Capture Pointer holds a relative mouse

- Status: proposed. Roadmap WE-09. Accepted once the group run's Ubuntu test and Windows steps and the owner's
  `PointerUITests` pass. Amends:
  - [ADR-0020](0020-hypervisor-devices.md) points 5 and 6: ten root hub ports for OSMates' own devices; the tablet's
    wheel and pan take a Resolution Multiplier, and a relative USB mouse, `1209:0006`, sits on port 10;
  - [ADR-0023](0023-optical-discs.md) point 2 and [ADR-0099](0099-engine-machines-play-and-record-through-a-usb-audio-device.md)
    decision 1: discs keep ports 4 to 8 and sound port 9 of ten;
  - [ADR-0035](0035-frames-events-and-input.md) point 4: the keyboard, the tablet and the mouse are three devices, and
    a report on one waits until the guest took the other two's;
  - [ADR-0043](0043-shared-folders.md) point 11: the person's wheel turns by parts of a notch in the guest's unit,
    momentum included, and a pinch is Ctrl and the wheel;
  - [ADR-0048](0048-the-machine-window.md) points 5, 6, 8 and 19 and its "Confining the pointer": Machine > Capture
    Pointer holds the Mac's pointer for the relative mouse, ⌃⌘P reaches the menus while the keyboard is captured, the
    chord releases both and mouse motion spoils it while the pointer is held;
  - [ADR-0054](0054-keyboard-shortcuts-and-layouts.md) decision 2: in Mac Style a lone Control waits for the next
    event, and Control-click is the secondary click;
  - [ADR-0055](0055-windows-suite-on-a-base-install.md) point 1: the `wheel` step after `click`;
  - [ADR-0057](0057-device-ids.md)'s table: `1209:0006` is the mouse;
  - [ADR-0064](0064-hypervisor-memory-and-suspend.md) point 9: a HID device saves its feature reports, the xHCI its ten
    ports, virtio-gpu its cursor's hot spot;
  - [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 14: input's bound adds 10 ms for each wheel report;
  - [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md) point 12: HID
    devices answer GET_REPORT by report type and ID;
  - [ADR-0085](0085-the-agents-pointer-and-taking-control.md) point 2: Capture Pointer takes control, and the hold
    starts once watching ends; point 5 step 5: in Mac Style a lone Control the person still holds waits instead of
    going down;
  - [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md)'s evidence: the `tools/list` sizes
    and digests after the help of `scroll_x` and `scroll_y`;
  - [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md): `usb-hid` and `xhci` cover feature reports
    and the mouse.
  - Point 8 is amended by
    [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
    (2026-11-07, roadmap UI-17 part 15): Capture Pointer and Release Pointer, with ⌃⌘P, are in the I/O menu beside
    Capture Keyboard; while the pointer is held the window's subtitle says "Keep the mouse still and press ⌃⌥ to release
    the pointer and keyboard". Evidence: `EngineMenuUITests.testTheIOMenuOffersThePointer`,
    `MachineWindowSubtitleTests.saysHowToReleaseWhileTheKeyboardIsHeldOverAnyStatus`.
- Date: 2026-10-30
- Evidence: `USBHIDDeviceTests`, `USBInputTests` (the wheel's, the mouse's, the pinch's and the release's tests among
  them), `XHCITests` (its tests in `XHCIIsochronousTests.swift` and `DeviceStateTests.swift` too),
  `DeviceIdentifiersTests`, `VirtioGPUTests`, `ScrollAccumulatorTests`, `FramebufferPointerTests`, `TypingTests`,
  `VirtualMachineRunnerDisplayTests`, `VirtualMachineRunnerTests.aPauseDropsMotionAndKeepsReleases`, `KeyRouterTests`,
  `CaptureStateTests`, `MachineCommandsTests`, `MacButtonEventTests`, `MacKeyEventTests`, `WindowsSuitePlanTests`,
  `RecordedInputTests`, `HypervisorFuzzTests` (`usb-hid`, `xhci`), `MCPStaticSurfaceTests`;
  `IntegrationTests.HypervisorEngine.scrollsInPartsOfANotchOnUbuntu`; the Windows suite's `wheel` and `device-ids`
  steps; `PointerUITests`.
  - `make fuzz FUZZ_TARGETS=usb-hid,xhci FUZZ_SECONDS=300` on this change, with the feature reports, the mouse and the
    tenth port: `usb-hid` ran 1,146,841 inputs to 947 edges and a corpus of 502, `xhci` 162,973 to 5,586 edges and
    1,533, and neither left a finding.
  - `toolsListFitsItsBudget` with the help of `scroll_x` and `scroll_y`: full 53,482 bytes of 64,000, operator 44,279,
    read-only 14,547; the largest tool, `input_actions`, 5,632 of 8,000, 150 more than at
    [ADR-0120](0120-the-tool-list-has-a-size-budget-that-ci-holds.md).
  - The day-0 probe, 2026-10-30, on throwaway clones of `winbase-dd8add0` in machine mode with this change's devices
    (Windows 11 Pro 26H2 Arm64): at each of three boots Windows read feature report 2 of the tablet and of the mouse
    (`02 00`), set `02 01`, read it back and set `02 05`, wheel and pan at their maximum, on both devices. With the
    recorder's `WH_MOUSE_LL` hook and Raw Input, `vm scroll --dy 0.25` gave `WM_MOUSEWHEEL` -30, `--dx 0.5`
    `WM_MOUSEHWHEEL` +60, `--dy 1` -120 and `--dy 3` three of -120, from `VID_1209&PID_0002` with
    `MOUSE_MOVE_ABSOLUTE`. `device-ids` listed the mouse, `PID_0006` on `Port_#0010`, and no change to the tablet's
    line.
  - To come: the group run's Ubuntu test and Windows steps, and the owner's `make uitest` run.

## Context

The engine's tablet reports whole notches: a part of one turns the wheel a whole detent, and the window turns a
mouse's line or 40 trackpad points into a notch, so a trackpad scrolls in jumps, faster than the Mac's own apps, and
its momentum arrives as the same jumps. Virtualization.framework's pointing device already gives Linux parts of a
notch, 12 lines to one.

HID has a way for a device to report finer than a detent: a Resolution Multiplier (Generic Desktop 0x48) in the same
logical collection as the control. Microsoft's Enhanced Wheel Support paper gives a tested descriptor for Wheel and AC
Pan, says Windows sets the multiplier to its maximum with a feature SET_REPORT and hands applications the report value
times 120 over the multiplier's physical maximum, and asks vendors to ship with it off. Linux sets every multiplier to
its logical maximum when hid-input connects, after reading the feature report back when it holds more than one field,
and reports `REL_WHEEL_HI_RES` in 120ths of a detent. Microsoft's touchpad guidance asks for wheel events of 1 to 120
units, inertia as more wheel events, and pinch as Ctrl and the vertical wheel. The engine's HID devices answered
GET_REPORT with the input report whatever was asked, and stalled any feature SET_REPORT.

A Mac's Control-click is the secondary click. In Mac Style Command is the guest's Control, so a person's Control is
free for that; it reached the guest as Ctrl with a left click.

Games read relative motion, through Raw Input or DirectInput on Windows, and an absolute tablet gives them jumps or
nothing. AppKit hands an app relative deltas with a constant location while the app disconnects the cursor from the
mouse (`CGAssociateMouseAndMouseCursorPosition`), and `CGWarpMouseCursorPosition` places the cursor without events.
Linux's hid-generic puts an interface's collections of the same usage into one input device, so a relative and an
absolute mouse on one interface would share one evdev node.

## Decision

1. **Wheel resolution.** The tablet and the mouse put Wheel and AC Pan each in a logical collection with a Resolution
   Multiplier, in the shape of Microsoft's sample: report size 2, logical 0 to 1, physical 1 to 120, feature report 2,
   whose byte after the ID holds the wheel's multiplier in bits 0 and 1, the pan's in bits 2 and 3 and four bits of
   padding. Input report 1 holds the buttons, X, Y, Wheel and AC Pan, 8 bytes with the ID. Both start at 0, a whole
   detent, after power-on and every reset. Windows (data `02 05`) and Linux (logical maximum) set 1 when their driver
   loads, so a unit is 1/120 of a detent: one `WHEEL_DELTA` unit, one `REL_WHEEL_HI_RES` unit. 120 is the finest unit
   both deliver, Linux's integer `value x 120 / multiplier` is exact at it, and it is under Linux's cap of 255. A
   guest that never sets it, or sets `VScrollHighResolutionDisable`, keeps whole detents. The day-0 probe found that
   Windows sets both devices, the absolute tablet as well as the mouse, so scrolls stay on the device whose pointer
   they belong to: an agent's and the free pointer's on the tablet, the held pointer's on the mouse.
2. **Report types and IDs.** GET_REPORT answers by the type and ID in `wValue` (HID 1.11, 7.2.1): input gives the
   current input report with its relative fields at 0, feature gives the stored feature report, anything else
   stalls. SET_REPORT of an output report sets the keyboard's LEDs as before; of a feature report it stores the
   report when the ID is the device's and the length and ID byte match, else it stalls. A multiplier value outside
   0 to 1 counts as a whole detent. A reset puts the feature reports back; a saved machine keeps them.
3. **Units and reports.** A scroll's notches become units of each axis's current multiplier: a value within 1e-6 of
   a whole number is that number, and a part of a unit turns the wheel by one, away from zero. Wheel and pan fields
   stay 8 bits, as Microsoft tested; a report carries at most the largest multiple of the multiplier that fits in 127,
   120 at x120 and 127 at a whole detent, whole notches first and the part last, both axes in the same reports. So 3
   notches are 120 three times, 1.25 notches are 120 then 30, and an application that counts whole `WHEEL_DELTA`s
   per message still sees one per notch. Wheel reports are not paced and not counted in the 30-second bound, as a
   drag's are not ([ADR-0066](0066-keys-at-a-measured-pace.md)): a 1000-notch scroll is 1000 reports, about a second
   at the endpoint's 1 ms, within the tablet's queue. osmatesd's bound for input adds 10 ms for each wheel report a
   request can make, one a notch, so a guest that takes reports ten times slower still answers in time.
4. **Agents.** No MCP or CLI change in shape. Points go to the tablet, notches to its wheel. A whole notch is a detent
   as before; a part of a notch, or of 100 pixels, is now that part of a detent on a guest that set the multiplier, as
   on Virtualization.framework, and the tools' help says so. The relative mouse and Capture Pointer are the person's
   only.
5. **The person's scrolling.** `ScrollAccumulator` replaces `ScrollNotches`. A wheel's line is a notch. Precise
   points become guest pixels at the view's ratio, and a notch is `InputAction.pixelsPerNotch` (100) guest pixels at
   the guest's scale 1, so at Windows' scale 2 in a Retina window 100 points of trackpad travel are a notch, and a
   window shown smaller turns the wheel further for the same travel. Deltas are negated, as AppKit's move the
   content and already carry the person's Natural scrolling setting. Each axis is cut to whole units of the target
   device's multiplier and the rest carries; a gesture that begins drops the carry. Momentum events go like the
   others, so the Mac's inertia reaches the guest as more wheel events, and touching the trackpad again stops it.
6. **Pinch.** The view's `magnify(with:)` sends zoom steps at the pointer's pixel: 5 notches of the vertical wheel per
   unit of magnification, pinching out zooming in, cut to the tablet's unit with the rest carried. The engine presses
   left Control at a pinch's first step unless the guest has a Control down, sends wheel-only reports between, and
   lets Control up at the step that ends the pinch, so the guest sees one press per pinch. A Control press from a key
   during the pinch takes that Control over. A pinch ends at its ended or cancelled phase, when the window resigns
   key, when the view leaves its window and when the pointer becomes held. A step whose point the display no longer
   covers, after a mode change, turns no wheel, and an end there still lets Control up. Rotation and smart zoom go
   nowhere.
7. **Control-click in Mac Style.** For Windows and Linux machines in Mac Style, on both engines, while the pointer is
   not held:
   - a Control pressed while no other modifier is down in the guest or waits, a waiting Command apart, waits;
   - a left press while Control waits and no other modifier is down or waiting is the right button, and so are its
     drags and its release; that Control is used, and its release sends nothing;
   - a left press whose event carries Control and no other modifier, while the router has no Control, is the right
     button too: the click that captures the keyboard;
   - a key, a scroll, another button, Shift or Option sends the waiting Control first, then itself; a waiting Command
     waits beside it, and Command's decision sends Control first;
   - Control let go while it waits and unused is a tap;
   - a Control still held when the person takes the machine from an agent waits too.

   The chord tracker sees Control's press when it happens, so ⌃⌥ reaches the guest as both modifiers and releases, as
   point 6 of ADR-0048 has it. The monitor hands AppKit the press as the right button, made from a copy of its Core
   Graphics event with the right button's type and number and without Control, and does the same for that press's
   drags and release; the router reads them with the modifiers the Mac has down, Control included. A Control the guest
   already has stays Control, so a click after Control-C is a Ctrl-click. PC Style keeps Ctrl-click, macOS guests get
   the Mac's events, and agents' clicks with `ctrl` stay Ctrl-clicks.
8. **⌃⌘P.** Control-Command-P is Machine > Capture Pointer, or Release Pointer while the pointer is held. While the
   keyboard is captured, on windows that offer the item, it goes to the menus as ⌘V does for paste, so it works in
   captured full screen too. The letter is the one the layout types with Command alone, as for ⌘V and ⌘Q, since with
   Control down AppKit gives a control character. In Mac Style neither its Control nor its Command reaches the guest,
   and the guest's Ctrl+P stays on ⌘P; in PC Style its Command is no Windows key tap. Other windows send it to the
   guest as before.
9. **The mouse.** "OSMates USB Mouse", `1209:0006` from pid.codes' test range like the others, serial `3`, full speed,
   non-boot (subclass 0, protocol 0, so no firmware driver binds it), one interrupt IN endpoint of 8 bytes every
   1 ms. Report 1: five buttons, X and Y relative from -32767 to 32767 in 16 bits, Wheel and AC Pan with multipliers
   as on the tablet. It is a device of its own, not a collection of the tablet, so Linux gives it an evdev node of its
   own. It is always attached and reports only while the pointer is held.
10. **Port.** OSMates' own devices take ports 1 to 10 (`XHCIController.builtInPortCount`): the keyboard 1, the tablet
    2, the serial port 3, discs 4 to 8, sound 9 and the mouse 10. Every other port keeps its device and Windows its
    location.
11. **Turns.** A report on the keyboard, the tablet or the mouse waits until the guest took the other two's, so a
    Shift-click in a game keeps its order. The keyboard keeps its pace.
12. **Capture Pointer.** One item under Capture Keyboard, titled Release Pointer while held, on engine windows of
    Windows and Linux machines, enabled while the window shows a display and the machine takes input. Capturing the
    pointer captures the keyboard. The pointer is held while the keyboard is captured and the person asked for it.
    The chord and Release Keyboard release both; Release Pointer gives the pointer back and keeps the keyboard. Any
    release, focus leaving the display, the window resigning key, a pause, a stop or an agent starting to drive, ends
    the hold and the request; ⌃⌘P or the menu holds again. While an agent drives, Capture Pointer takes control first,
    as a click does, and the hold starts once the agent's watch ends
    ([ADR-0085](0085-the-agents-pointer-and-taking-control.md)).
13. **Holding.** The view saves where the Mac's pointer is in the global display space, warps it to the centre of the
    displayed image, disconnects it and hides it, once per hold. Moves and drags become mouse reports: AppKit's deltas
    times the guest pixels per view point, fractions carried. macOS adds a warp's distance to the next event's deltas,
    so the view takes off the distance of every warp it made since the last move, as GLFW and SDL do. Buttons go to the
    mouse with no point, scrolls to its wheel at its multiplier, and drops and drags off the view are off. The view
    warps to the image's centre again whenever the image moves or changes size on screen: its frame or letterbox, a new
    mode, the window moving, resizing, changing screen or backing properties, entering or leaving full screen, and a
    change of the screens. A held event located off the image warps again and goes nowhere. The end lets the mouse's
    buttons up, connects the pointer and shows it where the guest's cursor is, when the guest shows one, from
    virtio-gpu's cursor position and hot spot clamped to the image; otherwise at the saved point. Once the mouse moved
    the guest's pointer, the tablet's last point is forgotten: `cursor_position` says the pointer has not been placed,
    and a resize puts nothing back. The end warps before it connects the pointer, as GLFW and SDL do, so macOS does not
    hold the pointer still for a moment after.
14. **Motion from AppKit.** Not `GCMouse`: AppKit's events are one ordered stream with the keys and buttons the router
    and the runner order, Apple documents their deltas with a disconnected cursor, and they cover a trackpad. They
    carry the Mac's tracking speed and acceleration.
15. **The chord while held.** Mouse motion counts as something between Control and Option, so a game's Ctrl and Alt
    while the player looks around do not release; to release, the person keeps the mouse still for the chord. An
    Option let go before Control still goes up with Control's release, motion between or not, so Windows shows no
    key tips. Control goes to the guest at once and Control-click stays Ctrl-click, since games crouch on Ctrl while
    they fire.
16. **The window's stream.** `RunningMachine.windowInputs` carries `WindowInput`: an action as before, or a
    `WindowPointer`, which only the engine's window makes: a mouse report (motion in guest pixels, the buttons down
    after it, wheel and pan in notches) or a zoom step. `RunningMachine.perform(_:)` takes a `WindowPointer`; actions go
    through `perform(_:shown:)` as before. The runner sends them in the input turn: mouse reports in a row with the same
    buttons merge, a button change keeps its place, zoom steps in a row merge and keep an end; while paused only a
    report that lets buttons up, with no motion, and a zoom step that ends, with no notches, go. `InputAction`, the
    daemon's contract and the worker's requests do not change. The tablet's and the mouse's input report 1 has one
    layout, `USBInput.PointerReport`, which every reader of a report's bytes goes through.
17. **Notice and accessibility.** At each Capture Pointer the notice says "Keep the mouse still and press ⌃⌥ to
    release the pointer and keyboard", and under VoiceOver "Choose Machine > Release Pointer to release the pointer".
    The display's value says "Keyboard and pointer captured", and its help names Capture Pointer and ⌃⌘P.
18. **Tests.** Ubuntu on the engine reads both devices' evdev nodes and prints their events on its serial console.
    The Windows suite's `wheel` step, after `click`, records `WH_MOUSE_LL` wheel messages through `vm scroll`, with
    the suite's input recorder, which `OSMatesTesting.WindowsInputRecorder` now holds for the suite and the UI tests
    alike and which also writes each Raw Input mouse event with its device and `GetCursorPos`.
    `PointerUITests` post the person's events on the Linux test guest of Virtualization.framework and on a clone of the
    Windows base; a Control-click starts with a posted Control. Apple documents deltas for the events an app receives
    while the cursor is disconnected, not for posted ones, so `FramebufferPointerTests` pin the held motion's scaling
    with events carrying delta fields, the UI test checks its source and direction, and a hand check with a real
    mouse stands in if posted moves lose their deltas.

Not chosen:

- A Windows Precision Touchpad. Possible without a hack: `NSTouch` gives each finger's normalized position and
  Microsoft publishes a default certification blob. But macOS still acts on three- and four-finger swipes and on
  pinches and no public API stops that for one window, a precision touchpad moves the guest's pointer by Windows'
  rules away from the Mac's, which the tablet and agents' coordinates rely on, and tap to click would fire on both
  sides. The wheel gives scrolling, inertia and zoom.
- A relative collection on the tablet: Linux would merge it with the absolute one into one evdev node.
- `GCMouse` deltas: a path apart from AppKit's buttons and keys, and nothing documents trackpads there.
- 16-bit wheel fields: one report could carry 273 notches at x120, but Microsoft tested 8 bits and Windows keeps a
  wheel delta in 16 bits, which a whole-detent guest would overflow.
- A Ctrl tap per pinch step: Windows sees Control toggle tens of times a second.
- Capture Pointer coming back with focus: the warp would come at the window's activation, under a title-bar click or
  drag.
- Counting wheel reports in the 30-second bound: ADR-0066 counts the keyboard only, and drags already go unbounded.
- Matching ⌃⌘P by the key's place: on Dvorak P is on R's key, and shortcuts follow the layout's character
  ([ADR-0054](0054-keyboard-shortcuts-and-layouts.md)).
- A notch tuned on one app: apps scroll a notch by different distances; the guest's pixels and scale are what the
  view knows.

## Consequences

- Trackpads scroll smoothly in Windows and Linux on the engine, with inertia; mouse wheels keep whole detents.
- Agents' parts of a notch scroll that part; a guest that keeps whole detents rounds them up as before. An
  application that waits for 120 a message moves only once the parts add up.
- Windows lists a second HID mouse, `VID_1209&PID_0006`. A Windows base made before this change lists other devices
  and is made again.
- While the pointer is held the desktop pointer gets the Mac's acceleration and then Windows' own when Enhance pointer
  precision is on; games reading raw input get the Mac's only.
- Control in Mac Style reaches the guest at the next event, so a Control-hover hint shows only then; Command already
  waits so.
- ⌃⌘P no longer reaches a captured engine guest; no Windows or GNOME shortcut on Ctrl+Win+P or Ctrl+Super+P is known.
- The guest chooses where on its own image the Mac's pointer reappears at a hold's end, once per release.
- An agent's absolute input while the person holds the pointer cannot happen: an agent starting to drive ends the
  hold.
- A hung frontmost worker keeps the pointer disconnected until another app comes forward.
- Content moves as far as the fingers in Edge at scale 2; apps that scroll a notch by fewer pixels move less.
- Passthrough ports, when they come, start at 11.
