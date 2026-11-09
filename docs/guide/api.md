# Write scripts for OSMates

Check the exit status before reading a result. Use `--json` so your script can read values without depending on messages written for people.

## Read the output

1. Add `--json` to a command that supports it, such as `osmates vm info dev --json`.
2. Read standard output as JSON. Read standard error separately for messages and failures.
3. Check the exit status before deciding what to do next.

Most commands print one JSON value, with sorted keys and ISO 8601 dates. Two print JSON Lines, one object per line:

- `vm events --json`, with or without `--follow`;
- `audit show --json`.

`vm set --json` always prints the machine's updated info, including disk size and forwarded ports. These flags select a different output:

| Command | Output |
|---|---|
| `vm exec --detach --json` | The job it started |
| `vm import --check --json` | What the import would bring in |
| `diagnostics --list --json` | The parts the archive would contain |

Guest strings stay inside their JSON values. Control and invisible characters use `\u` escapes, including U+2028 and U+2029. A reader such as Python's `str.splitlines` still sees one line per value.

## Check the exit status

| Status | Meaning |
|---|---|
| `0` | The command succeeded |
| `1` | The command failed |
| `64` | The command line was wrong; nothing ran |
| `65` | The input was wrong, discovered while running |
| `75` | The same command may work later |
| `130` | Control-C cancelled the work |

For example, an unsuitable Windows installation file gives status 65. Trying to start a third macOS machine without waiting, or an unfinished OSMates update, can give status 75.

### Read a program's exit status

`vm exec` and `osmates run` use the program's exit status, with these exceptions:

| Status | Meaning |
|---|---|
| `124` | The program ran out of time |
| `125` | OSMates couldn't complete the command |
| `128 + signal` | A signal ended the program |
| `1` | The program's status was outside 0 to 255 |

Windows programs can return statuses outside 0 to 255. A shell sees only eight bits, but `vm exec --json` keeps the full status in its result.

`vm exec --json` exits 0 once the program ends and OSMates prints the result. Read the program's status from that result. This lets a script using `set -e` inspect a failed program's output.

`osmates ssh` and `osmates code` use SSH's exit status.

### Handle a failed check or cancelled job

`vm resize`, `vm sign-in`, `vm copy`, `vm wait`, `audit verify` and `recordings export` print their result before exiting 1 when their check fails.

A job cancelled elsewhere ends the command following it with status 1, or 125 for `osmates run`. If that command's own Control-C cancels the job, it exits 130.

## Handle an error

With `--json`, a failed command normally leaves standard output empty. The last line of standard error contains an `error` object.

| Field | How to use it |
|---|---|
| `code` | Identify the failure, when a code is present, such as `machineNotRunning` |
| `kind` | Read `failed`, `temporary` or `wrongInput` |
| `message` | Show the problem and suggested remedy to a person |
| `actions` | Read the steps OSMates offers to fix it |

For `temporary`, try the same command later. For `wrongInput`, change the input first.

Each action has a `purpose` and a `destructive` flag. It gives either a `command` with `<placeholders>` to fill in or a `url` to open. Check whether an action discards something before running it.

Messages for people may precede the error on standard error, but never follow it. There are three exceptions to the usual output rules:

- A failed check prints its result on standard output first.
- `vm events --json` and `audit show --json` keep any lines printed before a failure.
- A wrong command line prints a text usage error and exits 64, even with `--json`.

### Handle an MCP tool error

A failed MCP call sets `isError`. Its structured content contains `error` with the same `code`, `kind` and `message` fields. Its `actions` give tool calls instead of shell commands.

`osmates agent` commands with `--json` print their tool's structured content. `osmates agent call` prints the named tool's result. Their errors follow the [MCP error schema](../reference/schemas/0/mcp/error.json), with tool actions you can run as `osmates agent call <tool> '<arguments>'`.

## Validate results with schemas

Use the [API index](../reference/api.json) to find output schemas, exit statuses and error codes. Schemas use JSON Schema 2020-12. Published copies live under `https://osmates.com/schemas/`, followed by the API major version.

| What you need | Schema path under `schemas/0/` |
|---|---|
| A command's output | `cli/vm/info.json`, for example |
| A command's alternate output | `cli/vm/exec.detach.json`, for example |
| A command error | `cli/error.json` |
| An MCP tool's arguments | `mcp/tools/vm_exec/input.json`, for example |
| An MCP tool's structured result | `mcp/tools/vm_exec/output.json`, for example |
| An MCP error | `mcp/error.json` |
| The `info` and `events` resources | `mcp/resources/info.json` and `mcp/resources/events.json` |
| A network access log line | `files/egress-log.json` |

A JSON Lines schema describes one line. Each schema contains the types it needs, so a validator needn't fetch other files. Use the newest schema for your API major version; it accepts all outputs from that major version.

Objects may contain fields the schema doesn't list yet. Values are never `null`. Ignore unknown fields and don't depend on key order.

Every tool has structured content, but MCP results with images omit it and put the same information in text. Failed image results still include their structured `error`.

A long-running tool may return a job with `state: "running"`, or its finished result with `job`. Its schema covers both. Each branch's `title` names the result type, including `running`.

`audit show --json` prints stored lines unchanged, including a line that isn't an audit record.

## Check compatibility before updating

Read the version with `osmates --version`, `osmates status --json` or MCP's `serverInfo`. The API uses OSMates' version and follows [Semantic Versioning](https://semver.org).

Before 1.0.0, any release may change the API. Check the release notes before updating a script. Features added in a beta may also change before release.

From 1.0.0:

- Breaking changes require a major version.
- New commands, options, tools and fields arrive in minor versions.
- Patch versions leave the API unchanged.
- A removal is marked deprecated in a minor version before the next major removes it.

Within a major version, output can gain fields, values and cases. Treat an unfamiliar value as unknown.

### Choose what your script relies on

The compatibility promise covers commands, arguments, options, JSON output and exit statuses. It also covers error objects, error codes and kinds, MCP tools, profiles, tool arguments and structured results.

Text for people can change: help, descriptions, suggestions, tool-result text, output without `--json` and messages on standard error. JSON key order, library files and diagnostics archives aren't part of the promise either.
