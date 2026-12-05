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
    let loginJob = FakeLaunchAgentControl(status: .notRegistered)
    let remoteHelper = FakeLaunchAgentControl(status: .notRegistered)

    func registration(
        _ control: FakeLaunchAgentControl, readOnly: Bool = false, build: String? = "build-1",
        within: Duration = .seconds(5)
    ) -> ServiceRegistration {
        ServiceRegistration(
            control: control, loginJob: loginJob, remoteHelper: remoteHelper, isOnReadOnlyVolume: readOnly,
            build: build, openLoginItems: { [app] in app.openedLoginItems += 1 },
            whenRegistered: { [app] in app.reloads += 1 }, registerRetry: (.milliseconds(10), within))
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
        #expect(registration.problem == .readOnlyVolume)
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
        #expect(registration.problem == .waitingForApproval)
        #expect(registration.problem?.explanation.actions == [.openLoginItems])
        #expect(registration.state(connectionProblem: nil) == .waitingForApproval)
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
        #expect(registration.state(connectionProblem: nil) == .didNotStart(.alreadyRegistered))
        #expect(!registration.isRegistering)
        #expect(control.registeredBuild == nil && app.reloads == 0)
    }

    @Test func aBundleWithoutTheServiceSaysToDownloadAgain() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        control.answer(.missingFromApp)
        let registration = registration(control)

        await registration.register()

        #expect(registration.problem == .missingFromApp)
        #expect(registration.state(connectionProblem: nil) == .missingFromApp)
        #expect(registration.problem?.explanation.suggestion == "Download OSMates again.")
        #expect(control.registeredBuild == nil)
    }

    @Test func aFailureKeepsMacOSWordsUntilARegistrationWorks() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        control.answer(.failed("The operation couldn't be completed."))
        let registration = registration(control)

        await registration.register()
        #expect(registration.problem == .failed("The operation couldn't be completed."))
        #expect(
            registration.state(connectionProblem: nil) == .didNotStart(.failed("The operation couldn't be completed.")))

        await registration.register()
        #expect(registration.problem == nil && registration.isEnabled)
        #expect(registration.state(connectionProblem: nil) == .running)
        #expect(app.reloads == 1)
    }

    // ADR-0123 point 7: the login job follows each registration of osmatesd's agent that was made or waits for approval,
    // records no build, and goes with Unregister; its failure leaves osmatesd's status alone.
    @Test func registersTheLoginJobWithOsmatesd() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        let order = Locked<[String]>([])
        loginJob.onRegister { order.withLock { $0 = control.calls } }
        let registration = registration(control)
        #expect(!registration.loginItemMissing)

        await registration.register()

        #expect(control.calls == ["register"] && loginJob.calls == ["register"])
        #expect(order.withLock { $0 } == ["register"], "after osmatesd's")
        #expect(loginJob.registeredBuild == nil && control.registeredBuild == "build-1")
        #expect(registration.loginStatus == .enabled && !registration.loginItemMissing)

        await registration.unregister()
        #expect(control.calls.last == "unregister" && loginJob.calls.last == "unregister")
        #expect(registration.status == .notRegistered && registration.loginStatus == .notRegistered)

        for failure: LaunchAgentError in [.readOnlyVolume, .missingFromApp, .failed("no")] {
            let before = loginJob.calls
            control.answer(failure)
            await registration.register()
            #expect(loginJob.calls == before, "no login job after \(failure)")
        }

        control.requireApproval()
        await registration.register()
        #expect(loginJob.calls.last == "register", "a registration waiting for approval takes it too")
        #expect(registration.problem == .waitingForApproval)

        let enabled = FakeLaunchAgentControl(status: .enabled, registeredBuild: "build-1")
        let other = ServiceRegistrationTests()
        other.loginJob.answer(.failed("launchd refused it"))
        let alone = other.registration(enabled)
        await alone.register()
        #expect(alone.loginFailure == .failed("launchd refused it"))
        #expect(alone.loginProblem?.description == "macOS didn't register OSMates' login item: launchd refused it")
        #expect(alone.isEnabled && alone.failure == nil && alone.problem == nil)
        #expect(alone.loginItemMissing, "osmatesd runs, and no login starts a machine")
        await alone.registerLoginJob()
        #expect(alone.loginFailure == nil && alone.loginProblem == nil && !alone.loginItemMissing)

        other.loginJob.set(.notRegistered)
        other.loginJob.answer(.missingFromApp)
        await alone.registerLoginJob()
        #expect(alone.loginProblem?.suggestion == "Download OSMates again.")
        other.loginJob.set(.enabled)
        alone.refresh()
        #expect(alone.loginFailure == nil && alone.loginProblem == nil, "enabled in Login Items meanwhile")
    }

    // ADR-0093 point 4: Remote's helper follows osmatesd's agent as the login job does, after it, records no build and
    // goes with Unregister; its failure fails nothing and shows nowhere until Remote serves something.
    @Test func registersRemotesHelperWithOsmatesd() async {
        let control = FakeLaunchAgentControl(status: .notRegistered)
        let order = Locked<[String]>([])
        remoteHelper.onRegister { [loginJob] in order.withLock { $0 = control.calls + loginJob.calls } }
        let registration = registration(control)

        await registration.register()
        #expect(remoteHelper.calls == ["register"])
        #expect(order.withLock { $0 } == ["register", "register"], "after osmatesd's and the login job")
        #expect(remoteHelper.registeredBuild == nil && control.registeredBuild == "build-1")

        await registration.unregister()
        #expect(remoteHelper.calls.last == "unregister" && remoteHelper.status == .notRegistered)

        control.answer(.failed("no"))
        await registration.register()
        #expect(remoteHelper.calls.last == "unregister", "no helper without osmatesd")

        control.requireApproval()
        await registration.register()
        #expect(remoteHelper.calls.last == "register", "a registration waiting for approval takes it too")

        let other = ServiceRegistrationTests()
        other.remoteHelper.answer(.failed("launchd refused it"))
        let alone = other.registration(FakeLaunchAgentControl(status: .notRegistered))
        await alone.register()
        #expect(alone.isEnabled && alone.failure == nil && alone.problem == nil)
        #expect(alone.loginFailure == nil && alone.loginStatus == .enabled)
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
