# ADR-0121: Hermes Agent is registered in the config.yaml it reads, edited as block YAML

- Status: proposed. Roadmap AG-22. Accepted once `make check` passes the unit tests below and
  `make contract CLIENTS=hermes` passes the two contract tests on a Mac with Hermes Agent and a provider key in its
  `.env`. Amends points 11 and 13 of [ADR-0036](0036-mcp-surface.md): Hermes Agent is the 14th client, YAML joins
  JSON, JSONC and TOML, a client's entry it turned off is no registration, and Hermes' contract tests join the others.
- Date: 2026-10-30
- Evidence: `YAMLDocumentTests`; `ClientRegistrarTests` (`writesHermesEntry`, `findsHermesConfiguration`,
  `refusesAHermesProfileThatIsMissing`, `clientsFollowTheDisk`, `showsOnlyTheHermesEntryInTheDiff`,
  `backsUpHermesConfigurationAndRestoresIt`, `keepsHermesSettingsOnTheEntry`, `setsElicitationInThePersonsMapping`,
  `replacesAHermesEntryItCannotRead`, `replacesAHermesEntryThatIsNoMapping`, `readsHermesOwnRewrite`,
  `turnedOffHermesEntryIsNotRegistered`, `turnedOffClineEntryIsNotRegistered`,
  `registersAHermesEntryWithoutElicitation`, `refusesHermesFilesItCannotEdit`, `honoursEnvironmentOverrides`);
  `ClientListingTests`; `GuideTests`; the command line on scratch homes, with every file it wrote read back by
  libyaml through `/usr/bin/ruby`; and on a Mac with Hermes Agent, `IntegrationTests.ClientContract`
  (`hermesReadsTheEntry`, `hermesSeesTheScreen`). Hermes Agent's docs and source read at NousResearch/hermes-agent
  088f657 (2026-10-29), its MCP client at modelcontextprotocol/python-sdk v2.3.0.

## Context

- Hermes Agent keeps its MCP servers under `mcp_servers` in `config.yaml`. A stdio server has `command`, `args` and
  `env`; `enabled`, `timeout` (300 seconds), `trust` (`full`), `tools` and `elicitation` are optional.
  `hermes mcp configure` writes the tools a person picks into the server's `tools`.
- Hermes loads no server whose `enabled` is false, 0, or a string that reads `false`, `0`, `no` or `off`; absent,
  null or anything else is on. Cline loads none with `disabled: true`.
- The file is in Hermes' home: `HERMES_HOME`, with `$VAR` and `~` expanded, else `~/.hermes`. A named profile has its
  own home, `<root>/profiles/<name>`. A bare `hermes` uses the profile that `hermes profile use` wrote to
  `<root>/active_profile` when that profile is live: its folder holds a file that marks a profile, and no tombstone
  names it. A `HERMES_HOME` that already is a profile's folder is used as it is.
- Hermes starts in no named profile whose folder is missing or has a tombstone in `profiles/.deleted`, and makes one
  only through `hermes profile create`. A folder is a named profile's when it is or lies in `<root>/profiles/<name>`
  and that `profiles` is under a `.hermes`, holds `.deleted`, sits beside a `config.yaml`, `.env` or `state.db`, or
  is under the root Hermes uses. A `config.yaml` written there would make a typo a profile.
- Hermes makes its home 0700 and the folders above it as `mkdir -p` does.
- Hermes reads the file as YAML 1.1 with ruamel and refuses a key set twice. Its own writes keep comments, quotes and
  flow lists, write new mappings and lists as blocks, and never fold a line.
- It starts an absolute `command` as written, with PATH, HOME, USER, LANG, LC_ALL, TERM, SHELL, TMPDIR and `XDG_*`
  from its environment, plus the entry's `env`. `${VAR}` in any string of an entry is replaced.
- Unless a server's `elicitation.enabled` is false, Hermes' MCP client declares form and URL elicitation, and it
  declines every URL request. OSMates gives a client that declares URL elicitation its question as a link
  ([ADR-0077](0077-agent-permissions-approvals-and-leases.md) point 8), so every call that waits for the person would
  fail at once.
- `hermes mcp add` connects to the server first, then asks whether to overwrite and which tools to enable.
  `hermes mcp remove` drops `mcp_servers` once it is empty.
- `hermes mcp test <name>` connects and lists the tools without a model. It exits 0, 1 on a failure, 3 when the name
  is not in the file.
- `hermes chat --oneshot -q` answers once, through the home's session gateway, which the command starts. Gateways
  share one host lock per user, in `$XDG_STATE_HOME/hermes/gateway-locks`. `--format stream-json` prints each tool
  call and the result as JSON lines; `--toolsets mcp-<server>` keeps one server's tools. An explicit `-m` that trips
  Hermes' cost or data guard is refused when nobody can confirm it.
- Provider keys are in the home's `.env`, OAuth logins in its `auth.json`. With no login of its own, Hermes borrows
  and refreshes Claude Code's and the Codex CLI's, whose refresh tokens are single-use, unless
  `auth.adopt_external_logins` is false.

## Decision

1. **Client.** `hermes`, named Hermes Agent, after Xcode. Its next step is a new session. `HERMES_HOME` and
   `HERMES_DATA_DIR_SUFFIX` move its file, so the app gives the Terminal command for it
   ([ADR-0107](0107-agents-have-a-window-of-their-own-and-each-machines-settings-say-which-agents-may-use-it.md)).
2. **File.** The `config.yaml` a bare `hermes` reads, by Hermes' own rules:
   - `HERMES_HOME`'s, when its parent is named `profiles`;
   - else the profile's that `active_profile` names, when the name is valid by Hermes' rule
     (`[a-z0-9][a-z0-9_-]{0,63}` once lowercased), is not `default`, and the profile is live;
   - else `HERMES_HOME`'s, or `~/.hermes`'s with `HERMES_DATA_DIR_SUFFIX` appended.

   `active_profile` is read from `~/.hermes` when `HERMES_HOME` is inside it, links resolved, else from
   `HERMES_HOME`. An install into a named profile Hermes would refuse is refused and makes no folder; the refusal
   names `hermes profile create <name>`. Uninstall still removes an entry it finds there. Hermes' home, when the
   install makes it, is 0700, as Hermes makes it; the folders above it follow the umask. `ClientRegistrar` reads the
   catalog each time, so the app sees `hermes profile use` without a relaunch.
3. **Entry.** `mcp_servers.osmates` with `command`, `args`, `enabled: true` and `elicitation` holding
   `enabled: false`, strings in double quotes and the arguments as a one-line list.
   - Elicitation off: Hermes then declares none, and `osmatesd` waits for the person up to the call's
     `wait_seconds`, as for any client without URL elicitation. OSMates asks no form questions (ADR-0077).
   - `enabled: true`, as `hermes mcp add` writes it, so an entry someone turned off is not taken as registered. An
     entry whose `enabled` Hermes reads as off is no registration: Agents > Apps offers Connect,
     `osmates mcp clients` says `no`, and an install turns it on. Cline's `disabled: true` reads the same way.
   - No `env`: `osmates mcp` reads no variable a client sets. No `timeout`: no call holds a client 300 seconds unless
     it asks to wait that long ([ADR-0031](0031-jobs.md) point 3, ADR-0036 point 4). No `trust`: `osmatesd` holds
     the session to its profile and grants.
4. **The person's settings stay.** In an `osmates` mapping it reads, an install sets only those four values, the
   last inside the person's own `elicitation`, and keeps every other key byte for byte, such as `tools`, `timeout`
   and `trust`; `osmates mcp install` says it is already registered when those four match. An `osmates` it cannot
   read as a mapping, such as an alias, a single value, a list, a tag or one holding a block scalar, is replaced
   whole, and the diff shows what goes. Uninstall removes the whole entry.
5. **Editing.** `YAMLDocument` edits block YAML in place, as the JSONC and TOML documents do: every byte outside the
   lines it sets stays.
   - It follows the path through block mappings by indentation, past comments and blank lines. A value that opens a
     quote, a bracket or a brace runs to the line that closes it, and a `- ` list at a key's own indentation belongs
     to that key. A key's lines run to the last line deeper than it, one that reads as a comment included, as it may
     be text of a block or quoted scalar, and under a `+` block scalar to its last blank line. A server added after
     the last one goes after all of them.
   - It looks only at the lines it walks or writes, and refuses, naming the line, where it would have to guess: a tab
     that indents, a second document, a top level or `mcp_servers` that is not a block mapping (inline, anchored,
     aliased, tagged, a list or a single value), an inline `osmates` or an `elicitation` that is not a block mapping
     when an install must set a value inside it, a line at a key's indentation that is no key, a key set twice, an
     anchor in lines it would replace or remove.
   - `null`, `~` and `{}` are an empty mapping. Removing the last server removes `mcp_servers` too, as
     `hermes mcp remove` does, unless comments remain in it.
   - Keys are written plain. What YAML 1.1 cannot carry raw or reads as a line break, C1 controls, U+2028, U+2029,
     U+FEFF, U+FFFE and U+FFFF, is written as `\u` escapes.
   - Like the JSONC and TOML documents, it reads the person's own files, which the threat model of
     [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md) does not count as untrusted: no fuzz target.
6. **Not through Hermes.** `osmates mcp install hermes` edits the file itself, with the diff and backup every file
   client gets, instead of running `hermes mcp add`, which connects and asks.
7. **Contract.** `IntegrationTests.ClientContract` gives Hermes a throwaway `HERMES_HOME` and its own
   `XDG_STATE_HOME`, so its gateway neither joins nor hosts the person's. The home's `config.yaml` starts with
   `auth.adopt_external_logins: false`, and `osmates mcp install hermes` adds the entry to it. Each test checks that
   Claude Code's and Codex's credential files did not change. `make contract` runs both when `CLIENTS` names
   `hermes`, which it does by default.
   - `hermesReadsTheEntry` needs no model: `hermes mcp test osmates` lists `screen_capture`, a second install says
     osmates is already registered, and after `osmates mcp uninstall hermes` the test exits 3.
   - `hermesSeesTheScreen` links the person's Hermes `.env` into the home, never `auth.json`: a refresh there would
     spend the person's own token. A model and provider, when given, go into the home's `config.yaml`, not `-m`. It
     allows Hermes by the Python its `hermes` launcher runs, runs `hermes chat --oneshot --ignore-rules --toolsets
     mcp-osmates --format stream-json -q` with the suite's prompt, and passes on a `tool_use` of
     `mcp__osmates__screen_capture` and a `result` that reads the square. It stops the home's gateway and waits for
     its process to end.

## Consequences

- 14 clients. No MCP tool changes.
- A `config.yaml` whose `mcp_servers` is inline, anchored, aliased or tagged is refused with its line. So is an
  inline `osmates`, or an `elicitation` that is not a block mapping, whose values an install must change, and an
  anchor in the lines an install or uninstall would replace or remove. Any other `osmates` it cannot read as a
  mapping is replaced whole, and the diff shows it. Hermes' own writer writes none of these.
- Another profile, as `hermes -p` or Hermes Desktop may pick, is registered with `HERMES_HOME` set to its folder,
  once the profile exists.
- Installing again turns on an entry the person turned off with `enabled: false`; the diff shows that line. Until
  then Agents > Apps and `osmates mcp clients` show Hermes as not connected, and a Cline entry with `disabled: true`
  likewise.
- An entry with no `elicitation.enabled: false`, as `hermes mcp add` writes it, shows in Agents > Apps and
  `osmates mcp clients` as connected with its profile, as Hermes loads it. `osmates mcp install` and Change… add the
  two lines.
- Hermes Agent's sessions show as the Python it runs on, with `hermes-agent` as the name it reports (ADR-0077). A
  Python signed ad hoc is keyed by its cdhash: its grants last at most 24 hours, and a new Python asks again.
- Installing before Hermes leaves a `config.yaml` that Hermes' installer keeps instead of copying its commented
  example; Hermes fills its defaults in memory.
- With Hermes' Remote Config backend, the file is not what Hermes reads, and the entry does nothing.
- `hermesSeesTheScreen` needs a provider key in Hermes' `.env` and a model that reads images: Hermes' default, or
  `OSMATES_CONTRACT_HERMES_MODEL` with `OSMATES_CONTRACT_HERMES_PROVIDER`.
