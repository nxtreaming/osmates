---
status: accepted
date: 2026-10-07
---

# ADR-0011: Agents see and control a machine through its display window

## Context

Agents need a machine's screen and its keyboard and pointer. Virtualization.framework has no public API to read a
display's framebuffer or to inject input. Private SPI offers both (`_VZVNCServer`, `_VZKeyEvent`), and ADR-0002
rules it out.

`VZCustomVirtioDevice` (macOS 27) cannot implement a virtio-input device: the driver selects what it reads by
writing to the device's configuration space, and the API offers no callback for those writes.

Checks with a Linux guest that reports its input events with evtest established:

- **Capture.** ScreenCaptureKit captures the part of the worker's own window that shows the display, at the
  guest's pixel size. It works whether the window is visible, hidden, minimised or was never shown, and needs no
  Screen Recording permission.
- **Input.** AppKit events sent to `VZVirtualMachineView`'s responder methods reach the guest's USB keyboard and
  pointing device. That covers keys, modifiers, absolute pointer moves, all three buttons, drags, and vertical and
  horizontal scrolling, also with the window hidden. `NSWindow.sendEvent(_:)` delivers keys but not pointer events.
- **What the events must look like.** The events have to be shaped like hardware events:
  - a modifier change has to carry its key's device-dependent flag, for example `NX_DEVICELSHIFTKEYMASK`, or it is
    ignored;
  - a mouse event has to carry its button number, or every button arrives as the left one.

## Decision

1. **Devices.** A Linux machine with a display (`VirtualMachineSpec.display`) gets a virtio-gpu display of exactly
   that size, a USB keyboard and a USB screen-coordinate pointing device. A macOS machine will get a Mac display, a
   Mac keyboard and a Mac trackpad, which were shown to work the same way. `automaticallyReconfiguresDisplay`
   is off, so a screenshot pixel is a guest pixel.
2. **Window.** The worker shows the display in a window it owns. Closing the window hides it; the machine and its
   control keep working.
3. **Screenshots.** ScreenCaptureKit captures the view's area of the worker's own window
   (`SCShareableContent.currentProcess`, `SCScreenshotManager`), at the display's size, and encodes it as PNG.
   `scalesToFit` is on, so that a window with fewer pixels than the display still fills the image.
4. **Input.** AppKit events, shaped like hardware events, go to the view's responder methods (`InputSynthesizer`).
   Each keystroke is followed by a 1 ms pause, because the guest loses part of a burst of keystrokes sent in one
   turn of the run loop. This uses public API in a way Virtualization.framework does not document, so ADR-0002's
   conditions apply:
   - `IntegrationTests.DisplayControl` is the canary and runs on every macOS beta;
   - the fallback is input through the guest agent (uinput on Linux, CGEvent on macOS);
   - this ADR is the record.
5. **Coordinates and units.** Actions use guest pixels from the top-left corner, the same coordinates as
   screenshots. A scroll is measured in wheel notches, and a positive value scrolls down. The engine translates
   notches per guest family:
   - a Linux guest gets 12 lines per notch, which it reads as 120 units of `REL_WHEEL_HI_RES`, and a positive line
     scrolls it up;
   - a macOS guest with its default natural scrolling counts one line as one notch, and a positive line scrolls
     it down.

   Text is typed as keystrokes on a US layout.
6. **Reaching the worker.** The supervisor reaches a worker through the XPC session the worker opened (the
   `MachineControl` port), so the worker has no listener of its own.
7. **Adapter scope.** The Virtualization adapter uses AppKit and ScreenCaptureKit, because both are part of
   operating a `VZVirtualMachineView`. This refines ADR-0004: an adapter covers one technology area.

## Consequences

- Agents can see and drive any guest that drives virtio-gpu and USB HID, without code in the guest.
- A guest that uses another keyboard layout receives US keystrokes, and its text changes. The guest agent will
  type text directly.
- Input and capture depend on the worker's window existing, though not on it being visible.
- If a macOS update changes how the view handles synthesised events, the canary fails, and input moves to the
  guest agent until the change is understood.

## Amendments

- Point 5 is amended by [ADR-0044](0044-display-follows-the-window.md) on the engine: coordinates are guest
  pixels of what the display shows when the action runs.
- Points 1 and 3 are amended by [ADR-0048](0048-the-machine-window.md): a Virtualization.framework display
  takes the size its window or `vm resize` asks for, and screenshots and input use the size it shows.
- Point 4 is amended by [ADR-0054](0054-keyboard-shortcuts-and-layouts.md): a Linux guest gets events made
  from the window's key transitions, and agents' keys its USB keyboard drops are refused.
- Point 4 is amended by [ADR-0066](0066-keys-at-a-measured-pace.md): each change of the keyboard takes a turn
  a key interval after the turn before, where a keystroke went whole with 1 ms after it.
- Points 4 and 5 are amended by [ADR-0067](0067-scrolls-follow-the-guests-pointing-device.md) for scrolls: a
  scroll is a wheel event of the window at its point; a part of a line is a whole line, away from zero, and a
  macOS guest's notch is one line.
- Point 3 is amended by [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): a capture waits at most 10
  seconds, a window the stream gives nothing of is read by captures, and a display counts as seen only while
  macOS draws it.
- Point 1 is amended by [ADR-0079](0079-snapshots-and-machine-settings.md) point 13: Virtualization.framework
  loads the saved memory of a Linux guest only while the guest drives the USB controller its keyboard and
  pointer use, so such memory is refused before it is saved when the guest has no driver for it.
- Point 5 is amended by
  [ADR-0115](0115-windows-installation-media-and-regional-settings.md):
  text is typed on the guest's keyboard layout as one engine action.
- Points 1 and 4 are amended by [ADR-0175](0175-accelerated-linux-input-through-the-agent.md): a Linux machine with 3D
  acceleration has no framework view, USB keyboard or pointing device, and actions go to the guest agent's keyboard
  and tablet as Linux input events.

Tests: `IntegrationTests.DisplayControl`.
