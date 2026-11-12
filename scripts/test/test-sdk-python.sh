#!/bin/sh
# sdk/python's unit tests against its fake transport: no machine starts, the vendor SDKs' tests skip when absent.
set -eu

cd "$(dirname "$0")/../../sdk/python"
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests
