#!/bin/sh
# Builds and runs the UI tests with the daemon registered for the run (ADR-0047).
# Xcode build flags arrive as arguments; the test filter applies only to the test run.
set -e

tests=
for test in $UITEST_FILTER; do
    tests="$tests -only-testing:$test"
done

if automationmodetool | grep -q "requires user authentication"; then \
	echo "Automation Mode asks for authentication, which hangs the test runner. Once, as an administrator:"; \
	echo "  sudo automationmodetool enable-automationmode-without-authentication"; \
	echo "and allow Xcode Helper under System Settings > Privacy & Security > Device Control and Data Access."; \
	exit 1; fi
names=$(for config in "${LIBRARY}"/*.osmate/config.json; do \
	[ -f "$config" ] && [ "$(plutil -extract startsAtLogin raw -o - "$config" 2>/dev/null)" = true ] && \
	plutil -extract name raw -o - "$config"; done | paste -sd , - | sed 's/,/, /g'); \
	if [ -n "$names" ]; then \
	echo "$names start at login, and registering osmatesd here can start them. Turn Start at Login off for this run."; \
	exit 1; fi
xcodebuild -project ${PROJECT} -scheme ${SCHEME} -testPlan UITests -configuration ${CONFIGURATION} \
	-derivedDataPath ${DERIVED_DATA} -destination "platform=macOS,arch=arm64" -onlyUsePackageVersionsFromResolvedFile \
	"$@" -quiet build-for-testing
entitlements=$(codesign -d --entitlements - --xml "${RUNNER}" 2>/dev/null) || { \
	echo "No signed UI test runner at ${RUNNER}."; exit 1; }; \
	if printf '%s' "$entitlements" | plutil -convert xml1 -o - - | \
	grep -A1 '<key>com.apple.security.app-sandbox</key>' | grep -q '<true/>'; then \
	echo "The UI test runner is signed with App Sandbox, so every command it starts would run in its sandbox."; \
	echo "OSMatesUITests/OSMatesUITests.entitlements turns it off; check that Xcode still applies it."; \
	exit 1; fi
"${APP}/Contents/MacOS/OSMates" --register-daemon
launchctl kickstart -k gui/$(id -u)/com.osmates.OSMates.Daemon
set +e
TEST_RUNNER_OSMATES_WINDOWS_ISO="${OSMATES_WINDOWS_ISO}" TEST_RUNNER_OSMATES_MACOS_IPSW="${OSMATES_MACOS_IPSW}" \
	TEST_RUNNER_OSMATES_TEST_GUEST="$TEST_GUEST" \
	TEST_RUNNER_OSMATES_UITEST_AGENT_MACHINE="${OSMATES_UITEST_AGENT_MACHINE}" \
	TEST_RUNNER_OSMATES_UITEST_MACOS_MACHINE="${OSMATES_UITEST_MACOS_MACHINE}" \
	TEST_RUNNER_OSMATES_UITEST_WINDOWS_MACHINE="${OSMATES_UITEST_WINDOWS_MACHINE}" \
	xcodebuild -project ${PROJECT} -scheme ${SCHEME} -testPlan UITests -configuration ${CONFIGURATION} \
	-derivedDataPath ${DERIVED_DATA} -destination "platform=macOS,arch=arm64" -onlyUsePackageVersionsFromResolvedFile \
	"$@" ${tests} test-without-building; \
	status=$?; "${APP}/Contents/MacOS/OSMates" --unregister-daemon; exit $status
