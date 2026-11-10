---
status: accepted
date: 2026-10-08
---

# ADR-0036: The MCP tools speak the clients' vocabularies, in text first, behind a profile
- Builds on ADR-0012, which serves the 2026-07-28 and the earlier MCP eras from one stdio server.

## Context

The 12 tools of ADR-0012 worked in one client. Others dropped the screenshot, refused a schema, cut a
description or gave up on a long call. Each model family also drives a screen with words of its own, and a model
made to translate them makes mistakes.

## Decision

1. **Tools.** 27 tools in five groups: machines (`vm_list`, `vm_info`, `vm_create`, `vm_clone`, `vm_delete`,
   `vm_start`, `vm_stop`, `vm_sign_in`, `vm_logs`, `vm_events`), snapshots (`vm_snapshot`, `vm_snapshots`,
   `vm_revert`), the guest (`vm_exec`, `vm_read_file`, `vm_write_file`, `vm_push`, `vm_pull`, `vm_run`), the screen
   (`screen_capture`, `screen_wait`, `screen_text`, `input_actions`, `type_text`) and jobs (`job_status`,
   `job_output`, `job_cancel`). Long ones are jobs (ADR-0031).
2. **Text first.** Every result says in text what happened, with each id a later call needs: job, frame, machine,
   snapshot. Structured content repeats it for clients that read it.
3. **Images.** A result with an image has no structured content: Codex drops every content block of a result
   that has one (openai/codex#10334). The image's facts, its size, scale and frame, are in the text.
4. **Input vocabulary.** `input_actions` takes the actions of Anthropic's computer tool, OpenAI's computer tool
   and Gemini's computer use as they are, with their key names: `left_click`, `click`, `click_at`, `key`,
   `keypress`, `hotkey`, `scroll` in notches or in pixels, `left_mouse_down`, `hold_key`, `wait` up to 300
   seconds, `cursor_position`, `zoom`. After a failed action the rest of a batch is not run, and says so.
   `type_text` types on the US layout or pastes (ADR-0035).
5. **Coordinates.** Display pixels from the top-left corner by default. `coordinate_space` `screenshot` with
   `screenshot_width` takes the pixels of a scaled screenshot, and `normalized_1000` a 0 to 999 grid.
6. **Reading the screen.** `screen_capture` scales to `max_long_edge` and takes a `region` at full resolution.
   `screen_text` reads the text with Vision on the host, behind the `TextRecognizer` port, and gives each line's
   box in display pixels. `screen_wait` waits for a change or for stillness (ADR-0035).
7. **Schemas.** `ToolSchemaTests` checks every tool against what the Claude API, Amazon Bedrock, Gemini, OpenAI, Codex
   and Claude Code accept: an object at the root without combinators, one string type on every node, `enum` only
   on strings, names of `[a-zA-Z0-9_-]{1,64}`, a schema under 5,000 bytes, a description under 2,048 characters.
   Ranges are checked by the server, since clients drop them, and before the call does anything: a call refused for
   an argument asks the person nothing, starts no job, waits for nothing, takes no screenshot, reads no controls and
   sends no input. `osmates mcp` checks a machine request, a guest program, a guest path, a workspace's guest path, a
   forward and a clipboard's parts with the domain's own rules, and `vm_create` checks its request against this Mac's
   limits from osmatesd's status. What needs the state of a machine, its guest or the Mac is left to osmatesd and the
   guest, after any question to the person: names of machines, snapshots, jobs, elements and guest accounts; a name
   taken meanwhile, an IPSW's own minimums and the checksum file beside an image's URL, which the creation's job
   finds; `vm_resize`'s size against the machine's engine and system, `vm_grow_disk`'s against its disk, and
   `vm_forward` against the machine's forwards and the Mac's ports; a copy's or a workspace's files on the Mac; and
   coordinates and regions against the size the display shows, which `screen_capture` and `input_actions` read first,
   `input_actions` before it reads its actions, and `screen_text` against the screenshot it reads, before Vision
   reads it.
8. **Profiles.** `osmates mcp --profile` lists and takes only some tools: `read-only` looks, `operator` also uses
   the machines there are, `full` also creates, clones, deletes and runs throwaway machines. A tool outside the
   profile is unknown to the client. The profile is a filter in the server process, not a boundary: the daemon
   enforces nothing until machines have permissions.
9. **Resources.** `osmates://guide` tells how to use the tools. `osmates://{vm}/info`, `/screen` and `/events`
   give a machine's state, display and events. A subscription to info or events is told of the machine's events,
   through `subscriptions/listen` or `resources/subscribe`.
10. **No state in the connection.** The server keeps nothing a later call needs. A session goes on after its
    machine reverts or restarts and after `osmatesd` restarts.
11. **Registering.** `osmates mcp install <client>` registers the server with Claude Code, Claude Desktop, Codex,
    Gemini CLI, Antigravity, Grok Build, Cursor, VS Code, Devin, Cline, Zed, OpenCode and Xcode: through the
    client's own command where it has one, else by editing its JSON, JSONC or TOML file. It shows the change to
    its own entry, keeps a backup and the file's mode, and `uninstall` takes the entry out. `--profile` is part of
    the entry.
12. **Plugin.** `plugins/osmates` is a Claude Code plugin with the server and a skill, and the repository is its
    marketplace. A test checks the skill against tools that exist.
13. **Contract tests.** `IntegrationTests.ClientContract` runs Claude Code, Codex, Gemini CLI and Cursor's agent
    headless against a machine that shows a test pattern, and passes a client whose model reads the square's
    colour and place from `screen_capture`. `make contract` runs them, and a nightly CI job on a self-hosted
    runner.

## Consequences

- One tool call drives the screen whichever model family writes it.
- The first `screen_text` of a new build takes minutes, while the system prepares Vision's model for it.
- VS Code and Xcode have no headless mode, so no contract test: Xcode runs the Claude and Codex agents that are
  tested, and VS Code's era is covered by `IntegrationTests.AgentProtocol`.
- A profile narrows what a client is offered. It does not stop another process of the user from calling the
  daemon.

## Amendments

- Point 1 is amended by [ADR-0045](0045-clipboard.md), with `vm_read_clipboard` and `vm_write_clipboard` in the guest group: 30 tools.
- Point 1 is amended by [ADR-0044](0044-display-follows-the-window.md), with `vm_resize` among the machines.
- Point 1 is amended by [ADR-0058](0058-windows-accessibility-tree.md), with `screen_elements` and `element_action` in the screen group: 32 tools.
- [ADR-0060](0060-stops-wait-for-windows-servicing.md) gives `vm_stop` a `force` argument. Point 8 and the last consequence are superseded
  by [ADR-0077](0077-agent-permissions-approvals-and-leases.md): osmatesd limits the session to its profile and to what the person allowed, and
  `control_acquire` and `control_release` join the machines: 34 tools.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) adds `vm_suspend` to the machines and `discard_memory` to `vm_stop`: 39 tools.
- [ADR-0079](0079-snapshots-and-machine-settings.md) adds to point 2: `vm_snapshots` names each snapshot by its identifier first, with why it was
  taken and whether it is kept, without what deleting it frees (its point 9), and `vm_revert`'s result
  names the snapshot taken before the revert.
- [ADR-0082](0082-workspaces-and-shares-on-virtualization.md) adds `vm_workspace_push` and `vm_workspace_diff` to the guest group: 37 tools.
- [ADR-0084](0084-port-forwards-through-the-guest-agent.md) adds `vm_forward` to the machines: 35 tools.
- [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md) adds `vm_grow_disk` to the machines: 38 tools.
- Point 7 was amended on 2026-10-27: `element_action` acted on an element before it refused `coordinate_space`, and
  `screen_wait` waited before it refused `max_long_edge`; a tool now checks its arguments before it starts a
  job, waits, reads the screen or the guest's controls, or acts, `wait_seconds` among them ([ADR-0031](0031-long-operations-run-as-jobs.md) point
  3). `vm_create`, `vm_snapshot` and `vm_clone`, which checked theirs after the person was asked or in the
  job, check them before, as do the tools that reach the guest, for their programs, paths and workspaces,
  `vm_forward`, `vm_write_clipboard` and `vm_logs`.
- [ADR-0090](0090-linux-machines-from-arm-disk-images.md) adds paths and https URLs to `vm_create`'s `image`, and `checksum` and `user_data`;
  no tool is added.
- Point 10 is amended by [ADR-0093](0093-daemon-updates-restore-running-machines.md): `osmates mcp` of an earlier build hands its session to the installed
  build through `execv`, and the session goes on across an update.
- Points 1 and 9 are amended by [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): no tool or resource reads the audit trail; the tool count
  stays 39.
- Points 1 and 9 are amended by [ADR-0101](0101-recording-and-exporting-agent-sessions.md): no tool or resource reads a recording; the tool count stays
  39; `vm_info` says whether the machine records agents' sessions.
- Points 2, 3 and 9 are amended by [ADR-0102](0102-guest-content-is-marked-and-bounded.md): both forms of a result carry the guest's text inside
  `<guest-data>` marks and `guest_data` members, bounded at 32 KiB; a clipboard read with an image keeps no
  structured content; the info and events resources are marked; the tool count stays 39.
- Decision 2 is amended by [ADR-0104](0104-shared-errors-and-recovery-actions.md): an error result's structured content carries `error` with its
  message, code, kind and actions, and `vm_start` and `vm_run` take `queue`.
- Point 11 is amended by [ADR-0107](0107-agent-window-and-machine-access-settings.md): the app registers the server too, through the same `ClientRegistrar`,
  which looks for `claude` on the PATH, then in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`, runs it
  with its own folder first on the PATH and HOME set to the home it planned for, and ends it after 60
  seconds; a client's next step is typed; no tool reads the trail or a recording, and the count stays 39.
- Points 2, 3, 5 and 7 are amended by [ADR-0108](0108-input-coordinates-reference-display-frames.md): frame ids are strings, `input_actions` takes `frame_id`
  and refuses a pointer action of another epoch after its display read, `screen_wait` takes a frame id as
  `since_frame`, and `screen_elements` reads the display before the tree.
- Point 7 is amended by [ADR-0120](0120-mcp-tool-list-size-budget.md): a description, of a tool or of a node in its schema, is at most 1,024
  UTF-16 code units, and the instructions at most 4,096, opening with what the server does and when to use
  it; `tools/list` keeps within 8,000 bytes a tool and 64,000 in all; the tool count stays 39.
- Points 11 and 13 are amended by [ADR-0121](0121-agent-registration-uses-block-yaml.md): Hermes Agent's `config.yaml` is edited as block YAML, 14
  clients, an entry its client turned off is no registration, and Hermes' contract tests run with the
  others.
- Point 4 is amended by [ADR-0115](0115-windows-installation-media-and-regional-settings.md): `type_text` types on the guest's layout and `auto` pastes what
  it cannot type; `vm_create` takes `edition`, `product_key`, `language`, `region`, `keyboard`
  and `time_zone`.
- Point 1 is amended by [ADR-0117](0117-imported-windows-machines-keep-system-uuid.md), with `vm_import` among the machines: 40 tools.
- Point 2 is amended by [ADR-0130](0130-api-versioning-and-published-json-schemas.md): structured content never keeps `null`, and every `isError`
  result carries `error`.
- Points 7 and 9 are amended by [ADR-0130](0130-api-versioning-and-published-json-schemas.md) too: each tool's structured content has a published schema,
  `docs/reference/schemas/<major>/mcp/tools/<tool>/output.json`, which tools/list does not carry, and the `info` and `events` resources have
  schemas.
- Points 3, 8 and 12 are amended by [ADR-0143](0143-agent-commands-share-mcp-sessions.md): every tool builds structured content, which the server
  leaves out of a result that keeps an image, except a failure, which keeps its `error` (ADR-0130); a
  session's profile is the narrower of `--profile` and the client's; the plugin carries the `osmates agent`
  skill and no server.
- Amended by [ADR-0086](0086-worker-enforces-network-egress-policy.md) on 2026-11-03: `vm_egress` narrows a machine's network access, in the operator
  and full profiles, for 41 tools; `vm_info` says the policy and path, `vm_logs` reads `egress` by
  name or id, `vm_create` takes `egress` and `vm_clone` a narrower `egress_mode`.
- Point 1 is amended by [ADR-0147](0147-importing-machines-and-exporting-disks.md) on 2026-11-03: `vm_import` takes Windows, Linux and macOS machines,
  with `user` and `other_disks`, and `vm_info` lists the disks an import brought; no tool exports a
  disk.
- Point 8 is amended by [ADR-0150](0150-local-mcp-over-authenticated-http.md) on 2026-11-04: a session over HTTP has its token's profile; the tools,
  their text and outputs are the stdio server's, and over HTTP `vm_create` from a file and `vm_import` are
  refused.
- Points 8 and 11 are amended by [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) on 2026-11-04: `osmates mcp --mac` keeps `--profile`, bounded on the
  other Mac by its profile for that client, and `osmates mcp install --mac` registers a server named `osmates-<Mac>` beside
  the local one, and leaves an entry of that name that is another Mac's or not OSMates'.

- Amended by [ADR-0164](0164-free-pro-and-team-editions.md): on a Mac whose edition limits its machines, a session's instructions end with one sentence
  saying that OSMates Free runs two machines at once and that a start past that waits, read once a session from
  `osmatesd`; `queue` of `vm_start` and `vm_run` waits for the edition's places too, and tools/list is the same in
  every edition.

- Points 2 and 5 are amended by [ADR-0169](0169-api-shapes-before-version-one.md) on 2026-11-10: structured content's
  keys are camelCase (`coordinateSpace`, `exitCode`, `guestData`); arguments keep their snake_case names.

Tests: `ToolSchemaTests`, `everyToolWithAnImageTakesItsSizeAndFormat`, `MCPServerTests`, `MCPApprovalTests`, `refusesArgumentsBeforeAskingThePerson`, `refusesGuestArgumentsBeforeAskingThePerson`, `VirtualMachineToolboxTests`, `refusesScreenArgumentsBeforeTheWork`, `refusesACoordinateSpaceBeforeTheGuestActs`, `VirtualMachineToolboxCreationTests`, `vmCreateRefusesTheRequestBeforeTheJob`, `VirtualMachineToolboxSnapshotTests`, `refusesASnapshotNameBeforeTheJob`, `OSMatesClientsTests`, `VisionTextRecognizerTests`, `IntegrationTests.AgentProtocol`, `IntegrationTests.ClientContract`.
