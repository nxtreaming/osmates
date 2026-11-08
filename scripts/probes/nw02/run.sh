#!/bin/sh
# Runs the host-only network probe from the repository root: `run.sh p1 <log dir>` runs every guestless row with no machine running,
# `run.sh p2 <test guest> <log dir>` boots the test guest twice, one boot after the other.
set -u
probe=.build/nw02-probe
case "${1:-}" in
p1)
    mkdir -p "$2"
    for row in host host-nodns static two-host host-shared two-shared handoff subnet; do
        perl -e 'alarm 600; exec @ARGV' "$probe" --vmnet "$row" > "$2/p1-$row.log" 2>&1
        echo "p1 $row exit $?"
    done
    ;;
p2)
    mkdir -p "$3"
    for run in peer outside; do
        perl -e 'alarm 120; exec @ARGV' "$probe" "$2" "$3" "$run" > "$3/p2-$run.log" 2>&1
        echo "p2 $run exit $?"
    done
    ;;
*)
    echo "usage: run.sh p1 <log dir> | p2 <test guest> <log dir>"
    exit 2
    ;;
esac
