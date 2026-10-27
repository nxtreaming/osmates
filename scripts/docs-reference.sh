#!/usr/bin/env bash
set -euo pipefail

# Usage: docs-reference.sh <osmates> <folder>
# Writes cli.json and mcp.json, the CLI and MCP reference that osmates.com renders, from a built osmates (ADR-0092).
# Neither needs osmatesd, and neither depends on the home folder.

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

mv "$WORK/cli.json" "$WORK/mcp.json" "$FOLDER/"
