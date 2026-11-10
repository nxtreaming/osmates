#!/usr/bin/env bash
set -euo pipefail

# Usage: scripts/test/mcp-conformance.sh <OSMates.app> [<stopped machine>]
# Installs the MCP TypeScript SDK's client at the versions scripts/test/mcp-conformance/package-lock.json pins into
# .build/mcp-conformance and runs check.mjs against the app's `osmates mcp serve` in both protocol eras. With a machine,
# a clone of it runs alone, the client may observe it for the run, and check.mjs calls the tools that read a machine.
# Needs Node.js 20 or later; the results are in .build/mcp-conformance/results-<time>.json.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
app="${1:?usage: $0 <OSMates.app> [<stopped machine>]}"
source_machine="${2:-}"
cli="$app/Contents/Helpers/osmates"
work="$ROOT/.build/mcp-conformance"
stamp="$(date -u +%Y%m%dT%H%M%SZ)"
results="$work/results-$stamp.json"

node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 20 ? 0 : 1)' ||
    { echo "Node.js 20 or later is needed, and node is $(node --version)." >&2; exit 1; }
mkdir -p "$work"
cp "$ROOT/scripts/test/mcp-conformance/package.json" "$ROOT/scripts/test/mcp-conformance/package-lock.json" \
    "$ROOT/scripts/test/mcp-conformance/check.mjs" "$work/"
(cd "$work" && npm ci --ignore-scripts --no-audit --no-fund --loglevel=error)

if [[ -z "$source_machine" ]]; then
    exec node "$work/check.mjs" --cli "$cli" --output "$results"
fi

running="$("$cli" vm list --json | python3 -I -c '
import json, sys
print(", ".join(m["status"]["name"] for m in json.load(sys.stdin)["machines"]
                if m["status"]["state"] in ("starting", "running", "paused", "stopping")))')"
[[ -z "$running" ]] || { echo "One guest at a time: stop $running first." >&2; exit 1; }
# The client is the program that starts `osmates mcp`, here node.
node="$(node -p process.execPath)"
clone="mcp-$(printf "%s" "$stamp" | tr "[:upper:]" "[:lower:]")"
clean_up() {
    "$cli" agents revoke "$node" --vm "$clone" >/dev/null 2>&1 || true
    "$cli" vm stop "$clone" --force >/dev/null 2>&1 || true
    "$cli" vm delete "$clone" || echo "Delete $clone with osmates vm delete $clone." >&2
}
"$cli" vm clone "$source_machine" "$clone" --owner-pid $$
trap clean_up EXIT
"$cli" vm start "$clone" --wait agent --no-window
"$cli" agents allow "$node" --vm "$clone" --scope observe --for 24h
node "$work/check.mjs" --cli "$cli" --machine "$clone" --output "$results"
