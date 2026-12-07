---
status: accepted
date: 2026-12-08
---

# ADR-0241: `osmates mcp` serves the agent skill through the MCP skills extension

- Builds on [ADR-0012](0012-mcp-server.md) for the server, [ADR-0102](0102-guest-content-is-marked-and-bounded.md)
  point 9 for what a client lists, [ADR-0120](0120-mcp-tool-list-size-budget.md) for the size of `tools/list` and
  [ADR-0143](0143-agent-commands-share-mcp-sessions.md) point 11 for the skill.

## Context

- The skill for `osmates agent` ships in the Claude Code plugin. Someone who registers `osmates mcp` without the
  plugin doesn't get it, and the plugin's copy changes when the plugin does, not when the app does.
- The MCP skills extension, `io.modelcontextprotocol/skills` (SEP-2640, final), serves Agent Skills over resources. A
  server declares it in `server/discover`, beside `resources`. `skills/list` and `skills/get` give each skill's front
  matter as JSON and a manifest of its files: URI, SHA-256 and size. `resources/read` serves each file at
  `skill://<path>/<file>`. A host checks a file's size and digest, and the front matter field by field, against the
  entry before it loads the skill.
- In 2025-11-25 and earlier, both sides declare an extension in `initialize`; a side whose capabilities leave it out
  doesn't support it.
- Claude Code 2.1.331 and later load skills from a server in interactive sessions and name them `<server>:<skill>`;
  `claude -p`, the Agent SDK and cloud sessions don't. 2.1.337 uses a server's skills only when the server speaks
  2026-07-28 and its `server/discover` declares the extension. It declares the extension itself on `skills/list` and
  `skills/get`, and on other requests only behind a feature flag that was off when this was written.
- The skill's front matter was YAML with a block list, and the package has no YAML parser and no external dependency.

## Decision

1. **One skill, the plugin's.** `osmates mcp` serves the skill `osmates` at `skill://osmates/SKILL.md`: the plugin's
   `SKILL.md`, byte for byte. `ToolboxSkills.swift` holds the copy, and `SkillTests` fails until it equals the file.
   A client gets the skill of the build it runs.
2. **Front matter of JSON values.** Each front matter line is `key: <JSON value>`, which YAML reads as the same value.
   `MCPSkill` reads those lines into the entry's `frontmatter`, so what a host compares is what the file says. A
   `SKILL.md` with any other line, a plain scalar or a block list, is not served.
3. **Who gets it.** `server/discover` declares the extension, as `{}` without directory reads, to every 2026-07-28
   client, as the extension asks of a server that serves skills. A client of 2025-11-25 or earlier gets the skill
   only when its `initialize` declared the extension; then `initialize` declares it too. Otherwise its `initialize`
   is unchanged, `skills/list` and `skills/get` are methods it doesn't know (-32601), and a skill's URI is no resource
   (-32602).
4. **The answers.** `skills/list` gives the one entry. `skills/get` gives it for its URI, and -32602 for another URI
   or none. `resources/read` gives `SKILL.md` as `text/markdown`. A 2026-07-28 result says `complete`, `ttlMs` 0 and
   `cacheScope` `public`. `resources/list` lists no skill file, and the instructions don't name the skill.
5. **What doesn't change.** `tools/list`, the instructions, `resources/list` and `resources/templates/list` are the
   same bytes whether a client declares the extension or not, and `tools/list` stays in ADR-0120's budget.
   `server/discover` gains one key and still depends only on the profile. `MCPStaticSurfaceTests` lists
   `skills/list` with the other listings, so a guest can't change it either.
6. **The plugin stays** for `claude -p` and the Agent SDK. A Claude Code session with the plugin and the server
   sees the skill twice, once from each; the extension has a host tell them apart by origin.

## Consequences

- Claude Code users who registered `osmates mcp` get `/osmates:osmates` without the plugin, and it changes with the
  app.
- A client loads the skill only after the person, or Claude Code's own check, allows it; its `allowed-tools` takes
  effect only once the person approves it for that skill.
- The skill still says to use OSMates' MCP tools when they're in the conversation, so an agent with the server uses
  the tools and follows the same loop.
- The skill's text lives in two files, which `SkillTests` keeps equal.
- `server/discover` grows by 36 bytes for every 2026-07-28 client, so its ADR-0102 digest changes; `initialize`,
  `tools/list` and `resources/templates/list` keep theirs for a client that doesn't declare the extension.

## Alternatives

- Declaring the extension in `server/discover` only to a client that declared it on that request: Claude Code
  2.1.337 declares it on `skills/list` and `skills/get` alone, so it would never see the skill.
- A resource bundle in OSMatesCore: Xcode would embed and sign one more bundle inside the framework, for one file.
- A YAML parser: the package takes no dependency, and the skill needs nothing YAML has beyond JSON values.
- A second skill written for MCP, naming tools instead of commands: one more text to keep in step, while the skill
  already sends an agent with the tools to them.
- A pointer to the skill in the server's instructions: every client would read the change.
- `directoryRead`: the skill is one file.
