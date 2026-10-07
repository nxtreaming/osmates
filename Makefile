# Entry point for building, testing and formatting OSMates. See README.md.

PROJECT       := OSMates.xcodeproj
SCHEME        := OSMates
CONFIGURATION ?= Debug
DERIVED_DATA  := .build/xcode
APP           := $(DERIVED_DATA)/Build/Products/$(CONFIGURATION)/OSMates.app
PACKAGE       := Packages/OSMatesKit
TEST_GUEST    := .cache/guest-images/test-guest
SWIFT_SOURCES := OSMates OSMatesWorker OSMatesDaemon OSMatesCLI $(PACKAGE)/Package.swift $(PACKAGE)/Sources $(PACKAGE)/Tests
# Extra xcodebuild arguments. CI, which has no signing identity, passes CODE_SIGNING_ALLOWED=NO instead.
XCODEBUILD_FLAGS ?= -allowProvisioningUpdates

.PHONY: all build test integration format lint check clean

all: build

## Build and sign OSMates.app with the development team in Configs/Shared.xcconfig.
build:
	xcodebuild -project $(PROJECT) -scheme $(SCHEME) -configuration $(CONFIGURATION) \
		-derivedDataPath $(DERIVED_DATA) -destination "platform=macOS,arch=arm64" \
		$(XCODEBUILD_FLAGS) -quiet build

## Unit tests of the shared modules.
test:
	swift test --package-path $(PACKAGE) --skip OSMatesIntegrationTests

## End-to-end tests with real virtual machines; registers and unregisters the LaunchAgent.
integration: build $(TEST_GUEST)/Image
	OSMATES_APP="$(abspath $(APP))" OSMATES_TEST_GUEST="$(abspath $(TEST_GUEST))" \
		swift test --package-path $(PACKAGE) --filter OSMatesIntegrationTests

$(TEST_GUEST)/Image: scripts/make-test-guest.sh scripts/test-guest/init
	scripts/make-test-guest.sh

format:
	xcrun swift-format format --in-place --recursive --parallel $(SWIFT_SOURCES)

lint:
	xcrun swift-format lint --strict --recursive --parallel $(SWIFT_SOURCES)

check: lint test

clean:
	rm -rf .build $(PACKAGE)/.build
