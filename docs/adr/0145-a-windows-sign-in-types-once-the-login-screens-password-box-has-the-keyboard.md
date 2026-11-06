# ADR-0145: A Windows sign-in types once the login screen's password box has the keyboard

- Status: proposed. Roadmap FX-80, which closes FX-14. Accepted once `vm sign-in`, run the moment `vm info` reports the
  login screen after a cold boot, is verified 6 times in 6 at host load 28 to 60 on a clone of the current Windows
  base, and the group run's Windows sign-ins pass at their first call. Amends:
  - [ADR-0032](0032-agent-protocol-2.md): adds `login/focus`, which the Linux and macOS agents answer with `-32007`;
  - point 2 of [ADR-0034](0034-signing-in.md) and points 1, 2 and 4 of
    [ADR-0037](0037-sign-in-waits-for-the-screen.md): a Windows guest whose agent answers is typed to once its password
    box has the keyboard, without the waits for its frames;
  - points 4 and 13 of [ADR-0041](0041-programs-on-the-users-desktop.md): a third helper, as LocalSystem on the
    Winlogon desktop; after a refused password the next sign-in types nothing;
  - point 1 of [ADR-0055](0055-windows-suite-on-a-base-install.md) and point 4 of
    [ADR-0118](0118-every-release-passes-a-nights-soak-of-windows-on-the-engine.md): the runner signs in once, and a
    sign-in that is not verified fails its step or cycle; the suite's `stops` checks a refused password;
  - point 8 of [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md): the agent's library gains
    `logon_wire`, the login screen helper's request and answer, which `agent_helper_wire` reads in every frame.
  Point 2 is amended on 2026-11-06 for roadmap FX-140: the helper serves a second request, `keyboard`, the layout
  `keyboard/layout` answers while nobody is signed in
  ([ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md)
  point 8), read as the session helper reads a desktop's, with nothing loaded; one read of either kind runs at a time,
  and it answers within 5 seconds of its request.
- Date: 2026-11-01; implemented 2026-11-03.
- Evidence: the agent's tests (`cd osmates-agent && cargo test`: `classifies_the_login_screens_focus`,
  `login_focus_takes_waits_of_at_most_ten_seconds`, `login_focus_is_unavailable_outside_windows`,
  `one_login_focus_at_a_time`, `each_helper_serves_its_own_requests`,
  `the_helper_takes_the_focus_and_the_keyboard_alone`,
  `the_login_screens_answer_is_checked`, `the_login_seed_reaches_the_helpers_request_and_the_agents_answer`,
  `replays_every_corpus`, `every_method_refuses_unknown_fields`), a coverage-guided campaign of 300 seconds a target
  (`make fuzz FUZZ_TARGETS=agent_helper_wire,agent_frame FUZZ_SECONDS=300`, 2026-11-04) with no finding:
  `agent_helper_wire` 5,958,943 inputs (coverage 2639), `agent_frame` 6,818,642 (1525), its Windows test
  `reads_the_password_box_as_localsystem` run in a guest as LocalSystem with the password box shown, and the unit plan
  (`VirtualMachineSupervisorTests`, `VirtualMachineSupervisorAnswerTests`, `VirtualMachineSupervisorTypingTests`,
  `JobQueueTests`, `GuestAgentClientLoginFocusTests`, `GuestAgentFuzzTests`, `GuestRequestTests`, `AgentOperationTests`,
  `AuditDetailTests`, `DaemonRequestAuditTests`, `DaemonRequestRecordingTests`, `ToolSchemaTests`), and
  `IntegrationTests.Windows` in the group run on main: `stops` with point 8's refused password, and the steps that sign
  in after a cold boot, a restart, a lock or a sign-out (`agent`, `secure-boot`, `display`, `display-fallback`,
  `basic-display`, `desktop-run`, `keyboard-layouts`, `lock-and-sign-out`, `snapshot-revert`, `guest-requests`). Probes
  on a clone of `winbase-d692b89` (Windows 11 Pro 26H2), 2026-11-03:
  - P1: `SetTokenInformation(TokenSessionId)` refuses a duplicate opened without `TOKEN_ADJUST_DEFAULT` with error 5;
    with it the helper starts in session 1 on the Winlogon desktop at the system integrity level (0x4000), and a
    helper's start and first answer take about 40 ms at an idle host. `reads_the_password_box_as_localsystem` passed.
  - P2, the focused element in each state: the curtain, LogonUI's window (Window, `LogonUI Logon Window`), so
    `otherControl`; the box, LogonUI's `PasswordBox` (Edit, `IsPassword`, enabled, on screen), so `passwordBox`;
    "The password is incorrect", its OK button, so `otherControl`; after Return the box again; a signed-in user's lock
    screen at its curtain, Default as the input desktop and the desktop element of csrss.exe, so `nothing`, and after
    Control the box; the login screen of a new session after `tsdiscon`, the same as the first. Control+A then two
    letters left two dots where three had been typed. Three letters typed at the shown box after about 35 seconds
    without a key never reached it, twice; after a Control they did (roadmap FX-124). Point 5's Control comes at most a
    round before the password.
  - P2 at two cold boots, recorded every 100 ms from 4 to 5 seconds after the agent reported the login screen, the
    earliest a probe started through the agent or a startup task: `otherControl` until Control, then `passwordBox`
    about half a second later, while the box faded in. Across a sign-out, recorded from before it: `nothing` on the
    user's desktop, `otherControl` from LogonUI's first reading in the new session, `passwordBox` only after Control.
    `passwordBox` was never read under the curtain. A cold boot's first 1.4 to 1.9 seconds of black came before any
    probe could start; P3 and the cold-boot run of the status line check that the keys typed at the first
    `passwordBox` all land.
  - P3, with this branch's build: `vm sign-in` the moment `vm info` reported the login screen after a cold boot was
    verified 6 times in 6 with 24 busy processes at nice 10 beside it, 1.40 to 1.85 seconds after the report. The
    1-minute load average was 22 to 31 before the boots and 82 to 182 at the reports, above the status line's 28 to
    60, so this run does not meet it; no capture of the processes was kept. Twice more without the 24 processes, at 84
    to 112, it was verified in 2.48 and 2.68 seconds. Windows logged no failed logon. A helper's start and first answer
    took 51 to 116 ms under that load, so the bounds of point 5 stay: 60 seconds, and 3 for a round.
  - P3 again, 2026-11-04, on a fresh clone with the same 24 processes: verified 1.61 seconds after the report at load
    51.6 and 1.83 seconds at 90.6; the third start was refused, as macOS's network sharing service did not answer
    within 8 seconds. An Xcode build, another app's virtual machine, fseventsd and dasd took about a core each, and
    the load stayed at 37 to 322 for the next 15 minutes, so one boot of the six is in the band.

## Context

`signIn` waits for the screen's frames to stand still, presses Control, waits for a change and for stillness again,
and types (ADR-0037). Right after a cold boot Windows shows 1.4 to 1.9 seconds of black without a new frame, so the
first wait passes and the keys go to a screen that takes none. At host load 28 to 60, `vm sign-in` the moment `vm info`
reported the login screen lost the password 6 times in 6, and Windows logged no failed logon for any of them: LogonUI
never took the keys. Waiting for the screen to finish drawing passed 2 times in 5 at load 83 to 147; the other 3 ended
at "The password is incorrect", so part of the password reached LogonUI and part did not. A frame count does not say
when LogonUI takes keys.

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
   - `otherControl`: another element of LogonUI has the focus, as OK does after a refused password;
   - `nothing`: no element of LogonUI has it, Winlogon is not the input desktop, or no session has the console.

   It answers as soon as it reads `passwordBox`, or at the end of the wait with the last reading; with no session at
   the console it answers `nothing` at once, since no helper can start. Linux and macOS answer `-32007`. One read runs
   at a time; another that comes meanwhile is answered `-32003`. It is a method of its own: `session/state` is the
   heartbeat and part of the machine's events, and this read starts a process.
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
   session. The answer uses only `IsPassword`, `IsEnabled`, `IsOffscreen` and `ProcessId`; control type, `Name`,
   `AutomationId` and `HasKeyboardFocus` come with ADR-0058's cache request but play no part in it, and `ClassName` is
   not fetched. A reading that times out, or whose element is gone, is `nothing`; any other failure answers `-32000`
   with the system's code.
4. **Host.** `GuestRequest.loginFocus(wait:)`, at most 10 seconds, and `GuestReply.loginFocus` with `LoginFocus`,
   an agent session's read as `session/state` is, audited with its wait and the answer. `GuestAgentClient` waits the
   wait and 20 seconds, and closes the connection on a value it does not know (ADR-0102). Failures keep their existing
   errors; `-32003` is `guestAgentBusy`.
5. **Signing in to Windows.** When the agent answered `session/state`, after the checks of ADR-0034 point 4 and
   ADR-0041 point 14, each round of `signIn` presses Control, which lifts the curtain and types nothing, and reads the
   focus with a wait of 3 seconds. At `passwordBox` it presses Control+A, which the worker sends to the A of the
   guest's layout, so the password replaces what the box held, and types the password and Return in the same request
   ([ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md)).
   Otherwise it reads `session/state` and ends when someone is signed in or no login or lock screen shows. A round
   lasts at least its 3 seconds, so a guest that answers early does not set the pace of the presses. After 60 seconds
   without `passwordBox` nothing is typed, and the result is unverified, saying what kept the keyboard. A read that
   fails fails the sign-in, with nothing typed. The login screen and a signed-in user's lock screen take the same
   rounds.
6. **Where the frames still decide.** macOS, and a Windows guest whose agent does not answer, as an imported one before
   its agent is installed ([ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md)), keep
   ADR-0037's waits; the latter's result stays unverified.
7. **A refused password.** OK keeps the keyboard, so the next sign-in types nothing and says to dismiss the message. A
   throwaway run keeps its three attempts, for a sign-in that comes through late or a password box left holding text,
   and now types a refused password once.
8. **Suites.** The Windows suite's runner and the release soak sign in once. A sign-in that is not verified fails the
   step or the cycle. The suite's `stops` step checks point 7 at the login screen: with a wrong password kept through
   `vm password` the sign-in fails, the next types nothing and says another control has the keyboard, and after Return
   and the right password the step signs in. The right password is kept again also when the check throws.

## Consequences

- Keys reach Windows' login screen only once its password box has the keyboard, whatever the host's load. A password
  box of another program, as the credential prompt of User Account Control on the same desktop, never counts.
- A sign-in at a login screen that still draws itself takes up to 60 seconds more, and each round starts a process in
  the guest.
- The box is found by `IsPassword`, so the read does not change with the display language. A Windows build that draws
  its box another way answers `otherControl` or `nothing`, and nothing is typed.
- Once created, a LocalSystem process runs on the Winlogon desktop for at most its read's wait, 10 seconds at most,
  and 15 seconds more, one at a time; a sign-in's reads wait 3 seconds. A launch that hangs inside Windows holds the
  read, and the next reads answer `-32003`, until it returns (point 2). It has no window, starts nothing, and only
  LocalSystem reaches its pipe. Its executable is the service's own.
- After a refused password the person or agent dismisses the message; OSMates presses no Return on a guess.
- A read whose session ends meanwhile, as at a sign-out, answers `-32000` ("the session helper closed the pipe"), and a
  sign-in fails with it, with nothing typed.
- The known issue of FX-14 goes, and the suites no longer try a sign-in again.
