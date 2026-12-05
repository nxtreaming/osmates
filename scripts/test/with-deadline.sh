#!/bin/sh
# Usage: scripts/test/with-deadline.sh <seconds> <command> [<argument>...]
# Runs a command that runs tests. Past the deadline it samples each test process the command started, so the log
# shows where every thread waits, then ends them and the command and exits 124. SAMPLE_DIR keeps the samples.
set -u
deadline=$1
shift
samples=${SAMPLE_DIR:-${TMPDIR:-/tmp}}

descendants() {
    for child in $(pgrep -P "$1"); do
        echo "$child"
        descendants "$child"
    done
}

watch() {
    target=$1
    shift
    end=$(($(date +%s) + deadline))
    while [ "$(date +%s)" -lt "$end" ]; do
        sleep 5
        kill -0 "$target" 2> /dev/null || exit 0
    done
    # The command's own end must not cut a sample short.
    trap '' TERM
    echo "with-deadline.sh: $* passed its deadline of $deadline s" >&2
    tree=$(descendants "$target")
    tests=
    for process in $tree; do
        case $(basename "$(ps -o comm= -p "$process")" 2> /dev/null) in
            swiftpm-testing-helper | xctest) tests="$tests $process" ;;
        esac
    done
    [ -n "$tests" ] || echo "with-deadline.sh: no test process was running" >&2
    mkdir -p "$samples"
    for process in $tests; do
        file="$samples/test-$process.sample.txt"
        echo "with-deadline.sh: sampling test process $process into $file" >&2
        if /usr/bin/sample "$process" 5 -mayDie -file "$file" > /dev/null 2>&1; then
            cat "$file"
        else
            echo "with-deadline.sh: could not sample $process" >&2
        fi
    done
    # shellcheck disable=SC2086
    [ -z "$tests" ] || kill $tests 2> /dev/null
    waited=0
    while kill -0 "$target" 2> /dev/null && [ "$waited" -lt 10 ]; do
        sleep 1
        waited=$((waited + 1))
    done
    # shellcheck disable=SC2086
    kill -KILL "$target" $tree 2> /dev/null
    exit 124
}

stop() {
    kill "$watcher" 2> /dev/null
    # shellcheck disable=SC2046
    kill $(descendants "$command") "$command" 2> /dev/null
    exit "$1"
}

"$@" &
command=$!
watch "$command" "$@" &
watcher=$!
trap 'stop 130' INT
trap 'stop 143' TERM
wait "$command"
status=$?
kill "$watcher" 2> /dev/null
wait "$watcher"
[ $? -ne 124 ] || exit 124
exit "$status"
