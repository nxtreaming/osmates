# ADR-0012: A dual-era MCP server of our own, served by `osmates mcp`

- Status: accepted. The last consequence is superseded by
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md): osmatesd holds each agent's session to what the person
  allowed its client.
  Amended by [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md) (SF-10 part 3): a request whose id
  is still running gets JSON-RPC's -32600 and does not run, as MCP forbids reusing an id in a session; a cancelled
  request's id stays taken until its call ends, and the next build does not run a cancelled call.
  Corrected for roadmap QA-11 (2026-11-03): the Context's sentence on the Swift MCP SDK's activity. The decision
  stands until a release of the SDK has 2026-07-28 and tasks.
  Point 3 is amended by [ADR-0150](0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md) on
  2026-11-04: MCP also runs over Streamable HTTP on 127.0.0.1:7330, served by `osmates-remoted` with the same
  `MCPServer`, whose sink names the request each message belongs to.
  Point 3 is amended by [ADR-0151](0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md) on 2026-11-04: MCP also runs as lines between two Macs' helpers, for
  `osmates mcp --mac`, served on the paired Mac by the same `MCPServer` in stdio's mode.
  The Context's eras were checked on 2026-11-08 for roadmap AG-18, against the installed clients and with no model
  behind them. Claude Code 2.1.319 asks a stdio server `server/discover` and speaks 2026-07-28, declaring URL
  elicitation, and the tasks extension only in a session that takes MCP tasks: a `claude -p` that reads stream-json
  with `CLAUDE_AUTO_BACKGROUND_TASKS=1` and keeps its built-in tools, not a one-shot one nor one with `--tools ""`.
  It reads a finished task's result from `tasks/get`. Codex 0.167.0 still opens with `initialize` and 2025-06-18; with
  its feature `mcp_connection_sharing`, off by default and settable in the person's `config.toml`, it asks
  `server/discover` first and speaks 2026-07-28. Evidence: `IntegrationTests.ClientContract`
  (`claudeCodeFollowsATaskToItsResult`, both passes of `codexSeesTheScreen`).
- Date: 2026-10-07
- Evidence: [spike S5](../spikes/2026-10-07-s5-mcp.md), `IntegrationTests.AgentProtocol`, `OSMatesMCPTests`

## Context

Agents reach OSMates over MCP. In October 2026 clients speak two eras:

- **Modern (2026-07-28):** Claude Code. No handshake; every request carries its version and capabilities.
- **Legacy (2025-06-18, 2025-11-25):** Codex, Gemini CLI, MCP Inspector, and Xcode through the Claude and Codex
  agents it runs. They start with `initialize`.

The Swift MCP SDK's latest release, 0.12.1 (2026-05-07), stops at 2025-11-25 and has no tasks. Its main branch is
active again since late October 2026, with 2026-07-28 in an open pull request. The part of MCP that OSMates needs is
small: JSON-RPC over stdio, discovery, and tools.

## Decision

1. **Our own core.** OSMates implements MCP in its own adapter module, `OSMatesMCP`. `MCPServer` is generic over
   an `MCPToolbox`, and `VirtualMachineToolbox` is the OSMates tool set. The module depends on Application and
   Domain only.
2. **Both eras.** `MCPServer` serves modern requests statelessly by the version in their `_meta`, and serves legacy
   clients after `initialize`, on the same connection if need be. It follows the modern MUST rules:
   - `server/discover`;
   - `resultType` on every result;
   - `-32602` for missing required metadata;
   - `-32022` with the supported versions.
3. **Transport.** The transport is stdio: `osmates mcp`, launched by the agent. The process reaches `osmatesd` over
   XPC (ADR-0007) like the rest of the command-line tool. HTTP waits until there is a need and a safety model for
   it.
4. **Tools.** The tools are thin calls into `VirtualMachineService`: `vm_list`, `vm_start`, `vm_stop`,
   `screen_capture` and `input_actions`.
   - Input uses the computer-use action vocabulary (`left_click`, `type`, `key`, `scroll` and so on).
   - Coordinates are display pixels by default, or screenshot pixels or a 0–999 grid on request.
   - Screenshots are scaled to a requested long edge (default 1280) and report their scale.
   - Annotations mark `vm_list` and `screen_capture` read-only, and `vm_stop` and `input_actions` destructive.
5. **Untrusted content.** Tool descriptions are fixed text. Nothing from a guest is ever placed in them, and the
   server's instructions tell the model that guest content is untrusted.

## Consequences

- Any agent that speaks either era works without a bridge or SDK upgrade. When Codex and others move to the
  modern era, nothing changes.
- OSMates owns protocol conformance, so the unit tests encode each MUST rule that a client was seen to enforce,
  and a spec revision means a code change here.
- Until phase 3 adds approval and leases, any agent registered with OSMates can drive every running machine.
