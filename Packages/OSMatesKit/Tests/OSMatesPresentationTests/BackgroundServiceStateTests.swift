import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0232: each problem of the background service with its own next step, the same for every surface.
@Suite struct BackgroundServiceStateTests {
    static let silent = Explanation(problem: "The connection to osmatesd was interrupted.")

    func state(
        _ status: LaunchAgentStatus, _ failure: LaunchAgentError? = nil, connection: Explanation? = nil
    ) -> BackgroundServiceState {
        BackgroundServiceState(status: status, failure: failure, connectionProblem: connection)
    }

    @Test func readsTheStatusTheLastFailureAndTheConnection() {
        #expect(state(.enabled) == .running)
        #expect(state(.enabled, .failed("x")) == .running, "a later enable clears it")
        #expect(state(.enabled, connection: Self.silent) == .notResponding(Self.silent))
        #expect(state(.notRegistered) == .off, "turned off, or never turned on")
        #expect(state(.notRegistered, connection: Self.silent) == .off, "off says so before osmatesd's silence")
        #expect(state(.requiresApproval) == .waitingForApproval)
        #expect(state(.notRegistered, .requiresApproval) == .waitingForApproval)
        #expect(state(.requiresApproval, .failed("x")) == .waitingForApproval)
        #expect(state(.notRegistered, .missingFromApp) == .missingFromApp)
        #expect(state(.requiresApproval, .missingFromApp) == .missingFromApp)
        #expect(state(.notRegistered, .failed("x")) == .didNotStart(.failed("x")))
        #expect(state(.notRegistered, .alreadyRegistered) == .didNotStart(.alreadyRegistered))
        #expect(state(.requiresApproval, .alreadyRegistered) == .waitingForApproval)
    }

    // The next step last, where a surface puts its prominent button.
    @Test func eachProblemHasItsNextStep() {
        #expect(BackgroundServiceState.running.actions.isEmpty)
        #expect(BackgroundServiceState.off.actions == [.turnOn])
        #expect(BackgroundServiceState.waitingForApproval.actions == [.openLoginItems])
        #expect(BackgroundServiceState.didNotStart(.failed("x")).actions == [.registerAgain])
        #expect(BackgroundServiceState.missingFromApp.actions == [.openDownloadPage])
        #expect(BackgroundServiceState.notResponding(Self.silent).actions == [.collectDiagnostics, .reconnect])
        #expect(BackgroundServiceAction.allCases.filter(\.registers) == [.turnOn, .registerAgain])
    }

    @MainActor
    @Test func theRegistrationGivesItsStateWithTheLibrarysConnection() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        let registration = ServiceRegistration(
            control: control, loginJob: FakeLaunchAgentControl(status: .notRegistered),
            remoteHelper: FakeLaunchAgentControl(status: .notRegistered), isOnReadOnlyVolume: false, build: "build-1",
            openLoginItems: {}, whenRegistered: {})
        #expect(registration.state(connectionProblem: nil) == .off)

        await registration.register()
        #expect(registration.state(connectionProblem: nil) == .running)
        let lost = ServiceError.serviceUnreachable("The connection to osmatesd was interrupted.")
        #expect(registration.state(connectionProblem: lost) == .notResponding(Explanation(lost)))
    }
}
