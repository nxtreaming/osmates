
PROJECT       := OSMates.xcodeproj
SCHEME        := OSMates
CONFIGURATION ?= Debug
DERIVED_DATA  := .build/xcode
APP           := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/OSMates.app
RUNNER        := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/OSMatesUITests-Runner.app
PACKAGE       := Packages/OSMatesKit
TEST_GUEST    := .cache/guest-images/test-guest
LIBTPMS       := $(PACKAGE)/Frameworks/CLibTPMS.xcframework
SWIFT_SOURCES := OSMates OSMatesWorker OSMatesDaemon OSMatesCLI OSMatesRemoteHelper OSMatesSBOMTool OSMatesUITests \
	$(PACKAGE)/Package.swift $(PACKAGE)/Sources $(PACKAGE)/Tests
AGENT         := osmates-agent
AGENT_VARIANT := .build/agent-variant
UPDATE_VARIANT := .build/xcode-update-variant
UPDATE_VARIANT_APP := $(UPDATE_VARIANT)/Build/Products/$(CONFIGURATION)/OSMates.app
AGENT_TARGETS := aarch64-unknown-linux-musl aarch64-pc-windows-gnullvm aarch64-apple-darwin
ARCH_PROBES   := .cache/arch-probes
GRAPHICS_PROBES := .cache/graphics-probes
STATE_PROBE   := .build/state-probe/osmates-state-probe
TEST_TOOLS    := .cache/test-tools
FIO_MSI       := $(TEST_TOOLS)/fio-3.43-x64.msi
ALSA_DEBS     := $(TEST_TOOLS)/alsa
WEBVIEW2_SDK  := $(TEST_TOOLS)/webview2
WINDOWS_UPDATE := $(TEST_TOOLS)/windows-update/KB5127648
ATTACHMENTS   := .cache/integration-attachments
LIBRARY       := $(HOME)/Library/Application Support/OSMates/Machines
# CI has no signing identity and passes CODE_SIGNING_ALLOWED=NO instead.
XCODEBUILD_FLAGS ?= -allowProvisioningUpdates

# The MCP clients `make contract` drives; each calls its model, and needs its command-line tool signed in.
CLIENTS       ?= claude,codex,gemini,cursor,hermes

# What `make integration` runs: a suite or a test, such as IntegrationTests/Windows/checksWindows.
INTEGRATION_FILTER ?= OSMatesIntegrationTests

# What `make uitest` runs: classes or tests, such as OSMatesUITests/AcknowledgmentsUITests; empty runs the whole plan.
UITEST_FILTER ?=

# What `make screenshots` renders: the screenshot suites, into .build/screenshots/<SCREENSHOT_PART>, the branch's name
# by default, as a UI overhaul part's pull request shows them.
SCREENSHOT_FILTER ?= Screenshots
SCREENSHOT_PART ?= $(shell git rev-parse --abbrev-ref HEAD)
SCREENSHOTS = .build/screenshots/$(SCREENSHOT_PART)
# Real guests' screens for the Dock tile's shots, top-bar.png (Linux) and taskbar.png (Windows); empty draws two.
SCREENSHOT_FRAMES ?=
ACCENTED = $(filter accented,$(OSMATES_PSEUDOLANGUAGE))
ACCENTED_BUNDLES = .build/accented

# An installed release that `make soak` and `make windows-base` run instead of this tree's build; its version must be
# MARKETING_VERSION (ADR-0118).
SOAK_APP      ?=
SOAK_RELEASE  := $(DERIVED_DATA)/Build/Products/Release/OSMates.app
SOAK_RUN_APP  := $(if $(SOAK_APP),$(SOAK_APP),$(SOAK_RELEASE))

# What `make release` makes and `make publish` uploads: VERSION is MARKETING_VERSION, CHANNEL=beta for a beta.
VERSION       ?=
CHANNEL       ?=
OSMATES_FEED_URL  ?= https://osmates.com/beta/appcast.xml
OSMATES_DOWNLOADS ?= https://osmates.com/beta/files/
# The beta's folder in the downloads bucket, which osmates.com's gated routes read (ADR-0154).
R2_FOLDER         ?= beta/

# What `make fuzz` runs: seconds a target, a comma list of targets (every one when empty), and children at once
# (ADR-0103).
FUZZ_SECONDS  ?= 60
FUZZ_TARGETS  ?=
FUZZ_JOBS     ?= 4
LIBFUZZER_DIR := .build/fuzz/libfuzzer
# The guest agent's targets, agent_*, run through cargo-fuzz on the nightly osmates-agent/fuzz pins.
CARGO_FUZZ    := .build/cargo-fuzz/bin/cargo-fuzz
AGENT_FUZZ    := .build/fuzz/agent
comma         := ,
empty         :=
space         := $(empty) $(empty)
FUZZ_NAMES    := $(subst $(comma), ,$(FUZZ_TARGETS))
SWIFT_FUZZ_NAMES := $(filter-out agent_%,$(FUZZ_NAMES))
AGENT_FUZZ_NAMES := $(if $(FUZZ_NAMES),$(filter agent_%,$(FUZZ_NAMES)),$(notdir $(wildcard $(AGENT)/fuzz/corpus/agent_*)))
REPLAY_TARGET := $(firstword $(subst :, ,$(OSMATES_FUZZ_REPLAY)))
REPLAY_FILE   := $(patsubst $(REPLAY_TARGET):%,%,$(OSMATES_FUZZ_REPLAY))
# Both halves without names; else the half of each name, or of the replayed target.
FUZZ_HALVES   := $(if $(OSMATES_FUZZ_REPLAY),$(if $(filter agent_%,$(REPLAY_TARGET)),agent,swift),$(if $(FUZZ_NAMES),\
	$(if $(SWIFT_FUZZ_NAMES),swift) $(if $(filter agent_%,$(FUZZ_NAMES)),agent),swift agent))
# A Swift trap is a SIGTRAP; children of an exit test need the runtime that DYLD_INSERT_LIBRARIES names; an allocation
# over 512 MiB is a finding.
FUZZ_ASAN_OPTIONS := handle_sigtrap=1:strip_env=0:max_allocation_size_mb=512:allocator_may_return_null=0

# The disk image `make sbom` writes a release's SPDX document for, and the folder it goes in (ADR-0087).
DMG           ?=
SBOM_OUTPUT   ?= $(dir $(DMG))

.PHONY: all build build-tests agent agent-variant update-variant libtpms test fuzz fuzz-names fuzz-swift fuzz-agent \
	integration windows-base macos-base screenshots \
	uitest contract soak format lint check clean integration-locked windows-base-locked macos-base-locked uitest-locked \
	contract-locked soak-locked release publish announce sbom docs-reference api-baseline cask-check

all: build

## The app, then each String Catalog brought in step with the strings the build extracted, which only an Xcode IDE build
## writes by itself (ADR-0047 point 2).
build: $(LIBTPMS)
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_FLAGS) -quiet build
	scripts/sync-strings.sh $(DERIVED_DATA) $(CONFIGURATION)

## The unit tests as Xcode and its test tools build them, through the scheme's test plan (ADR-0038), and the UI tests
## of its second plan, which CI compiles and does not run (ADR-0047).
build-tests: $(LIBTPMS)
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_FLAGS) -quiet build-for-testing
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -testPlan UITests -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_FLAGS) -quiet build-for-testing

## docs/reference from the build's osmates, api.json and schemas/ included; CI checks it is committed (ADR-0130).
docs-reference: build
	scripts/docs-reference.sh $(APP)/Contents/Helpers/osmates docs/reference

## The reference of the last release, which APIBaselineTests compare docs/reference with (ADR-0130).
api-baseline:
	scripts/api-baseline.sh .build/api-baseline

agent:
	scripts/build-guest-agent.sh .build/agent

## The agent with another protocol, which the integration tests install for the app to replace (ADR-0040). Its macOS
## package is signed as the app's last build signed the agent; its executable's SHA-256 is the variant's build (ADR-0081).
agent-variant:
	scripts/fetch-llvm-mingw.sh .build/llvm-mingw
	cd $(AGENT) && for target in $(AGENT_TARGETS); do \
		MACOSX_DEPLOYMENT_TARGET=27.0 cargo build --release --locked --features other-protocol --target $$target \
			--target-dir ../$(AGENT_VARIANT)/target || exit 1; \
	done
	install -m 0755 $(AGENT_VARIANT)/target/aarch64-unknown-linux-musl/release/osmates-agent \
		$(AGENT_VARIANT)/osmates-agent-linux-arm64
	install -m 0755 $(AGENT_VARIANT)/target/aarch64-pc-windows-gnullvm/release/osmates-agent.exe \
		$(AGENT_VARIANT)/osmates-agent-windows-arm64.exe
	agent="$$(scripts/package-mac-agent.sh $(AGENT_VARIANT)/target/aarch64-apple-darwin/release/osmates-agent \
		$(AGENT_VARIANT)/osmates-agent-macos-arm64.pkg $(AGENT_VARIANT)/macos-signed)" && \
		install -m 0755 "$$agent" $(AGENT_VARIANT)/osmates-agent-macos-arm64

## The app as the next build of this tree: MARKETING_VERSION's patch 99 and agents of another build with the same
## protocol, the engine as it is. IntegrationTests.Update installs this build and swaps the variant in (ADR-0093).
update-variant: $(LIBTPMS)
	version="$$(sed -n 's/^MARKETING_VERSION *= *//p' Configs/Shared.xcconfig)" && \
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIGURATION) \
		-derivedDataPath $(UPDATE_VARIANT) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_FLAGS) -quiet MARKETING_VERSION="$${version%.*}.99" OSMATES_AGENT_FEATURES=build-variant build

## libtpms and OpenSSL's libcrypto, which the TPM of the Hypervisor.framework engine links (ADR-0022).
libtpms: $(LIBTPMS)

$(LIBTPMS): scripts/build-libtpms.sh ThirdParty/openssl/component.json ThirdParty/libtpms/component.json
	scripts/build-libtpms.sh $@

## The unit tests, then on the same build the Activity table's timing alone, which no other suite's main thread work
## may count in (ADR-0107 point 7), and the fuzz targets' corpus and fixed mutations, whose children then have the
## processors to themselves; a child that traps prints where; cargo test replays the agent's fuzz corpus (ADR-0103).
test: $(LIBTPMS)
	swift test --package-path $(PACKAGE) --skip OSMatesIntegrationTests --skip FuzzTests
	OSMATES_ACTIVITY_TIMING=$(CURDIR)/$(PACKAGE)/.build/activity-timing.txt \
		swift test --package-path $(PACKAGE) --filter ActivityTableTimingTests
	SWIFT_BACKTRACE=enable=yes swift test --package-path $(PACKAGE) --filter FuzzTests
	cd $(AGENT) && cargo test --locked
	scripts/test-appcast.sh
	scripts/test-cask.sh
	scripts/test-release.sh
	scripts/test-announce.sh
	scripts/test-check-interface.sh

## The views of OSMatesInterface drawn off screen in light and dark, as PNGs a pull request shows; `make test` draws them
## without writing (ADR-0047 point 2). OSMATES_PSEUDOLANGUAGE=double draws them at twice their words' length, and
## accented from a copy of OSMatesInterface's catalog with every letter accented, which the package's resource
## bundle path points the views at.
screenshots: $(LIBTPMS)
	rm -rf $(SCREENSHOTS) $(ACCENTED_BUNDLES)
	mkdir -p $(SCREENSHOTS)
	@test -d $(APP) || echo "No $(APP): the shots show the generic app icon; make build first for OSMates' own."
	$(if $(ACCENTED),python3 -I scripts/accented-strings.py \
		$(PACKAGE)/Sources/OSMatesInterface/Resources/Localizable.xcstrings \
		$(ACCENTED_BUNDLES)/OSMatesKit_OSMatesInterface.bundle)
	OSMATES_SCREENSHOTS="$(abspath $(SCREENSHOTS))" \
		OSMATES_SCREENSHOT_APP="$(abspath $(APP))/Contents/Helpers/OSMatesWorker.app" \
		OSMATES_SCREENSHOT_FRAMES="$(SCREENSHOT_FRAMES)" \
		$(if $(ACCENTED),PACKAGE_RESOURCE_BUNDLE_PATH="$(abspath $(ACCENTED_BUNDLES))") \
		swift test --package-path $(PACKAGE) --filter '$(SCREENSHOT_FILTER)'
	@echo "Screenshots in $(SCREENSHOTS)"

## Every fuzz target for FUZZ_SECONDS, driven by libFuzzer with coverage under AddressSanitizer, findings in
## .build/fuzz/findings and .build/fuzz/agent/findings; with OSMATES_FUZZ_REPLAY, that input alone (ADR-0103). A name in
## FUZZ_TARGETS needs its corpus folder; agent_* names are the guest agent's, which cargo-fuzz runs on a pinned nightly.
fuzz: fuzz-names $(addprefix fuzz-,$(FUZZ_HALVES))

fuzz-swift fuzz-agent: fuzz-names

fuzz-names:
	@for target in $(FUZZ_NAMES); do \
		case $$target in \
		agent_*) folder="$(AGENT)/fuzz/corpus/$$target" ;; \
		*) folder="$(PACKAGE)/Fuzz/$$target" ;; \
		esac; \
		[ -d "$$folder" ] || { echo "make fuzz: no fuzz target named $$target" >&2; exit 1; }; \
	done

fuzz-swift: $(LIBTPMS) $(LIBFUZZER_DIR)/libFuzzer.a
	OSMATES_FUZZ_ENGINE=libfuzzer OSMATES_FUZZ_SECONDS=$(FUZZ_SECONDS) \
		OSMATES_FUZZ_TARGETS="$(subst $(space),$(comma),$(strip $(SWIFT_FUZZ_NAMES)))" \
		OSMATES_FUZZ_JOBS=$(FUZZ_JOBS) OSMATES_FUZZ_OUTPUT="$(abspath .build/fuzz)" ASAN_OPTIONS=$(FUZZ_ASAN_OPTIONS) \
		swift test --package-path $(PACKAGE) --scratch-path .build/fuzz/swift --sanitize address \
		-Xswiftc -sanitize-coverage=edge,inline-8bit-counters,pc-table,trace-cmp \
		-Xlinker -force_load -Xlinker "$(abspath $(LIBFUZZER_DIR)/libFuzzer.a)" -Xlinker -lc++ \
		--filter $(if $(OSMATES_FUZZ_REPLAY),FuzzTests/replays,FuzzTests)

## The agent's targets one after another, the committed corpus read only: libFuzzer writes new inputs to the first
## folder it is given. rustup takes the nightly from osmates-agent/fuzz/rust-toolchain.toml.
fuzz-agent: $(CARGO_FUZZ)
	cd $(AGENT)/fuzz && rustup toolchain install --no-self-update
ifneq ($(OSMATES_FUZZ_REPLAY),)
	cd $(AGENT)/fuzz && PATH="$(abspath .build/cargo-fuzz/bin):$$PATH" cargo fuzz run \
		--target-dir "$(abspath $(AGENT_FUZZ)/target)" $(REPLAY_TARGET) "$(abspath $(REPLAY_FILE))"
else
	@for target in $(AGENT_FUZZ_NAMES); do \
		mkdir -p "$(abspath $(AGENT_FUZZ))/corpus/$$target" "$(abspath $(AGENT_FUZZ))/findings/$$target" && \
		(cd $(AGENT)/fuzz && PATH="$(abspath .build/cargo-fuzz/bin):$$PATH" cargo fuzz run \
			--target-dir "$(abspath $(AGENT_FUZZ)/target)" $$target "$(abspath $(AGENT_FUZZ))/corpus/$$target" \
			corpus/$$target -- -max_total_time=$(FUZZ_SECONDS) -timeout=10 -malloc_limit_mb=512 -max_len=16384 \
			-artifact_prefix="$(abspath $(AGENT_FUZZ))/findings/$$target/") || exit 1; \
	done
endif

$(CARGO_FUZZ):
	cd $(AGENT) && cargo install cargo-fuzz --version 0.13.2 --locked --root ../.build/cargo-fuzz

$(LIBFUZZER_DIR)/libFuzzer.a: scripts/fetch-libfuzzer.sh
	scripts/fetch-libfuzzer.sh $(LIBFUZZER_DIR)

## The Windows architecture probes the integration tests copy into the guest (ADR-0041).
$(ARCH_PROBES)/arch-probe-arm64x.exe: scripts/make-arch-probes.sh scripts/arch-probe/arch-probe.c \
		scripts/arch-probe/admin.manifest scripts/arch-probe/admin.rc
	scripts/make-arch-probes.sh $(ARCH_PROBES)

## The Direct3D and OpenGL probes and the browser scripts the Windows suite's graphics step runs (ADR-0114).
$(GRAPHICS_PROBES)/graphics-probe.exe: scripts/make-graphics-probes.sh $(wildcard scripts/graphics-probe/*)
	scripts/make-graphics-probes.sh $(GRAPHICS_PROBES)

## The state probe, which saves and restores a small machine's vCPUs and GIC with the engine's code, signed ad hoc with
## the hypervisor entitlement (ADR-0064). Swift builds it again only when its sources changed.
$(STATE_PROBE): FORCE
	swift build --package-path $(PACKAGE) --product OSMatesStateProbe
	mkdir -p $(dir $@)
	install -m 0755 "$$(swift build --package-path $(PACKAGE) --show-bin-path)/OSMatesStateProbe" $@
	codesign --force --sign - --entitlements $(PACKAGE)/Sources/OSMatesStateProbe/OSMatesStateProbe.entitlements $@

## fio, which the Windows suite runs in its guest to measure the disk; GPLv2, for the tests only (ADR-0046).
$(FIO_MSI): scripts/fetch-test-tools.sh
	scripts/fetch-test-tools.sh $(TEST_TOOLS) fio

## alsa-utils and its libraries for the Ubuntu engine guest's sound test, for the tests only (ADR-0099).
$(ALSA_DEBS)/fetched: scripts/fetch-test-tools.sh
	scripts/fetch-test-tools.sh $(TEST_TOOLS) alsa

## Microsoft's WebView2 SDK for the Windows suite's graphics step, for the tests only (ADR-0114).
$(WEBVIEW2_SDK)/fetched: scripts/fetch-test-tools.sh
	scripts/fetch-test-tools.sh $(TEST_TOOLS) webview2

## The cumulative update the Windows suite's servicing-stop installs, 4.5 GB, fetched only for the runs that take the
## step: from the ISO, or with OSMATES_WINDOWS_STEPS, which can name it in a range (ADR-0060).
$(WINDOWS_UPDATE)/build.txt: scripts/fetch-test-tools.sh
	scripts/fetch-test-tools.sh $(TEST_TOOLS) windows-update

WINDOWS_RUN := $(strip $(OSMATES_WINDOWS_ISO)$(OSMATES_WINDOWS_BASE)$(OSMATES_WINDOWS_MACHINE))
ISO_RUN := $(if $(strip $(OSMATES_WINDOWS_BASE)$(OSMATES_WINDOWS_MACHINE)),,$(strip $(OSMATES_WINDOWS_ISO)))
ifneq ($(ISO_RUN)$(if $(WINDOWS_RUN),$(strip $(OSMATES_WINDOWS_STEPS))),)
WINDOWS_TOOLS := $(WINDOWS_UPDATE)/build.txt
endif

# One run per user registers osmatesd, build included (ADR-0055); -k keeps the file, so waiting runs start in turn.
# What a run reads from .cache is made first, outside the lock: a caller's `make -o` never reaches a sub-make.
INTEGRATION_LOCK := $(shell getconf DARWIN_USER_TEMP_DIR)com.osmates.OSMates.integration.lock

integration windows-base macos-base uitest contract soak:
	@lockf -ks -t 0 "$(INTEGRATION_LOCK)" true || echo "Waiting for the integration run of $$(cat "$(INTEGRATION_LOCK)")."
	@OSMATES_INTEGRATION_LOCK="$(INTEGRATION_LOCK)" lockf -k "$(INTEGRATION_LOCK)" sh -c \
		'echo "$(CURDIR) pid $$$$ since $$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$$OSMATES_INTEGRATION_LOCK" && exec "$$0" "$$@"' \
		$(MAKE) --no-print-directory $@-locked

integration: $(TEST_GUEST)/Image $(ARCH_PROBES)/arch-probe-arm64x.exe $(GRAPHICS_PROBES)/graphics-probe.exe $(FIO_MSI) \
	$(ALSA_DEBS)/fetched $(WEBVIEW2_SDK)/fetched $(WINDOWS_TOOLS)
windows-base macos-base uitest contract: $(TEST_GUEST)/Image
# swift test links libtpms, which a build makes first unless SOAK_APP skips it.
windows-base soak: $(LIBTPMS)
soak: $(TEST_GUEST)/Image $(WINDOWS_UPDATE)/build.txt

## Registers the LaunchAgent for the run and unregisters it afterwards.
integration-locked: build agent-variant $(STATE_PROBE)
	mkdir -p $(ATTACHMENTS)
	OSMATES_APP="$(abspath $(APP))" OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		OSMATES_AGENT_VARIANT="$(abspath $(AGENT_VARIANT))" \
		OSMATES_ARCH_PROBES="$(abspath $(ARCH_PROBES))" OSMATES_FIO_MSI="$(abspath $(FIO_MSI))" \
		OSMATES_ALSA_DEBS="$(abspath $(ALSA_DEBS))" OSMATES_GRAPHICS_PROBES="$(abspath $(GRAPHICS_PROBES))" \
		OSMATES_WEBVIEW2_SDK="$(abspath $(WEBVIEW2_SDK))/sdk" \
		$(if $(WINDOWS_TOOLS),OSMATES_WINDOWS_UPDATE="$(abspath $(WINDOWS_UPDATE))") \
		OSMATES_STATE_PROBE="$(abspath $(STATE_PROBE))" \
		$(if $(wildcard $(UPDATE_VARIANT_APP)),OSMATES_UPDATE_VARIANT="$(abspath $(UPDATE_VARIANT_APP))") \
		swift test --package-path $(PACKAGE) --filter '$(INTEGRATION_FILTER)' \
		--attachments-path "$(abspath $(ATTACHMENTS))"

# Checked as make reads the file, before any prerequisite builds.
ifneq ($(filter windows-base soak,$(MAKECMDGOALS)),)
ifeq ($(strip $(OSMATES_WINDOWS_ISO)),)
$(error Set OSMATES_WINDOWS_ISO)
endif
endif

## Installs the Windows suite's base from OSMATES_WINDOWS_ISO and keeps it stopped, or names the one that matches the
## tree (ADR-0055); with SOAK_APP, that app makes it and nothing is built (ADR-0118).
windows-base-locked: $(if $(SOAK_APP),,build)
	mkdir -p $(ATTACHMENTS)
	OSMATES_WINDOWS_MAKE_BASE=1 OSMATES_APP="$(abspath $(if $(SOAK_APP),$(SOAK_APP),$(APP)))" \
		OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		swift test --package-path $(PACKAGE) --filter 'IntegrationTests/Windows/makesABase' \
		--attachments-path "$(abspath $(ATTACHMENTS))"

ifneq ($(filter macos-base,$(MAKECMDGOALS)),)
ifeq ($(strip $(OSMATES_MACOS_IPSW)),)
$(error Set OSMATES_MACOS_IPSW)
endif
endif

## Installs the macOS suite's base from OSMATES_MACOS_IPSW, `latest` or an IPSW file, and keeps it stopped, or names the
## one that matches the tree and this Mac (ADR-0112).
macos-base-locked: build
	mkdir -p $(ATTACHMENTS)
	OSMATES_MACOS_MAKE_BASE=1 OSMATES_APP="$(abspath $(APP))" OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		swift test --package-path $(PACKAGE) --filter 'IntegrationTests/MacOS/makesABase' \
		--attachments-path "$(abspath $(ATTACHMENTS))"

## The app's UI tests, against the build and the daemon registered from it (ADR-0047). They need Automation Mode;
## OSMATES_WINDOWS_ISO and OSMATES_MACOS_IPSW, files in ~/Downloads, run the installs. The machine window's tests run
## the Linux test guest and the engine's firmware, with no other machine's worker running (ADR-0048);
## OSMATES_UITEST_AGENT_MACHINE names a running Windows machine with Notepad for the agent's takeover (ADR-0085),
## OSMATES_UITEST_MACOS_MACHINE a stopped macOS machine, such as the macOS base, that a library test clones (ADR-0112),
## and OSMATES_UITEST_WINDOWS_MACHINE a stopped Windows machine, such as the Windows base, that the menu bar extra's test
## clones and suspends (ADR-0111) and the engine's pointer tests clone (ADR-0113). Registering runs the login job, which
## in a login session that had no login run yet starts the library's machines set to start at login, so the run refuses
## while one is (ADR-0123). It stops before registering if Xcode signed the test runner with App Sandbox, and
## UITEST_FILTER runs some classes or tests of the plan.
uitest-locked: build
	@if automationmodetool | grep -q "requires user authentication"; then \
		echo "Automation Mode asks for authentication, which hangs the test runner. Once, as an administrator:"; \
		echo "  sudo automationmodetool enable-automationmode-without-authentication"; \
		echo "and allow Xcode Helper under System Settings > Privacy & Security > Device Control and Data Access."; \
		exit 1; fi
	@names=$$(for config in "$(LIBRARY)"/*.osmate/config.json; do \
		[ -f "$$config" ] && [ "$$(plutil -extract startsAtLogin raw -o - "$$config" 2>/dev/null)" = true ] && \
		plutil -extract name raw -o - "$$config"; done | paste -sd , - | sed 's/,/, /g'); \
		if [ -n "$$names" ]; then \
		echo "$$names start at login, and registering osmatesd here can start them. Turn Start at Login off for this run."; \
		exit 1; fi
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -testPlan UITests -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" $(XCODEBUILD_FLAGS) -quiet \
		build-for-testing
	@entitlements=$$(codesign -d --entitlements - --xml "$(RUNNER)" 2>/dev/null) || { \
		echo "No signed UI test runner at $(RUNNER)."; exit 1; }; \
		if printf '%s' "$$entitlements" | plutil -convert xml1 -o - - | \
		grep -A1 '<key>com.apple.security.app-sandbox</key>' | grep -q '<true/>'; then \
		echo "The UI test runner is signed with App Sandbox, so every command it starts would run in its sandbox."; \
		echo "OSMatesUITests/OSMatesUITests.entitlements turns it off; check that Xcode still applies it."; \
		exit 1; fi
	"$(APP)/Contents/MacOS/OSMates" --register-daemon
	launchctl kickstart -k gui/$$(id -u)/com.osmates.OSMates.Daemon
	TEST_RUNNER_OSMATES_WINDOWS_ISO="$(OSMATES_WINDOWS_ISO)" TEST_RUNNER_OSMATES_MACOS_IPSW="$(OSMATES_MACOS_IPSW)" \
		TEST_RUNNER_OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		TEST_RUNNER_OSMATES_UITEST_AGENT_MACHINE="$(OSMATES_UITEST_AGENT_MACHINE)" \
		TEST_RUNNER_OSMATES_UITEST_MACOS_MACHINE="$(OSMATES_UITEST_MACOS_MACHINE)" \
		TEST_RUNNER_OSMATES_UITEST_WINDOWS_MACHINE="$(OSMATES_UITEST_WINDOWS_MACHINE)" \
		xcodebuild -project $(PROJECT) -scheme $(SCHEME) -testPlan UITests -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" $(XCODEBUILD_FLAGS) \
		$(foreach test,$(UITEST_FILTER),-only-testing:$(test)) test-without-building; \
		status=$$?; "$(APP)/Contents/MacOS/OSMates" --unregister-daemon; exit $$status

## The release soak of Windows on the engine, one night, on a clone of the base make windows-base names: this tree's
## Release build, or SOAK_APP; OSMATES_SOAK_ONLY picks phases, and a run cut short goes on at the next make soak of the
## same commit in the same boot of the Mac. Its report and record are in .build/soak/<run> (ADR-0118).
soak-locked:
	$(if $(SOAK_APP),,$(MAKE) --no-print-directory build CONFIGURATION=Release)
	mkdir -p .build/soak $(ATTACHMENTS)
	OSMATES_SOAK=1 OSMATES_SOAK_FOLDER="$(abspath .build/soak)" OSMATES_SOAK_BUILD=$(if $(SOAK_APP),installed,release) \
		OSMATES_SOAK_ONLY="$(OSMATES_SOAK_ONLY)" OSMATES_APP="$(abspath $(SOAK_RUN_APP))" \
		OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" OSMATES_WINDOWS_ISO="$(OSMATES_WINDOWS_ISO)" \
		OSMATES_WINDOWS_BASE=auto OSMATES_WINDOWS_UPDATE="$(abspath $(WINDOWS_UPDATE))" \
		swift test --package-path $(PACKAGE) --filter 'IntegrationTests/ReleaseSoak' \
		--attachments-path "$(abspath $(ATTACHMENTS))"

contract-locked: build
	OSMATES_CONTRACT_CLIENTS="$(CLIENTS)" OSMATES_APP="$(abspath $(APP))" \
		OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		swift test --package-path $(PACKAGE) --filter "IntegrationTests/ClientContract"

## A notarized DMG and its appcast in .build/release/$(VERSION), the same here and in CI (ADR-0083).
release: $(LIBTPMS)
	@test -n "$(VERSION)" || { echo "Set VERSION to MARKETING_VERSION, such as make release VERSION=0.2.0." >&2; exit 64; }
	OSMATES_FEED_URL="$(OSMATES_FEED_URL)" OSMATES_DOWNLOADS="$(OSMATES_DOWNLOADS)" R2_FOLDER="$(R2_FOLDER)" \
		scripts/release.sh $(VERSION) $(CHANNEL)

## A disk image's SPDX document and the source archives beside it, as `make release` writes them (ADR-0087).
sbom: $(LIBTPMS)
	@test -n "$(DMG)" || { echo "Set DMG to a disk image with OSMates.app, such as make sbom DMG=OSMates-0.2.0.dmg." >&2; exit 64; }
	OSMATES_DOWNLOADS="$(OSMATES_DOWNLOADS)" scripts/sbom.sh write "$(DMG)" "$(SBOM_OUTPUT)"

## The Homebrew cask through brew style, brew audit and livecheck against a fixture appcast; needs Homebrew (ADR-0127).
cask-check:
	scripts/cask.sh check

## Uploads a release to the bucket behind OSMATES_DOWNLOADS with the R2_* credentials in the environment (ADR-0154).
publish:
	@test -n "$(VERSION)" || { echo "Set VERSION to the release's, such as make publish VERSION=0.2.0." >&2; exit 64; }
	OSMATES_DOWNLOADS="$(OSMATES_DOWNLOADS)" R2_FOLDER="$(R2_FOLDER)" scripts/publish.sh .build/release/$(VERSION)/feed

## Posts a published release's notes to the OSMates Discord's #releases through DISCORD_RELEASES_WEBHOOK (ADR-0154).
announce:
	@test -n "$(VERSION)" || { echo "Set VERSION to the release's, such as make announce VERSION=0.2.0." >&2; exit 64; }
	scripts/announce.sh $(VERSION)

# A checkout gives the inputs new mtimes, so the guest is rebuilt only when their hash differs from the one it recorded.
TEST_GUEST_HASH := $(shell scripts/make-test-guest.sh --inputs-hash)
$(TEST_GUEST)/Image: $(if $(filter $(TEST_GUEST_HASH),$(shell cat $(TEST_GUEST)/inputs.sha256 2> /dev/null)),,FORCE)
	scripts/make-test-guest.sh

FORCE:

format:
	xcrun swift-format format --in-place --recursive --parallel $(SWIFT_SOURCES)
	cd $(AGENT) && cargo fmt
	cd $(AGENT) && rustfmt --edition 2024 fuzz/fuzz_targets/*.rs

## The Windows agent's build script compiles its version resource with llvm-mingw's windres (ADR-0089). The interface
## check holds CONTRIBUTING.md's interface conventions and the String Catalogs' keys.
lint:
	@missing=0; for file in docs/adr/[0-9]*.md; do \
		if ! grep -Fq "$${file##*/}" docs/adr/README.md; then \
			printf 'ADR missing from docs/adr/README.md: %s\n' "$$file" >&2; missing=1; \
		fi; \
	 done; exit $$missing
	xcrun swift-format lint --strict --recursive --parallel $(SWIFT_SOURCES)
	scripts/check-interface.sh
	scripts/fetch-llvm-mingw.sh .build/llvm-mingw
	cd $(AGENT) && cargo fmt --check
	cd $(AGENT) && rustfmt --edition 2024 --check fuzz/fuzz_targets/*.rs
	cd $(AGENT) && cargo metadata --locked --format-version 1 --manifest-path fuzz/Cargo.toml > /dev/null
	cd $(AGENT) && cargo clippy --locked --all-targets -- -D warnings
	cd $(AGENT) && cargo clippy --locked --all-targets --features build-variant -- -D warnings
	cd $(AGENT) && cargo clippy --locked --release --target aarch64-unknown-linux-musl -- -D warnings
	cd $(AGENT) && cargo clippy --locked --release --all-targets --target aarch64-pc-windows-gnullvm -- -D warnings

check: lint test

clean:
	rm -rf .build $(PACKAGE)/.build $(LIBTPMS) $(AGENT)/target
