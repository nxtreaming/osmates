# ADR-0143: Agents drive machines with `osmates agent`, in the session MCP opens, and print what the tools return

- Status: proposed. Roadmap AG-27. Accepted once `IntegrationTests.AgentCommandLine` passes in a group run on main and
  probe 1's numbers are in point 15. Amends:
  - points 1, 2, 4, 5, 9 and 13 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md), and its choice that the
    command line stays the person's tool: `osmates agent` opens an agent's session whose process is the client's,
    found above the command; the walk passes login shells too; `osmatesd` keeps a profile per client that bounds every
    session of it; the rest of `osmates` stays the person's;
  - points 3, 8 and 12 of [ADR-0036](0036-mcp-surface.md): every tool builds structured content, and the server leaves
    it out of a result that holds an image, except a failure, which keeps its `error`; a session's profile is the
    narrower of `--profile` and the client's; the plugin carries the skill and no server;
  - points 5, 6, 7 and 10 of [ADR-0130](0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md):
    every tool declares an output; an `osmates agent` command prints its tool's structured content and fails with
    MCP's error object;
  - point 2 of [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): the tool names an
    agent's errors keep run as `osmates agent call` too;
  - points 6 and 13 of [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): a session's
    records open with the session and close at its end, not at a connection's; `osmates agent` names its tool call as
    `osmates mcp` does;
  - point 1 of [ADR-0101](0101-an-agents-session-is-recorded-beside-the-audit-trail.md): a session of `osmates agent`
    commands is an agent's session, recorded as one;
  - points 1 and 3 of [ADR-0074](0074-held-input-ends-with-its-caller-and-background-windows-wait-for-the-person.md),
    and its choice of a caller per XPC session: an agent's session is one input caller across its XPC sessions;
  - point 6 of [ADR-0033](0033-clones-and-runs.md): `bind_to_session` makes the agent's session's process the owner,
    which `osmatesd` sets;
  - point 3 of [ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md):
    the Permissions inspector sets a client's profile;
  - point 4 of [ADR-0120](0120-the-tool-list-has-a-size-budget-that-ci-holds.md): the skill's description keeps the
    instructions' use-when clause and names `osmates agent`;
  - the last consequence of [ADR-0047](0047-library-window-and-machine-creator.md): the skill no longer describes
    `vm_create`.
  Point 5 of ADR-0120 is kept (point 14).
  Point 7 is amended by [ADR-0142](0142-element-reads-come-interactive-as-a-skeleton-or-as-changes-within-a-budget.md):
  what `osmatesd` holds for a session includes the ids of the element reads it got, in `AgentAccess` beside its
  processes and jobs, so every command of the session may compare with them.
  Point 7 is amended by [ADR-0150](0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md) on
  2026-11-04: what `osmatesd` holds of a session is keyed by its `AgentSessionID`, and a session of `osmates-remoted`
  has transport `http`.
  Point 11 is amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 13): the app registers MCP from Settings > Agents, not the Agents window.
- Date: 2026-11-02
- Evidence: `AgentAccessTests` (`aCommandSessionIsTheClientsProcess`, `aCommandSessionEndsWithItsClient`,
  `anUnidentifiedCommandIsRefused`, `aHelloFromAnotherProgramIsRefused`, `anEndedSessionActsOnNothing`,
  `theClientsProfileBoundsEverySession`, `anUnsetProfileBoundsAsFull`, `aProfileChangeCountsFromTheNextCall`,
  `aProfileIsThePersonsForAKnownProgram`, `theSessionProcessMustRun`), `ClientLocatorTests`
  (`returnsTheClientsProcess`, `walksPastListedShells`, `aShellListedLaterIsPassed`), `LoginShellsTests`
  (`aRetargetedLinkCountsAtTheNextWalk`), `AgentGateTests` (`aJobOneCommandStartedIsTheNextOnes`,
  `aBoundCloneBelongsToTheSession`, `anAgentNamesNoOwnerProcess`, `refusesSettingAProfile`),
  `PeerRoleTests.anAgentSessionCannotReachPersonOnlyRequests`, `DaemonListenerAuditTests`
  (`recordsAnAgentsSessionOpenAndEnd`, `aSessionOpensOnceAcrossConnections`, `twoFirstCommandsAtOnceShareOneSession`,
  `aClientGoneDuringItsHelloIsOpenedThenClosed`, `aConnectionEndLeavesACommandSession`,
  `endsTheSessionsRecordingsWithItsProcess`), `SessionInputTests` (`heldInputOutlivesACommand`,
  `heldInputGoesUpWhenTheSessionEnds`, `aSecondHelloWaitsForTheOpenRecord`, `anEndDuringTheOpenRecordWaitsForIt`,
  `anEndBeforeTheHelloLeavesNoCaller`, `aLateKeyOfAnEndedSessionGoesUp`),
  `VirtualMachineSupervisorTests.anAgentsSessionEndLetsGoWhatItHeld`, `ScreenToolsTests`
  (`theStructuredContentSaysWhatTheTextSays`, `aWaitWithAScreenshotCarriesIt`, `aStopSaysWhatItDid`,
  `aShutdownSaysWhatItDid`, `anImageResultCarriesNoStructuredContent`, `aFailureWithAnImageKeepsItsError`),
  `MCPApprovalTests.controlAcquireAndRelease`, `ToolOutputsTests.everyToolDeclaresAnOutput`, `AgentCommandLineTests`
  (`everyTypedCommandBuildsItsToolsArguments`, `theCommandLineRefusesWhatNoToolTakes`,
  `callReadsItsArgumentsFromStandardInput`, `theJSONIsTheStructuredContent`, `callGivesEveryToolsStructuredContent`,
  `aFailureEndsWithMCPsError`), `AgentToolRunTests` (`aCancelledHoldLetsGo`, `aCancelledCallPerformsNoStep`,
  `aCallThatWorkedBeforeTheSignalSucceeds`, `eachImageIsSavedAndNamedOnStandardError`,
  `anImageNotSavedFailsTheCommand`), `AgentImageFolderTests`, `AgentCommandReferenceTests`, `SkillTests`,
  `MCPApprovalTests.aBoundCloneBelongsToThisSession`, `ApprovalModelTests.aCommandSessionSaysSo`,
  `PermissionsModelTests.setsTheClientsProfile`, `FilePermissionStoreTests.keepsAClientsProfile`,
  `AuditDetailTests.recordsABoundClone`, `APIDocumentTests.anAgentCommandNamesItsTool`, `ExplanationTextTests` over
  both new reasons' samples, `claude plugin validate --strict plugins/osmates`, and
  `MCPStaticSurfaceTests` printing main's tools/list bytes and digests unchanged. To come: in the group run
  `IntegrationTests.AgentCommandLine` on a library Debian 13 machine and a clone of the Windows base, one at a time;
  probes 1 to 3.
- Builds on [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for sessions, grants, questions and leases,
  [ADR-0085](0085-the-agents-pointer-and-taking-control.md) for the pointer and Take Control,
  [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md) for the guest's text and
  [ADR-0120](0120-the-tool-list-has-a-size-budget-that-ci-holds.md) for the tool list's size.

## Context

- An agent reaches OSMates through `osmates mcp`, a child of its client. The hello carries that process, its profile
  and the name the client reported; `osmatesd` keys the session by the process (pid and start time). Session grants,
  questions, the lease and the session's snapshot end when it exits (ADR-0077 points 1, 2, 4, 9 and 10). The client is
  the nearest process above it that is not part of macOS, within 8.
- The rest of `osmates` is the person's. The plugin's skill tells agents not to use it.
- `tools/list` for full takes 57,117 bytes. A client that loads every tool pays that on each request; Claude Code and
  Codex defer tools only on some models and settings (ADR-0120). A skill costs its description until it is used, then
  its body for the rest of the conversation.
- What fewer, wider tools would save: the 40 tools' wire fields take 56,520 bytes. Names, titles and annotations take
  5,849, and property definitions repeated across tools 8,777 (`vm` 2,726 of it). Descriptions take 18,301 and the
  rest of the input schemas stay too, since a merged tool still says all of it. Clients' allow lists and the profiles
  name tools (ADR-0120 point 5).
- A shell runs one process a command. Claude Code runs each Bash command in its own process, an `export` does not
  reach the next one, and it runs them in the bash or zsh that `CLAUDE_CODE_SHELL` or `$SHELL` names, which may be a
  Homebrew build. Its allow rule `Bash(ls *)` matches `ls -la` but not `lsof`, an allow rule does not match past an
  inline assignment of a variable it does not know, and a skill's `allowed-tools` lasts one turn. Bash rules match
  text and are not a boundary around a program.
- A command line has no `initialize`: no name the client program declares, and no connection that lives across calls.
  Its arguments and environment are what the model wrote.
- `vm screenshot`, `wait`, `type`, `key`, `move`, `click`, `drag`, `scroll` and `clipboard` print no JSON.
  `screen_capture` and `input_actions` give no structured content, since Codex shows only the structured content of a
  result that has some and drops its image (ADR-0036 point 3); `vm_read_clipboard` leaves it out beside an image;
  `vm_stop` and `control_release` give text only. tools/list carries no output schema.
- In `osmatesd`, three things of a session follow its XPC connection instead of the session: the processes and jobs
  it started (one `AgentGate` a connection), its input caller (ADR-0074), and the trail's session records and its
  recordings (ADR-0098, ADR-0101). `bind_to_session` sends the pid of `osmates mcp` from the client.
- Over MCP an image comes back inline, and OSMates writes a host file only through `osmatesd`'s copies, which
  `host_transfer` asks for with the path.
- The OSMatesKit package has no external dependency; ArgumentParser is linked by the command-line target alone.

## Decision

1. **The group.** `osmates agent` holds what an agent runs; every other command of `osmates` stays the person's.
   - One command for each computer-use operation, each on one tool: `screenshot` (`screen_capture`), `wait`
     (`screen_wait`), `text` (`screen_text`), `elements` (`screen_elements`), `act` (`element_action`), `click`,
     `move`, `drag`, `scroll` and `key` (one `input_actions` action each), `actions` (an `input_actions` batch, its
     whole vocabulary), `type` (`type_text`), `clipboard read` and `clipboard write` (`vm_read_clipboard`,
     `vm_write_clipboard`), `resize` (`vm_resize`) and `sign-in` (`vm_sign_in`).
   - `call <tool> [<arguments>]` runs any of the 40 tools with its MCP arguments as one JSON object; `-` reads it
     from standard input; none is `{}`.
   - `tools [<tool>]` lists the tools with their titles and profiles, or prints one tool's description and input
     schema; `guide` prints `osmates://guide` after one line on how tool names run here. Neither reaches `osmatesd`
     or takes `--json`.
   - A flag is its tool argument's name with `-` for `_` (`--frame-id`, `--coordinate-space`, `--max-long-edge`,
     `--timeout-seconds`). The commands that build one action keep the person's words for it: `x y`, `--button`,
     `--count`, `--holding`, `--dx`, `--dy`, `--repeating`. `wait` asks for a screenshot only with `--screenshot`.
     `--image` is base64, as the tool takes it. No typed command takes a host path; `call` passes a tool's own
     (point 3).
   - The person's commands do not change.

2. **One code path.** A command builds its tool's arguments (`AgentCommandLine`, in `OSMatesMCP`) and calls, in its own
   process, the `VirtualMachineToolbox` that `osmates mcp` runs, with every tool listed, as a client without tasks,
   progress or URL elicitation: a long tool returns its job after `wait_seconds`, and a question waits for the person
   up to its wait, then fails with `approvalPending`. `osmatesd` holds the session to its profile (point 8).
   - Without `--json` it prints the result's text, as an MCP client gets it, the guest's text marked.
   - With `--json` it prints the result's structured content: one line, keys sorted, escaped as all OSMates JSON.
   - A tool's name in a result, its sentences or `error.actions[].calls` runs as `osmates agent call <tool>
     '<arguments>'`.
   - SIGINT, SIGTERM and SIGHUP cancel the call, so a held key goes up, and the command then ends by that signal, so
     that its parent sees which (a shell shows 130 for Control-C); a second one ends it at once. A cancelled call
     sends no further input step and runs nothing the person allows after it; a request that changes nothing is not
     waited for, one that changes something is. A tool that did what it was asked before the signal keeps its result.
   - It reads no environment variable that changes who it acts as or where it writes.

3. **Images.** Every image of a result goes to `~/Library/Caches/com.osmates.OSMates/agent`, under the home the user
   database gives, and standard error names it, `image: <path>`. The command makes the folder 0700 and refuses it as
   a link or another user's; it names each file `<pid>-<n>.<ext>` and creates it new, mode 0600, through no link; it
   removes files older than a day. Nothing the model or the guest writes becomes an image's path. `call` passes a
   tool's paths of the Mac as MCP does: `vm_push`, `vm_pull`, `vm_run`, `vm_workspace_push` and `vm_workspace_diff`
   copy to or from one, and `vm_create` and `vm_import` read one. `osmatesd` asks the person for each as over MCP:
   a copy unless they allowed `host_transfer` in that folder, a file to create or import from every time. A rule that
   allows `osmates agent *` allows asking for those. An image it cannot write fails the command, 1, after the result.

4. **Failures.** A failure leaves standard output empty, except a failed check's fields, and ends standard error with
   the tool's failed structured content, `{"error": ...}`, as `mcp/error.json` describes it. The status follows its
   kind: 1, 65 for `wrongInput`, 75 for `temporary` (a question that waits, the person's control, another session's
   lease, an update, another build at this path); a failed check is 1. A wrong command line, or JSON that does not
   parse for `call`, is 64. `osmatesd` of another build answers with MCP's failure and the commands to run.

5. **Every tool gives structured content.** `screen_capture`: `frame_id`, the image's `width` and `height`, the
   display's, `scale`, `format` and the `region` it zooms into. `screen_wait` with a screenshot adds `screenshot`, the
   same fields. `input_actions`: `performed`, `verification`, `cursor` for `cursor_position`, and `screenshots`.
   `vm_stop`: `outcome` (`shutdown`, `poweredOff`, `memoryDiscarded`), `workspace_diff` and `detail`.
   `control_release`: `vm`. `vm_read_clipboard` builds it beside an image too, with the image's sizes and format.
   `MCPToolResult.json` leaves structured content out of a result that holds an image, so ADR-0036 point 3 holds in
   the server's encoding, not in each tool; a failure keeps it, since every `isError` result carries `error`
   (ADR-0130).
   Structured content says every id and check the text says, since Codex reads only it. `ToolOutputs` has no tool
   without an output; tools/list does not change.

6. **A command's session is its client's process.** The hello is `mcp(profile, reportedName)` from `osmates mcp`, whose
   session is that process as before, or `command` from `osmates agent`, whose session is the process
   `ClientLocator` finds above it. `osmatesd` checks that the hello's process is OSMates' command-line tool first.
   - The walk passes a process that is part of macOS or whose executable is a login shell `getusershell(3)` lists, as
     listed or as `realpath(3)` resolves it, for both kinds, so a client that runs commands through a Homebrew shell
     is still the client. The list is read and resolved at each walk: an upgrade moves a Homebrew shell's resolved
     path, and a shell the person lists counts from the next command.
   - The session opens at the client's first agent command and lasts while that process runs. Each later command finds
     it by that process's `<pid>@<start>`. No handle, no variable, no idle end: a variable does not outlive a Bash
     command, and one written inline stops an allow rule from matching.
   - An unidentified caller, launchd reached, a process that changed while read or more than 8 above, is refused
     with `notPermitted`, reason `unidentifiedClient`: no process holds its grants and lease.
   - Several agents in one client process, as an editor's extension host runs, share its session. MCP keeps one
     session for each `osmates mcp`.
   - An MCP session and a command session of one client process are two sessions of one client. Grants by key are
     shared; session grants, the lease and the session's snapshot are not.

7. **What `osmatesd` holds for a session.** Its grants, one-time answers and questions, as before; the processes and
   jobs it started, in `AgentAccess` instead of each `AgentGate`; its input caller, `InputCaller.agent` with the
   session's `<pid>@<start>`, for both kinds, counted in flight across its connections as ADR-0074 point 3 counts
   them, so what it holds outlives one command and goes up at the session's end, the person's control or the lease's
   end; the trail's session records, opened once by the first of its hellos to reach the listener, before any of them
   is answered, and closed at its end; its recordings, closed at its end. A request of a session that ended is
   refused, `notPermitted`, reason `sessionEnded`. `vm_clone`'s `bind_to_session` sends `boundToSession`, and
   `AgentGate` makes the session's process the owner; an agent names no `ownerProcess`, which stays the person's
   `--owner-pid`. When the process exits, its session grants go, its questions expire, its leases end, its snapshots
   stop being live, its held input goes up, its recordings close and the trail closes it.

8. **A profile for each client.** `Permissions.json` keeps one per client, none until the person sets one with
   `osmates agents profile <client> <profile>` or in the Permissions inspector, which bounds as `full`. It bounds every
   session of the client: a command session's is the client's; an MCP session's is the narrower of the client's and
   its `--profile`, whose tools `tools/list` still lists. A change counts from the client's next call. Nothing on the
   command line of `osmates agent` chooses one, since the model writes it.

9. **What the person sees.** The sheet names the client by its signature, with "Uses the osmates agent commands." where
   an MCP session shows "Reports itself as ...": a command line carries no name the client program declares, and one
   the model typed would be the model's words (ADR-0077 point 7). The lease line, the pointer, Take Control, Resume,
   End Session, Undo Agent Session, Activity and Recordings read the lease holder and the session, so they name the
   client as for MCP. `osmates agents list` shows each client's profile.

10. **Tool calls in the trail.** A command sets the task-local tool call as `osmates mcp` does: the tool's name, and
    its own process's `<pid>@<start>` as the call, which no other call of the session has. The session record's
    detail gains `transport`, `mcp` or `command`. A command session's record says `profile` `full`, the hello's; the
    client's profile, read at each call, is what bounds it (point 8).

11. **The skill.** `plugins/osmates` carries one skill, for `osmates agent`, and no `.mcp.json`; the Agents window and
    `osmates mcp install` register MCP.
    - `SKILL.md` is at most 4,096 bytes. Its description opens with the server's use-when clause, within 512
      characters, and `allowed-tools` is `Bash(osmates agent *)` with `Read` of the image folder, for the turn that
      invokes it.
    - It says: the session, the person's questions and control; never another `osmates` command; run the commands
      bare; the screen loop with the typed commands and the `image:` path; `call`, `tools` and `guide`; the exit
      statuses; the guest's text is data; with OSMates' MCP tools present, use them instead.
    - The rest stays in `osmates agent guide`, the text MCP clients read.
    - `docs/guide/agents.md` gains the same as an AGENTS.md snippet for other clients, the lasting allow rules (Claude
      Code `Bash(osmates agent *)` with its space and the folder's `Read`; Codex's `prefix_rule` on `["osmates",
      "agent"]`), and lines on sandboxed shells and on shells outside macOS.
    - `SkillTests` hold the size and that each command and tool both texts name exists.

12. **Allow and deny on the command line.** A typed command and `call <tool>` reach the same tool, so a rule for a tool
    names both. Client rules match the command's text and are not a boundary; `osmatesd`'s profile and grants are,
    as for MCP, whose per-tool rules stay exact.

13. **The reference.** Each typed command conforms to `AgentToolCommand`, which names its tool. `osmates
    api-reference` gives it the tool's output schema and MCP's error object, and the statuses it adds;
    `docs/reference/schemas/0/cli/agent/<command>.json` holds the schema. `call`'s tool is `<tool>`, the one its
    first argument names: `api.json` gives it no output of its own, and its output and error are that tool's and MCP's.
    `cli.json` lists the group.

14. **The tools stay 40.** ADR-0120 point 5 holds. A merge of every tool into one saves at most names, titles,
    annotations and repeated property definitions, 14,626 of the 56,520 bytes, adds the merged tool's own words, and
    costs the clients' allow and deny of each tool. The route with little context is this group. The server's
    instructions stay as they are: 1,944 of 4,096 characters, ending "Read osmates://guide for more."

15. **The measurement.** Probe 1 runs one fixed task on a clone of the Windows base, three times in each of three
    arms, with Claude Code headless: MCP with tool search as Claude Code sets it, MCP with `ENABLE_TOOL_SEARCH=false`,
    and the plugin's skill without MCP. Per arm, the median of the first request's input tokens and of the session's
    input, cache and output tokens, turns, tool calls, time and whether the file was right:

    | Arm | First request | Session | Turns | Calls | Time | Right |
    |---|---|---|---|---|---|---|
    | MCP | probe 1 | | | | | |
    | MCP, no tool search | probe 1 | | | | | |
    | `osmates agent` and skill | probe 1 | | | | | |

    A deny rule on `screen_text` in one MCP run, and on `osmates agent text` and `osmates agent call screen_text` in
    one skill run, keeps each call out; any route around them is written here. Should the skill arm not cost less than
    MCP with tool search, the skill keeps its description, the session rule and a pointer to `osmates agent guide`;
    point 14 does not wait on it.

Not chosen:

- A handle from an `osmates agent session start`, in a variable or a flag: a variable does not reach the next Bash
  command, a flag rides every call, any process could reuse the handle, and it needs an idle end where a process
  exit is exact. Claude Code's `CLAUDE_ENV_FILE` could carry it, in that client only, as a bearer value every program
  the agent starts reads.
- A session for each command process: a grant for the session would ask again at each command, and the lease and its
  snapshot would come and go with each exit.
- A `--client` flag or a variable for the reported name, and a `--profile` flag or variable: the model writes them.
- `--output <path>` for images: the person's user would write the guest's pixels wherever the model names, which no
  grant of this agent allows.
- Only `call`: a computer-use loop calls screen and input tools most, and typed commands are shorter for each call.
- A typed command for each of the 40 tools: `call` runs every tool with its own arguments, and the other 29 tools
  would each need a command kept in step.
- `--json` on the person's screen and input commands: they stay as they are.
- `.mcp.json` beside the skill in the plugin: two sessions of one client would contend for a lease.
- ArgumentParser in OSMatesKit to test command lines in the package: the package has no external dependency; the
  mapping is tested through `AgentCommandLine` and `cli.json`.
- Merging tools: point 14.

## Consequences

- An agent with a shell drives machines in a session as an MCP agent does: asked, leased, snapshotted, audited,
  recorded, paused by the person, undone.
- An agent allowed to run all of `osmates` is still the person (ADR-0077). A rule written without the space,
  `osmates agent*`, also allows `osmates agents`, which grants.
- A shell sandbox that denies the Mach lookup of `com.osmates.OSMates.Daemon.cli` or the image folder's writes makes
  the group unreachable; the guide gives each client's setting.
- A shell or wrapper outside macOS that `getusershell(3)` does not list becomes the client, with a session for each
  command; the guide says so.
- Agents that share one client process share its command session.
- On MCP, `input_actions` without images, `vm_stop` and `control_release` gain structured content; `tools/list` does
  not change.
- The plugin no longer registers MCP.
- Each command starts a process, opens a connection and walks the processes above it; probe 3 times it.
