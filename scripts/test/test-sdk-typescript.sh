#!/bin/sh
# sdk/typescript's type check, its tests against its fake transport and a stand-in osmates, and Prettier's check: no
# machine starts. npm ci installs what package-lock.json pins into node_modules, again only after the lock file changes.
set -eu

cd "$(dirname "$0")/../../sdk/typescript"
if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1; then
    echo "test-sdk-typescript: skipped, Node.js 22.18 or later is not installed"
    exit 0
fi
if ! node -e 'const [major, minor] = process.versions.node.split(".").map(Number);
    process.exit(major > 22 || (major === 22 && minor >= 18) ? 0 : 1)'; then
    echo "test-sdk-typescript: skipped, it needs Node.js 22.18 or later and node is $(node --version)"
    exit 0
fi
[ node_modules/.package-lock.json -nt package-lock.json ] ||
    npm ci --ignore-scripts --no-audit --no-fund --prefer-offline --loglevel=error
npm run --silent typecheck
npm test
npm run --silent lint
