# ADR-0120: The tool list has a size budget that CI holds, and each tool is one kind of operation

- Status: accepted. Roadmap AG-23; while GitHub Actions starts no job, the notices of `make test` at the host gate stand
  in for CI's. Amends point 7 of [ADR-0036](0036-mcp-surface.md): a description, of a tool or of a node in its schema,
  is at most 1,024 UTF-16 code units, not under 2,048 characters; the instructions are at most 4,096 and open with what
  the server does and when to use it; `tools/list` keeps within 8,000 bytes a tool and 64,000 in all. The tool count
  was 39; it is 40 since `vm_import` (roadmap FX-74): the unit tests count 40, and
  `IntegrationTests.Recording.keepsRecordingsAwayFromAgents` takes the count and the names from
  `docs/reference/mcp.json`. Amends point 5 of
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md): each MCP tool declares one kind of operation, `vm_run`
  two (run and copy), and tools are not merged into one that takes an `action`. The `tools/list` sizes and digests in
  the evidence of
  [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md) are those after this ADR.
  Points 1 and 8 are amended by
  [ADR-0130](0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md): the budget and the lint hold
  what tools/list carries, which holds no output schema; the reference publishes the output schemas, and
  `ToolSchemaTests.outputSchemasStayOutOfToolsList` holds it.
  Point 4 is amended and point 5 kept by
  [ADR-0143](0143-agents-drive-machines-with-osmates-agent-in-the-session-mcp-opens.md): the plugin's skill keeps the
  instructions' use-when clause and names `osmates agent`; the command group with a skill is measured beside the tools
  in its point 15, and the tools stay unmerged.
  Amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  on 2026-11-03: `vm_egress` brings the list to 41 tools within the same budget; MCP gets no restart tool, and
  `vm_egress` tells an agent that `vm_stop` then `vm_start` restarts the machine.
- Date: 2026-10-30
- Evidence: `ToolSchemaTests` (`everyClientTakesTheTool`, `theInstructionsFitInClaudeCode`,
  `theInstructionsOpenWithWhatAndWhen`, `everyToolDeclaresItsOperations`, `theRulesCatchWhatClientsReject`,
  `theRulesHoldDescriptionsTo1024CodeUnits`) and `MCPStaticSurfaceTests.toolsListFitsItsBudget`. At this ADR the largest
  form of full's list is 2025-11-25's, 53,332 bytes of 64,000 for 39 tools; operator's is 44,129 for 35; read-only's is
  2026-07-28's, 14,547 for 13. The largest tool is `input_actions`, 5,482 bytes of 8,000. The longest description is
  `vm_info`'s, 1,000 code units of 1,024, and the instructions take 1,944 of 4,096, their first sentence 229 of 512.
  With `swift test --filter MCPStaticSurfaceTests` and the listing's ceiling at 50,000, the suite printed
  `::error title=tools/list budget::full: 53332 of 50000 bytes, 39 tools; largest input_actions 5482 of 8000`,
  failed with `full tools/list is 53332 bytes` and exited 1; with a tool's ceiling at 5,000 it failed on
  `input_actions is 5482 bytes` for operator and full; a `vm_info` description of 1,025 failed
  `everyClientTakesTheTool`, and a first sentence without "use it when" failed `theInstructionsOpenWithWhatAndWhen`.
  None of those changes was committed.

## Context

A client hands the model every tool's definition up front, or the names until a search loads one:

- Claude Code loads tool names and the server's instructions at the start, and a definition when tool search finds
  it. It loads every tool up front when tool search is off, for example with `ENABLE_TOOL_SEARCH=false`, on models
  before Opus 4 and Sonnet 4, behind a gateway that rejects tool search, and with `auto` while all tools take less
  than 10% of the context. It cuts the instructions and a description it loads up front at 4,096 characters, and a
  description it loads through search at 16,384; search matches within the first 4,096.
- Codex defers MCP tools behind `tool_search` on models that support it, and loads them up front on others, such as
  a model it has no metadata for and its Amazon Bedrock models. It compacts an input schema over 5,000 bytes and asks
  servers to keep the instructions' first 512 characters self-contained. The MCP tools of Agent Plugins v1 packages
  share a budget of 8,000 bytes a tool and 64,000 in all, past which Codex hides them; a server in `config.toml`,
  where `osmates mcp install codex` puts OSMates, is outside it.
- Gemini CLI sends every active tool's declaration with each request, and the instructions whole.
- VS Code defers tools only on endpoints with tool search, refuses more than 128 tools in a request across all
  servers, and cuts a schema node's description at 1,024 characters for GPT-4 models.
- OpenAI's Chat Completions has refused requests with a function description over 1,024 characters
  (`string_above_max_length`), by developers' reports from 2023 to 2025; its reference does not state the limit. The
  refusal fails the whole request, with every server's tools.
- Gemini's and OpenAI's function calling guides suggest 10 to 20 tools at most, softly.

`tools/list` took 53,127 bytes for a full-profile 2025-06-18 client after
[ADR-0108](0108-input-names-the-frame-its-points-come-from.md), and grows with each tool. AG-11's lint held each
schema, not the sum, and held descriptions and the instructions to Claude Code's former 2,048 characters; three
descriptions were over 1,024. `MCPStaticSurfaceTests` printed each profile's bytes for
[ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md) and held them to nothing. Fewer, wider
tools that take an `action` cost fewer bytes, but profiles and the clients' allow lists (Codex's `enabled_tools`,
Gemini CLI's `includeTools`, Claude Code's permissions) name tools.

## Decision

1. **What is counted.** The `tools/list` result as `StdioTransport` writes it, for each profile, in the two largest
   forms the server writes: 2026-07-28's, whose envelope carries the server's name and cache fields, and
   2025-11-25's, whose long tools carry `execution`. Earlier versions get 2025-11-25's tools without it. The larger
   form counts, and a tool is its object in the 2025-11-25 form. Bytes, not tokens: each model tokenizes JSON its own
   way, and bytes need no tokenizer. A tool's object holds no `outputSchema`: the output schemas are in
   `docs/reference/schemas`, and `MCPTool` has none to list (ADR-0130).
2. **Ceilings.** A tool takes at most 8,000 bytes and a listing at most 64,000. They are Codex's numbers for Agent
   Plugins, the one byte budget for a server's tools that a client OSMates registers with keeps. They bind OSMates in
   no client today; they keep the list at a size a client plans for. Every profile is held to the same 64,000: the
   others list a subset of full's tools, so full's is the one that can cross it. Both are constants in
   `ToolSchemaRules`, beside the schema rules.
3. **Characters.** A description, of a tool or of any node of its schemas, is at most 1,024 UTF-16 code units: Chat
   Completions' limit and VS Code's cut, and within Claude Code's 4,096 whether a tool loads up front or through
   search. The instructions are at most 4,096, Claude Code's cut. How-to text that does not fit goes to the
   description of the parameter it is about, or to `osmates://guide`: `input_actions` names each computer tool's
   actions in `action` and its typing limit in `actions`, and `screen_elements` its scopes in `scope`.
4. **The opening.** The instructions open with one sentence, within 512 characters, that says what the server does
   and when to use it: "OSMates runs macOS, Linux and Windows virtual machines on this Mac: use it when a task needs
   a machine to run commands in, to test or build something away from the Mac, to try a risky change, or to use a
   desktop app by its screen." It says what the plugin's skill says.
5. **One kind of operation a tool.** Each tool declares one `AgentOperation.Kind`; `vm_run` declares `run` and
   `copy`, since a run copies its workspace. A tool may choose among ways of doing its one kind, as
   `element_action`'s `action` and `input_actions`' actions do, or check what it would do without doing it. What
   needs another kind's grant is its own tool. Tools are not merged into one that takes an `action`, within a kind
   either, since profiles and the clients' allow lists name them. `everyToolDeclaresItsOperations` holds the kinds;
   review holds the rest.
6. **CI.** The unit tests in `make test`, which CI's Unit tests step runs, hold all of it. `toolsListFitsItsBudget`
   prints a line a profile, such as `::notice title=tools/list budget::full: 57308 of 64000 bytes, 40 tools; largest
   input_actions 5695 of 8000`, which GitHub Actions shows as an annotation of the run. Past a ceiling the line
   starts `::error` and the test fails, so the pull request's check fails. No job or script is added.
7. **Moving a limit.** A ceiling or a character limit moves only by amending this ADR with the reason. Near one,
   descriptions get shorter and how-to text moves to a parameter or `osmates://guide`; tools are not merged.
8. **Not used.** `_meta` with `anthropic/alwaysLoad`, which makes Claude Code load a tool up front, the cost this
   budget bounds; a ceiling on the number of tools, which VS Code counts across servers and the profiles already
   narrow; ceilings per profile below full's; a second check over `docs/reference/mcp.json`; `outputSchema` in
   tools/list, whose output schemas with their `$defs` would take full's list far past 64,000 bytes (ADR-0130).

## Consequences

- A pull request sees what its tools cost in its own CI run, and one that crosses a ceiling fails there.
- A client behind Chat Completions no longer meets a description it refuses. The tools take the same arguments;
  `input_actions` lists its vocabulary in `action` rather than in its description.
- `vm_info`'s description has 24 code units left and `input_actions`' 66: what they say next goes in a shorter
  sentence, a parameter or the guide.
- Full keeps about a sixth of its ceiling free. The tools for USB passthrough and import take much of it.
- Clients that defer tools still get each tool's whole description; the budget bounds the clients that load all.
