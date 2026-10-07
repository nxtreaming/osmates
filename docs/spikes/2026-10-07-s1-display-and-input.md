# Spike S1: screenshots and keyboard and pointer input

- Date: 2026-10-07
- Host: macOS 27.0 (26A428), Apple M4 Pro, Xcode 27.1; guests Alpine Linux (kernel 6.18.55) and macOS 27.0.1
  (26A434)
- Repeatable check: `IntegrationTests.DisplayControl` in `Packages/OSMatesKit/Tests/OSMatesIntegrationTests`,
  run by `make integration`; probes in [`probes/s1`](probes/s1)
- Decision: [ADR-0011](../adr/0011-display-capture-and-input.md)

## Question

Agents need a machine's screen and its keyboard and pointer, through public API only. Virtualization.framework
has no API for either. The research found that a process can capture its own `VZVirtualMachineView` with
ScreenCaptureKit, and that synthesised key events reach a guest. Pointer input had not been shown to work.

What reaches a Linux guest and a macOS guest, and what must the events look like? Do capture and input work
while the window is hidden?

## Method

- **Linux guest.** The test guest gained a virtio-gpu display, on which it draws a known pattern, and evtest on
  every input device, whose events it prints on the serial console. `scripts/make-test-guest.sh` now builds it
  from Alpine's `linux-virt` and `evtest` packages. They are verified against the repository index signed with
  the keys in the Alpine minirootfs (`scripts/fetch-alpine-packages.swift`), because the netboot initramfs has
  no evdev driver.
- **Probes.** Single-file programs sent AppKit events to `VZVirtualMachineView` in several ways and compared
  what evtest reported.
- **macOS guest.** A probe installed macOS 27.0.1 from Apple's IPSW into a 64 GB sparse disk. It provisioned a user
  with automatic login and Remote Login through `VZMacGuestProvisioningOptions` (macOS 27), sent input, and
  checked its effect in the guest over SSH:
  - typed shell commands that write files;
  - the pointer location from `NSEvent.mouseLocation` in the guest;
  - clicks and wheel turns reported by Terminal's xterm mouse reporting.
- **Product.** The results were then built into the product (below) and checked end to end through
  `osmates vm screenshot | type | key | click | drag | scroll`.

## Results

### Capture (ScreenCaptureKit, the worker's own window)

| Check | Result |
|---|---|
| `SCShareableContent.currentProcess` + `SCScreenshotManager`, no Screen Recording permission | Works; 20–50 ms per capture at 1024 × 768 |
| `sourceRect` set to the view's frame, output size set to the guest display | The image is exactly the guest display: the test pattern's square is at (200, 100), 100 × 100 |
| Window visible, ordered out, minimised, never shown | All four capture the current display |
| Window at half size (one point per guest pixel on a Retina screen) | Same image; the output size does not depend on the window |
| Window with fewer pixels than the guest display (found later, see below) | The display fills only part of the image, until `scalesToFit` is set |
| macOS guest, 1440 × 900 at 80 ppi | Works the same |

### Input into a Linux guest (USB keyboard, USB screen-coordinate pointing device)

| Event sent to the view | What evtest reports |
|---|---|
| `keyDown`/`keyUp` with the key code | The key; also with the window hidden, minimised or never shown |
| `flagsChanged` with only the device-independent flag (`.shift`) | Nothing; the following key arrives without the modifier |
| `flagsChanged` with the device-dependent flag added (`NX_DEVICELSHIFTKEYMASK` and the like) | `KEY_LEFTSHIFT`, `KEY_LEFTCTRL`, `KEY_LEFTALT`, `KEY_LEFTMETA` down and up around the key |
| The same key six times with no delay | All six presses |
| `mouseMoved`/`mouseDown`/`mouseUp`/`mouseDragged` at a window location | `ABS_X`/`ABS_Y` = position ÷ view size × 32767, and `BTN_LEFT`; a drag reports the moves between press and release |
| `rightMouseDown` or `otherMouseDown` made with `NSEvent.mouseEvent` | `BTN_LEFT`: the event's button number is 0 |
| The same with the button number set (through the event's `CGEvent`) | `BTN_RIGHT` and `BTN_MIDDLE`, at the right position |
| `scrollWheel` with one line | 10 units of `REL_WHEEL_HI_RES`; Linux turns 120 units into one `REL_WHEEL` notch. Horizontal scrolling works the same |
| `NSWindow.sendEvent(_:)` | Keys arrive; pointer events do not |

### Input into a macOS guest (macOS keyboard; trackpad or USB pointing device)

| Check | Trackpad (`VZMacTrackpadConfiguration`) | USB screen-coordinate pointing device |
|---|---|---|
| Text with Shift, `$`, `(`, `*`, `"`, `>`, typed into Terminal | `osmates-42 Ab` written as typed | Same |
| Command-V | Pastes the guest's pasteboard | Same |
| Pointer moved to (200, 150), (720, 450), (1300, 800) | Guest reports the pixel centres exactly | Within 0.1 pixel |
| Left, right and middle clicks in Terminal | Reported with the right button, column and row | Same |
| Three lines of scrolling, each way | Three wheel reports each way | Same |

The scroll direction differs between guests. With the macOS guest's default natural scrolling, a positive line
scrolls down. In Linux, a positive line scrolls up.

### macOS guest set-up

| Step | Time |
|---|---|
| Install from the 26.6 GB IPSW with `VZMacOSInstaller` | 202 s |
| First boot with provisioning to SSH reachable / automatic login (Dock running) | 29 s / 30 s |
| Later boots to SSH / login | 7 s / 15 s |

## What was built

- **Domain:** `DisplaySpec`, `DisplayPoint`, `Screenshot`, `InputAction` (press, type, move, click, drag, scroll),
  `Keystroke` with a parser for `shift+a`-style combinations, `USKeyboardLayout`.
- **Application:**
  - `VirtualMachineService.screenshot(of:)` and `perform(_:on:)`;
  - the supervisor checks actions against the display and forwards them through the new `MachineControl` port,
    which the runner implements in the worker.
- **XPC:** the daemon reaches a worker over the session the worker opened (`XPCMachineControl`), with
  `WorkerRequest` and `WorkerReply` in the contracts. The worker needs no listener.
- **Virtualization adapter:**
  - a display gets virtio-gpu plus a USB keyboard and pointing device;
  - `VirtualizationMachine` owns the `VZVirtualMachineView`;
  - `InputSynthesizer` makes hardware-shaped events;
  - `DisplayCapture` uses ScreenCaptureKit.
- **Worker:** `MachineWindow` shows the display; closing it only hides it.
- **CLI:** `osmates vm screenshot`, `type`, `key`, `move`, `click`, `drag`, `scroll`.

## Later findings: an agent driving a desktop

The same day, Claude Code drove an Xfce desktop through `osmates mcp`. It found two faults that the integration
test had missed, both now fixed and covered:

- **Typed text lost keys.** A `type` action sent every keystroke in one turn of the main run loop. The view passes
  key events on to the guest later, from the run loop, and the guest received only part of the burst: 41 to 61 of
  the 113 key presses of a 95-character string. `Task.yield()` between keystrokes did not help. A 1 ms pause after
  each keystroke delivered all 113, in order, in 0.24 s, three times out of three. The test had typed four
  characters; `IntegrationTests.DisplayControl` now also types the 95-character string.
- **Screenshots of a small window.** `SCStreamConfiguration.scalesToFit` is false by default, and then the output
  "only scales down". When the window has fewer pixels than the guest display, the display filled only the
  top-left part of the image, and the rest was transparent. The agent saw this once, with the window at about
  1200 × 675 pixels for a 1600 × 900 display. The probe `capture-during-resize.swift` reproduces it: with a window of
  820 × 616 pixels, the test pattern's square came out at (160, 81), 80 × 80, until `scalesToFit` was set. During an
  animated resize, a few captures are off by a few pixels, whether the source rectangle comes from AppKit's frame
  or from the window server's. A zoom gave no wrong capture.

Two observations remain open:

- The pointer does not appear in screenshots, so an agent cannot see where it left it.
- GTK showed a text-selection handle after pointer input, which it does for touch input. The guest may take the
  USB screen-coordinate device, a digitizer, for a touch screen. This is a guess.

## Conclusions

1. **Go for Linux guests.** Screenshots and all keyboard and pointer input work without code in the guest and
   without private API, whatever the window's state. They are in the product, with the integration test as the
   canary.
2. **Go for macOS guests.** The same events work with `VZMacKeyboardConfiguration` and either pointing device. The
   trackpad gives exact positions and is what macOS guests should use.
3. **The events must look like hardware events.** Modifier changes need their device-dependent flag, and mouse
   events need their button number. These details are undocumented, which is why ADR-0011 keeps a canary and a
   guest-agent fallback.
4. **Units depend on the guest.** In Linux, a wheel notch is 12 lines, and a positive line scrolls up. In macOS,
   with natural scrolling, a positive line scrolls down. Engines must translate the domain's direction ("positive
   scrolls down") per guest family.
5. **Provisioning makes macOS guests scriptable.** It takes 30 seconds to a logged-in desktop with SSH, which phase
   2 builds on.

## Follow-up work

- Phase 2, macOS guests in the product: macOS boot, disks and auxiliary storage; install from an IPSW;
  provisioning; trackpad; the macOS scroll direction; and a permanent macOS variant of
  `IntegrationTests.DisplayControl`.
- **Guest agent:** text input that does not depend on the guest's keyboard layout, and the input fallback.
- **Display size:** let the display follow the window (`automaticallyReconfiguresDisplay`) when agents do not
  need fixed coordinates, and report the new size with each screenshot.
- **Feedback for Apple:** ask for a public API for a display's frames and for input events.
