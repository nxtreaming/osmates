.DEFAULT_GOAL := help

PROJECT       := OSMates.xcodeproj
SCHEME        := OSMates
CONFIGURATION ?= Debug
# The official app's private package, which only the official build's checkout has (ADR-0164). A build with it keeps
# derived data of its own, as Xcode keeps a package graph per folder.
PRIVATE_EDITION := $(wildcard Packages/OSMatesEdition/Pro/Package.swift)
DERIVED_DATA  := .build/xcode$(if $(PRIVATE_EDITION),-official)
APP           := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/OSMates.app
RUNNER        := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/OSMatesUITests-Runner.app
PACKAGE       := Packages/OSMatesKit
# The integration suites, in a package of their own so that PACKAGE's unit tests build without them.
INTEGRATION   := Packages/OSMatesIntegration
TEST_GUEST    := .cache/guest-images/test-guest
LIBTPMS       := $(PACKAGE)/Frameworks/CLibTPMS.xcframework
VIRGL         := $(PACKAGE)/Frameworks/CVirgl.xcframework
ANGLE         := $(PACKAGE)/Frameworks/libEGL.xcframework $(PACKAGE)/Frameworks/libGLESv2.xcframework
VULKAN        := $(PACKAGE)/Frameworks/libvulkan.xcframework $(PACKAGE)/Frameworks/libvulkan_kosmickrisp.xcframework \
	$(PACKAGE)/Frameworks/RenderServer
VIRGL_INPUTS  := scripts/build/virgl-requirements.txt \
	$(foreach id,angle libepoxy virglrenderer venus-protocol directx-native mesa vulkan-loader,ThirdParty/$(id)/component.json)
DXMT          := $(PACKAGE)/Frameworks/libdxmt-native.xcframework
DXMT_INPUTS   := $(foreach id,dxmt directx-native llvm,ThirdParty/$(id)/component.json)
SWIFT_SOURCES := OSMates OSMatesWorker OSMatesDaemon OSMatesCLI OSMatesRemoteHelper OSMatesSBOMTool OSMatesUITests \
	OSMatesAppLauncher \
	Packages/OSMatesCore/Package.swift Packages/OSMatesCore/Sources $(PACKAGE)/Package.swift $(PACKAGE)/Sources \
	$(PACKAGE)/Tests $(INTEGRATION)/Package.swift $(INTEGRATION)/Tests Packages/OSMatesEdition/Package.swift \
	Packages/OSMatesEdition/Sources osmates-agent/macos/capture \
	scripts/test/metal-probe
AGENT         := osmates-agent
AGENT_VARIANT := .build/agent-variant
UPDATE_VARIANT := .build/xcode-update-variant
UPDATE_VARIANT_APP := $(UPDATE_VARIANT)/Build/Products/$(CONFIGURATION)/OSMates.app
AGENT_TARGETS := aarch64-unknown-linux-musl aarch64-pc-windows-gnullvm aarch64-apple-darwin
ARCH_PROBES   := .cache/arch-probes
GRAPHICS_PROBES := .cache/graphics-probes
STATE_PROBE   := .build/state-probe/osmates-state-probe
METAL_PROBE   := .build/metal-probe/osmates-metal-probe
TEST_TOOLS    := .cache/test-tools
FIO_MSI       := $(TEST_TOOLS)/fio-3.43-x64.msi
BENCH_TOOLS   := $(TEST_TOOLS)/bench
ALSA_DEBS     := $(TEST_TOOLS)/alsa
WEBVIEW2_SDK  := $(TEST_TOOLS)/webview2
EDK2_OTHER    := $(TEST_TOOLS)/edk2-2025.02-8
WINDOWS_UPDATE := $(TEST_TOOLS)/windows-update/KB5127648
ATTACHMENTS   := .cache/integration-attachments
LIBRARY       := $(HOME)/Library/Application Support/OSMates/Machines
# CI has no signing identity and passes CODE_SIGNING_ALLOWED=NO instead.
XCODEBUILD_FLAGS ?= -allowProvisioningUpdates
# Xcode builds every package for arm64e.x1 too, checked pointer arithmetic, which no program of OSMates takes, and a
# setting on the command line is the one that reaches the packages' targets: OSMatesCore.framework ships arm64 and
# arm64e alone (ADR-0220). It replaces Configs/Shared.xcconfig's, so it keeps x86_64 out too (ADR-0221).
XCODEBUILD_SETTINGS := EXCLUDED_ARCHS="x86_64 arm64e.x1"
# Packages resolve to Package.resolved's pins alone, the official app's among them, so no build moves or drops one.
XCODEBUILD_PACKAGES := -onlyUsePackageVersionsFromResolvedFile

# The MCP clients `make contract` drives; each calls its model, and needs its command-line tool signed in.
CLIENTS       ?= claude,codex,gemini,cursor,hermes

# The stopped machine `make benchmark` measures on clones of, such as a clone of the macOS base, and benchmark.py's
# options, such as --runs 5; the Release build it runs (ADR-0171).
BENCH_MACHINE ?=
BENCH_OPTIONS ?=
BENCH_APP     := $(DERIVED_DATA)/Build/Products/Release/OSMates.app
# A stopped machine whose running clone `make mcp-conformance` also calls the tools that read a machine on.
CONFORMANCE_MACHINE ?=

# What `make test` runs, in turn; `make check` leaves out the timing tests and the fuzz corpus.
TEST_GOALS    := test-swift test-repository test-timing test-fuzz-corpus test-agent test-scripts test-sdk
SCRIPT_CHECKS := test-appcast.sh test-cask.sh test-release.sh test-announce.sh test-check-interface.sh test-benchmark.sh
SDK_CHECKS    := test-sdk-python.sh test-sdk-typescript.sh test-vagrant.sh test-hermes.sh

# How long `make hdr-look` shows its pattern, in seconds.
HDR_SECONDS   ?= 20

# What `make integration` runs: a suite or a test, such as IntegrationTests/Windows/checksWindows.
INTEGRATION_FILTER ?= OSMatesIntegrationTests

# What `make uitest` runs: classes or tests, such as OSMatesUITests/AcknowledgmentsUITests; empty runs the whole plan.
UITEST_FILTER ?=

# An installed release that `make soak`, `make soak-week` and `make windows-base` run instead of this tree's build; its
# version must be MARKETING_VERSION (ADR-0118).
SOAK_APP      ?=
SOAK_RELEASE  := $(DERIVED_DATA)/Build/Products/Release/OSMates.app
SOAK_RUN_APP  := $(if $(SOAK_APP),$(SOAK_APP),$(SOAK_RELEASE))
# How long `make soak-week` runs, in hours: 168 by default, 336 at most (ADR-0211).
SOAK_HOURS    ?= 168

# The tag of a release, v<version> or v<version>-beta.<n>, which `make tag` pushes and `make release` builds
# (ADR-0230).
TAG           ?=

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
# The disk image `make dmg` lays out APP in, the tree's build unless APP names another (ADR-0213).
OUT           ?= .build/dmg/OSMates.dmg

.PHONY: help all build edition build-tests agent agent-variant update-variant libtpms virgl dxmt test test-build \
	test-swift test-repository test-timing test-fuzz-corpus test-agent test-scripts test-sdk hdr-look fuzz fuzz-names \
	fuzz-swift fuzz-agent integration windows-base macos-base \
	uitest contract soak soak-week benchmark mcp-conformance format lint check clean integration-locked \
	windows-base-locked macos-base-locked uitest-locked contract-locked soak-locked soak-week-locked benchmark-locked \
	mcp-conformance-locked tag release dmg sbom docs-reference api-baseline cask-check shell-check

all: build ## Build the app.

## The app, then each String Catalog brought in step with the strings the build extracted, which only an Xcode IDE build
## writes by itself (ADR-0047 point 2).
build: $(LIBTPMS) $(VIRGL) $(DXMT) ## Build the app and sync string catalogs.
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_PACKAGES) $(XCODEBUILD_FLAGS) $(XCODEBUILD_SETTINGS) -quiet build
	scripts/build/sync-strings.sh $(DERIVED_DATA) $(CONFIGURATION)

## The official app: the build above with the private package in Packages/OSMatesEdition/Pro, which only the official
## build's checkout has; without it the app builds from source, Free, with make build. Xcode reads a package manifest it
## read before from its cache, by the manifest's text alone, so one read without the private package builds the app
## from source until `swift package purge-cache` (ADR-0164).
edition: ## Build the official app with its private package.
	@test -n "$(PRIVATE_EDITION)" || { echo "make edition: Packages/OSMatesEdition/Pro holds no private package." \
		"See docs/development/building.md#editions; make build builds the app from source." >&2; exit 1; }
	$(MAKE) --no-print-directory build
	@grep -q 10OSMatesPro "$(APP)/Contents/Helpers/osmatesd" || { echo "make edition: osmatesd does not carry" \
		"OSMatesPro, as Xcode built from a manifest it had read without the private package. Run" \
		"swift package purge-cache, then make edition again." >&2; exit 1; }
	@echo "$(APP) is the official app."

## The unit tests as Xcode and its test tools build them, through the scheme's test plan (ADR-0038), and the UI tests
## of its second plan, which CI compiles and does not run (ADR-0047).
build-tests: $(LIBTPMS) $(VIRGL) $(DXMT) ## Build the unit and UI tests.
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_PACKAGES) $(XCODEBUILD_FLAGS) $(XCODEBUILD_SETTINGS) -quiet build-for-testing
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -testPlan UITests -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_PACKAGES) $(XCODEBUILD_FLAGS) $(XCODEBUILD_SETTINGS) -quiet build-for-testing

## docs/reference from the build's osmates, api.json and schemas/ included; CI checks it is committed (ADR-0130).
docs-reference: build ## Generate the CLI, MCP and schema reference.
	scripts/check/docs-reference.sh $(APP)/Contents/Helpers/osmates docs/reference

## The reference of the last release, which APIBaselineTests compare docs/reference with (ADR-0130).
api-baseline: ## Fetch the last release’s API reference.
	scripts/check/api-baseline.sh .build/api-baseline

agent: ## Build the guest agents.
	scripts/build/build-guest-agent.sh .build/agent

## The agent with another protocol, which the integration tests install for the app to replace (ADR-0040). Its macOS
## package is signed as the app's last build signed the agent; its executable's SHA-256 is the variant's build (ADR-0081).
agent-variant: ## Build agents with another protocol for integration tests.
	AGENT="$(AGENT)" AGENT_TARGETS="$(AGENT_TARGETS)" AGENT_VARIANT="$(AGENT_VARIANT)" scripts/test/agent-variant.sh

## The app as the next build of this tree: MARKETING_VERSION's patch 99 and agents of another build with the same
## protocol, the engine as it is. IntegrationTests.Update installs this build and swaps the variant in (ADR-0093).
update-variant: $(LIBTPMS) $(VIRGL) $(DXMT) ## Build an app variant for update tests.
	version="$$(sed -n 's/^MARKETING_VERSION *= *//p' Configs/Shared.xcconfig)" && \
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIGURATION) \
		-derivedDataPath $(UPDATE_VARIANT) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_PACKAGES) $(XCODEBUILD_FLAGS) $(XCODEBUILD_SETTINGS) -quiet MARKETING_VERSION="$${version%.*}.99" \
		OSMATES_AGENT_FEATURES=build-variant build

## libtpms and OpenSSL's libcrypto, which the TPM of the Hypervisor.framework engine links (ADR-0022).
libtpms: $(LIBTPMS) ## Build libtpms and libcrypto.

$(LIBTPMS): scripts/build/build-libtpms.sh ThirdParty/openssl/component.json ThirdParty/libtpms/component.json
	scripts/build/build-libtpms.sh $@

## virglrenderer with Venus and libepoxy, and beside them ANGLE's EGL and OpenGL ES on Metal, the Vulkan loader,
## KosmicKrisp and the render server: the renderer of accelerated Linux guests. CVirgl.xcframework comes last, so a run
## that stops early builds again. ANGLE takes up to 30 GB of disk.
virgl: $(VIRGL) ## Build virglrenderer, libepoxy, ANGLE, the Vulkan loader and KosmicKrisp.

$(VIRGL): scripts/build/build-virgl.sh $(VIRGL_INPUTS)
	scripts/build/build-virgl.sh $@

## DXMT, Direct3D 11 and 12 on Metal, which the render server's Direct3D contexts load, with the LLVM 15 libraries it
## links, built from source and kept in .build/dxmt for the next build.
dxmt: $(DXMT) ## Build DXMT and the LLVM libraries it links.

$(DXMT): scripts/build/build-dxmt.sh $(DXMT_INPUTS)
	scripts/build/build-dxmt.sh $@

## Each goal of TEST_GOALS, the next one also after one fails; make test fails at the end if any did.
test: ## Run the unit, repository, timing, fuzz corpus, agent, script and SDK tests.
	@$(MAKE) --no-print-directory -k $(TEST_GOALS)

## The package's tests, built once for the goals that run them.
test-build: $(LIBTPMS) $(VIRGL) $(DXMT)
	swift build --package-path $(PACKAGE) --build-tests

SWIFT_TESTS := PACKAGE="$(PACKAGE)" AGENT="$(AGENT)" CURDIR="$(CURDIR)" scripts/test/swift-tests.sh

test-swift: test-build ## Run the package’s unit tests.
	$(SWIFT_TESTS) unit

## RepositoryChecks: the scripts, docs, release files and module imports the repository keeps.
test-repository: test-build ## Run the repository checks.
	$(SWIFT_TESTS) repository

## The Activity table's timing tests and the marks on 5,000 copied files alone, which no other suite's work may count
## in (ADR-0107 point 7, ADR-0129).
test-timing: test-build ## Run the timing tests alone.
	$(SWIFT_TESTS) timing

## The fuzz targets' corpus and fixed mutations, whose children then have the processors to themselves; a child that
## traps prints where (ADR-0103).
test-fuzz-corpus: test-build ## Run the fuzz targets’ corpus.
	$(SWIFT_TESTS) fuzz-corpus

## cargo test, which replays the agent's fuzz corpus (ADR-0103), then the tests of the agent's macOS capture package and
## of scripts/test/metal-probe; none of them needs the package's build.
test-agent: ## Run the agent’s cargo test and the capture and Metal packages’ tests.
	cd $(AGENT) && cargo test --locked
	$(SWIFT_TESTS) agent-packages

## The release, appcast, cask, announcement, interface check and benchmark scripts against fakes.
test-scripts: ## Run the release, appcast and other script checks.
	@failed=; for script in $(SCRIPT_CHECKS); do scripts/test/$$script || failed="$$failed $$script"; done; \
		[ -z "$$failed" ] || { echo "make test-scripts: failed:$$failed" >&2; exit 1; }

## The SDKs' and integrations' own suites against fakes of osmates; each says when it skips for a missing tool.
test-sdk: ## Run the SDK and integration suites.
	@failed=; for script in $(SDK_CHECKS); do scripts/test/$$script || failed="$$failed $$script"; done; \
		[ -z "$$failed" ] || { echo "make test-sdk: failed:$$failed" >&2; exit 1; }

## ScanoutHDRLookTests' HDR test pattern in EDR, for HDR_SECONDS, for a person to look at (ADR-0206).
hdr-look: test-build ## Show the HDR test pattern for HDR_SECONDS.
	OSMATES_HDR_LOOK=$(HDR_SECONDS) swift test --package-path $(PACKAGE) --skip-build --filter ScanoutHDRLookTests

## Every fuzz target for FUZZ_SECONDS, driven by libFuzzer with coverage under AddressSanitizer, findings in
## .build/fuzz/findings and .build/fuzz/agent/findings; with OSMATES_FUZZ_REPLAY, that input alone (ADR-0103). A name in
## FUZZ_TARGETS needs its corpus folder; agent_* names are the guest agent's, which cargo-fuzz runs on a pinned nightly.
fuzz: fuzz-names $(addprefix fuzz-,$(FUZZ_HALVES)) ## Run fuzz targets with coverage and AddressSanitizer.

fuzz-swift fuzz-agent: fuzz-names

fuzz-names:
	@for target in $(FUZZ_NAMES); do \
		case $$target in \
		agent_*) folder="$(AGENT)/fuzz/corpus/$$target" ;; \
		*) folder="$(PACKAGE)/Fuzz/$$target" ;; \
		esac; \
		[ -d "$$folder" ] || { echo "make fuzz: no fuzz target named $$target" >&2; exit 1; }; \
	done

## swift test hands its linker flags to every link, libOSMatesCore.dylib's too, so both link the one libFuzzer.dylib and
## its coverage counts the shared modules' code (ADR-0220).
fuzz-swift: $(LIBTPMS) $(VIRGL) $(LIBFUZZER_DIR)/libFuzzer.dylib ## Run the Swift fuzz targets.
	OSMATES_FUZZ_ENGINE=libfuzzer OSMATES_FUZZ_SECONDS=$(FUZZ_SECONDS) \
		OSMATES_FUZZ_TARGETS="$(subst $(space),$(comma),$(strip $(SWIFT_FUZZ_NAMES)))" \
		OSMATES_FUZZ_JOBS=$(FUZZ_JOBS) OSMATES_FUZZ_OUTPUT="$(abspath .build/fuzz)" ASAN_OPTIONS=$(FUZZ_ASAN_OPTIONS) \
		swift test --package-path $(PACKAGE) --scratch-path .build/fuzz/swift --sanitize address \
		-Xswiftc -sanitize-coverage=edge,inline-8bit-counters,pc-table,trace-cmp \
		-Xlinker "$(abspath $(LIBFUZZER_DIR)/libFuzzer.dylib)" -Xlinker -rpath -Xlinker "$(abspath $(LIBFUZZER_DIR))" \
		--filter $(if $(OSMATES_FUZZ_REPLAY),FuzzTests/replays,FuzzTests)

## The agent's targets one after another, the committed corpus read only: libFuzzer writes new inputs to the first
## folder it is given. rustup takes the nightly from osmates-agent/fuzz/rust-toolchain.toml.
fuzz-agent: $(CARGO_FUZZ) ## Run the guest agent fuzz targets.
	AGENT="$(AGENT)" AGENT_FUZZ="$(abspath $(AGENT_FUZZ))" CARGO_FUZZ_BIN="$(abspath .build/cargo-fuzz/bin)" \
		OSMATES_FUZZ_REPLAY="$(OSMATES_FUZZ_REPLAY)" REPLAY_TARGET="$(REPLAY_TARGET)" \
		REPLAY_FILE="$(abspath $(REPLAY_FILE))" AGENT_FUZZ_NAMES="$(AGENT_FUZZ_NAMES)" FUZZ_SECONDS="$(FUZZ_SECONDS)" \
		scripts/test/fuzz-agent.sh

$(CARGO_FUZZ):
	cd $(AGENT) && cargo install cargo-fuzz --version 0.13.2 --locked --root ../.build/cargo-fuzz

$(LIBFUZZER_DIR)/libFuzzer.dylib: scripts/build/fetch-libfuzzer.sh
	scripts/build/fetch-libfuzzer.sh $(LIBFUZZER_DIR)

## The Windows architecture probes the integration tests copy into the guest (ADR-0041).
$(ARCH_PROBES)/arch-probe-arm64x.exe: scripts/test/make-arch-probes.sh scripts/test/arch-probe/arch-probe.c \
		scripts/test/arch-probe/admin.manifest scripts/test/arch-probe/admin.rc
	scripts/test/make-arch-probes.sh $(ARCH_PROBES)

## The Direct3D and OpenGL probes and the browser scripts the Windows suite's graphics step runs (ADR-0114).
$(GRAPHICS_PROBES)/graphics-probe.exe: scripts/test/make-graphics-probes.sh $(wildcard scripts/test/graphics-probe/*)
	scripts/test/make-graphics-probes.sh $(GRAPHICS_PROBES)

## The state probe, which saves and restores a small machine's vCPUs and GIC with the engine's code, signed ad hoc with
## the hypervisor entitlement (ADR-0064), and beside it the shared modules' library, which it loads from its own folder
## (ADR-0220). Swift builds it again only when its sources changed.
$(STATE_PROBE): FORCE
	swift build --package-path $(PACKAGE) --product OSMatesStateProbe
	mkdir -p $(dir $@)
	bin="$$(swift build --package-path $(PACKAGE) --show-bin-path)" && install -m 0755 "$$bin/OSMatesStateProbe" $@ && \
		install -m 0755 "$$bin/libOSMatesCore.dylib" $(dir $@)
	codesign --force --sign - --entitlements $(PACKAGE)/Sources/OSMatesStateProbe/OSMatesStateProbe.entitlements $@

## The Metal probe, which the benchmark runs in a macOS guest and on the Mac (ADR-0171); the linker signs it ad hoc.
METAL_PROBE_BUILD := swift build -c release --package-path scripts/test/metal-probe --scratch-path .build/metal-probe/build
$(METAL_PROBE): FORCE
	$(METAL_PROBE_BUILD)
	install -m 0755 "$$($(METAL_PROBE_BUILD) --show-bin-path)/osmates-metal-probe" $@

## fio, which the Windows suite runs in its guest to measure the disk; GPLv2, for the tests only (ADR-0046).
$(FIO_MSI): scripts/test/fetch-test-tools.sh
	scripts/test/fetch-test-tools.sh $(TEST_TOOLS) fio

## fio and iperf3 for macOS, built from their checked sources, which the benchmark runs in a macOS guest and as the
## Mac's iperf3 server; for the tests only (ADR-0171).
$(BENCH_TOOLS)/macos/iperf3: scripts/test/fetch-test-tools.sh
	scripts/test/fetch-test-tools.sh $(TEST_TOOLS) bench

## alsa-utils and its libraries for the Ubuntu engine guest's sound test, for the tests only (ADR-0099).
$(ALSA_DEBS)/fetched: scripts/test/fetch-test-tools.sh
	scripts/test/fetch-test-tools.sh $(TEST_TOOLS) alsa

## Microsoft's WebView2 SDK for the Windows suite's graphics step, for the tests only (ADR-0114).
$(WEBVIEW2_SDK)/fetched: scripts/test/fetch-test-tools.sh
	scripts/test/fetch-test-tools.sh $(TEST_TOOLS) webview2

## Another trixie build of EDK2, which the Windows suite's firmware-update step updates a machine from (ADR-0172).
$(EDK2_OTHER)/fetched: scripts/test/fetch-test-tools.sh
	scripts/test/fetch-test-tools.sh $(TEST_TOOLS) edk2

## The cumulative update the Windows suite's servicing-stop installs, 4.5 GB, fetched only for the runs that take the
## step: from the ISO, or with OSMATES_WINDOWS_STEPS, which can name it in a range (ADR-0060).
$(WINDOWS_UPDATE)/build.txt: scripts/test/fetch-test-tools.sh
	scripts/test/fetch-test-tools.sh $(TEST_TOOLS) windows-update

WINDOWS_RUN := $(strip $(OSMATES_WINDOWS_ISO)$(OSMATES_WINDOWS_BASE)$(OSMATES_WINDOWS_MACHINE))
ISO_RUN := $(if $(strip $(OSMATES_WINDOWS_BASE)$(OSMATES_WINDOWS_MACHINE)),,$(strip $(OSMATES_WINDOWS_ISO)))
ifneq ($(ISO_RUN)$(if $(WINDOWS_RUN),$(strip $(OSMATES_WINDOWS_STEPS))),)
WINDOWS_TOOLS := $(WINDOWS_UPDATE)/build.txt
endif

# One run per user registers osmatesd, build included (ADR-0055); -k keeps the file, so waiting runs start in turn.
# What a run reads from .cache is made first, outside the lock: a caller's `make -o` never reaches a sub-make.
INTEGRATION_LOCK = $(shell getconf DARWIN_USER_TEMP_DIR)com.osmates.OSMates.integration.lock

integration: ## Run the integration suites.
windows-base: ## Install or find the Windows test base.
macos-base: ## Install or find the macOS test base.
uitest: ## Run the app’s UI tests.
contract: ## Run the MCP client contract tests.
soak: ## Run the Windows release soak.
soak-week: ## Run one Windows clone for SOAK_HOURS and judge its worker's memory.
benchmark: ## Measure one guest on clones of BENCH_MACHINE.
mcp-conformance: ## Check osmates mcp with the MCP SDK's client.

integration windows-base macos-base uitest contract soak soak-week benchmark mcp-conformance:
	@lockf -ks -t 0 "$(INTEGRATION_LOCK)" true || echo "Waiting for the integration run of $$(cat "$(INTEGRATION_LOCK)")."
	@OSMATES_INTEGRATION_LOCK="$(INTEGRATION_LOCK)" lockf -k "$(INTEGRATION_LOCK)" sh -c \
		'echo "$(CURDIR) pid $$$$ since $$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$$OSMATES_INTEGRATION_LOCK" && exec "$$0" "$$@"' \
		$(MAKE) --no-print-directory $@-locked

integration: $(TEST_GUEST)/Image $(ARCH_PROBES)/arch-probe-arm64x.exe $(GRAPHICS_PROBES)/graphics-probe.exe $(FIO_MSI) \
	$(ALSA_DEBS)/fetched $(WEBVIEW2_SDK)/fetched $(EDK2_OTHER)/fetched $(WINDOWS_TOOLS)
windows-base macos-base uitest contract: $(TEST_GUEST)/Image
# swift test links libtpms and virglrenderer, which a build makes first unless SOAK_APP skips it.
windows-base soak soak-week: $(LIBTPMS) $(VIRGL)
soak: $(TEST_GUEST)/Image $(WINDOWS_UPDATE)/build.txt
soak-week: $(TEST_GUEST)/Image
benchmark: $(BENCH_TOOLS)/macos/iperf3 $(FIO_MSI) $(METAL_PROBE)

## Registers the LaunchAgent for the run and unregisters it afterwards.
integration-locked: build agent-variant $(STATE_PROBE)
	INTEGRATION="$(INTEGRATION)" ATTACHMENTS="$(ATTACHMENTS)" ATTACHMENTS_PATH="$(abspath $(ATTACHMENTS))" \
		INTEGRATION_FILTER='$(INTEGRATION_FILTER)' OSMATES_APP="$(abspath $(APP))" OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		OSMATES_AGENT_VARIANT="$(abspath $(AGENT_VARIANT))" OSMATES_STATE_PROBE="$(abspath $(STATE_PROBE))" \
		OSMATES_ARCH_PROBES="$(abspath $(ARCH_PROBES))" OSMATES_FIO_MSI="$(abspath $(FIO_MSI))" \
		OSMATES_ALSA_DEBS="$(abspath $(ALSA_DEBS))" OSMATES_GRAPHICS_PROBES="$(abspath $(GRAPHICS_PROBES))" \
		OSMATES_WEBVIEW2_SDK="$(abspath $(WEBVIEW2_SDK))/sdk" OSMATES_EDK2_OTHER="$(abspath $(EDK2_OTHER))" \
		$(if $(WINDOWS_TOOLS),OSMATES_WINDOWS_UPDATE="$(abspath $(WINDOWS_UPDATE))") \
		$(if $(wildcard $(UPDATE_VARIANT_APP)),OSMATES_UPDATE_VARIANT="$(abspath $(UPDATE_VARIANT_APP))") \
		scripts/test/integration.sh

# Checked as make reads the file, before any prerequisite builds.
ifneq ($(filter windows-base soak soak-week,$(MAKECMDGOALS)),)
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
		swift test --package-path $(INTEGRATION) --filter 'IntegrationTests/Windows/makesABase' \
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
		swift test --package-path $(INTEGRATION) --filter 'IntegrationTests/MacOS/makesABase' \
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
	LIBRARY="$(LIBRARY)" RUNNER="$(RUNNER)" APP="$(APP)" PROJECT="$(PROJECT)" SCHEME="$(SCHEME)" \
		CONFIGURATION="$(CONFIGURATION)" DERIVED_DATA="$(DERIVED_DATA)" TEST_GUEST="$(abspath $(TEST_GUEST))" \
		OSMATES_WINDOWS_ISO="$(OSMATES_WINDOWS_ISO)" OSMATES_MACOS_IPSW="$(OSMATES_MACOS_IPSW)" \
		OSMATES_UITEST_AGENT_MACHINE="$(OSMATES_UITEST_AGENT_MACHINE)" \
		OSMATES_UITEST_MACOS_MACHINE="$(OSMATES_UITEST_MACOS_MACHINE)" \
		OSMATES_UITEST_WINDOWS_MACHINE="$(OSMATES_UITEST_WINDOWS_MACHINE)" UITEST_FILTER="$(UITEST_FILTER)" \
		scripts/test/uitest.sh $(XCODEBUILD_FLAGS)

## The release soak of Windows on the engine, one night, on a clone of the base make windows-base names: this tree's
## Release build, or SOAK_APP; OSMATES_SOAK_ONLY picks phases, and a run cut short goes on at the next make soak of the
## same commit in the same boot of the Mac. Its report and record are in .build/soak/<run> (ADR-0118). The official app
## imports OSMATES_SOAK_OFFLINE_FILE, an activation file made for this Mac, before the clone's first start, and is built
## as make edition builds it (ADR-0212).
soak-locked:
	$(if $(SOAK_APP),,$(MAKE) --no-print-directory \
		$(if $(and $(PRIVATE_EDITION),$(OSMATES_SOAK_OFFLINE_FILE)),edition,build) CONFIGURATION=Release)
	mkdir -p .build/soak $(ATTACHMENTS)
	OSMATES_SOAK=1 OSMATES_SOAK_FOLDER="$(abspath .build/soak)" OSMATES_SOAK_BUILD=$(if $(SOAK_APP),installed,release) \
		OSMATES_SOAK_ONLY="$(OSMATES_SOAK_ONLY)" OSMATES_SOAK_OFFLINE_FILE="$(OSMATES_SOAK_OFFLINE_FILE)" \
		OSMATES_APP="$(abspath $(SOAK_RUN_APP))" \
		OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" OSMATES_WINDOWS_ISO="$(OSMATES_WINDOWS_ISO)" \
		OSMATES_WINDOWS_BASE=auto OSMATES_WINDOWS_UPDATE="$(abspath $(WINDOWS_UPDATE))" \
		swift test --package-path $(INTEGRATION) --filter 'IntegrationTests/ReleaseSoak' \
		--attachments-path "$(abspath $(ATTACHMENTS))"

## The week's soak of one Windows clone on the engine, SOAK_HOURS long: this tree's Release build, or SOAK_APP, on a
## clone of the base make windows-base names, its worker's memory read every 5 minutes. It holds the integration lock for
## the whole run, as no other run may register its own osmatesd meanwhile; a run cut short, also by a restart of the
## Mac, goes on at the next make soak-week of the same request. Its report, JUnit and memory series are in
## .build/soak-week/<run> (ADR-0211).
soak-week-locked:
	$(if $(SOAK_APP),,$(MAKE) --no-print-directory build CONFIGURATION=Release)
	mkdir -p .build/soak-week $(ATTACHMENTS)
	OSMATES_SOAK_WEEK=1 OSMATES_SOAK_WEEK_HOURS="$(SOAK_HOURS)" OSMATES_SOAK_FOLDER="$(abspath .build/soak-week)" \
		OSMATES_SOAK_BUILD=$(if $(SOAK_APP),installed,release) OSMATES_APP="$(abspath $(SOAK_RUN_APP))" \
		OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" OSMATES_WINDOWS_ISO="$(OSMATES_WINDOWS_ISO)" \
		OSMATES_WINDOWS_BASE=auto \
		swift test --package-path $(INTEGRATION) --filter 'IntegrationTests/WeekSoak' \
		--attachments-path "$(abspath $(ATTACHMENTS))"

contract-locked: build
	OSMATES_CONTRACT_CLIENTS="$(CLIENTS)" OSMATES_APP="$(abspath $(APP))" \
		OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		swift test --package-path $(INTEGRATION) --filter "IntegrationTests/ClientContract"

ifneq ($(filter benchmark,$(MAKECMDGOALS)),)
ifeq ($(strip $(BENCH_MACHINE)),)
$(error Set BENCH_MACHINE to a stopped machine, such as a clone of the macOS base)
endif
endif

## One guest at a time on clones of BENCH_MACHINE, with this tree's Release build and its osmatesd registered for the run;
## the samples, the commands, the Mac and the build, and the summary the site reads go into .build/benchmark/<run>
## (ADR-0171).
benchmark-locked:
	$(MAKE) --no-print-directory build CONFIGURATION=Release
	scripts/test/with-daemon.sh "$(abspath $(BENCH_APP))" python3 -I scripts/test/benchmark.py run \
		--app "$(abspath $(BENCH_APP))" --machine "$(BENCH_MACHINE)" --guest-tools "$(abspath $(BENCH_TOOLS))" \
		--fio-msi "$(abspath $(FIO_MSI))" --metal-probe "$(abspath $(METAL_PROBE))" \
		--invocation 'make benchmark BENCH_MACHINE=$(BENCH_MACHINE)$(if $(BENCH_OPTIONS), BENCH_OPTIONS="$(BENCH_OPTIONS)")' \
		$(BENCH_OPTIONS)

## The MCP TypeScript SDK's client, at the versions scripts/test/mcp-conformance pins, against this build's
## `osmates mcp serve` in both protocol eras, and with CONFORMANCE_MACHINE on a running clone of it (ADR-0171).
mcp-conformance-locked: build
	scripts/test/with-daemon.sh "$(abspath $(APP))" scripts/test/mcp-conformance.sh "$(abspath $(APP))" \
		$(CONFORMANCE_MACHINE)

## Checks what a release needs without a build, then pushes a signed tag of main's commit, which starts the release
## job on GitHub Actions (ADR-0230).
tag: ## Check a release and push its tag.
	@test -n "$(TAG)" || { echo "Set TAG to the release's, such as make tag TAG=v0.3.0-beta.1." >&2; exit 64; }
	scripts/release/release.sh tag $(TAG)

## The release job's build and appcast on this Mac, with the credentials of its login keychain, in
## .build/release/publish; publishes nothing (ADR-0083).
release: $(LIBTPMS) $(VIRGL) $(DXMT) ## Build a signed, notarized release and its appcast on this Mac.
	@test -n "$(TAG)" || { echo "Set TAG to the release's, such as make release TAG=v0.3.0-beta.1." >&2; exit 64; }
	scripts/release/release.sh build $(TAG)
	scripts/release/release.sh feed $(TAG)

## APP in the release's disk image at OUT, laid out as the release lays it out, neither signed nor notarized: the
## window, its background and the volume's icon can be checked without a release (ADR-0213).
dmg: ## Lay out a disk image of APP at OUT.
	scripts/release/dmg.sh make "$(APP)" "$(OUT)"

## A disk image's SPDX document and the source archives beside it, as the release writes them, named in TAG's release
## (ADR-0087).
sbom: $(LIBTPMS) $(VIRGL) $(DXMT) ## Write a disk image’s SPDX document and sources.
	@test -n "$(DMG)" -a -n "$(TAG)" || { echo "Set DMG to a disk image with OSMates.app and TAG to its release's," \
		"such as make sbom DMG=OSMates-0.3.0.dmg TAG=v0.3.0-beta.1." >&2; exit 64; }
	OSMATES_DOWNLOADS="https://github.com/osmates/osmates/releases/download/$(TAG)/" \
		scripts/build/sbom.sh write "$(DMG)" "$(SBOM_OUTPUT)"

## The Homebrew cask through brew style, brew audit and livecheck against a fixture appcast; needs Homebrew (ADR-0127).
cask-check: ## Check the Homebrew cask.
	scripts/release/cask.sh check

# A checkout gives the inputs new mtimes, so the guest is rebuilt only when their hash differs from the one it recorded.
TEST_GUEST_HASH := $(shell scripts/test/make-test-guest.sh --inputs-hash)
$(TEST_GUEST)/Image: $(if $(filter $(TEST_GUEST_HASH),$(shell cat $(TEST_GUEST)/inputs.sha256 2> /dev/null)),,FORCE)
	scripts/test/make-test-guest.sh

FORCE:

format: ## Format Swift and Rust sources.
	xcrun swift-format format --in-place --recursive --parallel $(SWIFT_SOURCES)
	cd $(AGENT) && cargo fmt
	cd $(AGENT) && rustfmt --edition 2024 fuzz/fuzz_targets/*.rs

shell-check: ## Check shell syntax with each script's declared shell.
	sh scripts/check/shell-syntax.sh

## The Windows agent's build script compiles its version resource with llvm-mingw's windres (ADR-0089), and the Linux
## agent's carries the PipeWire helper (ADR-0246). The interface check holds docs/development/conventions.md's interface
## conventions and the String Catalogs' keys.
lint: shell-check ## Check source formatting and conventions.
	@missing=0; for file in docs/adr/[0-9]*.md; do \
		if ! grep -Fq "$${file##*/}" docs/adr/README.md; then \
			printf 'ADR missing from docs/adr/README.md: %s\n' "$$file" >&2; missing=1; \
		fi; \
	 done; exit $$missing
	xcrun swift-format lint --strict --recursive --parallel $(SWIFT_SOURCES)
	scripts/check/check-interface.sh
	scripts/check/check-schemas.sh
	scripts/check/check-links.sh
	scripts/build/fetch-llvm-mingw.sh .build/llvm-mingw
	scripts/build/build-pipewire-helper.sh .build/pipewire-helper
	cd $(AGENT) && cargo fmt --check
	cd $(AGENT) && rustfmt --edition 2024 --check fuzz/fuzz_targets/*.rs
	cd $(AGENT) && cargo metadata --locked --format-version 1 --manifest-path fuzz/Cargo.toml > /dev/null
	cd $(AGENT) && cargo clippy --locked --all-targets -- -D warnings
	cd $(AGENT) && cargo clippy --locked --all-targets --features build-variant -- -D warnings
	cd $(AGENT) && cargo clippy --locked --release --target aarch64-unknown-linux-musl -- -D warnings
	cd $(AGENT) && cargo clippy --locked --release --all-targets --target aarch64-pc-windows-gnullvm -- -D warnings

check: ## Run lint and every test goal but the timing tests and the fuzz corpus.
	@$(MAKE) --no-print-directory -k lint $(filter-out test-timing test-fuzz-corpus,$(TEST_GOALS))

clean: ## Remove build outputs.
	rm -rf .build $(PACKAGE)/.build $(INTEGRATION)/.build $(LIBTPMS) $(VIRGL) $(ANGLE) $(VULKAN) $(DXMT) $(AGENT)/target

help: ## List all named targets.
	@awk 'BEGIN {FS = ":.*## "} /^[a-zA-Z0-9_-]+:.*## / {printf "  %-22s %s\n", $$1, $$2}' $(MAKEFILE_LIST)
