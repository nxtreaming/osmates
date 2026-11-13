---
status: proposed
date: 2026-11-13
---

# ADR-0200: The app runs the person's own coding agent over ACP, and the agent drives machines through `osmates mcp`

- Builds on [ADR-0012](0012-mcp-server.md) and [ADR-0036](0036-mcp-surface.md) for `osmates mcp` and its profiles,
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for agent sessions, grants, questions and leases,
  [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) for the audit trail,
  [ADR-0102](0102-guest-content-is-marked-and-bounded.md) for text from outside the host and
  [ADR-0155](0155-library-window-and-shared-engine.md) for the app's windows and links.

## Context

- People already run coding agents on their Mac and connect them to `osmates mcp`. They asked to work with that same
  agent inside OSMates, next to a machine, without a terminal.
- The Agent Client Protocol (ACP) is the open standard for this: a client starts an agent as a subprocess and speaks
  JSON-RPC 2.0 with it on standard input and output, one message a line
  (agentclientprotocol.com/protocol/v1/overview.md, /transports.md). Version 1 is stable; version 2 is a draft.
  - The client calls `initialize`, `session/new` with a working folder and MCP servers, `session/prompt` for a
    turn, and the notification `session/cancel`. `session/load`, `session/resume`, `session/list` and
    `session/close` exist when the agent advertises them (/initialization.md, /session-setup.md,
    /session-list.md).
  - The agent streams `session/update` notifications: message and thought chunks, tool calls and their updates,
    plans and session titles (/prompt-turn.md, /tool-calls.md, /agent-plan.md). A tool call's content can be a diff
    of a file (`path`, `oldText`, `newText`).
  - The agent asks the client with `session/request_permission` before its own tool calls. On a cancel the client
    MUST answer each open question `cancelled`, and the agent MUST end the turn with the stop reason `cancelled`.
    `$/cancel_request` takes back a request (/cancellation.md).
  - The client offers `fs/*` and `terminal/*` only when it advertises them. An agent connects to every stdio MCP
    server it is given, with the `env` the client passes.
  - The security page: the agent runs with its process's rights; every string it sends is untrusted; clients
    should not open links or run anything from agent text, and should reveal bidi, zero-width and tag characters in
    commands, paths and diffs (/security.md).
- Official ACP libraries exist for TypeScript, Rust, Python, Kotlin and Java (agentclientprotocol.com/llms.txt). The
  three Swift libraries on the site are community ones (/libraries/community.md).
- Agents speak ACP natively or through an adapter, as the ACP registry lists them: Claude Code through
  `@agentclientprotocol/claude-agent-acp` (`claude-agent-acp`), Codex through `@agentclientprotocol/codex-acp`
  (`codex-acp`), Gemini CLI as `gemini --acp`, goose as `goose acp`, OpenCode as `opencode acp`
  (github.com/agentclientprotocol/registry). Each signs in its own way.
- The repository already has JSON-RPC pieces: MCP's `JSONValue`, `JSONRPCMessage` and `JSONRPCError`, and the
  `LineChannel` port with its socket adapter `LineSocket`, which bounds a line and stops reading while lines wait.
- A machine window belongs to its worker, which ends when the machine's window closes; an inspector in it would
  shrink the display, which a Windows guest follows with a new screen size
  ([ADR-0044](0044-display-follows-the-window.md)).

## Decision

1. **Client.** The app is an ACP version 1 client. `OSMatesACP` implements it over MCP's JSON-RPC types, made
   `package`-visible, and the `LineChannel` port. No community Swift library is taken: none is official, and the
   repository's own pieces already parse, bound and frame the messages. A version 2 agent that cannot speak 1 is
   ended with a message that names its version.
2. **The agent.** `ChildLocalAgents` (Platform) finds the agents the person installed and starts one.
   - It looks for each catalog entry's command on the app's PATH, then in `~/.local/bin`, `/opt/homebrew/bin`,
     `/usr/local/bin`, `~/.npm-global/bin`, `~/.bun/bin`, `~/.volta/bin`, `~/.cargo/bin` and nvm's node folders.
     The person can also choose any program, which the app remembers.
   - OSMates never installs, downloads, updates or signs in an agent, and reads or stores none of its keys. An agent
     that answers `session/new` with `-32000` gets the words "isn't signed in" and a pointer to its own sign-in. The
     client does not offer terminal sign-in.
   - The agent runs as the person, with the app's environment and the PATH extended by its own folder and the
     folders above, in the folder the person picks. Its standard input and output are one end of a socket pair,
     close-on-exec on both ends; standard error is kept to its last 8 KiB for the panel. A line is at most 32 MiB.
   - Closing the window closes the agent's input, and SIGTERM, then SIGKILL, end one still running 2 seconds later.
3. **OSMates' tools.** Each session gets one MCP server: the app's own `osmates mcp`, with the profile the person picks
   (Full by default, as in Connect), and an empty `env`. Its calls are an ordinary agent session of the agent's
   program, so osmatesd's profile check, grants, questions, leases and audit apply as to any agent. The panel
   grants nothing and answers none of osmatesd's questions.
4. **Capabilities.** The client advertises no `fs` and no `terminal`: the agent reads, writes and runs on the Mac
   with its own tools and rights, which OSMates neither widens nor narrows. Those requests, and any other request but
   a permission question, get `-32601`.
5. **The panel.** `LocalAgentView` (Interface) over `LocalAgentModel` (Presentation) shows the conversation:
   - the person's prompts, the agent's messages and thoughts, its plan, which each update replaces, and its tool calls
     with kind, status, paths, input and content;
   - a diff as lines marked with `+` and `-`, 3 lines of context, at most 5,000 lines a side, read-only;
   - the agent's text with its control, bidi and hidden characters escaped, Markdown's inline styles kept and links
     removed;
   - a permission question as a sheet in OSMates' words, by the call's kind, with the agent's title and option
     names shown as the agent's. Allow options are never the default; Escape picks the agent's reject-once option, or
     answers `cancelled` when it has none;
   - Stop, ⌘., which sends `session/cancel`, answers the turn's open questions `cancelled` and marks its unfinished
     tool calls cancelled;
   - New Conversation, and earlier conversations from `session/list` in the folder, opened with `session/load`, which
     replays them, or else `session/resume`.
6. **Windows.** The app hosts the panel, so a session outlives a machine's window and the worker links nothing of it.
   Window > Agent opens one for any machine. Ask Your Agent, in the app's and the machine window's Machine menus,
   opens one for that machine through `osmates://machine/<id>/agent`, and each session's first prompt carries a
   `resource_link` to `osmates://<name>/info`. A link only opens the window: nothing starts until the person clicks
   Start.
7. **Tests.** `FakeACPAgent` (Testing) speaks ACP's wire format in memory; `FakeLocalAgents` fakes the port for the
   model. Unit tests cover initialize, `session/new`, prompt turns, tool call updates, permission questions, cancel,
   `$/cancel_request`, session list and load, and an agent that quits. `ChildLocalAgentsTests` start real programs
   of macOS on the socket pair.

## Consequences

- People use the agent they already pay for and trust, signed in its way, without OSMates seeing a key.
- What the agent does to machines has the same limits and record as any agent's: a person's agent is never more
  trusted for coming through the app.
- The agent may ask twice for one action on a machine: once in its own question, for its tool call, and once in
  osmatesd's, for the machine. They guard different things.
- The agent's work on the Mac itself, outside machines, is the agent's and the person's, as in a terminal.
- The app links `OSMatesMCP` through `OSMatesACP`.
- Terminal sign-in, `fs` and `terminal` methods, elicitation, session modes, config options, slash commands, images in
  prompts and ACP version 2 are left for later.

## Alternatives

- **A community Swift library.** None is maintained by the ACP project, and each brings its own JSON and transport
  layer beside the repository's.
- **An official SDK through a helper in TypeScript or Rust.** It would add a runtime or a second language to the app
  for a protocol of a few methods.
- **The panel in the worker, as an inspector of the machine window.** The display would shrink and a Windows guest
  would change its screen size, the worker would link the client and MCP, and the session would end with the window.
- **OSMates as the agent's file system and terminal.** It would put OSMates between the agent and the person's own
  files without adding a guard: the agent runs as the person anyway.
- **Signing in for the agent.** It would make OSMates handle the agent's credentials, which it must not.
