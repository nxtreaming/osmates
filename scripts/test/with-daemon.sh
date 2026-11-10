#!/bin/sh
# Usage: scripts/test/with-daemon.sh <OSMates.app> <command> [<argument>...]
# Registers the app's osmatesd for one command and unregisters it after, as make uitest does. A registration runs the
# login job, which can start the machines set to start at login, so it refuses while one is (ADR-0123).
set -eu
app=$1
shift
library="$HOME/Library/Application Support/OSMates/Machines"
names=$(for config in "$library"/*.osmate/config.json; do
    [ -f "$config" ] && [ "$(plutil -extract startsAtLogin raw -o - "$config" 2>/dev/null)" = true ] &&
        plutil -extract name raw -o - "$config"
done | paste -sd , - | sed 's/,/, /g')
if [ -n "$names" ]; then
    echo "$names start at login, and registering osmatesd here can start them. Turn Start at Login off for this run." >&2
    exit 1
fi
"$app/Contents/MacOS/OSMates" --register-daemon
launchctl kickstart -k "gui/$(id -u)/com.osmates.OSMates.Daemon"
set +e
"$@"
status=$?
"$app/Contents/MacOS/OSMates" --unregister-daemon
exit $status
