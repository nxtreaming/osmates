#!/bin/sh
# integrations/hermes' tests against the Python SDK's fake transport: no machine starts. The provider and environment
# tests skip without HERMES_AGENT_REPO.
set -eu

cd "$(dirname "$0")/../../integrations/hermes"
for python in python3 python3.15 python3.14 python3.13 python3.12 python3.11; do
    if command -v "$python" >/dev/null 2>&1 && "$python" -c 'import sys; sys.exit(sys.version_info < (3, 11))'; then
        PYTHONDONTWRITEBYTECODE=1 "$python" -m unittest discover -s tests
        exit
    fi
done
echo "test-hermes: skipped, it needs Python 3.11 or later"
