import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// ADR-0093 points 8, 9 and 16: the new app finishes an update by itself when nothing runs, asks once when something
// does, and registers the LaunchAgent again once the earlier osmatesd is drained.
@Suite(.timeLimit(.minutes(1))) struct UpdateTransitionTests {
    static let path = "/Applications/OSMates.app"
    static let a = FakeInstalledApp.a
    static let b = FakeInstalledApp.b

    let app = FakeInstalledApp(own: .build(FakeInstalledApp.b))
    let agent = FakeLaunchAgentControl(registeredBuild: FakeInstalledApp.a.signature)
    let loginJob = FakeLaunchAgentControl()
    let remoteHelper = FakeLaunchAgentControl()
    let lock = FakeBundleLock()
    let service: FakeUpdateService
    let idle = Locked(true)

    init() {
        service = FakeUpdateService(identity: Self.identity(Self.a, phase: .outdated))
    }

    static func identity(_ build: AppBuild, phase: UpdatePhase, at path: String = path) -> ServiceIdentity {
        ServiceIdentity(build: build, application: path, processIdentifier: 512, phase: phase)
    }

    static let machine = UpdatePlan.Item(
        id: "A1B2C3D4-0000-4000-8000-000000000001", name: "debian", kind: .machine, library: true,
        engineRevision: "e1", memory: 4 << 30, state: "running")

    func transition(identityWait: Duration = .seconds(5), registerWithin: Duration = .seconds(30)) -> UpdateTransition {
        UpdateTransition(
            service: service, app: app, agent: agent, loginJob: loginJob, remoteHelper: remoteHelper, lock: lock,
            lockFile: URL(filePath: "/Users/dat/Library/Application Support/OSMates/finish-update.lock"),
            processIdentifier: 300, isIdle: { [idle] in idle.withLock { $0 } },
            timing: UpdateTransition.Timing(
                poll: .milliseconds(10), registerRetry: (.milliseconds(10), registerWithin),
                identityWait: identityWait, bringBackWait: .seconds(5)))
    }

    // The earlier osmatesd drains to ready, and a registration starts the new one.
    func drainsAndRestarts() {
        let service = service
        service.onDrain { plan in
            var drained = plan
            drained.phase = .ready
            for index in drained.items.indices {
                drained.items[index].holds = false
                drained.items[index].step = .suspended
            }
            return drained
        }
        agent.onRegister { service.set(identity: Self.identity(Self.b, phase: .serving)) }
    }

    @Test func doesNothingWhenTheDaemonRunsThisBuild() async throws {
        service.set(identity: Self.identity(Self.b, phase: .serving))
        agent.recordRegistration(by: Self.b.signature)

        #expect(await transition().check() == .current)
        #expect(agent.calls.isEmpty && service.drains.isEmpty)
    }

    @Test func finishesSilentlyWhenNothingRuns() async throws {
        drainsAndRestarts()

        #expect(await transition().check() == .current)
        #expect(agent.calls == ["unregister", "register"])
        #expect(agent.registeredBuild == Self.b.signature)
        #expect(service.drains.map(\.application) == [Self.path])
    }

    @Test func asksOnceWhenSomethingRuns() async throws {
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))

        guard case .pending(let identity, let plan, let offers) = await transition().check() else {
            Issue.record("no question")
            return
        }
        #expect(identity.build == Self.a && plan.items == [Self.machine])
        #expect(offers.first?.defaultChoice == .suspend)
        #expect(service.drains.isEmpty && agent.calls.isEmpty)
    }

    @Test func finishDrainsUnregistersRegistersAndFollowsTheBringBack() async throws {
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
        drainsAndRestarts()
        service.set(bringBack: [BringBack(name: "debian", step: .started, detail: "Resumed from memory saved …")])
        let seen = Mutex<[UpdateSituation]>([])

        let result = try await transition().finish(choices: [Self.machine.id: .shutDown]) { situation in
            seen.withLock { $0.append(situation) }
        }

        #expect(result == .current)
        #expect(service.drains.first?.choices == [Self.machine.id: .shutDown])
        #expect(agent.calls == ["unregister", "register"])
        let calls = service.calls
        let drain = try #require(calls.firstIndex(of: "drain"))
        let bringBack = try #require(calls.firstIndex(of: "bringBackStatus"))
        #expect(drain < bringBack)
        #expect(seen.withLock { $0 }.contains { if case .finishing = $0 { true } else { false } })
    }

    // A second `--finish-update` after an earlier one was cut follows the machines this build's osmatesd brings back.
    @Test func followsTheBringBackOfACurrentDaemon() async throws {
        service.set(identity: Self.identity(Self.b, phase: .serving))
        agent.recordRegistration(by: Self.b.signature)
        service.set(bringBack: [BringBack(name: "debian", step: .starting)])
        let transition = transition()
        #expect(await transition.check() == .current)

        let following = Task { try await transition.followBringBack { _ in } }
        while !service.calls.contains("bringBackStatus") { try await Task.sleep(for: .milliseconds(5)) }
        service.set(bringBack: [BringBack(name: "debian", step: .started)])

        #expect(try await following.value == .current)
        #expect(service.drains.isEmpty && agent.calls.isEmpty)
    }

    // ADR-0093 point 16: the finish says which machines did not come back, so that `--finish-update` exits 1.
    @Test func endsWithTheMachinesThatDidNotComeBack() async throws {
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
        drainsAndRestarts()
        let failed = BringBack(name: "debian", step: .failed, detail: "Its disk is missing.")
        let deleted = BringBack(name: "alpine", step: .skipped, detail: "It was deleted.")
        service.set(bringBack: [failed, BringBack(name: "arch", step: .started), deleted])

        let result = try await transition().finish(choices: [:]) { _ in }

        #expect(result == .notBack([failed, deleted]))
        #expect(result.isFinished)
    }

    @Test func refusesAChoiceTheItemDoesNotOffer() async throws {
        var windows = Self.machine
        windows.engine = true
        windows.engineRevision = "e0"
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [windows]))
        drainsAndRestarts()

        await #expect(throws: UpdateTransitionError.self) {
            try await transition().finish(choices: [windows.id: .suspend]) { _ in }
        }
        await #expect(throws: UpdateTransitionError.self) {
            try await transition().finish(choices: [windows.id: .cancel]) { _ in }
        }
        #expect(service.drains.isEmpty)
    }

    // launchd starts the new osmatesd a moment after the registration, and a lookup fails until then.
    @Test func waitsForTheNewDaemonToAnswer() async throws {
        drainsAndRestarts()
        let service = service
        agent.onRegister {
            service.failIdentity(times: 3)
            service.set(identity: Self.identity(Self.b, phase: .serving))
        }

        #expect(try await transition().finish(choices: [:]) { _ in } == .current)
        #expect(agent.registeredBuild == Self.b.signature)
    }

    @Test func saysUnavailableWhenNoDaemonAnswers() async {
        service.failIdentity(times: 1)

        guard case .unavailable = await transition().check() else {
            Issue.record("a check without an answer reads otherwise")
            return
        }
        #expect(service.drains.isEmpty && agent.calls.isEmpty)
    }

    // Another client of this build made the drained osmatesd restart before the finish saw it ready, and launchd
    // started this build's: the finish follows its bring back and leaves the registration to an idle check.
    @Test func followsANewDaemonThatStartedBeforeTheDrainWasSeenReady() async throws {
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
        service.onDrain { plan in
            var draining = plan
            draining.phase = .draining
            return draining
        }
        service.set(bringBack: [BringBack(name: "debian", step: .started)])
        let transition = transition()

        let finishing = Task { try await transition.finish(choices: [:]) { _ in } }
        for _ in 0..<500 where service.drains.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        service.set(identity: Self.identity(Self.b, phase: .serving))

        #expect(try await finishing.value == .current)
        #expect(agent.calls.isEmpty)
        #expect(service.calls.last == "bringBackStatus")
    }

    @Test func theDefaultsGoWhereNothingIsChosen() async throws {
        service.set(plan: UpdatePlan(phase: .outdated, room: 100 << 30, items: [Self.machine]))
        drainsAndRestarts()

        _ = try await transition().finish(choices: [:]) { _ in }

        #expect(service.drains.first?.choices == [Self.machine.id: .suspend])
    }

    @Test func retriesAlreadyRegistered() async throws {
        drainsAndRestarts()
        agent.answerAlreadyRegistered(times: 3)

        #expect(try await transition().finish(choices: [:]) { _ in } == .current)
        #expect(agent.calls == ["unregister", "register refused", "register refused", "register refused", "register"])
    }

    @Test func failsWithAlreadyRegisteredAfterItsRetries() async throws {
        drainsAndRestarts()
        agent.answerAlreadyRegistered(times: 1000)

        await #expect(throws: LaunchAgentError.alreadyRegistered) {
            try await transition(registerWithin: .milliseconds(200)).finish(choices: [:]) { _ in }
        }
    }

    @Test func aReplacedAppOnlyOffersRelaunch() async throws {
        app.replace(with: AppBuild(version: "0.3.0", signature: "dddd4444"))

        #expect(await transition().check() == .replaced)
        #expect(try await transition().finish(choices: [:]) { _ in } == .replaced)
        #expect(service.calls.isEmpty && agent.calls.isEmpty)
    }

    @Test func aCopyOnAReadOnlyVolumeDoesNotFinish() async throws {
        app.isOnReadOnlyVolume = true

        guard case .readOnly = await transition().check() else {
            Issue.record("it would finish from a read-only volume")
            return
        }
        #expect(service.drains.isEmpty && agent.calls.isEmpty)
    }

    @Test func leavesTheDaemonOfAnotherCopyAlone() async throws {
        service.set(identity: Self.identity(Self.a, phase: .serving, at: "/Users/dat/Downloads/OSMates.app"))

        guard case .otherCopy(let identity) = await transition().check() else {
            Issue.record("it took on another copy's osmatesd")
            return
        }
        #expect(identity.application == "/Users/dat/Downloads/OSMates.app")
        await #expect(throws: UpdateTransitionError.self) { try await transition().finish(choices: [:]) { _ in } }
        #expect(service.drains.isEmpty && agent.calls.isEmpty)
    }

    @Test func waitsForApprovalAndLeavesTheMarkers() async throws {
        drainsAndRestarts()
        agent.requireApproval()

        #expect(try await transition().finish(choices: [:]) { _ in } == .needsApproval)
        #expect(agent.registeredBuild == Self.a.signature, "nothing registered yet")
        #expect(loginJob.calls == ["unregister", "register"], "the login job waits for approval with it")
    }

    @Test func reRegistersARegistrationOfAnotherBuildWhenIdle() async throws {
        service.set(identity: Self.identity(Self.b, phase: .serving))

        #expect(await transition().check() == .current)
        #expect(agent.calls == ["unregister", "register"])
        #expect(agent.registeredBuild == Self.b.signature)
    }

    // ADR-0123 point 7: the check registers a login job that is missing while osmatesd's agent is enabled, and nothing
    // else.
    @Test func registersAMissingLoginJob() async throws {
        service.set(identity: Self.identity(Self.b, phase: .serving))
        agent.recordRegistration(by: Self.b.signature)
        loginJob.set(.notRegistered)

        #expect(await transition().check() == .current)
        #expect(loginJob.calls == ["register"] && agent.calls.isEmpty)
        #expect(loginJob.registeredBuild == nil, "the login job records no build")

        loginJob.set(.notRegistered)
        agent.set(.requiresApproval)
        #expect(await transition().check() == .current)
        #expect(loginJob.calls == ["register"], "nothing while osmatesd's agent waits for the person")
    }

    // An update unregisters and registers both agents, osmatesd's first; the login job's failure fails nothing
    // (ADR-0123 point 7, rl-distribution Q4).
    @Test func anUpdateRegistersBothAgentsAgain() async throws {
        drainsAndRestarts()
        let (agent, order) = (agent, Locked<[String]>([]))
        loginJob.onRegister { order.withLock { $0 = agent.calls } }

        #expect(try await transition().finish(choices: [:]) { _ in } == .current)
        #expect(agent.calls == ["unregister", "register"] && loginJob.calls == ["unregister", "register"])
        #expect(order.withLock { $0 } == ["unregister", "register"], "the login job after osmatesd's")
        #expect(agent.registeredBuild == Self.b.signature)

        let again = UpdateTransitionTests()
        again.service.set(identity: Self.identity(Self.b, phase: .serving))
        again.loginJob.answer(.failed("launchd refused it"))
        #expect(await again.transition().check() == .current, "registered again when idle, its login job failing")
        #expect(again.agent.calls == ["unregister", "register"])
        #expect(again.loginJob.calls == ["unregister", "register"])
        #expect(again.agent.registeredBuild == Self.b.signature)

        let failing = UpdateTransitionTests()
        failing.drainsAndRestarts()
        failing.loginJob.answer(.failed("launchd refused it"))
        #expect(
            try await failing.transition().finish(choices: [:]) { _ in } == .current, "a finish, its login job failing")
        #expect(failing.loginJob.calls == ["unregister", "register"])
        #expect(failing.agent.registeredBuild == Self.b.signature)

        let waiting = UpdateTransitionTests()
        waiting.service.set(identity: Self.identity(Self.b, phase: .serving))
        waiting.agent.requireApproval()
        #expect(await waiting.transition().check() == .needsApproval)
        #expect(waiting.loginJob.calls == ["unregister", "register"], "the check's register-again waits with it")
    }

    // ADR-0093 point 4: Remote's helper follows osmatesd's agent after the login job, at a finish, at the check's
    // register-again and when it is missing; it records no build and its failure fails nothing.
    @Test func anUpdateRegistersRemotesHelperAfterTheLoginJob() async throws {
        drainsAndRestarts()
        let (agent, loginJob, order) = (agent, loginJob, Locked<[String]>([]))
        remoteHelper.onRegister { order.withLock { $0 = agent.calls + loginJob.calls } }

        #expect(try await transition().finish(choices: [:]) { _ in } == .current)
        #expect(remoteHelper.calls == ["unregister", "register"] && remoteHelper.registeredBuild == nil)
        #expect(order.withLock { $0 } == ["unregister", "register", "unregister", "register"], "after both")

        let again = UpdateTransitionTests()
        again.service.set(identity: Self.identity(Self.b, phase: .serving))
        again.remoteHelper.answer(.failed("launchd refused it"))
        #expect(await again.transition().check() == .current, "registered again when idle, the helper failing")
        #expect(again.remoteHelper.calls == ["unregister", "register"])
        #expect(again.agent.registeredBuild == Self.b.signature)

        let missing = UpdateTransitionTests()
        missing.service.set(identity: Self.identity(Self.b, phase: .serving))
        missing.agent.recordRegistration(by: Self.b.signature)
        missing.remoteHelper.set(.notRegistered)
        #expect(await missing.transition().check() == .current)
        #expect(missing.remoteHelper.calls == ["register"])
        #expect(missing.loginJob.calls.isEmpty && missing.agent.calls.isEmpty)

        let waiting = UpdateTransitionTests()
        waiting.drainsAndRestarts()
        waiting.agent.requireApproval()
        #expect(try await waiting.transition().finish(choices: [:]) { _ in } == .needsApproval)
        #expect(waiting.remoteHelper.calls == ["unregister", "register"], "it waits for approval with osmatesd's")
    }

    @Test func leavesTheRegistrationWhileThisBuildRunsSomething() async throws {
        service.set(identity: Self.identity(Self.b, phase: .serving))
        idle.withLock { $0 = false }

        #expect(await transition().check() == .current)
        #expect(agent.calls.isEmpty)
    }

    @Test func aCurrentDaemonWithForeignMachinesDrainsWithoutRegistering() async throws {
        var foreign = Self.machine
        foreign.kind = .foreignMachine
        foreign.build = "0.1.0 (cccc3333)"
        service.set(identity: Self.identity(Self.b, phase: .serving))
        service.set(plan: UpdatePlan(phase: .serving, room: 100 << 30, items: [foreign]))
        drainsAndRestarts()
        guard case .pending = await transition().check() else {
            Issue.record("no question for a machine of another build")
            return
        }

        let result = try await transition().finish(choices: [foreign.id: .suspend]) { _ in }

        #expect(result == .current)
        #expect(service.drains.count == 1 && agent.calls.isEmpty)
    }

    @Test func failsWithTheReasonWhenTheNewDaemonDoesNotAnswer() async throws {
        drainsAndRestarts()
        agent.onRegister {}

        await #expect(throws: UpdateTransitionError.self) {
            try await transition(identityWait: .milliseconds(200)).finish(choices: [:]) { _ in }
        }
    }

    @Test func aFailedStepWaitsForTheNextChoice() async throws {
        var failing = Self.machine
        failing.step = .failed
        failing.reason = "debian cannot be suspended: its save failed."
        service.set(plan: UpdatePlan(phase: .draining, room: 100 << 30, items: [failing]))

        let result = try await transition().finish(choices: [:]) { _ in }

        #expect(result == .failed("debian: debian cannot be suspended: its save failed."))
        #expect(agent.calls.isEmpty)
    }

    @Test func oneFinishAtATime() async throws {
        let file = URL(filePath: "/Users/dat/Library/Application Support/OSMates/finish-update.lock")
        lock.setHolder(WorkerLock(pid: 4242), at: file)

        await #expect(
            throws: UpdateTransitionError.anotherFinish("Another OSMates finishes the update (process 4242).")
        ) {
            try await transition().finish(choices: [:]) { _ in }
        }
        #expect(service.drains.isEmpty)
    }
}
