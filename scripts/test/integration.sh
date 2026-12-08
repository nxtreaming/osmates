#!/bin/sh
# Runs the integration suites with the paths selected by make.
set -e

mkdir -p "$ATTACHMENTS"
exec swift test --package-path "$INTEGRATION" --filter "$INTEGRATION_FILTER" --attachments-path "$ATTACHMENTS_PATH"
