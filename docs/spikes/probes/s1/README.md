# Spike S1 probes

Single-file programs that answered the platform questions of [spike S1](../../2026-10-07-s1-display-and-input.md).
The behaviour the product depends on is kept by `IntegrationTests.DisplayControl`; these probes cover what that
test does not: window states, delivery paths that do not work, and the macOS guest. They are evidence, not product
code, and are kept as they were run.

Build one with `swiftc -O -o probe <file>.swift` and sign it with
`codesign --force --sign - --entitlements ent.plist probe`.

| File | Arguments | Checks |
|---|---|---|
| `linux-input-and-window-states.swift` | `<test guest> <work dir> <points per pixel>` | keys and pointer through the view's responder methods and through `NSWindow.sendEvent`; capture and keys with the window ordered out and minimised |
| `linux-capture-and-scroll.swift` | `<test guest> <work dir> <points per pixel> [never-shown]` | cropped capture at guest size; scroll event variants; a window that was never shown; a half-size window |
| `linux-modifiers-buttons-timing.swift` | `<test guest> <work dir> 1` | modifier changes with and without device-dependent flags; right and middle buttons; repeated keys without delays |
| `linux-button-positions.swift` | `<test guest> <work dir> 1` | positions of right, middle and left clicks with button numbers set |
| `capture-during-resize.swift` | `<test guest> <work dir>` | capture with a window smaller than the display, with and without `scalesToFit`; captures during animated resizes and zooms, with the source rectangle from AppKit's frame and from the window server's |
| `macos-input.swift` | `install <ipsw> <bundle>`, then `run <bundle> trackpad` or `run <bundle> usb` | installs macOS from an IPSW, provisions a user with automatic login and SSH, then checks keys, pointer and scrolling through SSH in the guest |

The test guest is `.cache/guest-images/test-guest`, built by `scripts/make-test-guest.sh`.
