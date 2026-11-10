---
status: accepted
date: 2026-10-10
---

# ADR-0041: A program asks for the desktop of the user at the screen and for an architecture

## Context

A program in a guest runs as root, or as LocalSystem in session 0 in Windows (ADR-0028). It has no desktop, and not
the profile, settings or `PATH` of the user at the screen, so an agent cannot open an app there and drive it. Windows
on Arm runs Arm64 and, emulated, x64 code; Arm64EC code runs inside an x64 process. An Arm64X executable keeps both,
and `PROC_THREAD_ATTRIBUTE_MACHINE_TYPE` (Windows 11) tells process creation which to run.

What Windows documents, and which this change relies on:

- `WTSQueryUserToken` gives a LocalSystem service the primary token of the console session's user.
- `CreateProcessAsUserW` starts a process in the token's session, and `winsta0\default` makes it interactive.
  Handles cannot be inherited across sessions.
- `DuplicateHandle` copies a pipe, job or process handle between two processes the caller may duplicate handles of,
  and can make the copy inheritable there.
- All processes in a job run in the job's session, and `PROC_THREAD_ATTRIBUTE_JOB_LIST` (Windows 10) puts a process
  in its job as it is created. `PROC_THREAD_ATTRIBUTE_HANDLE_LIST` limits what it inherits.
- An object a service creates gets its system integrity level, which a user's program cannot write to, so a pipe the
  LocalSystem agent makes needs an explicit DACL and a medium label.
- `CreateProcess` fails with 740 for a program whose manifest asks for administrator rights; `ShellExecute` raises
  the consent prompt for it.

The clipboard helper of ADR-0035 broke the inheritance rule: it was created from session 0 into the user's session
with `bInheritHandles` and a handle list holding its pipe. Stable Rust's `Command` takes no token or attribute list,
so the agent put a program in its job only after it had started, and what the program started in between escaped the
job. The process table held its lock while a program started, so one slow start held up every lookup. A throwaway
clone (ADR-0033) boots to its login screen, where nobody is signed in.

macOS needs a per-user app in the user's session for the desktop (ADR-0019), and Linux a library
image with a desktop; until then those systems answer that the fields are not available.

## Decision

1. **Request.** `process/start` takes `desktop`, false by default, and `architecture`, `arm64` or `x64`.
   - `desktop` runs the program as the user signed in at the screen, in that user's session. `user` then names the
     account expected there.
   - `architecture` picks which code of a program built for more than one runs. `x64` also covers Arm64EC code,
     which runs in an x64 process. Without it, the system chooses.
2. **Scope by system.** Windows implements both fields. Linux and macOS answer `-32007` for each, with the system
   named in the message, until they support desktop sessions. macOS's clipboard answers `-32008` when nobody is
   signed in.
3. **The user at the screen** (Windows) is the user of the console session's token (`WTSGetActiveConsoleSessionId`,
   `WTSQueryUserToken`), read from that one token (`GetTokenInformation` `TokenUser`, `LookupAccountSidW`), so a
   sign-out between two reads cannot mismatch a name and a SID. `user` is resolved with `LookupAccountNameW` and
   compared by SID, so `name`, `COMPUTER\name` and `DOMAIN\name` all work. A locked screen does not stop the
   program. A window it opens meanwhile is on the user's desktop once the screen is unlocked, behind the window
   that was active before the lock, which is active again.
4. **Session helper** (Windows), replacing the `clipboard` subcommand. The agent starts itself as `session <pipe>`
   with the console session's token: `CreateProcessAsUserW`, `winsta0\default`, the user's environment from
   `CreateEnvironmentBlock`, and `bInheritHandles` false, so no handle crosses a session by inheritance.
   - The two talk over a named pipe with a random name: one instance, `FILE_FLAG_FIRST_PIPE_INSTANCE`,
     `PIPE_REJECT_REMOTE_CLIENTS`, a DACL for LocalSystem and the token's user only, and a medium integrity label.
     After it connects, the agent requires the pipe's client to be the helper's pid.
   - Messages use protocol 2's frame. A helper serves one request, `start` or `clipboard`, and exits; its params
     refuse unknown fields. Clipboard and accessibility requests use this channel too.
   - The exchange is bounded with overlapped I/O, waiting on the operation and the helper's process together: 10
     seconds to start the helper, connect and set the clipboard, and 60 more for the answer to `start`, since Windows
     scans a program it has not seen before it creates it. The host waits 90 seconds for `process/start`. After a
     cancelled operation the agent waits for it to complete, so the kernel never writes into freed memory.
   - Past the deadline, or on any error, the agent ends the helper and answers `-32000`, telling a timeout from a
     helper that exited. The helper exits with the system's code for what stopped it.
5. **One way to create a program** (Windows). The agent, for LocalSystem, and the helper, for the desktop, create a
   program the same way in their own session, with `CreateProcessW` and an attribute list:
   - a handle list with the three pipe ends, and an inheritable `NUL` for a program without input;
   - a job list with a new job, so nothing the program starts escapes it, and the job is a required parameter;
   - the machine type when `architecture` is set: `IMAGE_FILE_MACHINE_ARM64` or `IMAGE_FILE_MACHINE_AMD64`;
   - `CREATE_NO_WINDOW`: a console program runs without a window, a GUI program shows its windows.

   A bare name is found with `SearchPathW` in the program's `PATH`, then the system and Windows folders, with `.exe`
   added when it has no extension; the agent's own folder and the parent's `PATH` are not searched, and the current
   folder never is. An absolute path is kept; a relative one is taken from the working directory, never from a
   current folder of the agent's: `C:x` only when the working directory is on drive C, and `\x` from its drive or
   share. Arguments are quoted as the C runtime parses them, and `argv[0]` is always quoted. The environment is the
   creator's, the service's or the user's, with the request's variables over it, sorted with
   `CompareStringOrdinal`. The folder is the request's, or `C:\` for LocalSystem and the user's `%USERPROFILE%` on
   the desktop.
6. **A desktop start.** The agent makes the three pipes, duplicates the child ends into the helper as inheritable
   handles, and sends `start`. A pipe end is inheritable in the agent only for a LocalSystem start, so no other
   program the agent starts, as an update's `install`, can inherit one.
   - The helper creates the job with `JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE`, creates the program in it, and answers
     with their handle values. Until the agent keeps the job, any end of the helper ends the program.
   - The agent duplicates them back with only the access it uses (`JOB_OBJECT_TERMINATE | JOB_OBJECT_QUERY |
     JOB_OBJECT_SET_ATTRIBUTES`, and `SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION`), checks the process is the one
     reported and is in the job, clears the job's limits, then says `done`. A failure after it keeps the job
     terminates the job, and a helper that gets no `done` terminates it too, so no program is left unowned.
7. **Lifetime**, the same on both paths. `process/signal`, a timeout and `process/release` terminate the job. A job
   is not killed when its handle closes, so programs outlive an agent restart, as before. What the program starts
   belongs to the job and ends with it, also after the program itself has exited, so a launcher that starts an app
   and exits loses that app when the job ends. Apps the system starts on the program's behalf, such as packaged apps
   and URI activations, are not in the job. A program the consent prompt lets run is in it, at high integrity, and
   ends with it. Signing out ends the session's programs. A GUI window may open behind the active one and flash its
   taskbar button, since neither the helper nor the program is the foreground process.
   - A child that inherits the program's output keeps it open, as on Linux, so the program's request ends only when
     that child exits, at a timeout or at `job_cancel`. cmd's `start` passes cmd's handles on, even with its output
     redirected; PowerShell's `Start-Process` does not.
8. **Architecture** (Windows). The machine type runs the asked code; `x64` runs x64 and Arm64EC. An image without
   code for it fails `CreateProcessW` with 216, `ERROR_EXE_MACHINE_TYPE_MISMATCH`, which comes back as `-32000`
   `data.errno`: an x64 image with `arm64`, and `whoami.exe`, an Arm64 image, with `x64`. Without the field an
   Arm64X image runs its Arm64 code.
9. **Errors.**
   - `-32008`: nobody is signed in at the screen, or another user is, whose name is in `data.user`. `clipboard/set`
     answers it in macOS and Windows when nobody is signed in, where it answered `-32007`.
   - `-32007`: this system cannot do it (Linux and macOS, for both fields).
   - `-32602`: a field a method does not define, for every method; params for a method that takes none; `user` in
     Windows without `desktop` (the message points to `desktop`); an account Windows does not know; `C:x` while the
     working directory is on another drive, and `\x` while it is on neither a drive nor a share; a batch file,
     `.bat` or `.cmd` after trailing dots and spaces are trimmed (the message points to `cmd.exe /c`); and a quote
     in `argv[0]`. No port of Rust std's cmd.exe escaping is kept, so a batch file is refused rather than run.
   - `-32000` with the system's code: Windows refuses the program, as with 740 for one that needs administrator
     rights. The documented consent path is `cmd.exe /c start "" <program>`, whose prompt raises the `elevation`
     event of ADR-0035, answered as a person's input is.
10. **Unknown fields.** Every method refuses a field it does not define with `-32602`, and a method without params
    takes them absent, null or empty. `hello`, `update/write` and `update/apply` keep ignoring fields they do not
    know: they are the bootstrap of ADR-0040, whose messages may gain optional fields. This amends ADR-0032's
    handling of params (points 3 and 7).
11. **Process table.** A start takes a slot under the table's lock, starts the program (the helper exchange
    included) without the lock, and puts the record in under it again. A start that fails frees its slot, so a slow
    or stuck start no longer delays lookups and other starts.
12. **Host.**
    - `GuestProcessRequest` and `GuestCommand` gain `runsOnDesktop` and `architecture` (`GuestArchitecture`). An
      empty `user` is refused. The host checks the shape only; the agent knows what its system can do.
    - `-32008` is `ServiceError.guestNotSignedIn(atScreen:)`. With nobody at the screen it says how to sign in; with
      another user it names that user, since signing in would answer that someone is signed in already. A user name
      that is not 1 to 256 printable characters closes the connection, as any reply that breaks the protocol does.
    - `vm_exec` and `vm_run` take `desktop` and `architecture`. `osmates vm exec` and `osmates run` take
      `--desktop` and `--arch`, with the options they share in one group, as the MCP tools share theirs.
13. **Throwaway runs.** With `desktop`, `DisposableRun` reads the clone's screen once its agent answers. At the login
    screen it signs in with the password the clone kept, again after a sign-in that typed it and saw nobody signed
    in, three times at most, and fails the run unless one is verified. A login screen that has just shown loses
    keys, more so on a busy host; Windows then says the password is incorrect, and the next sign-in's Return only
    dismisses that. A source without a password fails the run naming the source, not the clone, through
    `ServiceError.noPassword`. What it copies in belongs to the account the program runs as: `user`, or with
    `desktop` the user at the screen. In Windows it has no owning account, since `file/write` takes none there (ADR-0028).
    This amends ADR-0033 point 7.
14. **The login screen** (Windows). `session/state` reports the login screen only while nobody is signed in and
    LogonUI runs in the console session. A clone's agent answers before LogonUI runs, while Windows still sets up
    the clone's new devices ("Getting devices ready") and may restart: for 23 seconds in a clone of the Windows 11
    24H2 machine. In between nobody is signed in and no login screen shows, which `vm info` says. `signIn` types
    nothing then, and `DisposableRun` waits for a login screen or a user, within its start timeout, before it signs
    in. This amends ADR-0034, points 3 and 4.

## Consequences

- An agent opens an app on the user's desktop with `vm_exec` `desktop` and `background`, sees it and drives it.
  `job_cancel` ends it and what it started without asking it to close, and unsaved work is lost.
- A tool sees the user's profile, registry, drive letters and `PATH`, app execution aliases among them.
- The clipboard no longer inherits a handle across sessions: it is a request on the session helper's channel. Every
  step of the desktop path is documented use, with no technique from ADR-0002's grey area.
- Linux and macOS still answer "The guest cannot do that" for `desktop` and `architecture`; support for each system must replace a `-32007` and include these fields.
- A batch file needs `cmd.exe /c`; the agent's folder and the parent's `PATH` are no longer searched, and a relative
  program path is taken from the working directory.
- A desktop start or a Windows paste costs a helper process and a pipe exchange. A desktop `vm_run` takes the time
  of a sign-in more, and fails when the source has no password. A wrong password is typed three times before the
  run fails.
- An agent from before this change ignores `desktop` and runs the program as root or LocalSystem. Agents update
  themselves to the app's build (ADR-0040), and from this one on a field an agent does not know is refused.
- On Windows 11 24H2 an Arm64X image runs its Arm64 code by default and Arm64EC with `x64`; an x64 image with
  `arm64` and `whoami.exe` with `x64` fail with 216. Settings, started with `ms-settings:`, outlives the job, and a
  program the consent prompt lets run ends with it.
- The session helper runs the agent's executable for one exchange, at most 70 seconds, and delays an update for that
  long (ADR-0040). It exits with the exchange, and with a broken pipe when the agent stops, so it needs no end of its
  own when the service stops.

## Amendments

- Amends point 4 of [ADR-0028](0028-windows-guest-agent.md) and its consequence that commands run as LocalSystem in session 0, points 3
  and 7 of [ADR-0032](0032-agent-protocol-2.md), point 7 of [ADR-0033](0033-clones-and-runs.md), points 3 and 4 of [ADR-0034](0034-signing-in.md), and the consequence of
  [ADR-0040](0040-guest-agent-updates-itself.md) on the clipboard helper.
- Points 4, 9 and 12 and the consequence on the session helper's lifetime are amended by [ADR-0045](0045-clipboard.md): a
  resident helper serves clipboard requests, and the host reports locked or signed-out sessions.
- Point 4 is amended by [ADR-0043](0043-shared-folders.md): a helper for one request also drops files, and takes those of a drag.
- Points 4, 9, 12 and 14 are amended by [ADR-0044](0044-display-follows-the-window.md): the session helper also serves `display`,
  `-32008` also answers a desktop Windows cannot start a program on yet, `guestNotSignedIn` keeps the agent's
  message for logs, and a session the console has left, or that a sign-out left unlocked, shows no login
  screen.
- Points 4 and 13 are amended by [ADR-0145](0145-windows-login-waits-for-password-focus.md): the agent also starts `session <pipe> logon` as LocalSystem on the
  Winlogon desktop of the console session for `login/focus`, and after a refused password the next sign-in
  types nothing, since OK keeps the keyboard.
- Points 2 and 13 are amended by [ADR-0136](0136-debian-desktop-creation-with-xfce.md): the Linux agent runs `desktop` programs as the user of
  seat0's active graphical session, with that user's environment, and a throwaway run from a Linux source
  waits for its autologin and types no password; macOS still answers `-32007` until desktop session
  support is added.

- Points 2 and 9 are amended on 2026-11-10 ([ADR-0081](0081-macos-accessibility-tree.md) point 17): macOS runs
  `desktop` programs through the session helper of the user at the screen. The daemon makes the three pipes and sends
  the program's ends with the helper's `start` call, as `SCM_RIGHTS` on the helper's socket. The helper starts the
  program as its user, in its Aqua session and a process group of its own, with the account's environment, the user's
  `TMPDIR` and the request's variables, in the account's home unless `cwd` names a folder; `osmates-agent` is the
  agent's own executable. The helper keeps the program's end as a zombie until the daemon reaps it, and answers
  `wait` within 10 seconds each time; the daemon signals the group, as for its own programs. A `start` is never sent
  again to a helper that restarted, and a program whose helper restarted ends without a code, which the daemon learns
  from the kernel (`EVFILT_PROC`). `user` names the account at the screen, and another answers `-32008` with that
  user. `architecture` still answers `-32007`. A program the helper starts asks macOS's privacy questions as OSMates
  Agent, its responsible app; an app opened with `open` asks as itself.

Tests: `every_method_refuses_unknown_fields`, `the_bootstrap_ignores_unknown_fields`, `refuses_malformed_start_fields`, `a_start_holds_a_slot_not_the_lock`, `architecture_is_not_available`, `checks_the_user_at_the_screen`, `a_windows_login_screen_is_logonui_without_a_user`, `quotes_as_the_c_runtime_parses`, `classifies_programs_and_refuses_batch_files`, `merges_without_case_and_sorts`, `refuses_malformed_messages`, `a_helper_job_ends_with_its_last_handle_until_it_is_kept`, `a_desktop_program_runs_on_the_pipes_the_daemon_sent`, `a_desktop_program_killed_by_a_signal_says_so`, `a_start_needs_its_descriptors_and_a_program`, `a_start_is_not_sent_again_to_the_next_helper`, `GuestProcessTests`, `GuestAgentClientTests`, `VirtualMachineToolboxTests`, `VirtualMachineRunnerTests`, `VirtualMachineSupervisorTests`, `JobQueueTests`, `ToolSchemaTests`, `IntegrationTests.Windows`, `IntegrationTests.AgentCore`, `IntegrationTests.MacOS`, `osmates-agent tests`.
