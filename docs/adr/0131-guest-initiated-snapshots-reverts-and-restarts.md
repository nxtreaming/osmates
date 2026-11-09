---
status: proposed
date: 2026-10-31
---

# ADR-0131: Programs in a guest may ask for their machine's snapshots, reverts and restarts once the person allows it

## Context

A coding agent can run inside a machine, as it would on a PC. Before a risky step it wants a checkpoint and a way back,
and sometimes a cold start. Only the host can take a snapshot, put one back or power-cycle the machine. The guest agent's channel provides this: off by default, turned on per machine through the `snapshots` scope, with the guest told afterwards which snapshot it is on.

What exists:

- The host asks and the agent answers; a message that answers no request closes the connection, and up to 64
  requests may wait ([ADR-0032](0032-agent-protocol-2.md) points 2, 7 and 8). On Windows the host already long-polls
  the guest: `clipboard/watch` waits up to 10 seconds ([ADR-0045](0045-clipboard.md)). Linux and macOS have no held
  request yet.
- The agent runs as root or LocalSystem. In macOS it serves its session helpers on a Unix socket in
  `/var/run/com.osmates.agent`, a folder it makes root's with mode 0755, and checks each peer
  ([ADR-0081](0081-macos-accessibility-tree.md)). In Windows it makes named pipes with an explicit DACL and a medium
  label for its helpers ([ADR-0041](0041-programs-on-the-users-desktop.md)).
- A grant gives a client scopes on a machine. `snapshots` covers taking and reverting snapshots and needs the lease.
  Nothing is granted by default, and a missing scope asks the person in the app's sheet (ADR-0077 points 3 to 7).
- A revert saves the machine first as its policy says, turns a running machine off, puts the files back and starts it
  again with its run's window and network choice. Retention keeps Keep snapshots of each automatic origin, counted by
  origin whatever caused them (ADR-0079 points 2 and 3).
- A snapshot or a start with under 6 GiB free is refused ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)).
- Every account OSMates makes is an administrator: cloud-init's sudo rule without a password, the answer file's
  Administrators, macOS's first account (ADR-0077).
- The guest reaches no part of the audit trail (ADR-0098 point 14).

Platform facts:

- unix(4) on macOS 27: connecting needs write access to the socket file. `LOCAL_PEERCRED` gives the peer's effective
  uid and groups, in both directions, and neither side can influence it. mbr_check_membership(3) is the way to test a
  group.
- unix(7) on Linux: `SO_PEERCRED` returns the peer's credentials; connecting needs write permission on the socket.
- `CreateNamedPipeW`: `FILE_FLAG_FIRST_PIPE_INSTANCE` fails when the pipe exists; `PIPE_REJECT_REMOTE_CLIENTS`
  rejects remote clients. `ImpersonateNamedPipeClient` takes the context of the last message read; `OpenThreadToken`
  with `OpenAsSelf` checks access against the process. Under UAC an administrator's programs run with a limited token
  whose Administrators SID is deny-only and which is linked to the full one (`TokenLinkedToken`). A deny-only SID also
  comes from restricted tokens. `TokenIsAppContainer` reads 0 for an identification-level token, which Microsoft says
  to refuse.
- Virtualization.framework lets a guest connect to a host vsock listener (`setSocketListener:forPort:`). The engine's
  Windows link is a serial port, which has nothing like it.

## Decision

1. **The command.** `osmates-agent host` is a mode of the agent's own executable on all three systems:
   `status`, `list`, `snapshot [--name <name>] [--memory]`, `revert <id or name>` and `restart`, each with `--json`.
   Exit status: 0 done or accepted, 1 refused or failed with OSMates' words on standard error, 3 the machine was
   reverted while the call waited (the notice on standard output), 64 usage, 69 no agent or no host. `--json` prints
   one object, `{code, message, result, notice}`, the last two when there are any.
   - Linux: `/usr/local/bin/osmates-agent`, already on the path.
   - macOS: the package's postinstall makes `/usr/local/bin` if it is missing and links
     `/usr/local/bin/osmates-agent` to the agent in its bundle,
     `/Library/Application Support/OSMates/OSMates Agent.app/Contents/MacOS/osmates-agent` (ADR-0081).
   - Windows: `install` adds the folder it installs to, `%ProgramFiles%\OSMates` as it resolves it, to the machine's
     `Path` under `HKLM\SYSTEM\CurrentControlSet\Control\Session Manager\Environment` when no entry names that folder.
     The entry is written out, so it does not depend on how sign-in expands variables inside `Path`, and the value
     keeps its type. Programs started afterwards with an environment built from the registry, as `vm exec --desktop`
     builds one for each program, see it at once; a session that was already open sees it at its next sign-in.

2. **Who in the guest.** Root and administrators, the same people who can shut the guest down:
   - Linux: uid 0. The account OSMates makes runs `sudo osmates-agent host ...` without a password, so the trail
     names root. The socket has mode 0600, so the kernel lets no one else connect.
   - macOS: uid 0, or a member of `admin`, gid 80 (`LOCAL_PEERCRED`, then `mbr_uid_to_uuid`, `mbr_gid_to_uuid` and
     `mbr_check_membership`).
   - Windows: LocalSystem; a token with `S-1-5-32-544` enabled; or a limited token whose linked token has it enabled.
     The token must not be restricted or an AppContainer, and must be at impersonation level or above; the pipe's
     medium label keeps lower integrity out. The agent reads the first frame, impersonates the client, opens the
     thread's token with `OpenAsSelf`, reverts to itself, and only then reads the token. An impersonation that fails
     refuses.
   - Anyone else gets "Only root can ask OSMates about this machine. Run it with sudo." on Linux, "Only root and
     administrators can ask OSMates about this machine." on macOS and Windows, and exit 1. Nothing reaches the host.
   - The command checks the agent first. On Linux and macOS the socket's peer has uid 0; on Windows the pipe's account is
     `S-1-5-18` or `S-1-5-32-544` (`GetSecurityInfo`). Every instance of a pipe shares its descriptor, and only
     LocalSystem may add one (point 3), so that account speaks for the instance the command reached. Otherwise it exits
     69: the socket is not the agent's. On Windows it opens the pipe at impersonation level
     (`SECURITY_SQOS_PRESENT | SECURITY_IMPERSONATION`), asking for the rights the DACL gives and no more.

3. **The local end.** Linux `/run/osmates-agent/host` (mode 0600) and macOS `/var/run/com.osmates.agent/host` (mode
   0666, admission at accept): a Unix stream socket in a folder of root's with mode 0755, made through a descriptor
   held open, as the session helper's is. That code moves to one module both use, and in macOS the agent makes the
   folder once, before either socket binds in it. Windows `\\.\pipe\osmates-agent-host`: the service makes it with
   `PIPE_REJECT_REMOTE_CLIENTS`, the helper pipes' medium label, and a DACL of LocalSystem with full control and
   Authenticated Users with `FILE_READ_DATA`, `FILE_WRITE_DATA`, `FILE_READ_ATTRIBUTES`, `READ_CONTROL` and
   `SYNCHRONIZE`. Not `GENERIC_WRITE`: its `FILE_APPEND_DATA` is `FILE_CREATE_PIPE_INSTANCE`, which would let any user
   add instances that serve the agent's callers. At most 8 instances. The agent always holds one, making the next
   before it closes one that failed, so the name does not lapse while it runs; whenever it holds none, it makes the pipe
   anew with `FILE_FLAG_FIRST_PIPE_INSTANCE`. If another process holds the name, the agent logs it and tries again
   every 10 seconds, and the command, finding another account, exits 69. The first frame must come within 5 seconds. One
   request per connection, in the agent's frame, at most 16 KiB with no data part, both checked from the frame's
   header before anything is allocated. A reply the caller does not read is given up after 10 seconds.

4. **The agent's queue.** At most 8 requests wait; more are refused. On Windows each caller holds one of the 8 pipe
   instances until its answer, so a caller that finds them busy for 5 seconds gets the same refusal. The host takes
   one at a time, and a `host/next` of a connection that has closed takes nothing.
   - A waiting request whose caller closed its end, or wrote more after its frame, is dropped: the agent polls the
     socket, and on Windows peeks at the pipe (`PeekNamedPipe`).
   - A request ends with exit 69, "OSMates did not take the request; the machine's worker is not connected", once 30
     seconds pass in which the agent holds no `host/next` and has no call taken.
   - If the host connection that took a request closes, the request waits 30 seconds for a newer connection's notice
     (point 11), then ends with exit 1: "The connection to OSMates closed before it answered.
     `osmates-agent host status` and `list` say where things are."
   - If the command's own connection to the agent closes unanswered, it exits 69: the agent went away, perhaps to
     update.
   - Names are 1 to 100 characters with no control, bidi or tag characters; a snapshot reference is at most 100
     characters; unknown fields are refused. Characters are Unicode scalars, and the host checks the same again.

5. **The channel.** The host still sends every request:
   - `host/next {waitMs}` waits up to 10 seconds and answers `{}` or `{call: {id, action, params, caller}}`; a bare
     `null` result is no answer to the host (ADR-0016 point 4). The id is 32 hexadecimal digits the agent picks. The
     caller is the account's name, its uid or SID, the process, and whether the agent counted it as an administrator.
   - `host/answer {id, answer}` hands OSMates' answer to the caller and says whether it was delivered.
   - `host/notice {notice}` gives the agent the machine's notice (point 11).
   - The worker holds one `host/next` while an agent of the app's build is connected, on all three systems. A reply
     out of shape closes the connection, as any reply does (ADR-0016 point 4).

6. **The switch.** A grant of ADR-0077 to the client `guest` of that machine: key `guest:<machine id>`, kind `guest`,
   named "Programs in <machine>", target only its own machine, scopes only `snapshots`, for 24 hours or always.
   - The machine's Settings > Agents pane has a section Programs in This Machine with one switch, which grants always
     or revokes. Its footer says that root, the guest's administrators and agents allowed to run programs as an
     administrator there can ask. `osmates agents allow guest --vm <machine> --scope snapshots --for always` and
     `osmates agents revoke guest --vm <machine>` do the same. `guest` is a reserved name there. `osmates agents list`
     and the Agents window show it.
   - Off by default. A temporary machine and one from a spec file refuse it. Deleting the machine removes it; a clone
     or an imported machine never has it. No agent session can grant it (ADR-0077 point 11).
   - The guest never causes a question: no sheet and no notification. With the switch off, a request is refused with
     the reason and how to turn it on.
   - For this client the scope also covers `restart`, because a revert of a running machine already turns it off and
     starts it again.

7. **The host's check order.** `GuestHostRequests` in `osmatesd`, for each call the worker relays:
   1. the call comes from the machine's current worker, as a report does (ADR-0078); otherwise it is rejected;
   2. `status` is answered here, with whether the switch is on and the notice; it is not recorded;
   3. the machine is in the library, not temporary and not from a spec file, and the grant is on; otherwise the call
      is refused and nothing is written for it (point 8);
   4. `list` is answered here, with the `guest` snapshots only; it is not recorded;
   5. the trail records the call `by: guest`; a call that cannot be written is refused with `auditUnavailable`;
   6. for `revert` and `restart`, no agent session holds the lease, active or paused; `snapshot` goes on;
   7. the machine is running, not busy (the supervisor's own refusals) and not restarting;
   8. for `revert` and `restart`, no update holds launches (ADR-0093 point 5);
   9. the action's own checks below. The result is recorded.

8. **Records.** With the switch on, `snapshot`, `revert` and `restart` are recorded as `call` and `result` with `by`
   of kind `guest`, `client` set to the account the agent named, escaped and cut, and no session; the guest's process
   is in the call's `detail` as `guestProcess`, so `audit show --session` never matches a guest's word. With the switch
   off, or on a temporary or spec-file machine, refusals are counted and `osmatesd` records one
   `guestRequestsRefused` event per machine a minute after the first refusal it counted, with the count. Completed
   snapshots, reverts and restarts, and a restart's start that failed, are `guestRequest` events, which `vm_events`
   shows. MCP marks a guest snapshot's name and account as guest data. Nothing is notified (ADR-0110 point 4).

9. **Snapshot and list.** A snapshot has origin `guest(account:)`. A name the guest gives must be valid and free among
   the `guest` snapshots; without one the name is "Asked by <account>, <yyyy-MM-dd HH:mm>", with the account cut so the
   name stays within 100 characters, which several snapshots may share. Memory is saved only with `--memory`, and
   refused where ADR-0079 point 13 says. The agent flushes the disks first.
   - Room: the library's volume must keep ADR-0073's floor after setting aside what the machine's root disk takes now
     (allocated bytes, as `du` counts them) and, with memory, the memory file. A new snapshot can come to keep at most
     the blocks its disk holds now, so the guest stops before the floor that refuses the person's starts and
     snapshots. The refusal names both figures.
   - Retention then deletes the oldest `guest` snapshots past the policy's Keep, never a kept one. The answer names the
     snapshot, what it holds and what retention deleted. `list` lists the `guest` snapshots only.

10. **Revert.** The target is looked up among the `guest` snapshots only, by id or by a name only one of them has;
    otherwise: "No snapshot that programs in dev took is called X." Then it is the revert of ADR-0079, with two
    differences:
    - the save first, when the policy asks for one, has origin `beforeGuestRevert(target:)`, counted under Keep apart
      from every other origin, and needs the room of point 9. Guest reverts never push out the person's or a session's
      snapshots; the guest neither lists nor reverts to these;
    - once the machine is saved, `osmatesd` asks the worker to answer the caller ("Reverting dev to X. OSMates saved it
      first, as its snapshot policy says.") and waits up to 3 seconds. Once the answer is delivered, it waits up to 10
      seconds more for the guest programs that a caller on the Mac follows, through `vm exec`, `vm_exec`, a job or a
      copy, to end and have their exit read, then turns the machine off. So the `vm exec` that ran the command reports
      its status. A program stops counting once its exit is read, it is released, or the worker answers
      `guestProcessLost` about it, which is how the worker reports a program its agent no longer holds and which ends
      its follower. The caller's process goes away with the machine, but it got its answer first.
    - The revert runs in a task of `osmatesd`'s own, not inside the worker's request that relayed it, since the revert
      ends that worker. The worker's request returns once the answer is delivered, or with the refusal when the revert
      fails before it.

11. **Notices.** `config.json` keeps `guestNotice`: a sequence; the latest revert (snapshot id, name, when it was
    taken, memory or disk, when, whether by the person, an agent or the guest, whether the guest booted, and why memory
    did not load); and the latest restart the guest asked for. Every revert of the machine, whoever asked, and every
    such restart raises the sequence; a revert writes it in the same write of `config.json` that puts the snapshot's
    hardware back, so it never waits for a start or a setting change. A memory revert that starts the disk instead,
    because the memory has Rosetta's share and this Mac lacks Rosetta
    ([ADR-0134](0134-optional-rosetta-for-linux-programs.md)), writes
    booted and why in that same write. A machine's assignment carries the notice, and the worker sends `host/notice`
    on each connection to the agent, before its first `host/next`; a machine with none sends sequence 0, so that the
    agent in a memory snapshot of it holds a notice the revert's is newer than. With the switch off, the notice and
    `status` carry only the sequence and when, whether memory came back and whether the guest booted.
    - The agent keeps the newest notice. A newer notice whose revert brought memory back ends every request waiting or
      taken in the agent with exit 3 and the notice. So a `snapshot --memory` that the machine is later reverted to
      returns a second time, with exit 3, naming its own snapshot. Any other notice is only kept.
    - `osmates-agent host status` prints it: "Reverted to before-tests (6f1c…), taken 2026-10-31 10:02, disk only, at
      10:15 by a program in this machine." A memory revert also ends a request made in the seconds between the restore
      and the agent's reconnection; its caller asks again.

12. **Restart.** Stop, then Start, as the person's would: a cold boot. In a task of its own, as a revert does,
    `osmatesd` marks the machine restarting, records the notice, answers the caller "Restarting dev" through the worker
    and waits up to 3 seconds, waits for the programs followed from the Mac as a revert does, and asks the guest to shut
    down as `vm stop` does (ADR-0049, ADR-0060). There is no time bound: Windows may install updates as it shuts down,
    and the machine shows the stop's wait meanwhile. Once the worker has ended with the machine stopped, `osmatesd`
    starts it with its run's window and network choice, through the launch gate and the room check, keeping a macOS
    machine's place as a revert does; a start that is refused or fails leaves it stopped, and the event says why. The
    restart checks the machine's state and the launch gate itself, before its answer. The mark refuses guest calls only.
    The person's and agents' start, stop, force stop, suspend, revert and delete act as on any machine that is shutting
    down, and cancel the restart: before its answer the caller is refused, "dev did not restart: a request from outside
    it came first."; after it, nothing starts the machine again and no event is written.

13. **Limits.** The worker relays at most 10 calls a minute per machine (a bucket of 10, refilled one every 6
    seconds), one at a time. Past that, the worker refuses and says when to try again, and records one
    `guestRequestsLimited` event a minute after the first refusal it counted, with the count. A worker of another
    build (ADR-0093 point 14) relays nothing and answers that OSMates is updating. Accounts and SIDs are cut at 256
    bytes and escaped.

14. **Words.** `osmatesd` writes every answer and refusal in English, as an explanation that says once what to do
    (ADR-0104). The agent prints it as it came.

## Consequences

- An agent inside a machine takes a checkpoint and goes back with one command, the same on Linux, macOS and Windows.
- With the switch on, root and the guest's administrators, and any agent that runs programs as them, can snapshot
  the machine, revert it to their own snapshots and restart it. The save before a guest's revert undoes it, and the
  person's and sessions' snapshots are never pruned for the guest.
- Guest snapshots and the saves before guest reverts take room on the Mac, up to Keep of each, and stop while the
  volume could not keep the 6 GiB floor beside the disk as it is.
- A revert's caller gets its answer before the machine stops, and a program a caller on the Mac follows, such as the
  `vm exec` that ran the command, reports its exit first when it ends within 10 seconds. A followed program that runs
  on holds a guest's revert or restart 10 seconds. What programs write during a revert's wait is in neither the save
  nor the reverted disk. Programs in the reverted guest learn of the revert from `osmates-agent host status`.
- A memory revert ends whatever was waiting in the guest with exit 3.
- A restart lasts as long as the guest's shutdown. If `osmatesd` exits between the stop and the start, the machine
  stays stopped.
- A restart runs the driver set update that waits for a cold start ([ADR-0114](0114-windows-driver-updates-and-display-recovery.md)).
- Each running machine keeps one more long poll to its agent: one request every 10 seconds.
- With the switch off the trail gets at most one record a minute per machine from the guest; with it on, at most 10
  calls a minute, and ADR-0098 point 8 still keeps the last 14 days.
- The threat model gains a boundary inside the guest: its programs to the root agent.

## Alternatives

- The guest sending messages of its own on the channel: the client closes a connection that does that, and a second
  direction doubles the rules a hostile agent can probe.
- A vsock listener on the host that guests connect to: any process in the guest could reach it without the agent's
  check, and Windows on the engine has no vsock.
- Asking the person in the sheet: a guest could raise questions without end, in words it picked.
- Letting any user of the guest ask: a revert discards everyone's work in that machine.
- A Linux group for the machine's account: the account already has sudo without a password, and a group needs a
  change to every seed's boot script.
- Counting the save before a guest's revert with the person's: five guest reverts would push out every snapshot the
  person's own reverts saved.
- Bounding guest snapshots by what deleting each frees: that figure misses blocks two snapshots share, so the sum can
  sit far below what they keep. Free space is what the person runs out of.
- A time bound on a restart: Windows may service updates at shutdown, and a PC that restarts comes back however long
  that takes.
- A switch the worker holds: every grant change would need a push to the worker; `osmatesd` checks grants in one place
  and counts what it refuses.
- Restart under `lifecycle`: that scope also stops and deletes, which the guest gets none of, and a revert already
  restarts.
- Reverting to any of the machine's snapshots: the person's and agents' snapshots stay theirs, and Undo Agent Session
  keeps its target.
- A restart that is the guest's own reboot: the guest can already do that. The host's restart gives a cold start,
  which picks up settings that apply when stopped and driver sets that wait for one ([ADR-0114](0114-windows-driver-updates-and-display-recovery.md)).
- Checking, on Windows, that the pipe's server process runs as LocalSystem (`GetNamedPipeServerProcessId`, then its
  token): a standard user's or an unelevated administrator's program cannot open LocalSystem's token, so the check
  would refuse the callers it is for. With only LocalSystem able to add instances, the pipe's account already names the
  server.
- A file in the guest holding the notice: a disk revert brings back the old file; only the host's notice is true.
- `%ProgramFiles%\OSMates` in `Path` as a variable: Microsoft documents no order in which sign-in expands variables
  inside `Path`, and the folder written out works the same.
- Waiting only for the program that asked: the host knows the program it started, such as `sh`, and the agent names
  the process that called, such as `osmates-agent` under `sudo`; nothing on the host ties the two. Every followed
  program counts, and one that runs on holds the revert 10 seconds.
- Waiting for jobs only: `vm exec` without `--detach` follows its program from the command line, with no job.

## Amendments

- This decision changes point 2 of [ADR-0016](0016-guest-agent.md): the agent also listens inside the guest, on a socket or pipe only it
  can make, for `osmates-agent host`;
- This decision changes [ADR-0032](0032-agent-protocol-2.md): adds `host/next`, `host/answer` and `host/notice`; the host still sends every
  request;
- This decision changes [ADR-0019](0019-macos-guest-agent.md): the package links `/usr/local/bin/osmates-agent`;
- This decision changes [ADR-0028](0028-windows-guest-agent.md): `install` puts the agent's folder on the machine's Path;
- This decision changes points 3, 4 and 6 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): a machine's programs are a client
  of their own, `guest`, which only the person grants, with only scope `snapshots` and only on that machine; for it
  the scope also covers restarts; it is never asked about;
- This decision changes points 1 to 3 of [ADR-0079](0079-snapshots-and-machine-settings.md): origins `guest` and `beforeGuestRevert`, each
  kept by the policy's Keep on its own; `config.json` keeps `guestNotice`;
- This decision changes points 2, 3 and 14 of [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): `by` may be
  `guest`; which guest calls are recorded; refusals while the switch is off are counted, one record a minute;
- This decision changes point 4 of [ADR-0102](0102-guest-content-is-marked-and-bounded.md): a guest snapshot's name
  and account are guest fields;
- This decision changes point 7 of [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): the agent's target
  `agent_host_request`, among the parser targets, whose corpus in `osmates-agent/fuzz/corpus/agent_host_request` `cargo test`
  replays, and `agent-replies` gains the host's `host/next` replies;
- This decision changes point 6 of [ADR-0107](0107-agent-window-and-machine-access-settings.md):
  a machine's Agents pane gains Programs in This Machine.

- [ADR-0131](0131-guest-initiated-snapshots-reverts-and-restarts.md) changes points 10 and 12 on 2026-11-02: after delivering the answer, a revert or restart waits up to 10 seconds for guest programs followed from the Mac to end and have their exit read. Previously, the `vm exec` that ran
  `osmates-agent host revert` ended with `machineStopping` on Debian 13 and Windows, since the machine went before its
  follower read the exit.
- Point 11 is amended by
  [ADR-0144](0144-macos-audio-configuration-at-startup.md) (2026-11-03):
  a memory revert of a macOS machine on Virtualization.framework whose memory records the Mac's microphone starts the
  reverted disk instead while an agent's lease holds the machine, or when a program asked for it and the microphone is
  off now, and writes booted and why as for Rosetta's share.
- Point 12 is amended by
  [ADR-0086](0086-worker-enforces-network-egress-policy.md)
  on 2026-11-03: the person asks for the same restart, `VirtualMachineSupervisor.restart(_:by:)`, through
  `osmates vm restart`, Machine > Restart and the library, which applies an allowlist that waits for it.
- The app's part is amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): Machine Settings > Agents' switch reads "Programs in This Machine May Ask
  for Snapshots, Reverts and Restarts", and the library's Permissions, not an Agents window, lists the programs' grant.
- Point 12 and the alternative on a time bound are amended by
  [ADR-0158](0158-watchdog-restarts-unresponsive-machines.md)
  (2026-11-09): a machine's watchdog restarts through the same path (`Restarter.watchdog`). It hears once the checks
  and the launch gate let the restart go, before the stop. Its stop is forced once it outlasts `stopTimeout` with no
  wait for Windows reported, also when the worker does not take it, and the bound counts again from the end of each
  wait. A machine that failed on its way down boots again for it. The person's and a guest's restarts keep no bound.

Tests: `agent-replies`, `MachineSettingsScreenshots`, `PermissionsModelTests`, `GuestHostCallTests`, `GuestNoticeTests`, `GuestCallRateTests`, `SnapshotRoomTests`, `SnapshotPolicyTests.aGuestRevertNeverPrunesThePersonsOrASessionsSnapshots`, `GuestHostRequestsTests`, `RunnerGuestCallsTests`, `GuestAgentClientTests`, `VirtualMachineSupervisorGuestTests`, `VirtualMachineSupervisorRosettaTests.revertThatLeavesRosettasMemoryOutTellsTheGuestItBooted`, `AgentAccessGuestTests`, `GuestClientKeyTests.neverMakesAGuestKey`, `AuditActorTests.aGuestHasNoSession`, `GuestFieldsTests.aGuestSnapshotsNameIsMarked`, `MachineSettingsModelTests.programsInThisMachine`, `MachineSettingsUITests.testProgramsInThisMachine`, `VirtualMachineToolboxSnapshotTests.aSnapshotAProgramInTheGuestTookIsMarkedAndSaysSo`, `WindowsSuitePlanTests.listsTheSuitesSteps`, `ThreatModelTests`, `IntegrationTests.GuestRequests`, `GuestHostRequestsTests.aRevertLetsTheProgramThatAskedReportItsExit`, `GuestHostRequestsTests.aRestartLetsTheProgramThatAskedReportItsExit`, `GuestHostRequestsTests.aProgramThatRunsOnHoldsTheRevertOnlyToItsBound`, `GuestHostRequestsTests.anAnswerThatWasNotDeliveredWaitsForNoProgram`, `VirtualMachineSupervisorGuestTests.programsWhoseExitWasReadOrThatWereReleasedAreNotWaitedFor`, `VirtualMachineSupervisorGuestTests.aProgramTheAgentNoLongerHoldsIsNotWaitedFor`, `VirtualMachineSupervisorGuestTests.aMachineStartedAgainForgetsTheProgramsFollowedBefore`, `checksGuestRequests`, `install`, `guest`, `snapshots`, `host::tests`, `fuzzing::tests::replays_every_corpus`, `host::listen_windows::tests`, `protocol::tests::read_message_within_refuses_a_large_header_before_allocating`, `main::tests::main_takes_host_verbs`, `install::tests::windows_install_*`, `local_folder::tests`.
