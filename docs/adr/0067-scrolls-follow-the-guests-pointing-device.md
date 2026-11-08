---
status: accepted
date: 2026-10-20
---

# ADR-0067: Agents' scrolls on Virtualization.framework follow the guest's pointing device

## Context

A scroll's units and direction differ per guest (ADR-0011 point 5). A Linux guest takes 12 lines per notch and
scrolls up on a positive line. A macOS guest with the Mac trackpad counts a line as a notch and, with its default
natural scrolling, scrolls down on a positive line. Applying Linux's mapping to a macOS guest sends
`vm scroll --dy 36` as one event of -432 lines, which scrolls up. At the top of a System Settings pane, nothing
moves, even after `vm move`.

The event had no window either. `CGEvent(scrollWheelEvent2Source:)` takes the location of the Mac's pointer, wherever
the person left it, while agents' clicks and moves are events of the machine's window at their point. Apple documents
that the view forwards keyboard and mouse events and that the Mac trackpad carries pointer events and multi-touch
gestures, not how the view places a wheel event or whether a move and a wheel reach the guest in order.

A Mac's mouse wheel sends a line per detent with no phase; a trackpad sends points with phases and momentum. How far a
line moves is the app's choice: Core Graphics counts about 10 pixels a line, a table view a row. On Apple's developer
forums an Apple engineer wrote that the trackpad device "allows gestures in the guests but is not configurable"; the
person asking reported that a guest with it shows no Mouse or Trackpad settings.

## Decision

1. **Pointing device.** `FrameworkPointer` is `trackpad` when the machine's configuration has the Mac trackpad and
   `usb` otherwise, read from the configuration's devices with the keyboard.
2. **Units and direction.**

   | Guest | Lines per notch | Down | Right |
   |---|---|---|---|
   | Linux, USB pointer | 12 | negative line | positive line |
   | macOS, Mac trackpad | 1 | positive line | positive line |

   A part of a line is a whole line, away from zero, and a value within 1e-6 of a whole number of lines is that
   number. On macOS 3 notches are 3 lines, and 0.5 and 1.25 notches are 1 and 2. On Linux, where lines were rounded to
   the nearest, a fraction below one half now turns the wheel a line further: 0.01 notch is 1 line and 0.35 notch 5,
   where they were 0 and 4. Whole numbers of lines and fractions of a half or more keep their values, so whole notches
   and halves do.
3. **The event.** A wheel event in lines, not continuous, with no phase or momentum, as a wheel's detent. It is the
   window's mouse event at the centre of the action's pixel, its Core Graphics event turned into a scroll that
   carries the axis, fixed-point and point deltas of a `CGEvent(scrollWheelEvent2Source:)` and the held modifiers, so
   its window and location are the action's, never the Mac's pointer. The pointer moves to the point first, with no
   pause before the wheel.
4. **The most lines a wheel.** A scroll goes in one wheel event unless it has more lines than the guest takes in
   one; then it goes in wheels of that many lines and the rest, 10 ms apart, as a drag's moves are. The USB pointer
   reports a line to Linux as 10 units of `REL_WHEEL_HI_RES` in a 16-bit field, and Linux adds each report to what
   the last notch left, up to 119 units, in 16 bits too, so its wheels have at most 3264 lines, 272 notches. The Mac
   trackpad took 1000 lines and trapped on 12000, so its wheels have at most 1000 lines, the most notches a scroll
   takes.
5. **Guest settings stay as they are.** The direction assumes the natural scrolling a macOS guest starts with, for
   which the Mac trackpad shows no setting. A user who changes it with `defaults` turns agents' scrolls around too, as
   a Mac's mouse would.
6. **The person's scrolls are untouched.** The window passes the Mac's own events, with their phases.
7. **Canary.** The scroll step of `IntegrationTests.MacOS` joins `IntegrationTests.DisplayControl` as the canary of
   ADR-0011 point 4 for macOS guests. `OSMATES_MACOS_IPSW=latest` runs the suite from the newest restore image this
   Mac supports, through `vm create --image macos`.
8. **Not used.** Pixel, continuous events for macOS: a trackpad's points come with phases and momentum, continuous
   events without them are a shape no device sends, and how the view hands them to the trackpad is not documented.
   Reading the guest's natural scrolling through its agent: a protocol message for a setting the guest does not show
   with this device. A USB pointing device beside the trackpad: macOS 13 and later use the trackpad, so a scroll would
   not change.

## Consequences

- `vm scroll` and `input_actions` scroll macOS machines the way they name. A notch moves a line, as far as the app
  makes it: about 10 points in Finder's list and in System Settings, so a Finder column, about 25 lines wide, takes
  more than 10 notches. Pixel vocabularies, at 100 pixels a notch, move a line per 100 pixels asked, and at least one.
- 1000 notches reach Linux as 1000 notches, where main's one event of 12000 lines wrapped to 92 notches the other
  way, and a macOS guest's worker no longer stops on them.
- Linux guests get the same wheel values for whole notches and halves, a line more where the lines have a fraction
  below one half (0.01 notch is 1 line and 0.35 notch 5, where they were 0 and 4), and their pointer stays at the
  scroll's point.
- A scroll held with Shift reaches the view sideways, as before: AppKit turns a line wheel event with Shift into a
  horizontal one, as it does a Mac mouse's.
- The macOS suite needs about 27 GB for the restore image, which `latest` keeps in `osmatesd`'s image cache, and
  about 27 GiB for the install (macOS 27.0.1); a file adds its copy in the staging bundle while the install runs.
- A macOS update that changes how the view handles synthesized scrolls fails the canary.

## Amendments

- Amends points 4 and 5 of [ADR-0011](0011-display-capture-and-input.md): a scroll is a wheel event of the
  machine's window at the action's point; a part of a line is a whole line, away from zero, and a macOS
  guest's notch is one line, which scrolls down when positive.

Tests: `FrameworkPointerTests`, `FrameworkDevicesTests`, `InputSynthesizerTests`, `aScrollIsAWheelEventOfTheWindowAtItsPoint`, `aLinuxScrollKeepsItsLines`, `aLinuxScrollOfTheMostNotchesGoesInWheelsItsReportHolds`, `aScrollCarriesTheHeldModifiers`, `IntegrationTests.MacOS`, `IntegrationTests.DisplayControl`, `pointerActionsLandOnTheGuestPixel`, `pointerActionsHoldModifiersAndScrollByPartOfANotch`.
