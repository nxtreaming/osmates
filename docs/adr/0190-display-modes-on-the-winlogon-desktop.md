---
status: proposed
date: 2026-11-12
---

# ADR-0190: Windows takes a new display mode at the sign-in screen and UAC prompts from a LocalSystem helper on the Winlogon desktop

## Context

`display/set` has the user's session helper set the mode and write the scale
([ADR-0044](0044-display-follows-the-window.md) point 5). Nobody signed in, or a secure desktop that refuses the helper,
is `-32008`, and the change waits for the next sign-in, unlock or closed prompt (point 6). ADR-0044's probe found that
the lock screen took a mode and the elevation prompt refused it, and that Windows' welcome screen after a sign-in holds
the secure desktop for up to about 4 seconds. Its alternatives set aside a LocalSystem helper on the Winlogon desktop
until a probe proved it.

The login screen's helper of [ADR-0145](0145-windows-login-waits-for-password-focus.md) already runs on that desktop:
the service's token, moved to the console session with `SetTokenInformation` and `TokenSessionId`, started as
`session <pipe> logon` with `CreateProcessAsUserW` on `winsta0\winlogon`, a pipe only LocalSystem opens, one request,
then it exits.

What Microsoft documents, and which this decision relies on:

- `SetDisplayConfig` and `QueryDisplayConfig` answer `ERROR_ACCESS_DENIED` to a caller without access to the console
  session, as a process not on the current desktop or in a remote session.
- Winlogon is the input desktop while a user signs in and while a User Account Control dialog is open; its security
  descriptor admits LocalSystem.
- `OpenInputDesktop` opens the desktop that receives input, `GetThreadDesktop` gives a thread's own, and
  `GetUserObjectInformationW` with `UOI_NAME` names either. A thread that does not call `SetThreadDesktop` connects to
  the desktop `STARTUPINFO`'s `lpDesktop` names.
- `SetThreadExecutionState` with `ES_DISPLAY_REQUIRED` turns the display on.
- `Win8DpiScaling` and `LogPixels` are the user's, in `HKEY_CURRENT_USER`; LocalSystem's is not a user's.

## Decision

1. **Route.** `display/set` in Windows, after ADR-0044's checks of the size:
   - A user signed in at the console: the user's session helper, as before. When `SetDisplayConfig` answers it
     `ERROR_ACCESS_DENIED`, another desktop has the input: the agent asks the Winlogon helper for the mode, then the
     user's helper again, which finds the mode shown, writes the scale when it differs and reads the session's DPI.
     The lock screen keeps the user's helper first; only that refusal brings the Winlogon helper.
   - Nobody signed in and the login screen showing, by the rule of `session/state`
     ([ADR-0041](0041-programs-on-the-users-desktop.md) point 14): the Winlogon helper alone. The answer has the mode,
     the login screen's DPI and the scale asked for, which the next sign-in's `display/set` gives the account
     (ADR-0044 point 7).
   - Nobody signed in and no login screen, or no session at the console: `-32008`, as before.

   A refusal on the way, and a Winlogon helper that fails, is a `-32008` without data that gives the reason, so the
   change waits for a desktop as it did before and the worker logs why.
2. **The helper's request.** ADR-0145's helper takes a third request, `display`, with `width` and `height` alone:
   640 to 8192 by 480 to 8192, no other field. A user's helper refuses it, and ADR-0145's helper refuses a user's
   `display`, which carries a scale.
3. **On Winlogon.** The helper turns the display on, then every 100 ms for 2 seconds:
   - names its own desktop and the input desktop; unless both are Winlogon it stops and answers `-32008`, the
     Winlogon desktop does not have the input;
   - answers once the GPU's path alone shows the mode, without setting a mode already shown;
   - sets the mode with `SetDisplayConfig`, the source mode and ADR-0044's flags; `ERROR_ACCESS_DENIED` answers
     `-32008`, Windows refuses the mode on the Winlogon desktop.

   Its answer is the mode and `GetDpiForSystem` in a system-aware thread. It writes no registry value, creates no
   window, starts nothing and exits after its answer.
4. **Checks.** The agent takes only an answer of the mode it asked for, at 96 to 480 DPI; `logon_wire` reads both the
   request and the answer, and the `agent_helper_wire` fuzz target reads them in every frame. The helper gets 10
   seconds to connect and 5 to answer, then the agent ends it. One display change runs on Winlogon at a time, and
   another fails as point 1 says; it does not share the focus and layout reads' turn, so a resize and a sign-in's
   reads do not refuse each other.
5. **Host.** Unchanged: the answer is `display/set`'s, and a `-32008` still waits for a user's desktop. The Windows
   suite's `display` step resizes at the login screen and during an elevation prompt.

## Consequences

- `vm resize`, `vm_resize` and the window resize Windows at the sign-in screen, at a UAC prompt and at the welcome
  screen after a sign-in, without waiting for the user's desktop. The scale still comes from a user's desktop.
- A change at a UAC prompt starts three processes in the console session, the user's helper twice and the Winlogon
  helper once; one at the login screen starts one.
- A LocalSystem process runs on the secure desktop for each such change, at most 15 seconds and one at a time. It
  reads and sets the GPU's mode and nothing else, and only LocalSystem reaches its pipe.
- A scale asked for at the login screen applies from the second sign-in, as ADR-0044 point 7 says; the answer says
  Windows draws at the login screen's 100%.
- A change that comes while no session has the console, or in the moment a sign-out leaves, still waits for the next
  sign-in: the host takes a waiting change up again on a user's desktop only.
- The sign-in's retries for the welcome screen (ADR-0044 point 5) stay for a Winlogon helper that is refused too.
- A Windows build whose Winlogon refuses `SetDisplayConfig` to LocalSystem answers `-32008` as before, and this
  decision is revisited with `ChangeDisplaySettingsExW`.

## Alternatives

`ChangeDisplaySettingsExW` with `CDS_UPDATEREGISTRY`, the older API with the same rule for the input desktop, which
would keep two ways to set a mode; a helper that stays on Winlogon and follows the input desktop, a privileged process
for as long as a prompt shows, for a change that comes a few times a minute at most; `SetThreadDesktop` from the
service, whose session 0 has its own window station and which should not reach an interactive desktop; writing the
user's scale from the Winlogon helper, whose `HKEY_CURRENT_USER` is LocalSystem's; starting the Winlogon helper first
whenever `consent.exe` runs, which misses the welcome screen, where the user's helper's refusal is Windows' own word
that another desktop has the input.

Tests: `display::winlogon::tests`, `logon_wire::tests`, `each_helper_serves_its_own_requests`,
`one_read_and_one_display_change_at_a_time`, `the_display_seed_reaches_the_helpers_request_and_the_agents_answer`,
`replays_every_corpus`, `IntegrationTests.Windows` (`display`).
