#!/usr/bin/env bash
set -euo pipefail

# Usage: docs-reference.sh <osmates> <folder>
# Writes cli.json and mcp.json, the CLI and MCP reference that osmates.com renders, from a built osmates (ADR-0092).
# api.json and schemas/<major>/ hold the API's statuses, codes and schemas (ADR-0130), edition-features.json the
# codes the account service names each edition's features by (ADR-0164), and requirements.json the deployment target
# and each template's defaults and minimums, which osmates/docs checks its guide against (ADR-0214). None needs
# osmatesd or the home.
# It also checks that help and --version exit 0 and a wrong command line 64.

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
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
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

# The API's major, its commands with their outputs and statuses, the tools' outputs, the error objects, the resources'
# schemas and the codes (ADR-0130).
"$OSMATES" api-reference >"$WORK/api-reference.json"
MAJOR="$(jq -r .major "$WORK/api-reference.json")"
[[ "$MAJOR" =~ ^[0-9]+$ ]] || die "osmates api-reference gave no major: $MAJOR"

# Every command with --json declares its output, and only those; every command api.json names is in cli.json, and an
# alternative's flag is an argument of its command.
jq -r '
    def commands($path): (.commandName) as $name | ($path + [$name]) as $here
        | ($here[1:] | join(" ")) as $text
        | (if [.arguments[]?.names[]?.name] | index("json") then "json \($text)" else empty end),
          "command \($text)",
          (.arguments[]?.names[]? | select(.kind == "long") | "option \($text) \(.name)"),
          (.subcommands[]? | commands($here));
    .command | commands([])' "$WORK/cli.json" | sort >"$WORK/cli-commands"

# Help and --version are requests: standard output, nothing on standard error, 0, with --json too. A wrong command
# line is ArgumentParser's 64 (ADR-0130).
ends() {
    local want="$1" status=0
    shift
    "$OSMATES" ${1+"$@"} </dev/null >"$WORK/ends.out" 2>"$WORK/ends.err" || status=$?
    [[ $status -eq $want ]] || die "osmates $* exited $status, not $want: $(head -c 400 "$WORK/ends.err")"
}
asks() {
    ends 0 ${1+"$@"}
    [[ -s "$WORK/ends.out" && ! -s "$WORK/ends.err" ]] || die "osmates $* printed nothing, or wrote to standard error"
}
asks
asks vm
asks -h
asks help
asks help vm create
asks vm list --json --help
asks --version
# A path is its command's names, and the root's has none.
while read -r -a names; do
    asks ${names[@]+"${names[@]}"} --help
done < <(sed -n 's/^command //p' "$WORK/cli-commands")
ends 64 vm info dev --no-such-flag --json
[[ ! -s "$WORK/ends.out" ]] || die "a wrong command line wrote to standard output"

grep '^json ' "$WORK/cli-commands" | sed 's/^json //' >"$WORK/json-commands"
jq -r '.cli.commands[] | select(.form) | .command' "$WORK/api-reference.json" | sort >"$WORK/declared"
cmp -s "$WORK/json-commands" "$WORK/declared" ||
    die "commands with --json and commands that conform to JSONCommand differ: $(diff "$WORK/json-commands" \
        "$WORK/declared")"
while read -r command; do
    grep -qxF "command $command" "$WORK/cli-commands" || die "api-reference names $command, which cli.json lacks"
done < <(jq -r '.cli.commands[].command' "$WORK/api-reference.json")
while read -r command flag; do
    grep -qxF "option $command $flag" "$WORK/cli-commands" ||
        die "the alternative of $command takes --$flag, which cli.json does not list"
done < <(jq -r '.cli.commands[] | select(.alternative) | "\(.command) \(.alternative.flag)"' \
    "$WORK/api-reference.json")
cmp -s <(jq -r '.tools[].name' "$WORK/mcp.json" | sort) <(jq -r '.mcp.tools[].name' "$WORK/api-reference.json" | sort) ||
    die "the tools of mcp.json and those api-reference describes differ"

# Each schema as a file of its own, with $schema and its $id, the URL osmates.com serves it at.
SCHEMAS="$WORK/schemas/$MAJOR"
URL="https://osmates.com/schemas/$MAJOR"
publish() {
    mkdir -p "$(dirname "$SCHEMAS/$1")"
    jq -S --arg id "$URL/$1" '{"$schema": "https://json-schema.org/draft/2020-12/schema", "$id": $id} + .' \
        >"$SCHEMAS/$1"
}
while read -r tool; do
    jq -e --arg tool "$tool" '.tools[] | select(.name == $tool) | .inputSchema' "$WORK/mcp.json" |
        publish "mcp/tools/$tool/input.json"
done < <(jq -r '.tools[].name' "$WORK/mcp.json")
while read -r tool; do
    jq -e --arg tool "$tool" '.mcp.tools[] | select(.name == $tool) | .output' "$WORK/api-reference.json" |
        publish "mcp/tools/$tool/output.json"
done < <(jq -r '.mcp.tools[] | select(.output) | .name' "$WORK/api-reference.json")
while read -r index; do
    name="$(jq -r --argjson i "$index" '.mcp.resources[$i].uriTemplate | split("/") | last' \
        "$WORK/api-reference.json")"
    jq -e --argjson i "$index" '.mcp.resources[$i].schema' "$WORK/api-reference.json" |
        publish "mcp/resources/$name.json"
done < <(jq -r '.mcp.resources | keys[]' "$WORK/api-reference.json")
while read -r name; do
    jq -e --arg name "$name" '.files[] | select(.name == $name) | .schema' "$WORK/api-reference.json" |
        publish "files/$name.json"
done < <(jq -r '.files[].name' "$WORK/api-reference.json")
# -e: a schema left out of api-reference's document stops here instead of publishing one that takes anything.
jq -e '.mcp.error' "$WORK/api-reference.json" | publish "mcp/error.json"
jq -e '.cli.error' "$WORK/api-reference.json" | publish "cli/error.json"
# A command's path is its folder: cli/vm/info.json, and cli/vm/exec.detach.json for its alternative.
while read -r command; do
    path="cli/${command// //}"
    jq -e --arg command "$command" '.cli.commands[] | select(.command == $command) | .output' \
        "$WORK/api-reference.json" | publish "$path.json"
    flag="$(jq -r --arg command "$command" '.cli.commands[] | select(.command == $command) | .alternative.flag // ""' \
        "$WORK/api-reference.json")"
    if [[ -n "$flag" ]]; then
        jq -e --arg command "$command" '.cli.commands[] | select(.command == $command) | .alternative.output' \
            "$WORK/api-reference.json" | publish "$path.$flag.json"
    fi
done < <(jq -r '.cli.commands[] | select(.output) | .command' "$WORK/api-reference.json")

# api.json indexes the schema files by their paths under docs/reference; mcp.json carries each tool's outputSchema.
jq -S --arg major "$MAJOR" --slurpfile tools "$WORK/mcp.json" '
    "schemas/\($major)/" as $folder
    | .cli.commands |= map(
        ("cli/" + (.command | gsub(" "; "/"))) as $path
        | if .output then .output = "\($folder)\($path).json" else . end
        | if .alternative then .alternative.output = "\($folder)\($path).\(.alternative.flag).json" else . end)
    | .cli.error = "\($folder)cli/error.json"
    | .mcp.error = "\($folder)mcp/error.json"
    | .mcp.resources |= map({uriTemplate, schema: "\($folder)mcp/resources/\(.uriTemplate | split("/") | last).json"})
    | .files |= map(.schema = "\($folder)files/\(.name).json")
    | del(.editionFeatures, .templates)
    | (.mcp.tools | map({(.name): (.output != null)}) | add) as $outputs
    | .mcp.tools = [$tools[0].tools[] | {name, input: "\($folder)mcp/tools/\(.name)/input.json"}
        + (if $outputs[.name] then {output: "\($folder)mcp/tools/\(.name)/output.json"} else {} end)]' \
    "$WORK/api-reference.json" >"$WORK/api.json"
jq -S --slurpfile api "$WORK/api-reference.json" '
    ($api[0].mcp.tools | map({(.name): .output}) | add) as $outputs
    | .tools |= map(if $outputs[.name] then . + {outputSchema: $outputs[.name]} else . end)' \
    "$WORK/mcp.json" >"$WORK/mcp-outputs.json"
mv "$WORK/mcp-outputs.json" "$WORK/mcp.json"
jq -S '{features: .editionFeatures}' "$WORK/api-reference.json" >"$WORK/edition-features.json"
jq -e '.features | length > 0' "$WORK/edition-features.json" >/dev/null ||
    die "osmates api-reference lists no edition feature"
TARGET="$(sed -n 's/^MACOSX_DEPLOYMENT_TARGET *= *//p' "$ROOT/Configs/Shared.xcconfig" | head -1)"
[[ "$TARGET" =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "Configs/Shared.xcconfig gives no MACOSX_DEPLOYMENT_TARGET"
jq -S --arg target "$TARGET" '{deploymentTarget: $target, templates}' "$WORK/api-reference.json" \
    >"$WORK/requirements.json"
jq -e '.templates | length > 0' "$WORK/requirements.json" >/dev/null || die "osmates api-reference lists no template"

# Only the current major's folder: an earlier major's stays as its last release left it.
rm -rf "${FOLDER:?}/schemas/$MAJOR"
mkdir -p "$FOLDER/schemas"
mv "$SCHEMAS" "$FOLDER/schemas/$MAJOR"
mv "$WORK/cli.json" "$WORK/mcp.json" "$WORK/api.json" "$WORK/edition-features.json" "$WORK/requirements.json" "$FOLDER/"
