#!/bin/sh
set -eu

# Check the files on disk, including new files and nested folders after a move.
cd "$(dirname "$0")/../.."
find scripts -type f -name '*.sh' -exec sh -c '
    status=0
    for script do
        header=$(head -n 1 "$script")
        case "$header" in
            "#!/bin/bash"|"#!/usr/bin/env bash"|"# shellcheck shell=bash")
                bash -n "$script" || status=1
                ;;
            "#!/bin/sh"|"#!/usr/bin/env sh"|"# shellcheck shell=sh")
                sh -n "$script" || status=1
                ;;
            *)
                echo "$script: declare sh or bash in a shebang or shellcheck directive" >&2
                status=1
                ;;
        esac
    done
    exit "$status"
' sh {} +
