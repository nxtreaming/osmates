#!/usr/bin/env bash
set -euo pipefail

# Usage: docs-reference.sh <osmates> <folder>
# Writes cli.json and mcp.json, the CLI and MCP reference that osmates.com renders, from a built osmates (ADR-0092).
# api.json and schemas/<major>/ hold the API's statuses, codes and schemas (ADR-0130). None needs osmatesd or the home.

die() {
    echo "error: $*" >&2
    exit 1
}

[[ $# -eq 2 ]] || {
    echo "usage: $0 <osmates> <folder>" >&2
    exit 64
}
OSMATES="$1"
FOLDER="$2"
PROFILES=(read-only operator full)
[[ -x "$OSMATES" ]] || die "$OSMATES is not an executable"
mkdir -p "$FOLDER"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# ArgumentParser's help subcommand, -h/--help and the subcommands' copies of --version aren't part of the reference.
"$OSMATES" --experimental-dump-help | jq -S '
    def visible: map(select(.shouldDisplay));
    def prune($root):
        .arguments |= ((. // []) | visible | map(select(
            ([.names[]?.name] | index("help")) == null
            and ($root or ([.names[]?.name] | index("version")) == null))))
        | if .subcommands then
            .subcommands |= (visible | map(select(.commandName != "help") | prune(false)))
          else . end;
    .command |= prune(true)' >"$WORK/cli.json"
[[ "$(jq .serializationVersion "$WORK/cli.json")" == 0 ]] ||
    die "--experimental-dump-help changed its format: serializationVersion is not 0"

# Every request names its protocol version: osmates answers requests at once and in any order, so none may wait on
# initialize. 2025-11-25 is the version whose tools/list says which tools take tasks.
request() {
    jq -cn --argjson id "$1" --arg method "$2" --argjson params "$3" '{
        jsonrpc: "2.0", id: $id, method: $method,
        params: ($params + {_meta: {
            "io.modelcontextprotocol/protocolVersion": "2025-11-25",
            "io.modelcontextprotocol/clientCapabilities": {}}})}'
}
for profile in "${PROFILES[@]}"; do
    {
        request 1 server/discover '{}'
        request 2 tools/list '{}'
        request 3 resources/templates/list '{}'
        request 4 resources/read '{"uri": "osmates://guide"}'
    } | "$OSMATES" mcp serve --profile "$profile" | jq -s 'sort_by(.id)' >"$WORK/$profile.json"
    jq -e '[.[].id] == [1, 2, 3, 4] and all(.[]; has("result"))' "$WORK/$profile.json" >/dev/null ||
        die "osmates mcp serve --profile $profile did not answer every request: $(jq -c . "$WORK/$profile.json")"
done

# The ids and names only: which files a client has, and whether it is installed, depend on the Mac.
"$OSMATES" mcp clients --json | jq '[.[] | {id, name}]' >"$WORK/clients.json"
mkdir "$WORK/home"
env -i HOME="$WORK/home" PATH=/usr/bin:/bin "$OSMATES" mcp clients --json | jq '[.[] | {id, name}]' \
    >"$WORK/clients-elsewhere.json"
cmp -s "$WORK/clients.json" "$WORK/clients-elsewhere.json" ||
    die "osmates mcp clients names other clients in an empty environment: $(diff "$WORK/clients.json" \
        "$WORK/clients-elsewhere.json")"

jq -S -n --slurpfile clients "$WORK/clients.json" \
    --slurpfile readOnly "$WORK/read-only.json" --slurpfile operator "$WORK/operator.json" \
    --slurpfile full "$WORK/full.json" '
    [["read-only", $readOnly[0]], ["operator", $operator[0]], ["full", $full[0]]] as $runs
    | $full[0] as $answers
    | {
        instructions: $answers[0].result.instructions,
        guide: $answers[3].result.contents[0].text,
        resourceTemplates: $answers[2].result.resourceTemplates,
        profiles: [$runs[][0]],
        tools: (
            [$runs[] | .[0] as $profile | .[1][1].result.tools[] | {profile: $profile, tool: .}]
            | group_by(.tool.name)
            | map(.[-1].tool as $tool
                | ($tool | del(.execution))
                    + {taskSupport: ($tool.execution.taskSupport // "forbidden"), profiles: map(.profile)})),
        clients: $clients[0]
    }' >"$WORK/mcp.json"

# The API's major, the commands with --json or statuses of their own, the statuses and the codes (ADR-0130).
"$OSMATES" api-reference >"$WORK/api-reference.json"
MAJOR="$(jq -r .major "$WORK/api-reference.json")"
[[ "$MAJOR" =~ ^[0-9]+$ ]] || die "osmates api-reference gave no major: $MAJOR"

# Every command with --json declares its form, and only those; every command api.json names is in cli.json.
jq -r '
    def commands($path): (.commandName) as $name | ($path + [$name]) as $here
        | ($here[1:] | join(" ")) as $text
        | (if [.arguments[]?.names[]?.name] | index("json") then "json \($text)" else empty end),
          "command \($text)",
          (.subcommands[]? | commands($here));
    .command | commands([])' "$WORK/cli.json" | sort >"$WORK/cli-commands"
grep '^json ' "$WORK/cli-commands" | sed 's/^json //' >"$WORK/json-commands"
jq -r '.cli.commands[] | select(.form) | .command' "$WORK/api-reference.json" | sort >"$WORK/declared"
cmp -s "$WORK/json-commands" "$WORK/declared" ||
    die "commands with --json and commands that conform to JSONCommand differ: $(diff "$WORK/json-commands" \
        "$WORK/declared")"
while read -r command; do
    grep -qxF "command $command" "$WORK/cli-commands" || die "api-reference names $command, which cli.json lacks"
done < <(jq -r '.cli.commands[].command' "$WORK/api-reference.json")

# Each tool's input schema as a file of its own, with $schema and its $id, the URL osmates.com serves it at.
SCHEMAS="$WORK/schemas/$MAJOR"
URL="https://osmates.com/schemas/$MAJOR"
while read -r tool; do
    mkdir -p "$SCHEMAS/mcp/tools/$tool"
    jq -S --arg tool "$tool" --arg id "$URL/mcp/tools/$tool/input.json" '
        .tools[] | select(.name == $tool) | .inputSchema
        | {"$schema": "https://json-schema.org/draft/2020-12/schema", "$id": $id} + .' \
        "$WORK/mcp.json" >"$SCHEMAS/mcp/tools/$tool/input.json"
done < <(jq -r '.tools[].name' "$WORK/mcp.json")

# api.json indexes the schema files by their paths under docs/reference.
jq -S --arg major "$MAJOR" --slurpfile tools "$WORK/mcp.json" '
    . + {mcp: {tools: [$tools[0].tools[] | {name, input: "schemas/\($major)/mcp/tools/\(.name)/input.json"}]}}' \
    "$WORK/api-reference.json" >"$WORK/api.json"

# Only the current major's folder: an earlier major's stays as its last release left it.
rm -rf "${FOLDER:?}/schemas/$MAJOR"
mkdir -p "$FOLDER/schemas"
mv "$SCHEMAS" "$FOLDER/schemas/$MAJOR"
mv "$WORK/cli.json" "$WORK/mcp.json" "$WORK/api.json" "$FOLDER/"
