# ADR-0037: Signing in waits for the login screen to stand still

- Status: accepted. Amends [ADR-0034](0034-signing-in.md), point 2.
  Amended by [ADR-0071](0071-guest-programs-outlive-a-silent-agent.md): a display macOS does not draw is signed in to
  with fixed waits, 1 second before Control and 3 after.
  Points 1, 2 and 4 are amended by
  [ADR-0145](0145-a-windows-sign-in-types-once-the-login-screens-password-box-has-the-keyboard.md):
  they hold for macOS and for a Windows guest whose agent does not answer; a Windows guest whose agent answers waits
  for its password box's focus instead.
- Date: 2026-10-09
- Evidence: `VirtualMachineSupervisorTests` (`signsInToMacOSAfterTheScreenStandsStill`,
  `aWindowsGuestWithoutAnAgentKeepsTheFrameWaits`), and for ADR-0071's amendment
  `VirtualMachineSupervisorAnswerTests.signsInWithFixedWaitsWhileUndrawn`; `IntegrationTests.Windows`

## Context

`signIn` pressed Control, waited one second and typed the password (ADR-0034). On Windows 11 build 26300, just
after it starts, the lock screen's curtain takes longer than that to lift. The password went to the screen while the
curtain moved, and the password box stayed empty: one sign-in in three failed when it began as the guest agent
connected. Keys that come while the login screen still draws itself are lost the same way.

## Decision

1. Before Control, `signIn` waits until the screen's frame count stands still for 300 ms, at most 10 seconds.
2. After Control, it waits for the frame count to change, at most 10 seconds, then to stand still for 300 ms, at
   most 10 seconds, and types the password then.
3. 300 ms is shorter than the blink of a caret, so a password box with a blinking caret stands still in between.
4. Each wait that runs out goes on to the next step: a screen that does not change after Control already shows the
   password box.

## Consequences

- Ten sign-ins in a row, each begun as the agent connected, were verified, where one in three had failed.
- A sign-in takes up to 3 seconds more, while the screen settles.
- It relies on frame counts (ADR-0035), so a machine without a display cannot be signed in to, as before.
