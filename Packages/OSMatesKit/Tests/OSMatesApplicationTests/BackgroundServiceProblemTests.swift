import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0106: the background service's problems, worded once for the welcome, the library, Settings and
// `--register-daemon`, and the build every registration of the app records.
@Suite struct BackgroundServiceProblemTests {
    @Test func eachProblemSaysWhatToDo() {
        let readOnly = BackgroundServiceProblem.readOnlyVolume.explanation
        #expect(
            readOnly.problem.description
                == "OSMates is open from a disk image or a temporary copy, so it can't run its background service.")
        #expect(readOnly.suggestion == "Move OSMates to the Applications folder and open it from there.")
        #expect(readOnly.actions.isEmpty && readOnly.kind == .failed)

        let approval = BackgroundServiceProblem.waitingForApproval.explanation
        #expect(approval.problem.description == "macOS doesn't let OSMates' background service run.")
        #expect(approval.suggestion == "Turn on OSMates in System Settings > General > Login Items & Extensions.")
        #expect(approval.actions == [.openLoginItems] && approval.kind == .failed)

        let missing = BackgroundServiceProblem.missingFromApp.explanation
        #expect(missing.problem.description == "This copy of OSMates lacks its background service.")
        #expect(missing.suggestion == "Download OSMates again." && missing.actions.isEmpty)

        let failed = BackgroundServiceProblem.failed("The operation couldn't be completed.").explanation
        #expect(
            failed.problem.description
                == "macOS didn't register OSMates' background service: The operation couldn't be completed.")
        #expect(failed.suggestion == nil && failed.actions.isEmpty)
    }

    @Test func aReadOnlyVolumeWinsOverEveryStatus() {
        for status in [LaunchAgentStatus.notRegistered, .enabled, .requiresApproval] {
            for failure in [nil, LaunchAgentError.requiresApproval, .missingFromApp, .failed("x")] {
                #expect(
                    BackgroundServiceProblem(status: status, isOnReadOnlyVolume: true, failure: failure)
                        == .readOnlyVolume)
            }
        }
    }

    @Test func readsTheStatusAndTheLastFailure() {
        func problem(_ status: LaunchAgentStatus, _ failure: LaunchAgentError? = nil) -> BackgroundServiceProblem? {
            BackgroundServiceProblem(status: status, isOnReadOnlyVolume: false, failure: failure)
        }
        #expect(problem(.notRegistered) == nil, "Register is the person's choice")
        #expect(problem(.enabled) == nil)
        #expect(problem(.enabled, .failed("x")) == nil, "a later enable clears it")
        #expect(problem(.requiresApproval) == .waitingForApproval)
        #expect(problem(.notRegistered, .requiresApproval) == .waitingForApproval)
        #expect(problem(.requiresApproval, .failed("x")) == .waitingForApproval)
        #expect(problem(.notRegistered, .missingFromApp) == .missingFromApp)
        #expect(problem(.notRegistered, .failed("x")) == .failed("x"))
        #expect(
            problem(.notRegistered, .alreadyRegistered) == .failed("macOS still had osmatesd's earlier registration."),
            "still refused once the retries end")
        #expect(problem(.enabled, .alreadyRegistered) == nil)
    }

    // `--register-daemon` prints the words the app shows.
    @Test func theErrorsSayWhatTheExplanationsSay() {
        #expect(
            LaunchAgentError.requiresApproval.description
                == BackgroundServiceProblem.waitingForApproval.explanation.description)
        #expect(
            LaunchAgentError.missingFromApp.description
                == BackgroundServiceProblem.missingFromApp.explanation.description)
        #expect(
            LaunchAgentError.readOnlyVolume.description
                == BackgroundServiceProblem.readOnlyVolume.explanation.description)
        #expect(LaunchAgentError.readOnlyVolume.description.contains("Move OSMates to the Applications folder"))
        #expect(LaunchAgentError.failed("x").description == "x")
    }

    @Test func aRegistrationRecordsItsBuildAlsoWhenItWaitsForApproval() throws {
        let enabled = FakeLaunchAgentControl(status: .notRegistered)
        try enabled.register(recording: "build-1")
        #expect(enabled.registeredBuild == "build-1")

        let waiting = FakeLaunchAgentControl(status: .notRegistered)
        waiting.requireApproval()
        #expect(throws: LaunchAgentError.requiresApproval) { try waiting.register(recording: "build-1") }
        #expect(waiting.registeredBuild == "build-1", "macOS holds this build's registration in Login Items")

        let refused = FakeLaunchAgentControl(status: .notRegistered)
        refused.answerAlreadyRegistered(times: 1)
        #expect(throws: LaunchAgentError.alreadyRegistered) { try refused.register(recording: "build-1") }
        #expect(refused.registeredBuild == nil)

        let failed = FakeLaunchAgentControl(status: .notRegistered)
        failed.answer(.failed("x"))
        #expect(throws: LaunchAgentError.failed("x")) { try failed.register(recording: "build-1") }
        #expect(failed.registeredBuild == nil)

        let unknown = FakeLaunchAgentControl(status: .notRegistered)
        try unknown.register(recording: nil)
        #expect(unknown.registeredBuild == nil && unknown.status == .enabled)
    }

    // ADR-0093 point 9: launchd still removes the job an unregister ended.
    @Test(.timeLimit(.minutes(1))) func aRegistrationRetriesWhileLaunchdRemovesTheEarlierJob() async throws {
        let refusedOnce = FakeLaunchAgentControl(status: .notRegistered)
        refusedOnce.answerAlreadyRegistered(times: 1)
        try await refusedOnce.register(recording: "build-1", retrying: (.milliseconds(10), .seconds(5)))
        #expect(refusedOnce.calls == ["register refused", "register"])
        #expect(refusedOnce.registeredBuild == "build-1" && refusedOnce.status == .enabled)

        let refused = FakeLaunchAgentControl(status: .notRegistered)
        refused.answerAlreadyRegistered(times: .max)
        await #expect(throws: LaunchAgentError.alreadyRegistered) {
            try await refused.register(recording: "build-1", retrying: (.milliseconds(10), .milliseconds(50)))
        }
        #expect(refused.registeredBuild == nil)
    }
}
