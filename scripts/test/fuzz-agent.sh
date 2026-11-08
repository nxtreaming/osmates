#!/bin/sh
# Runs the agent's fuzz targets with the pinned Rust toolchain (ADR-0103).
set -e

(cd $AGENT/fuzz && rustup toolchain install --no-self-update)
if [ -n "$OSMATES_FUZZ_REPLAY" ]; then
    cd $AGENT/fuzz && PATH="$CARGO_FUZZ_BIN:$PATH" cargo fuzz run \
        --target-dir "$AGENT_FUZZ/target" $REPLAY_TARGET "$REPLAY_FILE"
else
    for target in $AGENT_FUZZ_NAMES; do
        mkdir -p "$AGENT_FUZZ/corpus/$target" "$AGENT_FUZZ/findings/$target" && \
        (cd $AGENT/fuzz && PATH="$CARGO_FUZZ_BIN:$PATH" cargo fuzz run \
            --target-dir "$AGENT_FUZZ/target" $target "$AGENT_FUZZ/corpus/$target" \
            corpus/$target -- -max_total_time=$FUZZ_SECONDS -timeout=10 -malloc_limit_mb=512 -max_len=16384 \
            -artifact_prefix="$AGENT_FUZZ/findings/$target/") || exit 1
    done
fi
