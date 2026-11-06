import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The worker uses an agent of the app's build only, and replaces any other first (ADR-0040).
extension VirtualMachineRunnerTests {
    static let oldBuild = FakeGuestAgent.build(0x01)
    static let old = FakeGuestAgent.identity(oldBuild)
    static let app = FakeGuestAgent.identity()

    func runningOldAgent(
        _ spec: VirtualMachineSpec? = nil, guestAgentWait: Duration = .seconds(10),
        agentUpdateWait: Duration = .seconds(10), pasteWait: Duration = .seconds(10),
        outcomes: [FakeGuestAgent.UpdateOutcome] = [], held: Bool = false
    ) async throws -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator) {
        try await runningMachine(
            spec, guestAgentWait: guestAgentWait, agentUpdateWait: agentUpdateWait, pasteWait: pasteWait
        ) { guest in
            guest.identity = Self.old
            guest.updateOutcomes = outcomes
            if held {
                guest.holdUpdates()
            }
        }
    }

    func isUnavailable(_ error: any Error, saying text: String) -> Bool {
        guard case .guestAgentUnavailable(let reason) = error as? ServiceError else { return false }
        return reason.contains(text)
    }

    // A refused agent's connection stays open and idle, and the worker connects again only once it has closed.
    func holdsTheRefusedConnection(_ machine: FakeMachine) async throws {
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.guestAgentConnections == 1)
        machine.guest.disconnect()
        try await eventually { machine.guestAgentConnections == 2 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.guestAgentConnections == 2)
    }

    @Test func usesAnAgentOfTheAppsBuildAsIs() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()

        _ = try await runner.guest(.info)

        // The event is there by the time the agent serves, as `vm start --wait agent` relies on.
        #expect(coordinator.events.contains(.agentConnected(agent: "0.2.0 (aaaaaaaa)")))
        #expect(machine.guest.sentPackages.isEmpty)
        #expect(!coordinator.events.contains { if case .agentUpdating = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func updatesAnAgentOfAnotherBuildBeforeServing() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(held: true)
        try await eventually { await runner.agentStatus().update != nil }

        let request = Task { try await runner.guest(.info) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(machine.guest.infoRequests == 0)
        machine.guest.releaseUpdates()
        _ = try await request.value

        // And the worker's readiness check, once it asked for the guest's network: once for the clock it set and once
        // for the address (ADR-0078). The agent's status would read guest/info too.
        try await eventually { machine.guest.networkChecks.count == 1 }
        #expect(machine.guest.infoRequests == 1 + 2)
        #expect(machine.guest.identity == Self.app)
        #expect(machine.guest.appliedPackages == [FakeGuestAgent.package(for: .linux)])
        try await eventually { coordinator.events.contains(.agentConnected(agent: "0.2.0 (aaaaaaaa)")) }
        #expect(
            coordinator.events.prefix(2) == [
                .agentUpdating(from: "0.2.0 (01010101)", to: "0.2.0 (aaaaaaaa)"),
                .agentConnected(agent: "0.2.0 (aaaaaaaa)"),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    // Someone installs another agent while the app's serves, and the update puts the app's back.
    @Test func announcesTheAppsAgentAgainAfterAnUpdate() async throws {
        let (_, machine, run, coordinator) = try await runningMachine()
        try await eventually { coordinator.events.contains(.agentConnected(agent: "0.2.0 (aaaaaaaa)")) }

        machine.guest.identity = Self.old
        machine.guest.speaksProtocol = false
        machine.guest.disconnect()

        try await eventually {
            let events = coordinator.events
            guard let updating = events.firstIndex(of: .agentUpdating(from: "0.2.0 (01010101)", to: "0.2.0 (aaaaaaaa)"))
            else { return false }
            return events[updating...].contains(.agentConnected(agent: "0.2.0 (aaaaaaaa)"))
        }
        #expect(machine.guest.appliedPackages.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func updatesAnAgentOfAnotherProtocol() async throws {
        let (runner, machine, run, _) = try await runningMachine { guest in
            guest.identity = Self.old
            guest.speaksProtocol = false
        }

        _ = try await runner.guest(.info)

        #expect(machine.guest.appliedPackages.count == 1)
        #expect(machine.guest.speaksProtocol)
        // And the worker's readiness check, once it asked for the guest's network: once for the clock it set and once
        // for the address (ADR-0078). The agent's status would read guest/info too.
        try await eventually { machine.guest.networkChecks.count == 1 }
        #expect(machine.guest.infoRequests == 1 + 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesAnAgentItCouldNotUpdate() async throws {
        let reason = "Operation\tdid not complete: " + String(repeating: "x", count: 2000)
        let (runner, machine, run, coordinator) = try await runningOldAgent(
            outcomes: [.keepsItsBuild(reason: reason)])

        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "could not be updated to the app's 0.2.0 (aaaaaaaa)")
        }

        let cut = GuestText.printable(reason)
        #expect(cut.utf8.count == 1024 && cut.hasPrefix("Operation did not complete"))
        #expect(coordinator.events.contains(.agentUpdateFailed(reason: cut)))
        let status = await runner.agentStatus()
        #expect(status.identity?.build == Self.oldBuild)
        #expect(status.update == .failed(reason: cut))
        #expect(machine.guest.infoRequests == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    // A restart before update/apply, before its answer and after it.
    @Test(arguments: [
        (FakeGuestAgent.UpdateOutcome.dropsTransfer(), 1), (.restarts, 2), (.keepsItsBuild(reason: nil), 2),
    ])
    func sendsAnUpdateARestartCutShortAgain(cut: FakeGuestAgent.UpdateOutcome, applies: Int) async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(outcomes: [cut])

        _ = try await runner.guest(.info)

        #expect(machine.guest.identity == Self.app)
        #expect(machine.guest.sentPackages.count == 2)
        #expect(machine.guest.appliedPackages.count == applies)
        #expect(!coordinator.events.contains { if case .agentUpdateFailed = $0 { true } else { false } })
        #expect(
            coordinator.events.prefix(2) == [
                .agentUpdating(from: "0.2.0 (01010101)", to: "0.2.0 (aaaaaaaa)"),
                .agentConnected(agent: "0.2.0 (aaaaaaaa)"),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func sendsAgainUntilTheWaitHasPassed() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(outcomes: [.restarts, .restarts])
        _ = try await runner.guest(.info)
        #expect(machine.guest.appliedPackages.count == 3)
        #expect(!coordinator.events.contains { if case .agentUpdateFailed = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value

        let (late, lateMachine, lateRun, lateCoordinator) = try await runningOldAgent(
            agentUpdateWait: .milliseconds(300), outcomes: Array(repeating: .restarts, count: 10_000))
        let started = ContinuousClock.now
        await #expect {
            try await late.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "the update did not finish within 300 milliseconds")
        }
        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(lateMachine.guest.appliedPackages.count > 1)
        #expect(
            lateCoordinator.events.filter { if case .agentUpdateFailed = $0 { true } else { false } } == [
                .agentUpdateFailed(reason: "the update did not finish within 300 milliseconds")
            ])
        lateMachine.finish(with: .stopped)
        await lateRun.value
    }

    @Test func aFailureTheAgentNamesAfterARestartEndsTheUpdate() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(
            agentUpdateWait: .seconds(30), outcomes: [.restarts, .keepsItsBuild(reason: "disk full")])

        let started = ContinuousClock.now
        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "disk full")
        }

        #expect(ContinuousClock.now - started < .seconds(5))
        #expect(machine.guest.appliedPackages.count == 2)
        #expect(coordinator.events.contains(.agentUpdateFailed(reason: "disk full")))

        machine.guest.disconnect()
        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "disk full")
        }
        #expect(machine.guest.appliedPackages.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func triesAPairARestartFailedAgain() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(
            agentUpdateWait: .milliseconds(300), outcomes: Array(repeating: .restarts, count: 10_000))
        await #expect(throws: ServiceError.self) { try await runner.guest(.info) }
        let applied = machine.guest.appliedPackages.count

        machine.guest.updateOutcomes = []
        // As at the guest's next restart.
        machine.guest.disconnect()
        _ = try await runner.guest(.info)

        #expect(machine.guest.identity == Self.app)
        #expect(machine.guest.appliedPackages.count == applied + 1)
        let events = coordinator.events
        let failed = try #require(events.firstIndex { if case .agentUpdateFailed = $0 { true } else { false } })
        #expect(
            events[(failed + 1)...].prefix(2) == [
                .agentUpdating(from: "0.2.0 (01010101)", to: "0.2.0 (aaaaaaaa)"),
                .agentConnected(agent: "0.2.0 (aaaaaaaa)"),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func comesBackAsAThirdBuild() async throws {
        let third = FakeGuestAgent.identity(FakeGuestAgent.build(0x02))
        let (runner, machine, run, coordinator) = try await runningOldAgent(outcomes: [.becomes(third)])

        _ = try await runner.guest(.info)

        #expect(machine.guest.appliedPackages.count == 2)
        #expect(
            coordinator.events.filter { if case .agentUpdating = $0 { true } else { false } } == [
                .agentUpdating(from: "0.2.0 (01010101)", to: "0.2.0 (aaaaaaaa)"),
                .agentUpdating(from: "0.2.0 (02020202)", to: "0.2.0 (aaaaaaaa)"),
            ])
        machine.finish(with: .stopped)
        await run.value
    }

    // The seed of a Linux guest may put the app's build in place while the worker sends it.
    @Test func countsTheAppsBuildAsDoneHoweverItCame() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(outcomes: [.dropsTransfer(then: Self.app)])

        _ = try await runner.guest(.info)

        #expect(machine.guest.sentPackages.count == 1)
        #expect(machine.guest.appliedPackages.isEmpty)
        #expect(!coordinator.events.contains { if case .agentUpdateFailed = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func sendsACutTransferAgain() async throws {
        let (runner, machine, run, _) = try await runningOldAgent(outcomes: [.dropsTransfer()])
        _ = try await runner.guest(.info)
        #expect(machine.guest.sentPackages.count == 2)
        #expect(machine.guest.appliedPackages.count == 1)
        machine.finish(with: .stopped)
        await run.value

        let (late, lateMachine, lateRun, coordinator) = try await runningOldAgent(
            agentUpdateWait: .milliseconds(300), outcomes: Array(repeating: .dropsTransfer(), count: 10_000))
        await #expect(throws: ServiceError.self) { try await late.guest(.info) }
        #expect(
            coordinator.events.contains(.agentUpdateFailed(reason: "the update did not finish within 300 milliseconds"))
        )
        #expect(lateMachine.guest.appliedPackages.isEmpty)
        lateMachine.finish(with: .stopped)
        await lateRun.value
    }

    // A connection the worker gave up on owns the update until the agent closes it.
    @Test func sendsAgainWhileTheAgentIsBusy() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(outcomes: [.busy])

        _ = try await runner.guest(.info)

        #expect(machine.guest.sentPackages.count == 2)
        #expect(machine.guest.appliedPackages.count == 1)
        #expect(machine.guestAgentConnections == 2)
        #expect(!coordinator.events.contains { if case .agentUpdateFailed = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    // The record of an earlier run's failure is cleared by the transfer it sends again, not taken for this one's.
    @Test func sendsAgainOverAnEarlierFailure() async throws {
        let earlier = FakeGuestAgent.identity(
            Self.oldBuild, failedUpdate: GuestAgentFailedUpdate(build: FakeGuestAgent.appBuild, reason: "disk full"))
        let (runner, machine, run, coordinator) = try await runningOldAgent(outcomes: [.dropsTransfer(then: earlier)])

        _ = try await runner.guest(.info)

        #expect(machine.guest.sentPackages.count == 2)
        #expect(machine.guest.appliedPackages.count == 1)
        #expect(!coordinator.events.contains { if case .agentUpdateFailed = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    // The agent's own error, such as a Linux guest that cannot rename the update over its executable.
    @Test(arguments: [false, true])
    func reportsAnUpdateTheAgentRefuses(inTheTransfer: Bool) async throws {
        let reason = "cannot put the update in place: Operation not permitted\u{1B}"
        let shown = "cannot put the update in place: Operation not permitted "
        let (runner, machine, run, coordinator) = try await runningOldAgent(
            outcomes: [inTheTransfer ? .refusesTransfer(reason) : .refused(reason)])

        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: shown)
        }

        #expect(coordinator.events.contains(.agentUpdateFailed(reason: shown)))
        #expect(await runner.agentStatus().update == .failed(reason: shown))
        #expect(machine.guest.sentPackages.count == 1)
        #expect(machine.guest.appliedPackages.count == (inTheTransfer ? 0 : 1))
        #expect(machine.guest.infoRequests == 0)
        try await holdsTheRefusedConnection(machine)
        machine.finish(with: .stopped)
        await run.value
    }

    // Starting the machine again is what tries again.
    @Test func triesEachPairOnce() async throws {
        let (runner, machine, run, _) = try await runningOldAgent(outcomes: [.keepsItsBuild(reason: "disk full")])
        await #expect(throws: ServiceError.self) { try await runner.guest(.info) }

        machine.guest.disconnect()
        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "disk full")
        }
        #expect(machine.guest.appliedPackages.count == 1)

        machine.guest.identity = FakeGuestAgent.identity(FakeGuestAgent.build(0x03))
        machine.guest.disconnect()
        _ = try await runner.guest(.info)
        #expect(machine.guest.appliedPackages.count == 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func recordsALateReason() async throws {
        let (_, machine, run, coordinator) = try await runningOldAgent(
            agentUpdateWait: .milliseconds(300), outcomes: [.vanishes])
        try await eventually {
            coordinator.events.contains(
                .agentUpdateFailed(reason: "no agent answered within 300 milliseconds of the update"))
        }

        machine.guest.identity = FakeGuestAgent.identity(
            Self.oldBuild,
            failedUpdate: GuestAgentFailedUpdate(build: FakeGuestAgent.appBuild, reason: "Defender blocked it"))
        machine.guest.isReachable = true

        try await eventually { coordinator.events.contains(.agentUpdateFailed(reason: "Defender blocked it")) }
        #expect(machine.guest.appliedPackages.count == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func runsOneConnectStepAtATime() async throws {
        let (runner, machine, run, _) = try await runningOldAgent(held: true)

        let requests = (0..<8).map { _ in Task { try await runner.guest(.info) } }
        _ = await runner.agentStatus()
        try await Task.sleep(for: .milliseconds(100))
        machine.guest.releaseUpdates()
        for request in requests {
            _ = try await request.value
        }

        #expect(machine.mostGuestAgentConnectionsAtOnce == 1)
        #expect(machine.guest.sentPackages.count == 1)
        // And the worker's readiness check, once it asked for the guest's network: once for the clock it set and once
        // for the address (ADR-0078). The agent's status would read guest/info too.
        try await eventually { machine.guest.networkChecks.count == 1 }
        #expect(machine.guest.infoRequests == 8 + 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func answersStatusAtOnceDuringAnUpdate() async throws {
        let (runner, machine, run, _) = try await runningOldAgent(held: true)
        try await eventually { await runner.agentStatus().update != nil }

        let started = ContinuousClock.now
        let status = await runner.agentStatus()

        #expect(ContinuousClock.now - started < .milliseconds(100))
        #expect(status.update == .updating(to: "0.2.0 (aaaaaaaa)"))
        #expect(status.identity == Self.old)
        machine.guest.releaseUpdates()
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aSnapshotDuringAnUpdateIsCrashConsistent() async throws {
        let (runner, machine, run, _) = try await runningOldAgent(held: true)
        try await eventually { await runner.agentStatus().update != nil }

        let started = ContinuousClock.now
        #expect(
            try await runner.snapshot(into: URL(filePath: "/tmp/snapshot"), includingMemory: false).isWhole == false)

        #expect(ContinuousClock.now - started < .milliseconds(100))
        #expect(machine.guest.diskFlushes == 0)
        machine.guest.releaseUpdates()
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aPasteDuringAnUpdateGivesUpItsTurn() async throws {
        var spec = spec
        spec.display = DisplaySpec(width: 800, height: 600)
        let (runner, machine, run, _) = try await runningOldAgent(spec, pasteWait: .milliseconds(200), held: true)
        try await eventually { await runner.agentStatus().update != nil }

        let paste = Task { try await runner.perform([.paste("x")], by: .agent) }
        let click = Task { try await runner.perform([.press(Keystroke(.return))], by: .agent) }
        await #expect {
            try await paste.value
        } throws: { error in
            isUnavailable(error, saying: "being updated from 0.2.0 (01010101) to 0.2.0 (aaaaaaaa)")
        }
        try await click.value

        #expect(machine.performed == [.press(Keystroke(.return))])
        machine.guest.releaseUpdates()
        machine.finish(with: .stopped)
        await run.value
    }

    // An update, or a refused agent whose connection stays open, is not silence.
    @Test(arguments: [false, true])
    func anUpdateIsNotSilence(failing: Bool) async throws {
        let (runner, machine, run, coordinator) = try await runningMachine()
        try await eventually { coordinator.events.contains(.agentConnected(agent: "0.2.0 (aaaaaaaa)")) }

        machine.guest.identity = Self.old
        if failing {
            machine.guest.updateOutcomes = [.keepsItsBuild(reason: "disk full")]
        } else {
            machine.guest.holdUpdates()
        }
        machine.guest.disconnect()
        try await eventually { await runner.agentStatus().update != nil }
        try await Task.sleep(for: .milliseconds(400))

        #expect(
            await runner.agentStatus().update
                == (failing ? .failed(reason: "disk full") : .updating(to: "0.2.0 (aaaaaaaa)")))
        #expect(!coordinator.events.contains(.agentLost))
        #expect(!coordinator.events.contains(.guestUnresponsive))
        machine.guest.releaseUpdates()
        machine.finish(with: .stopped)
        await run.value
    }

    // Requests, and the readiness waits that ask for the guest's info, wait for the update beyond their own limit.
    @Test(arguments: [false, true])
    func aRequestWaitsForTheUpdate(asksForInfo: Bool) async throws {
        let (runner, machine, run, _) = try await runningOldAgent(guestAgentWait: .milliseconds(100), held: true)
        try await eventually { await runner.agentStatus().update != nil }

        let request = Task { try await runner.guest(asksForInfo ? .info : .sessionState) }
        try await Task.sleep(for: .milliseconds(300))
        machine.guest.releaseUpdates()

        var answer = try await request.value
        // The guest's clock as it answered.
        if case .info(var info) = answer {
            info.time = nil
            answer = .info(info)
        }
        #expect(answer == (asksForInfo ? .info(FakeGuestAgent.info) : .session(machine.guest.session)))
        #expect(machine.guest.identity == Self.app)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aStopDuringAnUpdateIsNoFailure() async throws {
        let (runner, machine, run, coordinator) = try await runningOldAgent(held: true)
        try await eventually { await runner.agentStatus().update != nil }

        machine.finish(with: .stopped)
        await run.value
        machine.guest.releaseUpdates()
        try await eventually { machine.guest.appliedPackages.count == 1 }
        try await Task.sleep(for: .milliseconds(100))

        #expect(!coordinator.events.contains { if case .agentUpdateFailed = $0 { true } else { false } })
    }

    @Test func setsTheClockAfterARestoreOnceUpdated() async throws {
        var spec = spec
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let (runner, machine, run, _) = try await runningOldAgent(spec)

        _ = try await runner.guest(.info)

        #expect(machine.guest.appliedPackages.count == 1)
        #expect(machine.guest.clockSettings.count == 1)
        let setting = try #require(machine.guest.clockSettings.first)
        #expect(setting.build == FakeGuestAgent.appBuild)
        #expect(setting.requestsBefore == 0)
        // And the worker's readiness check, once it asked for the guest's network: once for the clock it set and once
        // for the address (ADR-0078). The agent's status would read guest/info too.
        try await eventually { machine.guest.networkChecks.count == 1 }
        #expect(machine.guest.infoRequests == 1 + 2)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func picksThePackageByTheMachinesSystem() async throws {
        var windows = spec
        windows.guestSystem = .windows
        let (runner, machine, run, _) = try await runningMachine(windows)
        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "says it runs in linux, but the machine runs windows")
        }
        #expect(machine.guest.sentPackages.isEmpty)
        try await holdsTheRefusedConnection(machine)
        machine.finish(with: .stopped)
        await run.value

        let (other, otherMachine, otherRun, _) = try await runningMachine { guest in
            guest.identity = FakeGuestAgent.identity(Self.oldBuild, system: .windows)
        }
        _ = try await other.guest(.info)
        #expect(otherMachine.guest.appliedPackages == [FakeGuestAgent.package(for: .windows)])
        otherMachine.finish(with: .stopped)
        await otherRun.value
    }

    // An older app replaces what a newer one installed: the app's build wins.
    @Test func downgradesANewerAgent() async throws {
        let newer = GuestAgentIdentity(
            version: "0.3.0", build: FakeGuestAgent.build(0xFF), system: .linux, architecture: "aarch64")
        let (runner, machine, run, coordinator) = try await runningMachine { $0.identity = newer }

        _ = try await runner.guest(.info)

        #expect(machine.guest.identity == Self.app)
        #expect(coordinator.events.first == .agentUpdating(from: "0.3.0 (ffffffff)", to: "0.2.0 (aaaaaaaa)"))
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func refusesWithoutAPackage() async throws {
        let unreadable = ServiceError.guestAgentUnavailable("The app's guest agents cannot be read: no manifest")
        let (runner, machine, run, _) = try await runningMachine(guestAgents: .failure(unreadable))
        await #expect(throws: unreadable) { try await runner.guest(.info) }
        try await holdsTheRefusedConnection(machine)
        machine.finish(with: .stopped)
        await run.value

        let (other, otherMachine, otherRun, _) = try await runningMachine(
            guestAgents: .success([FakeGuestAgent.package(for: .windows)]))
        await #expect {
            try await other.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "The app has no guest agent for linux.")
        }
        otherMachine.finish(with: .stopped)
        await otherRun.value
    }

    @Test func refusesAnAgentOfAnotherArchitecture() async throws {
        let (runner, machine, run, _) = try await runningMachine { guest in
            guest.identity = GuestAgentIdentity(
                version: "0.2.0", build: Self.oldBuild, system: .linux, architecture: "x86_64")
        }

        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "The guest agent runs on x86_64, but the app's runs on aarch64.")
        }
        #expect(machine.guest.sentPackages.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // An agent of the app's build that does not speak its protocol is broken, and updating it changes nothing.
    @Test func refusesTheAppsBuildThatDoesNotSpeakItsProtocol() async throws {
        let (runner, machine, run, _) = try await runningMachine { $0.speaksProtocol = false }

        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "is the app's build, but does not speak its protocol")
        }
        #expect(machine.guest.sentPackages.isEmpty)
        #expect(machine.guest.infoRequests == 0)
        machine.finish(with: .stopped)
        await run.value
    }

    // The waits for an agent and for its update outlast the suite's limit, so only the refusal answers.
    @Test func refusesAnAgentFromBeforeUpdatesAtOnce() async throws {
        let (runner, machine, run, _) = try await runningMachine(
            guestAgentWait: .seconds(3600), agentUpdateWait: .seconds(3600)
        ) { $0.identity = nil }

        await #expect {
            try await runner.guest(.info)
        } throws: { error in
            isUnavailable(error, saying: "agents from before ADR-0040 have to be installed again by hand")
        }

        #expect(await runner.agentStatus().identity == nil)
        #expect(machine.guest.sentPackages.isEmpty)
        try await holdsTheRefusedConnection(machine)
        machine.finish(with: .stopped)
        await run.value
    }
}
