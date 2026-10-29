import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0106: the first run registers osmatesd by itself and records the build; after it, Register is the person's.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct ServiceRegistrationTests {
    final class App {
        var openedLoginItems = 0
        var reloads = 0
    }

    let app = App()

    func registration(
        _ control: FakeLaunchAgentControl, readOnly: Bool = false, build: String? = "build-1",
        within: Duration = .seconds(5)
    ) -> ServiceRegistration {
        ServiceRegistration(
            control: control, isOnReadOnlyVolume: readOnly, build: build,
            openLoginItems: { [app] in app.openedLoginItems += 1 }, whenRegistered: { [app] in app.reloads += 1 },
            registerRetry: (.milliseconds(10), within))
    }

    @Test func registersOnTheFirstRunAndRecordsTheBuild() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        let registration = registration(control)

        #expect(await registration.registerOnFirstRun())

        #expect(control.calls == ["register"])
        #expect(control.registeredBuild == "build-1")
        #expect(registration.isEnabled && registration.problem == nil)
        #expect(app.reloads == 1, "the library loads from the osmatesd it started")
        #expect(await !registration.registerOnFirstRun(), "once registered, never again by itself")
        #expect(control.calls == ["register"])
    }

    @Test func leavesAnUnregisterAlone() async {
        let control = FakeLaunchAgentControl(status: .notRegistered, registeredBuild: "build-0")
        let registration = registration(control)

        #expect(await !registration.registerOnFirstRun())

        #expect(control.calls.isEmpty)
        #expect(registration.status == .notRegistered && registration.problem == nil)
    }

    // Registered by hand or waiting in Login Items, before any build of the app recorded it.
    @Test(arguments: [LaunchAgentStatus.enabled, .requiresApproval])
    func leavesAnAgentMacOSKnowsAlone(_ status: LaunchAgentStatus) async {
        let control = FakeLaunchAgentControl(status: status)
        let registration = registration(control)

        #expect(await !registration.registerOnFirstRun())

        #expect(control.calls.isEmpty && control.registeredBuild == nil)
    }

    @Test func registersNothingFromAReadOnlyVolume() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        let registration = registration(control, readOnly: true)

        #expect(await !registration.registerOnFirstRun())

        #expect(control.calls.isEmpty && control.registeredBuild == nil)
        #expect(registration.problem == .readOnlyVolume && !registration.offersTryAgain)
    }

    @Test func registersNothingWithoutItsOwnBuild() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)

        #expect(await !registration(control, build: nil).registerOnFirstRun())

        #expect(control.calls.isEmpty)
    }

    @Test func aFirstRunThatWaitsForApprovalSaysSoAndRecordsTheBuild() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        control.requireApproval()
        let registration = registration(control)

        #expect(await registration.registerOnFirstRun())

        #expect(control.registeredBuild == "build-1")
        #expect(registration.problem == .waitingForApproval && !registration.offersTryAgain)
        #expect(registration.problem?.explanation.actions == [.openLoginItems])
        #expect(app.reloads == 0, "osmatesd does not run")
        registration.perform(.openLoginItems)
        #expect(app.openedLoginItems == 1)
        registration.perform(.listImages)
        #expect(app.openedLoginItems == 1, "only Login Items is the registration's")

        // The person turns OSMates on in Login Items and comes back.
        control.set(.enabled)
        registration.refresh()
        #expect(registration.isEnabled && registration.problem == nil)
    }

    // Register right after Unregister, while launchd still removes the job (ADR-0093 point 9).
    @Test func retriesWhileLaunchdRemovesTheEarlierJob() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        control.answerAlreadyRegistered(times: 1)
        let registration = registration(control)

        await registration.register()

        #expect(control.calls == ["register refused", "register"])
        #expect(registration.isEnabled && registration.problem == nil)
        #expect(control.registeredBuild == "build-1" && app.reloads == 1)
    }

    @Test func aRegistrationStillRefusedSaysSo() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        control.answerAlreadyRegistered(times: .max)
        let registration = registration(control, within: .milliseconds(50))

        await registration.register()

        #expect(registration.problem == .failed("macOS still had osmatesd's earlier registration."))
        #expect(registration.offersTryAgain && !registration.isRegistering)
        #expect(control.registeredBuild == nil && app.reloads == 0)
    }

    @Test func aBundleWithoutTheServiceSaysToDownloadAgain() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        control.answer(.missingFromApp)
        let registration = registration(control)

        await registration.register()

        #expect(registration.problem == .missingFromApp && !registration.offersTryAgain)
        #expect(registration.problem?.explanation.suggestion == "Download OSMates again.")
        #expect(control.registeredBuild == nil)
    }

    @Test func aFailureKeepsMacOSWordsUntilARegistrationWorks() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        control.answer(.failed("The operation couldn't be completed."))
        let registration = registration(control)

        await registration.register()
        #expect(registration.problem == .failed("The operation couldn't be completed."))
        #expect(registration.offersTryAgain)

        await registration.register()
        #expect(registration.problem == nil && registration.isEnabled && !registration.offersTryAgain)
        #expect(app.reloads == 1)
    }

    // Register in Settings and the library, after the person's Unregister.
    @Test func registerFromSettingsRecordsTheBuild() async {
        let control = FakeLaunchAgentControl(status: .enabled, registeredBuild: "build-0")
        let registration = registration(control)

        await registration.unregister()
        #expect(registration.status == .notRegistered && registration.problem == nil)
        await registration.register()

        #expect(control.calls == ["unregister", "register"])
        #expect(control.registeredBuild == "build-1" && registration.isEnabled)
    }
}
