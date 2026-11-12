---
status: accepted
date: 2026-10-08
---

# ADR-0034: OSMates types the account's password, and never on a guess

## Context

A Windows machine asks for its password from its second start on, and a macOS one when its screen locks. An
agent that is given the password leaks it into its transcript. A password typed while nobody asks for one goes to
whatever has the keyboard.

## Decision

1. **Keychain.** The password of a macOS or Windows machine stays in the user's Keychain after the machine is
   created, under the machine's identifier. `osmates vm password` sets it for a machine whose password changed.
   Linux machines from the library have none.
2. **Typing.** `signIn` presses Control, which lifts the lock screen and types nothing, waits a second, types the
   password on the US layout and presses Return. A password the US layout cannot type is refused.
3. **What the guest tells.** `session/state` of the agent (ADR-0032) gives the user at the screen, whether the
   login screen shows, and whether the screen is locked when the system can tell:
   - Windows: the session's user and flags, from Remote Desktop Services.
   - Linux: logind's first seat.
   - macOS: the console user. macOS has no public way to ask whether the screen is locked, so that is unknown.
4. **Never on a guess.** Nothing is typed when the guest reports the account signed in at an unlocked screen.
   When someone is signed in and the lock is unknown, nothing is typed either, unless the caller says the screen
   is locked: `--locked`, or `locked` of `vm_sign_in`. An agent looks at the screen first.
5. **Result.** The result is a verification (ADR-0035):
   - verified, when the agent then reports the account signed in at an unlocked screen, or a login screen gave
     way to a user;
   - unverified, when the guest cannot tell, or no agent answers;
   - failed, when the agent still reports no one signed in after 20 seconds.
   The password is in no result, log or event.

## Consequences

- An agent signs in to Windows without seeing the password, and knows whether it worked.
- At a macOS lock screen the caller has to say that it is one, and the result is unverified.
- A password that the US layout cannot type has to be typed by the user.
- Deleting a machine deletes its Keychain item.

## Amendments

- Point 2 is amended by [ADR-0037](0037-sign-in-waits-for-the-screen.md): sign-in waits for the screen before typing.
- Points 3 and 4 are amended by [ADR-0041](0041-programs-on-the-users-desktop.md): Windows reports a login screen only when nobody is signed in and LogonUI runs in the console session; sign-in types nothing while no user or login screen is reported.
- Point 3 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): Windows' `session/state` also gives its offset from UTC, which the worker
  keeps the machine's clock at.
- [ADR-0081](0081-macos-accessibility-tree.md) adds to point 3: macOS's `session/state` says whether the session helper of the user at the
  screen is allowed to use accessibility features, `allowed` or `notAllowed`, and leaves it out without a
  helper.
- Point 2 is amended by [ADR-0115](0115-windows-installation-media-and-regional-settings.md): the worker types the password on the guest's layout, and passes on its
  refusal.
- Point 2 is amended by [ADR-0145](0145-windows-login-waits-for-password-focus.md): a Windows guest whose agent answers is typed to once its login
  screen's password box has the keyboard, after Control+A, and nothing is typed when it does not get it
  within 60 seconds.
- Point 3 is amended by [ADR-0136](0136-debian-desktop-creation-with-xfce.md): Linux's `session/state` is graphical while a display manager is enabled,
  and shows a login screen until a user's graphical session is active.
- Amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: a paired Mac asks for Sign In of a macOS or Windows machine on its `/v1/events`
  connection; `osmatesd` serves it as the person through `asDevice`, types the password this Mac keeps, records it by
  the Mac and answers with the verification's status or why it failed. The device never sends or sees a password.
- Point 3 is amended by [ADR-0177](0177-macos-guests-short-of-memory-after-an-update.md) on 2026-11-11: macOS's
  `session/state` also gives `usableMemory`, `hw.memsize_usable` in bytes, only as a whole 64-bit value above zero; the
  host closes the connection on zero or anything else.

Tests: `VirtualMachineSupervisorTests`, `MachineLibraryTests`, `IntegrationTests.Windows`, `IntegrationTests.MacOS`.
