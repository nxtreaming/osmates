# Scripts and agents

What a script that runs `osmates`, or an agent on OSMates' MCP server, can rely on from one release to the next.

## What's promised

The API is:

- the commands, their arguments and options, and what each command prints with `--json`;
- the exit statuses;
- the error object a command prints when it fails with `--json`;
- the MCP tools, the profiles that list them, their arguments and their structured content, and the `error` of a failed call;
- the error codes, such as `noSuchMachine`, and the kinds `failed`, `temporary` and `wrongInput`.

Words for people aren't part of it: help, descriptions, problems and suggestions, a tool result's text, what a command prints without `--json`, and notes on standard error. Neither is the order of keys in JSON, the files in the library, or the diagnostics archive.

## Versions

The API's version is OSMates' version, read as [Semantic Versioning](https://semver.org). `osmates --version`, `osmates status --json` and the MCP server's `serverInfo` carry it.

- Before 1.0.0, any release may change any part of the API. The release notes say what changed.
- From 1.0.0, a change that breaks a script waits for the next major version, a new command, option, tool or field comes in a minor version, and a patch version changes nothing in the API.
- Within a major version, what OSMates prints only grows: new fields, values and cases. Read tolerantly: ignore fields you don't know, treat an unknown value as unknown, and don't rely on the order of keys.
- Something a major version will remove is marked deprecated first, in a minor version.
- What a beta adds may still change before its release.

## Read the output

`--json` prints one JSON value, with sorted keys and ISO 8601 dates. `vm events --json`, with or without `--follow`, and `audit show --json` print JSON Lines instead: one object a line. Each command prints one kind of value: `vm set --json` prints the machine's info after every change, its new disk size and forwards too. Three commands print another kind with a flag: `vm exec --detach --json` the job it started, `vm import --check --json` the survey of the machine it would import, and `diagnostics --list --json` the parts the archive would hold.

A string from a guest stays inside its value: control characters, invisible ones, and the line and paragraph separators U+2028 and U+2029 are `\u` escapes, so a tool that splits lines, such as Python's `str.splitlines`, sees one line per value.

## Schemas

Every output has a JSON Schema 2020-12 file under `https://osmates.com/schemas/` and the major version, and `docs/reference/api.json` in the OSMates repository indexes them, with the exit statuses and the error codes:

- a command's output, by its path: https://osmates.com/schemas/0/cli/vm/info.json for `vm info --json`, and the flag after a dot for its other output, as `cli/vm/exec.detach.json`; a JSON Lines command's schema describes one line;
- the error object, `cli/error.json`;
- an MCP tool's arguments and structured content, `mcp/tools/vm_exec/input.json` and `output.json`, and a failed call's structured content, `mcp/error.json`;
- the `info` and `events` resources, `mcp/resources/info.json` and `events.json`;
- a file OSMates writes for you to read, by its name: `files/egress-log.json` for a line of a machine's egress log.

Each file holds the types it uses, so a validator fetches nothing else. Validate with the newest schema of the major version you use: it takes every output of that major. An object may hold properties its schema doesn't list yet; no value is `null`. Every tool has structured content, but over MCP a result with an image carries none, its text saying the same, except a failure, which keeps its `error`. A long MCP tool answers with its job, `{"job": ..., "state": "running"}`, or with its result and `job`, so its schema is either, and each branch's `title` names it: `running`, or the kind of result. `audit show --json` prints the trail's lines as stored, and a line that is no record passes as it is.

## Exit statuses

Every command exits with:

- 0 when it did what it was asked;
- 1 when it failed;
- 64 when its command line is wrong, before it runs;
- 65 when what you gave it is wrong, found while it runs, such as a file that can't install Windows;
- 75 when the same command can work later, such as while two macOS machines run or an update of OSMates isn't finished;
- 130 when Control-C cancelled what it started.

`vm exec` and `osmates run` exit with the program's status, 124 when it ran out of time, 128 plus the signal that ended it, and 125 when the command itself failed. A status outside 0 to 255, as a Windows program's can be, exits 1, since a shell sees only 8 bits; `vm exec --json` has it whole. `osmates ssh` exits with ssh's status.

`vm resize`, `vm sign-in`, `vm copy`, `vm wait`, `audit verify` and `recordings export` print their result, then exit 1 when its check failed.

A job that someone cancelled ends the command that followed it with 1, or 125 from `osmates run`, and 130 when the command's own Control-C cancelled it.

`vm exec --json` exits 0 once the program ended and its result is printed: the program's status is in the result, so a script with `set -e` still reads it.

## Errors

With `--json`, a command that fails prints nothing on standard output, and the last line of standard error is the error object:

```json
{"error":{"actions":[{"command":"osmates vm start dev","destructive":false,"purpose":"start dev"}],"code":"machineNotRunning","kind":"failed","message":"dev is not running. Start it first."}}
```

- `code` names the failure, when it has one.
- `kind` is `failed`, `temporary` (try the same command later) or `wrongInput` (change what you gave it).
- `message` is the problem and what to do, for people.
- `actions` are the steps OSMates offers, each with its `purpose`, whether it's `destructive`, and the `command` to run, with `<placeholders>` for what you fill in, or a `url` to open.

Notes for people may come before it on standard error, never after. A check that failed prints its result on standard output first, and `vm events --json` or `audit show --json` keeps the lines it printed before it failed. A wrong command line, which `osmates` finds before it runs anything, prints its usage error as text and exits 64, with or without `--json`.

A failed MCP tool call has `isError`, and its structured content has `error` with the same `code`, `kind` and `message`, and `actions` with the tool calls that take each step.

An `osmates agent` command prints its tool's structured content with `--json`, as `cli/agent/<command>.json` describes it, and `osmates agent call` the named tool's. Its failures end standard error with that `error`, as `mcp/error.json` describes it, so its `actions` name tool calls, which run as `osmates agent call <tool> '<arguments>'`.
