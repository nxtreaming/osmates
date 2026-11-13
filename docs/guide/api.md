# Write scripts

Scripts can rely on `--json` output, exit statuses, error objects and published schemas. Everything else, including text for people, can change between releases.

## Read the output

1. Add `--json` to the command, for example `osmates vm info dev --json`.
2. Read standard output as JSON. Messages and failures go to standard error.
3. Check the exit status before you use the result.

Most commands print one JSON value with sorted keys and ISO 8601 dates. Two print JSON Lines, one object per line: `vm events --json` and `audit show --json`.

Three options print something other than the usual result:

| Command | Output |
|---|---|
| `vm exec --detach --json` | The job it started |
| `vm import --check --json` | What the import would bring in |
| `diagnostics --list --json` | The parts the archive would contain |

## Read the JSON shapes

Commands and MCP tools write the same shapes:

- Keys are camelCase, such as `diskSize` and `frameId`. MCP tool arguments keep their own names, such as `frame_id`.
- A choice is a string, such as `"running"`.
- A choice that carries values is an object with one key, its name, such as `{"volumeFull": {"path": "/Volumes/Work"}}`.
- Durations, such as `elapsed`, are whole milliseconds.
- A message is one string. The guest's words in it are escaped by commands and marked with `<guest-data>` by MCP tools.
- A failure inside a result, such as a job's `failure`, has the fields of the error object that command or tool prints when it fails.
- `configuration` in `vm info` holds the machine's settings, without the records OSMates keeps for itself.

Guest strings stay inside their JSON values. Control and invisible characters use `\u` escapes, including U+2028 and U+2029. A reader such as Python's `str.splitlines` still sees one line per value.

## Read the exit status

| Status | Meaning |
|---|---|
| `0` | The command succeeded |
| `1` | The command failed |
| `64` | The command line was wrong. Nothing ran |
| `65` | The input was wrong |
| `75` | The same command may work later |
| `130` | Control-C cancelled the work |

A third macOS machine started without `--queue` gives 75. An unsuitable Windows installation file gives 65.

### Statuses from a program

`vm exec` and `osmates run` return the program's own status, except:

| Status | Meaning |
|---|---|
| `124` | The program ran out of time |
| `125` | The command couldn't be completed |
| `128 + signal` | A signal ended the program |
| `1` | The program's status was outside 0 to 255 |

`vm exec --json` exits 0 once the program ends. Read the program's status from the `exitCode` field. A script with `set -e` can then still read a failed program's output.

Windows programs can return statuses above 255. The shell sees 8 bits, and `vm exec --json` keeps the full value.

A check that fails prints its result and then exits 1. This applies to `vm resize`, `vm sign-in`, `vm copy`, `vm wait`, `audit verify` and `recordings export`.

## Handle an error

With `--json`, a failed command leaves standard output empty. The last line of standard error is an `error` object.

| Field | Use |
|---|---|
| `code` | Identify the failure, for example `machineNotRunning`. Not always present |
| `kind` | `failed`, `temporary` or `wrongInput` |
| `message` | Show it to a person |
| `actions` | Steps that may fix it |

For `temporary`, run the command again later. For `wrongInput`, change the input first.

Each action has a `purpose` and a `destructive` flag. It carries either a `command` with `<placeholders>` or a `url`. Check `destructive` before you run it.

A wrong command line exits 64 with a text usage error, even with `--json`.

### MCP tool errors

A failed MCP call sets `isError`. The structured content holds the same `error` object, and its `actions` are tool calls. Run one with `osmates agent call <tool> '<arguments>'`.

## Validate results with schemas

The [API index](../reference/api.json) lists every output schema, exit status and error code. Schemas use JSON Schema 2020-12 and live under `https://osmates.com/schemas/0/`.

| What you need | Path |
|---|---|
| A command's output | `cli/vm/info.json` |
| A command's alternate output | `cli/vm/exec.detach.json` |
| A command error | `cli/error.json` |
| An MCP tool's arguments | `mcp/tools/vm_exec/input.json` |
| An MCP tool's result | `mcp/tools/vm_exec/output.json` |
| An MCP error | `mcp/error.json` |
| A network access log line | `files/egress-log.json` |
| An audit export line | `files/audit-export.json` |
| A trajectory's `entry.json` | `files/trajectory-entry.json` |
| A line of a trajectory's `events.jsonl` | `files/trajectory-events.json` |
| A trajectory export's `manifest.json` | `files/trajectory-manifest.json` |

A JSON Lines schema describes one line. Each schema is self-contained.

Objects can gain fields. Ignore fields you don't know and don't depend on key order. Values are never `null`.

MCP results with images have no structured content. The same information is in the text.

## Check compatibility before updating

Read the version with `osmates --version` or `osmates status --json`. The API follows the OSMates version and [Semantic Versioning](https://semver.org).

Before 1.0.0, any release can change the API. Read the release notes before you update a script. Beta features can change before release.

From 1.0.0:

- A breaking change needs a major version.
- New commands, options, tools and fields arrive in minor versions.
- Patch versions don't change the API.
- A removal is marked deprecated one minor version before the next major removes it.

Within a major version, output can gain fields and values. Treat a value you don't know as unknown.

### What you can rely on

The promise covers commands, options, JSON output, exit statuses, error objects, MCP tools, profiles, tool arguments and structured results.

It doesn't cover help text, output without `--json`, messages on standard error, tool-result text, JSON key order or diagnostics archives.
