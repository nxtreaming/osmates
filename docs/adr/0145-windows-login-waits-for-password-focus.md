---
status: accepted
date: 2026-11-01
---

# ADR-0145: A Windows sign-in types once the login screen's password box has the keyboard

## Context

`signIn` waits for the screen's frames to stand still, presses Control, waits for a change and for stillness again,
and types (ADR-0037). Right after a cold boot Windows shows 1.4 to 1.9 seconds of black without a new frame, so the
first wait passes and the keys go to a screen that takes none. A `vm sign-in` the moment `vm info` reported the login
screen lost the password every time, and Windows logged no failed logon: LogonUI never took the keys. Waiting for the
screen to finish drawing passed only sometimes; the other runs ended at "The password is incorrect", so part of the
password reached LogonUI and part did not. A frame count does not say when LogonUI takes keys.

No key takes LogonUI back to its curtain, and Escape leaves the text in the password box, so a sign-in cannot start
over from a known state. After a refused password LogonUI shows "The password is incorrect" with OK focused and no
password box.

The agent reports the login screen while nobody is signed in and LogonUI runs in the console session (ADR-0041 point
14), its black and curtain phases included. Its session helpers run as the console's user, with the token of
`WTSQueryUserToken`, on `winsta0\default`. At the login screen there is no user token.

What Microsoft documents, and which this decision relies on:

- Winsta0 has the desktops Default, ScreenSaver and Winlogon. Winlogon is the input desktop while a user logs on and
  while a User Account Control dialog is open, and its security descriptor admits a restricted set of accounts,
  LocalSystem among them. Window messages pass only between processes on the same desktop.
- The logon screen runs at a higher integrity level than other processes. UI under the system integrity level is
  reachable only from a process launched in the UAC desktop under SYSTEM; uiAccess has no effect there.
- `CreateProcessAsUserW` runs the process in the token's session, which `SetTokenInformation` with `TokenSessionId`
  changes. That needs the Act As Part Of the Operating System privilege, which LocalSystem holds enabled; the call
  enables the other privileges it needs for its duration.
- A thread that does not call `SetThreadDesktop` and inherits no desktop connects to the desktop `lpDesktop` names, so
  every thread of a process created on `winsta0\winlogon` is there.
- A LocalSystem service should not create a window on an interactive desktop, nor reach it with `OpenWindowStation`
  or `GetThreadDesktop`.
- `IsPassword` marks an element that holds protected content or a password. `AutomationId` is not guaranteed stable
  across builds and `Name` is localized. `IsOffscreen` is not affected by occlusion.
- `OpenInputDesktop` opens the desktop that receives input.

## Decision

1. **`login/focus`.** Params: `waitMs`, 0 to 10000. The answer's `focus` is:
   - `passwordBox`: UI Automation's focused element belongs to LogonUI, has `IsPassword` and `IsEnabled` and is not
     offscreen, and Winlogon is the input desktop;
   - `textBox`: the same without `IsPassword`, an edit control whose value is not read-only, as a user name box;
   - `otherControl`: another element of LogonUI has the focus, as OK does after a refused password;
   - `nothing`: no element of LogonUI has it, Winlogon is not the input desktop, or no session has the console.

   It answers as soon as it reads `passwordBox` or `textBox`, or at the end of the wait with the last reading; with no
   session at the console it answers `nothing` at once, since no helper can start. Linux and macOS answer `-32007`.
   One read runs at a time; another that comes meanwhile is answered `-32003`. It is a method of its own:
   `session/state` is the heartbeat and part of the machine's events, and this read starts a process.
2. **The login screen's helper.** The agent duplicates its own token as a primary token, with `TOKEN_ADJUST_DEFAULT`
   and `TOKEN_ADJUST_SESSIONID` beside the access `CreateProcessAsUserW` needs, sets its session to the console's, and
   starts its executable as `session <pipe> logon` with `CreateProcessAsUserW` on `winsta0\winlogon`, inheriting
   nothing. The pipe is ADR-0041's; with LocalSystem as the token's user its DACL admits LocalSystem alone. The helper
   serves the focus read and nothing else, creates no window, starts nothing, and exits after its answer. The agent
   gives it until 10 seconds after the launch began to connect and take the request, and the wait plus 5 seconds to
   answer, then ends it. `CreateEnvironmentBlock` and `CreateProcessAsUserW` take no timeout and run before these
   waits, so the launch itself has no bound of the agent's; while it lasts, point 1's one read at a time holds, and the
   host stops waiting after point 4's time.
3. **The read.** On its main thread the helper uses the agent's UI Automation client of ADR-0058, in the MTA. Every
   100 ms: the input desktop's name from `OpenInputDesktop` and `GetUserObjectInformationW`, then
   `GetFocusedElementBuildCache` within 1 second, then point 1's rule, where LogonUI is a `LogonUI.exe` in the helper's
   session. The answer uses only `IsPassword`, the control type, the value pattern's `IsReadOnly`, `IsEnabled`,
   `IsOffscreen` and `ProcessId`; `Name`, `AutomationId` and `HasKeyboardFocus` come with ADR-0058's cache request but
   play no part in it, and `ClassName` is not fetched. A reading that times out, or whose element is gone, is
   `nothing`; any other failure answers `-32000` with the system's code.
4. **Host.** `GuestRequest.loginFocus(wait:)`, at most 10 seconds, and `GuestReply.loginFocus` with `LoginFocus`,
   an agent session's read as `session/state` is, audited with its wait and the answer. `GuestAgentClient` waits the
   wait and 20 seconds, and closes the connection on a value it does not know (ADR-0102). Failures keep their existing
   errors; `-32003` is `guestAgentBusy`.
5. **Signing in to Windows.** When the agent answered `session/state`, after the checks of ADR-0034 point 4 and
   ADR-0041 point 14, each round of `signIn` presses Control, which lifts the curtain and types nothing, and reads the
   focus with a wait of 3 seconds. At `passwordBox` it presses Control+A, which the worker sends to the A of the
   guest's layout, so the password replaces what the box held, and types the password and Return in the same request
   ([ADR-0115](0115-windows-installation-media-and-regional-settings.md)).
   Otherwise it reads `session/state` and ends when someone is signed in or no login or lock screen shows. A round
   lasts at least its 3 seconds, so a guest that answers early does not set the pace of the presses. A `textBox` does
   not end the rounds: a password typed into a user name box would show as the name. After 60 seconds without
   `passwordBox` nothing is typed, and the result is unverified, saying what kept the keyboard. A read that
   fails fails the sign-in, with nothing typed. The login screen and a signed-in user's lock screen take the same
   rounds.
6. **Where the frames still decide.** macOS, and a Windows guest whose agent does not answer, as an imported one before
   its agent is installed ([ADR-0117](0117-imported-windows-machines-keep-system-uuid.md)), keep
   ADR-0037's waits; the latter's result stays unverified.
7. **A refused password.** OK keeps the keyboard, so the next sign-in types nothing and says to dismiss the message. A
   throwaway run keeps its three attempts, for a sign-in that comes through late or a password box left holding text,
   and now types a refused password once.
8. **Suites.** The Windows suite's runner and the release soak sign in once. A sign-in that is not verified fails the
   step or the cycle. The suite's `stops` step checks point 7 at the login screen: with a wrong password kept through
   `vm password` the sign-in fails, the next types nothing and says another control has the keyboard, and after Return
   and the right password the step signs in. The right password is kept again also when the check throws.
9. **Text typed at the login screen.** LogonUI takes its curtain back after about 35 seconds without a key, and the
   keys that lift it never reach a box, so a request of a client or an agent session that types text, as `vm type`,
   `type_text` and `input_actions`, on a Windows machine whose agent reports the login screen, or a signed-in user's
   locked screen, first takes point 5's rounds of Control and focus reads. At `passwordBox` or `textBox` it types as
   asked, into the box that has the keyboard, so a user name goes into a user name box; once someone is signed in or
   no login screen shows, it types as asked too. After 60 seconds with neither it types nothing and fails with
   `loginScreenKeptKeys`, which says whether another control kept the keyboard. Keys without text, the window's own
   keys and OSMates' own typing go as before, and so does a machine whose agent does not answer. The suite's
   `idle-keys` step types the password with plain `vm type` after 65 seconds without input, when the curtain is back,
   and it signs in.

## Consequences

- A sign-in's keys reach Windows' login screen only once its password box has the keyboard, and typed text only once
  one of its text boxes has, whatever the host's load. A box of another program, as the credential prompt of User
  Account Control on the same desktop, never counts.
- Text typed at the login screen takes a Control and a focus read first, about a second, and each part `vm type
  --method keys` sends takes one. It goes into a user name box as into the password box; while a control that takes
  no text, as OK after a refused password, keeps the keyboard, it waits 60 seconds and is refused.
- A sign-in at a login screen that still draws itself takes up to 60 seconds more, and each round starts a process in
  the guest.
- The boxes are found by `IsPassword` and the control type, so the read does not change with the display language. A
  Windows build that draws its boxes another way answers `otherControl` or `nothing`, and nothing is typed.
- Once created, a LocalSystem process runs on the Winlogon desktop for at most its read's wait, 10 seconds at most,
  and 15 seconds more, one at a time; a sign-in's reads wait 3 seconds. A launch that hangs inside Windows holds the
  read, and the next reads answer `-32003`, until it returns (point 2). It has no window, starts nothing, and only
  LocalSystem reaches its pipe. Its executable is the service's own.
- After a refused password the person or agent dismisses the message; OSMates presses no Return on a guess.
- A read whose session ends meanwhile, as at a sign-out, answers `-32000` ("the session helper closed the pipe"), and a
  sign-in fails with it, with nothing typed.
- The sign-in issue is fixed, and the suites no longer try a sign-in again.

## Amendments

- This decision changes [ADR-0032](0032-agent-protocol-2.md): adds `login/focus`, which the Linux and macOS agents answer with `-32007`;
- This decision changes point 2 of [ADR-0034](0034-signing-in.md) and points 1, 2 and 4 of
  [ADR-0037](0037-sign-in-waits-for-the-screen.md): a Windows guest whose agent answers is typed to once its password
  box has the keyboard, without the waits for its frames;
- This decision changes points 4 and 13 of [ADR-0041](0041-programs-on-the-users-desktop.md): a third helper, as LocalSystem on the
  Winlogon desktop; after a refused password the next sign-in types nothing;
- This decision changes point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md) and point 4 of
  [ADR-0118](0118-windows-overnight-soak-before-release.md): the runner signs in once, and a
  sign-in that is not verified fails its step or cycle; the suite's `stops` checks a refused password;
- This decision changes point 8 of [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): the agent's library gains
  `logon_wire`, the login screen helper's request and answer, which `agent_helper_wire` reads in every frame.
- [ADR-0145](0145-windows-login-waits-for-password-focus.md) changes point 2 on 2026-11-06: the helper serves a second request, `keyboard`, the layout
  `keyboard/layout` answers while nobody is signed in
  ([ADR-0115](0115-windows-installation-media-and-regional-settings.md)
  point 8), read as the session helper reads a desktop's, with nothing loaded; one read of either kind runs at a time,
  and it answers within 5 seconds of its request.
- Point 2 is amended by [ADR-0190](0190-display-modes-on-the-winlogon-desktop.md) (2026-11-12): the helper serves a
  third request, `display`, a mode without a scale, which it sets only while Winlogon is its desktop and the input
  desktop; one display change runs at a time, apart from the reads' turn, and it answers within 5 seconds of its
  request.
