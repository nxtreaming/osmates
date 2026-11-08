# ADR-0077: Agents act on a machine only as far as the person allows, the Mac approves what crosses into it, and one session drives a machine at a time

- Status: accepted. Roadmap SF-01, SF-02, SF-03 and SF-04. Point 1 is amended by
  [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md): only the app and a
  machine's worker ask osmatesd to show a window, and an agent's input reaches the worker as its session's caller once
  its gate passed it. Point 3 is amended by [ADR-0082](0082-workspaces-and-shares-on-virtualization.md):
  `host_transfer` covers `vm_workspace_push` and `vm_workspace_diff`. Supersedes point 8 of [ADR-0036](0036-mcp-surface.md) and its last consequence, and the last
  consequence of [ADR-0012](0012-mcp-server.md). Amends:
  - the build settings of [ADR-0006](0006-project-structure-and-tooling.md): the app has an Info.plist file for its URL
    scheme;
  - the Mach service and the peer requirement of [ADR-0007](0007-ipc-contracts-and-wire-format.md): one service per
    program, each held to that program's signing identifier, and clients hold osmatesd to its own;
  - point 1 of [ADR-0031](0031-jobs.md): an agent's session reads the jobs of machines it observes and cancels only its
    own;
  - point 7 of [ADR-0033](0033-clones-and-runs.md): an agent's clone has no shares and its clipboard off, and is the
    agent's;
  - points 4 and 7 of [ADR-0035](0035-frames-events-and-input.md): an agent's input goes one action at a time and
    stops at the person's input in the window, and a machine's events record its lease;
  - the clone rule of [ADR-0043](0043-shared-folders.md): shares are `host_transfer`, and an agent's clone gets none;
  - the guest-to-Mac rule of [ADR-0045](0045-clipboard.md): nothing the guest copies reaches the Mac's pasteboard while
    an agent's lease is active and not paused;
  - the worker's connection of [ADR-0048](0048-the-machine-window.md): it is the worker's role, which also makes the
    window's requests for the person;
  - [ADR-0056](0056-ssh.md)'s two parts left for SF-01: `sshEndpoint` is the app's and the command line's, and a
    machine an agent made has no bare ssh name.

  Point 10 is amended by [ADR-0079](0079-snapshots-and-machine-settings.md): a session's snapshot the person keeps
  outlives the last 3, and Undo Agent Session saves the machine first as its snapshot policy says and only then ends
  the session, so that a save that fails leaves the session going.
  Point 10 is amended by [ADR-0073](0073-machines-keep-room-consoles-and-kernel-faults.md): the session's snapshot is
  checked for room as any snapshot, so a session's first lease of a library machine is refused while the library's
  volume has less than 6 GiB free.
  Point 10 is amended by part 4 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) (point 20): Undo Agent Session
  turns a running machine off without the guest's shutdown, then starts it again.

  [ADR-0084](0084-port-forwards-through-the-guest-agent.md) uses scope `network` for forwards of the Mac's ports and
  shows it, adds the `forward` kind to the operator profile, and asks the person for each request that adds one; a
  stream to a guest's port, ssh's, is the person's.
  [ADR-0088](0088-a-stopped-machines-disk-grows-and-its-guests-volume-with-it.md) adds the operation `grow_disk`, in
  scope `lifecycle` and the operator profile, which takes the machine's lease.
  Points 1, 9 and 12 are amended by [ADR-0085](0085-the-agents-pointer-and-taking-control.md): the window's Take
  Control is the worker's report of the person's touch, and Resume Agent, End Agent Session and Undo stay requests;
  the person's touch is a press, a scroll or a gesture on the display, also in a window that is not key, a key the
  guest would get, Paste, Send Keys or a drop; it reaches no guest, the agent's input in flight stops at it and lets
  its keys go, a key repeat counts for nothing, and the commands are Take Control, Resume Agent and End Agent Session,
  in the library's detail too.
  Point 9 is amended by part 3 of [ADR-0064](0064-hypervisor-memory-and-suspend.md): what reaches a suspended
  machine's guest is refused, naming how it resumes, before the session takes its lease.
  The Accounts paragraph is amended by [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md): where a Linux
  image has doas, the account also gets a doas rule.
  Points 1, 2 and 7 are amended by [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md):
  each end of a session holds the other to a requirement of its running process, an agent's session needs no check of
  the command-line tool's file, and an outdated `osmatesd` opens the app once when an update holds and a newer client
  was refused.
  Points 1, 2 and 11 are amended by [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): the
  audit trail's requests are the app's and the command line's; `osmatesd` finds a command line's client as it finds an
  agent's, for the trail only; an agent's paths on the Mac refuse OSMates' own folders before any question; reading the
  trail is never an agent's.
  Points 10, 11 and 13 are amended by [ADR-0101](0101-an-agents-session-is-recorded-beside-the-audit-trail.md): a lease
  of a recorded machine starts with a screen of it, after the session's snapshot; the recording setting is the person's;
  recordings are read by the app and the command line only.
  Point 9 is amended by [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md)
  point 15 (2026-10-28): a lease that ends while it starts is not used, and its request fails; one the person paused
  meanwhile does not act; a snapshot it took ends with the session unless the session's own release or the expiry
  ended the lease; osmatesd sends a machine's worker one control message at a time, in order, each with the lease it
  holds then.
  Points 4, 7 and 13 and the consequence on screens are amended by [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md):
  Settings > Agents moves into the Agents window and each machine's Settings; the app allows a client ahead, by its
  program's path too, and edits a client's grants on a target with one `GrantRequest` whose `replacing` takes the place
  of every grant the client has there, its session's too (`osmates agents allow --replace`); `permissions` returns
  `creatorAccess`, what each machine's creator may do by having made it, which the app and `osmates agents list` show
  read-only.
  Point 7 is amended by [ADR-0110](0110-osmatesd-decides-what-the-person-is-told-and-only-the-app-tells-them.md): a
  question shares the app's one request for permission, goes to its machine's thread at the active level, and is
  followed from the app's start.
  Point 7 is amended by [ADR-0111](0111-the-menu-bar-extra-lists-running-machines-while-osmates-runs.md): in front means
  OSMates is active and the library shows, not minimized; a question that comes while OSMates is active without the
  library in front opens the library with its sheet, and a notification's click opens the question's link in this copy
  of the app.
  Point 5 is amended by [ADR-0120](0120-the-tool-list-has-a-size-budget-that-ci-holds.md): each MCP tool declares one
  kind of operation, `vm_run` two (run and copy), and tools are not merged into one that takes an `action`.
  Point 1 is amended by [ADR-0123](0123-a-machine-can-start-when-the-person-logs-in.md): `osmatesd` listens on a fourth
  Mach service, `com.osmates.OSMates.Daemon.login`, which takes only its own signing identifier and one request, and the
  requests open to every program name the four callers they take.
  Points 3, 4 and 6 are amended by
  [ADR-0131](0131-programs-in-a-guest-may-ask-for-their-machines-snapshots-reverts-and-restarts.md): a machine's
  programs are a client of their own, `guest`, which only the person grants, with only scope `snapshots` and only on
  that machine; for it the scope also covers restarts, and it is never asked about.
  Points 1, 2, 4, 5, 9 and 13 are amended by
  [ADR-0143](0143-agents-drive-machines-with-osmates-agent-in-the-session-mcp-opens.md): `osmates agent` opens an
  agent's session too, whose process is the client's that `ClientLocator` finds above the command, and an unidentified
  caller is refused; the walk passes a login shell `getusershell(3)` lists as it passes macOS; a session grant lasts
  until the session's process exits; `osmatesd` keeps a profile per client, none until the person sets one, that bounds
  every session of it, the narrower of it and `--profile` for `osmates mcp`; a lease ends when the session's process
  exits; the command line gains `osmates agent` and `osmates agents profile`, and the rest of it stays the person's.
  Point 11 is amended by [ADR-0142](0142-element-reads-come-interactive-as-a-skeleton-or-as-changes-within-a-budget.md):
  an agent compares only with element reads its own session got; the gate answers another id as a read no longer kept.
  Point 1 is amended on 2026-11-03 with point 4 of
  [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) (roadmap RL-18, its part 0):
  `osmatesd` listens on a fifth Mach service, `com.osmates.OSMates.Daemon.remote`, which takes only Remote's helper,
  `com.osmates.OSMates.Remote`; its caller, `remote`, may send no request, and every request on it is answered
  `remoteUnavailable` until the helper serves something (`PeerRoleTests.remoteRefusesEverythingUntilTheHelperShips`).
  Point 9 is amended by
  [ADR-0144](0144-a-macos-machine-on-virtualization-plays-and-records-with-the-sound-it-started-with.md) (2026-11-03):
  a lease of a Virtualization.framework machine whose run, or saved run, records the Mac's microphone is
  refused (`controlRefusedForMicrophone`) after the permission check, before it is taken or snapshots anything.
  Point 5 is amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  on 2026-11-03: the operation kind `egress`, scope `network`, under the session's lease; an edit that widens a
  machine's network access, and a restart, are the person's.
  Points 1, 2 and 9 and the amendment for RL-18's part 0 are amended by
  [ADR-0150](0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md) on 2026-11-04: the
  `.remote` service serves `osmates-remoted`'s own requests and the agent sessions it opens; a session is an
  `AgentSessionID`, a process or a remote session, whose client is the token it opened with, kind `remote`; its grants,
  questions and leases end with it, after 30 minutes without a request, at its token's revocation or 2 minutes without a
  helper.
  Points 1, 2 and 7 are amended by [ADR-0151](0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md) on 2026-11-04: a paired Mac's `osmates mcp --mac` opens an agent session
  on the `.remote` service; its client is the program that Mac found above the command, keyed
  `remote:<Mac id>:<client key>`, named `<client> on <Mac>`, with no longer durations than its kind; and a paired
  Mac lists and answers the person's questions in a sheet titled with this Mac's name, with a notification whose click
  opens `osmates://mac/<Mac id>/approval/<question id>` there, which only brings the question forward.
  Point 10 is amended on 2026-11-06 (roadmap UI-17, part 2 of the UI overhaul): Undo Agent Session carries the session
  snapshot the person confirmed, and `osmatesd` reverts only while it is still the machine's latest. When another
  became the latest meanwhile, nothing is saved, reverted or ended, and the refusal `sessionSnapshotChanged` (wrong
  input) names it; the library, the Snapshots window and the machine window ask again about that one, and
  `osmates vm undo-session` sends the snapshot it read and exits with the refusal. The check and the revert hold the
  machine: a lease start under way, with its session snapshot, ends before the check, and from the check to the undo's
  end no other session's lease starts (`machineBeingReverted`), so the snapshot cannot change under the revert.
  Evidence: `VirtualMachineSupervisorLeaseTests.undoRefusesASnapshotThatIsNoLongerTheLatest`,
  `VirtualMachineSupervisorLeaseTests.noSessionStartsWhileAnUndoReverts`,
  `VirtualMachineSupervisorLeaseTests.anUndoWaitsForASessionSnapshotUnderWay`,
  `LibraryModelTests.undoAsksAgainWhenAnotherSessionSnapshotBecameTheLatest`,
  `SnapshotsModelTests.aSessionSnapshotReplacedAfterTheQuestionIsAskedAboutAgain`,
  `MachineWindowModelTests.undoAsksAgainWhenAnotherSessionSnapshotBecameTheLatest`,
  `DaemonListenerAuditTests.anUndoCarriesTheConfirmedSnapshotAndItsRefusalCrosses`,
  `DaemonRequestAuditTests.recordsTheConfirmedSnapshotAndOnlyTheSwitchesTurned`,
  `MessageEnvelopeTests.roundTripsAnUndoARemoteChangeAndTheirRefusal`,
  `ExplanationTextTests.aChangedSessionSnapshotNamesTheLatest`.
  Points 4, 7 and 10 are amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 parts 6, 10 and 17). Point 4: revoking `host_transfer` from a grant takes its folders whose
  copies do not ask with it, so copies allowed again reach only their own folders; what else the grant gives stays.
  Point 7: "the sheet" is the Agent Question window, a window of its own, so the library stays usable while a question
  waits: it opens itself and becomes key while OSMates is active, and otherwise the Dock bounces once and the
  notification posts, whose click, like a question's link, Permissions' Answer… and the menu bar extra's line, opens the
  window at that question. Its title is the question; closing it leaves the question waiting; Escape is Don't Allow, and
  Return answers nothing. A paired Mac's question shows in the same window, "On “Mac mini”". A Don't Allow from a
  notification that osmatesd or the paired Mac did not take opens the window at that question with why. Its controls'
  identifiers start with `question.`. Point 10: the Snapshots window and its agent-session banner are gone; Undo Agent
  Session… is in the library's Machine menu and Overview > Agent, which ask again about the snapshot that replaced the
  one confirmed, and `SnapshotsModelTests.aSessionSnapshotReplacedAfterTheQuestionIsAskedAboutAgain` went with the
  banner. Evidence: `AgentAccessTests.revokingCopiesTakesTheirFolders`, `AgentQuestionsTests`
  (`thisMacsQuestionsComeFirstUntilAnotherIsAskedFor`, `aLinkToAQuestionNoLongerOpenChangesNothing`,
  `aNotificationsDontAllowThatFailsWaitsInTheWindowWithWhy`), `AgentWordsTests.theQuestionIsTheWindowsTitle`,
  `LibraryModelTests` (`undoAsksAgainWhenAnotherSessionSnapshotBecameTheLatest`,
  `undoAsksAgainWithTheMachineAsItIsNow`), `PermissionsScreenshots`; the UI tests `AgentQuestionUITests`
  (`testAnswerOpensTheWindowAndEscapeIsDontAllow`, `testANewQuestionBringsBackAMinimizedWindow`,
  `testAQuestionWaitsWhileThePersonChecksActivityAndRevokes`),
  `MenuBarUITests.testAQuestionWithTheLibraryClosedOpensItsWindow` and
  `SnapshotBrowserUITests.testTheMachineMenuUndoesTheAgentSessionTheTableShows`.
  Point 8 is amended on 2026-11-08 for roadmap AG-18: a client nobody answers in learns how the person lets it go
  ahead. Claude Code 2.1.319 in `claude -p` serves no elicitation and retries the call at once with `cancel`, so the
  question's link only ever came back as not opened. A question that a grant answers now carries that grant for 24
  hours, `AllowAhead`: the client by its key, so the build that asked even after the file at its path changed or went,
  the machine, the scopes it needs, and its shares' or its copy's folders, each in its own mode. The pending text and a
  decline's or cancel's end with it as `osmates agents allow` commands, a second one with `host_transfer` when the
  folders have both modes, as that command gives all its folders one. A decline or cancel reads the question again
  first, and runs the call when the person answered meanwhile. What asks each time, a machine after End Session or
  Undo, and a client that gets only its session have no grant. The words name the person's command, as an error only
  an agent's session gets may (point 2 of
  [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md)).
  Evidence: `ApprovalTests` (`aQuestionSaysHowToAllowTheClientAhead`, `onlyWhatCanBeAllowedAheadSaysHow`),
  `AllowAheadTests`, `ShellWordsTests`, `AgentAccessTests` (`allowingAheadNamesTheBuildThatAsked`,
  `allowingAheadKeepsEachSharesMode`), `MCPApprovalTests` (`aDeclinedOrCancelledLinkLeavesTheQuestionOpen`,
  `aDeclineAfterTheAnswerRunsTheCall`, `noURLElicitationWithoutTheCapability`),
  `IntegrationTests.ClientContract.claudeCodePrintModeEndsAtAQuestion`.
- Date: 2026-10-24
- Evidence: `AgentOperationTests`, `AgentProfileTests`, `PermissionGrantTests`, `LeaseBookTests`, `ApprovalTests`,
  `AgentClientTests`, `SnapshotRecordTests`, `MachineConfigurationTests.keepsTheCreatorAndTheAdministrator`,
  `SSHHostNamesTests.anAgentsMachineHasNoBareName`, `AgentAccessTests` (point 4's answers:
  `aGrantFromTheCommandLineAnswersWhatItCovers`, `aFolderAllowedFromTheCommandLineAnswersTheCopiesInIt`,
  `aReadOnlyFolderAnswersOnlyTheCopiesOutOfIt`, `twoGrantsThatEachCoverPartOfAQuestionAnswerIt`,
  `aSharesQuestionIsAnsweredOnlyWithItsFolder`, `aGrantAnswersTheQuestionsOnTheMachinesTheClientMadeFromIt`,
  `aGrantElsewhereLeavesAMachineThatWaitsForThePerson`, `aGrantLeavesAForwardQuestionOpen`,
  `aQuestionThatGrowsWhileAGrantChecksItStaysOpen`), `AgentGateTests`,
  `ClientLocatorTests`, `VirtualMachineSupervisorLeaseTests`, `VirtualMachineRunnerTests`
  (`refusesAnAgentsInputWhileThePersonHasTheMachine`, `stopsABatchAtThePersonsInput`,
  `letsGoOfWhatTheAgentHeldWhenThePersonTakesOver`, `reportsThePersonsInputOncePerPause`,
  `answersBeginControlWithRecentInput`, `rejoinsWithItsLease`, `theWindowShowsTheLease`),
  `KeyRouterTests.aKeyForTheGuestIsThePersonsInput`,
  `ClipboardSyncTests.guestToMacStopsWhileAnAgentDrives`, `FilePermissionStoreTests`, `SystemCodeIdentityTests`,
  `SystemProcessMonitorTests`, `HostPathTests`, `HostFilesTests`, `WindowFramesTests`, `ApprovalModelTests`,
  `PeerRoleTests`, `MCPApprovalTests`, `ToolSchemaTests`, the guest agent's `process::unix` tests
  (`an_account_is_named_by_its_short_name`, `another_name_of_an_account_is_refused`);
  `IntegrationTests.AgentSafety`, `IntegrationTests.CodeIdentity`,
  `IntegrationTests.DaemonRestart.aLeaseOutlivesADaemonRestart`, and the suites that now allow their runner first
  (`AgentProtocol`, `AgentCore`, `ClientContract`, the MCP steps of `Windows`). Group run 1, on main 5f576a0 on
  2026-10-26: `CodeIdentity`, `AgentSafety` without Accessibility 4/4, `AgentProtocol` and `AgentCore` with 16 tests,
  `DaemonRestart.aLeaseOutlivesADaemonRestart`, and no step of `Windows` asked; Undo Agent Session took the disk back
  on a Windows clone (13/13) and on macOS 27.0.1 (10/10); the Linux scenario through the command line and
  `osmates mcp` ran 43/46, with the copy question `allow --folder` covers left open (point 4's answers above) and two
  steps its script misread. The hand checks have not run.
- Builds on [ADR-0010](0010-workers-rejoin-a-restarted-daemon.md) for the lease a worker hands back,
  [ADR-0013](0013-live-snapshots.md) and [ADR-0029](0029-hypervisor-snapshots.md) for the snapshot a session starts
  with, [ADR-0032](0032-agent-protocol-2.md) for the guest's flush before it, and
  [ADR-0035](0035-frames-events-and-input.md) for events.

## Context

Every process signed by OSMates' team reached `osmatesd` on one Mach service with the same rights, and the daemon
served every request the same way. A profile narrowed what `osmates mcp` offered
([ADR-0036](0036-mcp-surface.md)). Nothing else stood between an agent and every machine. Roadmap M4 asks for:

- permissions per machine, off by default (SF-01);
- approval on the Mac for what is destructive or crosses into it (SF-02);
- one driver per machine, with a sign on screen, paused when the person touches it (SF-03);
- a way back from an agent's session (SF-04).

What the daemon can know about a caller:

- An XPC listener drops session requests from peers that fail its requirement, and
  `isFromSameTeam(andMatchesSigningIdentifier:)` names one program. One Mach service per program therefore tells the
  app, the command-line tool and a worker apart. The C calls that check a single message
  (`xpc_peer_requirement_match_received_message`) are not available in Swift.
- `XPCSession` gives no process identifier of its peer.
- Security reads the signature of a running process by its identifier (`SecCodeCopyGuestWithAttributes`): its team,
  signing identifier, platform identifier, designated requirement and certificates.
- An MCP client launches `osmates mcp` as its child, often through a shell. Claude Code and Codex are bare Developer ID
  binaries with no bound Info.plist: only their signing identifier and certificate name them, apart from what they
  report over MCP.

Who the risk is: the model. A guest's screen, files and output can tell it what to do. The client program it runs in
is the person's software. An agent that may run commands on the Mac runs them as the person, `osmates` among them.
The daemon cannot tell who typed a command, and OSMates does not try.

What can be undone. Apple's guidelines say to avoid alerts for common actions that can be undone, even destructive
ones, and to alert for uncommon ones that cannot be undone; to ask for permission only when a feature needs it, and as
specifically as possible. A disk snapshot of a running machine costs under a second, so what an agent changes on a
machine's disks can be undone. Copies to or from the Mac, a machine's shared folders, what reaches the Mac's
pasteboard, what the guest sends over its network, and deletions with their snapshots cannot.

Accounts. Every account OSMates provisions is an administrator: cloud-init gives it passwordless `sudo`, the Windows
answer file puts it in Administrators, and macOS makes its first account one. Microsoft does not service UAC as a
security boundary. A program run as that account can act as an administrator.

MCP lets a server send the person to a page the client does not see, through URL mode elicitation: an
`InputRequiredResult` in 2026-07-28, or the error `-32042` in 2025-11-25. In URL mode, accept means the person agreed
to open the link, and a client hook can answer without a person. The spec asks servers to use HTTPS outside
development. OSMates has no web server, and its link carries only a question's id, so it is not pre-authenticated.
Claude Code honours `_meta["anthropic/requiresUserInteraction"]`, a prompt in the terminal on every call of a tool.

The owner chose, for the questions the design left open: answers only in OSMates' sheet, with Don't Allow in a
notification refusing; the lease taken by the first change, with `control_acquire` and `control_release`; after the
person's pause the agent waits until they resume or end the session; a lease that starts within 30 seconds of the
person's input starts paused; one disk snapshot per session per machine, flushed by the guest agent; ad hoc and
unsigned clients 24 hours at most, unidentified ones the session only; names from the signature, with the reported
name as secondary text; a program run as an account OSMates made counts as `exec_admin`, and the sheet says so; the
`network` scope in the model, hidden until DV-01 and SF-05; leases of 30 minutes by default, 1 to 240, renewed by each
call of the holder; questions that expire after 10 minutes, and a refusal that holds 10 minutes; no tool sets
`anthropic/requiresUserInteraction`. The others take the design's recommendation: the command line stays the person's
tool; the app and `osmates agents allow` grant; only what a session snapshot cannot undo asks each time; a client hosted
by a signed interpreter may be allowed always; `vm_list` lists every machine with what the client may do. Unlike the
design, a worker is not held to the machine it serves (point 1), since that would hold back nothing the person's
user cannot already do.

## Decision

1. **Callers.** `osmatesd` listens on three Mach services, `com.osmates.OSMates.Daemon.app`, `.cli` and `.worker`.
   Each requires OSMates' team and that program's signing identifier, so XPC drops anything else; clients require
   `com.osmates.OSMates.Daemon` in turn. `DaemonRequest.allowedCallers` is checked for every request:
   - only a worker checks in, rejoins, reports and records; a worker also makes the requests of its machine's window
     for the person, as [ADR-0048](0048-the-machine-window.md) has it, Pause, Resume, End Session and Undo among them.
     It is not held to the machine it serves: it runs as the person's user without a sandbox, so it could start the
     signed `osmates` or change the machines' files anyway;
   - only the app lists and answers questions; the app and the command line read and change grants and reach ssh;
   - a command-line session becomes an agent session when its first message opens one (`openAgentSession`).
     `osmates mcp` sends it on every new session, so a restarted daemon learns the session again. Its requests then go
     to an `AgentGate`, which classifies, authorizes and leases each one; the rest of a command-line session is the
     person.
2. **Clients.** The hello carries the `osmates mcp` process's identifier, its profile and the name the client gave in
   MCP. While that process waits for the answer, the daemon reads its start time, checks that it is OSMates'
   command-line tool, and walks up from it, at most 8 processes, to the nearest one that is not part of macOS (no
   platform identifier), reading each start time before and after. That process's signature names the client:
   - code signed by a team or by Apple, valid: keyed by its designated requirement, so updates keep the key;
   - ad hoc code: by its cdhash; unsigned code: by its path;
   - launchd reached, a process that changed while it was read, or more than 8: unidentified, keyed by the session.

   Its name comes from the signature: an app's bundle name, or for a bare binary the last part of its signing
   identifier and its certificate's organization (“claude-code” by Anthropic PBC). The name a client reports is shown
   as reported, escaped, and never used as its identity or its name.
3. **Scopes.** `observe`, `input`, `exec_user`, `exec_admin`, `guest_files`, `host_transfer`, `snapshots`,
   `lifecycle` and `network`. Each request of an agent session maps to operations (`AgentOperation`):

   | Scope | Operations | Needs the lease | Asks each time |
   |---|---|---|---|
   | `observe` | information, logs, events, the screen, the snapshot list, reading the guest's clipboard, the controls | no | no |
   | `input` | input actions, typing, signing in, resizing, writing the guest's clipboard, acting on a control | yes | no |
   | `exec_user` | a program as an account that is not an administrator | yes | no |
   | `exec_admin` | a program as root, LocalSystem or an account OSMates made, or on its desktop | yes | no |
   | `guest_files` | reading files; writing them | writing | no |
   | `host_transfer` | `vm_push`, `vm_pull`, `vm_run`'s copies, shared folders | copies to the guest | yes, unless the person allowed the folder |
   | `snapshots` | taking and reverting snapshots | yes | no |
   | `lifecycle` | start, stop, delete, growing the disk, a clone's source; on new machines: create, clone, `vm_run` | start, stop, delete and growing the disk | deleting a machine the client did not make |
   | `network` | DV-01's forwarding, SF-05's egress | | |

   A host file a request names, such as installation media, asks each time beside `lifecycle` on new machines. On a
   machine with shared folders, input, programs and guest files also need `host_transfer` with each shared folder
   allowed. A session follows, feeds and stops only the processes it started; it reads the jobs of machines it observes
   and cancels only its own. Taking the lease on purpose needs a scope that changes the machine.

   A program's account is classified by the name the request sends, so the guest agent runs a program only as an
   account named by its short name: macOS's directory also finds root as “System Administrator” or “Root”, and the
   agent refuses such a name.
4. **Grants.** A grant gives one client scopes on one machine, or `lifecycle` on new machines, and for
   `host_transfer` the folders whose copies do not ask.
   - It lasts for the session (until its `osmates mcp` exits, never stored), 24 hours, or always. Always is only for a
     team- or Apple-signed client; an unidentified client gets only the session.
   - Nothing is granted by default.
   - A machine a client made from an image gives it every scope but `host_transfer` and `network`, while it may make
     machines. A clone it made gives it its scopes on the source, as they are now. An agent's clone has no shared
     folders and its clipboard off.
   - The app's sheet and `osmates agents allow` grant; `allow` names a client by its key, by a name only one client
     has, or by its program's path, whose signature osmatesd reads, so the build there now. An ad hoc program gets a
     new key with each build and keeps its name, so `allow` refuses a name several clients have, and `revoke` takes
     every client a name or a path names. A grant from `allow` answers each open question of the client that what the
     client then holds covers, by the test the operation's next try makes, as a client waits for the answer before it
     calls again: a copy in an allowed folder too, and a question on a machine the client made from the grant's
     target. On a machine it stands for the person's answer after End Session or Undo, on that machine only. The
     app's Agents settings, `osmates agents revoke` and deleting the machine take grants away, at the client's next
     call. An unidentified client is never kept, but shows with its session's grants while the session runs. End
     Session and Undo make every client ask again for that machine.
   - Grants and the clients seen are kept in `~/Library/Application Support/OSMates/Permissions.json`, written whole.
     It is not secret: a process of the person could change it, as it could run `osmates`.
5. **Profiles.** `openAgentSession` carries the profile `osmates mcp` was started with. The daemon refuses what the
   profile excludes, whatever the grants. Each MCP tool declares its operations, and a profile lists a tool only when
   it allows all of them: `read-only` looks and reads files, `operator` uses the machines there are, `full` also
   creates, clones, deletes and runs throwaway machines.
6. **Questions.** An operation that needs a scope the client lacks asks the person. There is one question per session
   and machine while it is open, and scopes needed meanwhile join it, shared folders included. The person is also
   asked for each:
   - copy between the Mac and a machine, unless the person allowed copies in that folder. A folder covers a path when
     it is or holds the path's deepest existing item, resolved, as `FileManager.getRelationship` decides; the names
     after it may not be `.`, `..` or empty. A copy asks one question, which allows it once or allows its folder for a
     time;
   - host file a request names, such as installation media;
   - deletion of a machine the client did not make.

   Everything else an agent does to a machine's disks is undone by Undo Agent Session (point 10), and asks nothing.
   A question expires after 10 minutes. After Don't Allow, the same client and machine is refused for 10 minutes
   without a new question, and the client's other questions on it are answered with the refusal. A scope the person
   left out of an Allow is refused the same way, `host_transfer` for a machine's shares too, for every call that
   needs it. The daemon answers a request at once with the open question; nothing waits in XPC, and the same call
   again finds the same question.

   The path a copy was allowed for is written and read as it was resolved then. Paths reach the daemon resolved: it
   resolves an agent's when it asks, and the command line the person's. A copy opens each folder from `/` one name at
   a time without following a link, makes the missing ones there, writes its file beside its final name and renames
   it in that folder, and starts `tar` in it. A guest that puts a link in place of a shared folder's subfolder after
   the question gets the copy refused, not sent through the link.
7. **The sheet.** The app asks in a sheet on its window, one question at a time, with how many more wait.
   - It names the client by its signature, with its program's icon and signer, and what it reports itself as. It says
     what the operation does in the app's own localized words, with the machine's name, the paths, whether the account
     is an administrator and which shared folders Undo does not restore. Nothing the model wrote appears but paths,
     whose control and bidi characters show escaped.
   - A grant lists the scopes the profile allows, the needed ones ticked, and a duration the client's signature
     allows, with why the others are missing. Scopes that join the question while it shows come to the sheet ticked,
     and an Allow of the question as it was before is refused. Allow is off while no scope is ticked. A copy offers
     This Copy Only or Copies in its folder for a duration.
   - Its buttons are Don't Allow and Allow, with no default button; Escape is Don't Allow. Deleting a machine uses the
     destructive style.
   - When no app waits for questions, the daemon opens the app without activating it. While the app is not in front,
     it bounces its Dock icon once and posts a notification whose only action is Don't Allow; a click brings the
     question's sheet forward.
   - `osmates://approval/<id>` brings that question's sheet forward, and does nothing else: only `apr-` and 12
     hexadecimal digits, without a query or anything after.
8. **In the client.** `osmates mcp` answers a pending question:
   - to a 2026-07-28 client that takes URL elicitation, with an `InputRequiredResult` whose input request sends the
     person to `osmates://approval/<id>`, and the question's id as `requestState`. The retry waits up to 25 seconds for
     the answer, and asks again with the state alone while there is none;
   - to a 2025-11-25 client that takes it, with `-32042`, then `notifications/elicitation/complete` once the person
     answers;
   - to any other client, by waiting `wait_seconds`, then saying in text which question is open and how to go on.

   A client's decline or cancel means the link was not opened: that call fails and the question stays open in the app,
   unless the person answered it meanwhile, when the call runs. The pending text and the not-opened failure end with the
   `osmates agents allow` commands that answer the question, where a grant can. The id needs no MAC: osmatesd binds the
   question to its session, so a changed id only fails the call. Only the sheet allows, and only the sheet and the
   notification refuse. No tool sets `anthropic/requiresUserInteraction`: the Mac decides, and a prompt in the client as
   well would ask twice for one action.
9. **Leases.** One agent session drives a machine at a time.
   - A changing operation (point 3) needs the session to hold the machine's lease, and takes it when it is free; each
     call of the holder renews it. `control_acquire` takes it for 1 to 240 minutes, 30 by default, waiting up to 30
     seconds for another session's, and `control_release` ends it.
   - It ends when it expires, when its session's process exits, when the machine is deleted, and at End Session or
     Undo. It outlives a stop. The worker of a running machine keeps a copy and hands it to a restarted daemon, which
     keeps it while the session's process runs.
   - The person's click, scroll or key in the machine's display pauses it: the worker's local monitor, which agents'
     input does not pass, counts them, but not ⌘ shortcuts the menus take; the window's paste counts too. The worker
     refuses the agent's next input action and the rest of its batch, lets go of the keys and buttons the agent held,
     and tells the daemon. An agent's sign-in stops the same way. A lease that starts within 30 seconds of the
     person's input starts paused.
   - While it is paused the agent's changes wait, however long, and reads go on; programs and copies already running
     go on. Resume continues. After End Session, the next session on that machine asks the person.
10. **The session's snapshot.** When a session first takes a library machine's lease, the daemon takes a snapshot of
    its disks, after the guest agent flushed them, before anything changes them. It is named after the client and the
    time and marked as that session's, which ends at the process's exit, End Session or Undo, or when a restarted
    daemon finds the process gone. A later lease of the same live session takes none, unless another session took the
    machine in between.
    - A failed snapshot, such as one a full volume holds, refuses the lease. A machine that is starting is waited for
      within the call's 30 seconds; after that the call says it is starting.
    - A machine keeps its last 3, and the latest of every live session.
    - Undo Agent Session, in the app, in the machine's window and with `osmates vm undo-session`, ends the session and
      reverts the machine to its latest session snapshot, stopping and starting it if it runs. It restores disks only:
      not memory, shared folders, copies on the Mac, or what the guest sent over its network. It asks first, without a
      default button, and goes back only to the snapshot it asked about.
    - A machine started from a spec file has no snapshots, and no undo.
11. **Never from an agent.** Starting a spec file, pausing a machine, setting a password, changing a machine's
    settings or shares, compacting a disk, reaching it with ssh, deleting a session's snapshot, reading or changing
    grants, answering a question, ending or undoing a session, and touching a process or job another session started.
    While an agent's lease is active and not paused, nothing the guest copies reaches the Mac's pasteboard.
12. **Seeing it.** The machine's window shows the lease below its title bar, also in full screen: who drives it, Pause,
    and while paused Resume, End Session and Undo Agent Session, and that closing the lid or a low battery still puts
    the Mac to sleep. The window grows so the guest's display keeps its size, as a change of its own that asks the
    display for nothing. A lease shows a window the person closed without taking the focus; a machine started without
    its window ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md) point 13) keeps it closed, and its Dock icon
    opens it with the lease. The worker's Machine menu has the same commands. The app's machine detail, `vm list`,
    `vm info`, `vm_list` and `vm_info` show who drives a machine. The machine's events record every change of its
    lease.
13. **Surfaces.** MCP gains `control_acquire` and `control_release`, and `vm_list` says what this client may do with
    each machine. The CLI gains `osmates agents list|allow|revoke`, `osmates vm control <vm>
    [--pause|--resume|--end]` and `osmates vm undo-session <vm> [--yes]`.

## Consequences

- An agent that speaks only MCP can do nothing to a machine until the person allows it. It cannot move a file across
  the Mac's boundary, by a copy or through a shared folder, without being asked or a folder being allowed.
- An agent that may run commands on the Mac is the person to OSMates: it can run `osmates`, or grant itself. Its
  client's approval of shell commands is the boundary there.
- A client's identity is the program that launched the server. A client hosted by an interpreter, such as Node.js,
  shares the interpreter's identity with every script it runs; the sheet shows the interpreter and the name the
  client reports.
- On machines OSMates made, running programs means administrator rights, and the sheet says so.
- The first change of a session waits for a disk snapshot: under a second, plus the guest's flush.
- On engine machines the person pauses an agent with a click as on the others; keys go to the guest as
  [ADR-0048](0048-the-machine-window.md) has them.
- What a guest sends over its network is not asked about and not undone; its machine's egress policy limits where it
  goes ([ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)).
- A daemon restart forgets open questions, session grants and the leases of stopped machines. Agents ask again.
- Tests that drive OSMates over MCP first allow their runner with `osmates agents allow --for 24h`, every run, since
  test runners are signed ad hoc. `IntegrationTests.AgentSafety` presses the sheet and the accessory through
  Accessibility, which the process running the tests needs; without it those tests are off and the person checks them
  by hand. Its pause test moves the real pointer and clicks through the window server, so only a person at an
  otherwise idle Mac runs it.
- osmatesd and the workers write and read a copy's Mac path only without a link on it. The command line resolves the
  person's paths before it sends them, and the worker its own folders.
- What an agent changes on a machine's disks is not asked about one by one. The person's protection is the session's
  snapshot.
- The approval link is not HTTPS, against a SHOULD in MCP. OSMates has no server to point to.
- The app's Info.plist file holds the URL scheme, which no `INFOPLIST_KEY_` setting carries; the rest stays in build
  settings.
- UI-04, UI-05, UI-06 and UI-13 move the app's Agents settings and the machine detail's agent section into screens of
  their own. Notifications get no screen or setting in OSMates
  ([ADR-0110](0110-osmatesd-decides-what-the-person-is-told-and-only-the-app-tells-them.md)).
