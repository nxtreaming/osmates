#!/bin/sh
# Builds and packages the agent with another protocol for the integration tests (ADR-0040).
set -e

scripts/build/fetch-llvm-mingw.sh .build/llvm-mingw
scripts/build/build-pipewire-helper.sh .build/pipewire-helper
(cd $AGENT && for target in $AGENT_TARGETS; do \
	MACOSX_DEPLOYMENT_TARGET=27.0 cargo build --release --locked --features other-protocol --target $target \
		--target-dir ../$AGENT_VARIANT/target || exit 1; \
done)
install -m 0755 $AGENT_VARIANT/target/aarch64-unknown-linux-musl/release/osmates-agent \
	$AGENT_VARIANT/osmates-agent-linux-arm64
install -m 0755 $AGENT_VARIANT/target/aarch64-pc-windows-gnullvm/release/osmates-agent.exe \
	$AGENT_VARIANT/osmates-agent-windows-arm64.exe
agent="$(scripts/build/package-mac-agent.sh $AGENT_VARIANT/target/aarch64-apple-darwin/release/osmates-agent \
	$AGENT_VARIANT/osmates-agent-macos-arm64.pkg $AGENT_VARIANT/macos-signed)" && \
	install -m 0755 "$agent" $AGENT_VARIANT/osmates-agent-macos-arm64
