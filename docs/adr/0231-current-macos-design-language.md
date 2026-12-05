---
status: accepted
date: 2026-12-05
---

# ADR-0231: Native means the current macOS design language, with Liquid Glass on controls and bars

## Context

- [ADR-0155](0155-library-window-and-shared-engine.md) point 16 kept Liquid Glass "only where the system puts it", and
  the interface check rejected every drawn shape, `ConcentricRectangle` included. Read as "use defaults", the rules
  gave screens of default controls in grey forms, which look dated next to Apple's own apps on macOS 26 and 27.
- Apple's guidance for macOS 26 and 27:
  - "Liquid Glass forms a distinct functional layer for controls and navigation elements ... that floats above the
    content layer." "Don't use Liquid Glass in the content layer." (HIG, Materials)
  - Group nearby glass in one container, since "glass can not sample other glass" (WWDC25 session 323).
  - A shape near a window's edge is concentric with it (WWDC25 session 356).
  - Extra large controls are for "the actions that people launch your app to get done" (WWDC25 session 310).
  - An app built with Xcode 27 can no longer opt out of the new design (WWDC26 session 102).
- `glassEffect`, `GlassEffectContainer`, `.glass`, `.glassProminent`, `ConcentricRectangle`, `.rect(corners:)` with
  `.concentric`, `safeAreaBar` and `buttonSizing` are public SwiftUI API from macOS 26.0, inside the 26.4 floor
  ([ADR-0221](0221-current-and-previous-macos.md)). AppKit's `cornerConfiguration`, `textInputBorderShape`,
  `.textFieldStyle(.bordered)` and `.pickerStyle(.tabs)` are macOS 27's.
- On macOS 27.0.1, `.controlSize(.extraLarge)` lays out a button at 36 points against 28 for `.large`, although its
  documentation still says it resolves to large outside visionOS.

## Decision

1. **Native means current.** The app and the worker use the design language of the newest macOS they run on, through
   public API, and each screen is held next to Apple's own apps on the same macOS. Composing system controls with care
   is expected; re-creating one is not.
2. **Glass is the controls and navigation layer.** System bars and sheets, the glass button styles, and `glassEffect`
   on custom controls inside a `GlassEffectContainer`. Content sits on the window's own background: no glass or
   material cards, no glass on glass, no imitation glass.
3. **Corners come from their container:** `ConcentricRectangle`, `.rect(corners: .concentric(minimum:))` and
   `containerShape`, never a fixed radius.
4. **Primary flows use large controls:** extra large in setup, onboarding and empty states, one prominent action per
   view, and a choice between a few options as toggle buttons. [Code conventions](../development/conventions.md#interface-conventions)
   keeps the working list.
5. **A screen starts from a specimen.** A new or redone screen compares 2 to 4 variants of system controls in light
   and dark before it is built, and its pull request carries the variants, the choice and a screenshot beside the
   closest Apple app screen.
6. **The check follows.** `scripts/check/check-interface.sh` takes the concentric shapes and the glass APIs, and
   rejects a fixed radius in each API's form, shadows, gradients and blurs.

## Consequences

- A search can't tell a control from content, so review alone holds where glass goes.
- Screens built under the old rules stay as they are until each is redone.
- Screenshots from macOS 27 don't prove 26.4: window corner radii differ, and extra large controls are measured on 27
  only.
- A custom piece needs a look under Reduce Transparency, Increase Contrast and, on macOS 27, Show Borders, which system
  controls handle by themselves.

## Alternatives

- Keep glass "only where the system puts it": the rule behind the dated screens.
- A check for glass on content: a search sees a modifier, not the layer it sits in.
