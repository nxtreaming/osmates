#!/bin/sh
# integrations/vagrant's tests against the fake osmates in its test/support: no Vagrant and no machine.
set -eu

cd "$(dirname "$0")/../../integrations/vagrant"
if ! command -v ruby >/dev/null 2>&1 || ! command -v rake >/dev/null 2>&1; then
    echo "test-vagrant: skipped, Ruby 2.6 or later with rake is not installed"
    exit 0
fi
rake test
