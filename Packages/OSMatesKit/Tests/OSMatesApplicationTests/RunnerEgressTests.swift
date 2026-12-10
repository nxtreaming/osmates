import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

// A run's network path and what a policy does to it (ADR-0086 decisions 1, 3, 4, 14 and 16).
@Suite(.timeLimit(.minutes(1))) struct RunnerEgressTests {
    let engine = FakeEngine()
    let host = FakeHostNetwork([IPv4Address(0x0808_0808)])
    let filter = FakeEgressControl()
    let log = FakeEgressLog()
    static let logFile = URL(filePath: "/tmp/egress/alpine.jsonl")
    static let allowlist = EgressPolicy(mode: .allowlist, rules: [try! EgressRule("example.com")])

    static func spec(_ policy: EgressPolicy? = nil) -> VirtualMachineSpec {
        var spec = Fixtures.spec()
        spec.egress = policy
        spec.egressLog = logFile
        return spec
    }

    func makeRunner(_ coordinator: FakeWorkerCoordinator, spec: VirtualMachineSpec) -> VirtualMachineRunner {
        VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: host,
            retryDelays: [.milliseconds(20)],
            timing: VirtualMachineRunner.Timing(
                guestAgentWait: .seconds(10), heartbeatInterval: .milliseconds(20),
                heartbeatTimeout: .milliseconds(500), addressWithin: .seconds(5), addressPoll: .milliseconds(10),
                addressRecheck: .milliseconds(20), readinessRecheck: .seconds(30), probeTimeout: .milliseconds(100),
                startNetworkWindow: .zero, lossJoinEvery: .milliseconds(10)),
            guestAgents: .success(FakeGuestAgent.packages), egress: filter, egressLog: log)
    }

    func running(_ spec: VirtualMachineSpec) async throws
        -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator)
    {
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { coordinator.reportedStates.contains(.running) }
        return (runner, try #require(engine.machines.first), run, coordinator)
    }

    func networks(_ coordinator: FakeWorkerCoordinator) -> [GuestNetwork] {
        coordinator.events.compactMap { if case .networkChanged(let network) = $0 { network } else { nil } }
    }

    @Test func appliesThePolicyBeforeTheMachineStarts() async throws {
        let (_, machine, run, _) = try await running(Self.spec(Self.allowlist))
        #expect(filter.policies.first == Self.allowlist)
        #expect(machine.networkPath == .filtered)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func picksTheDirectPathForAnOpenOne() async throws {
        let (runner, machine, run, _) = try await running(Self.spec())
        #expect(machine.networkPath == .direct)
        #expect(await runner.egressStatus().run == .direct)
        #expect(await runner.egressStatus().sharedNetwork == nil, "on its own NAT network")
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func detachesADirectRunNarrowedToBlocked() async throws {
        let (runner, machine, run, coordinator) = try await running(Self.spec())
        #expect(try await runner.applyEgress(.blocked) == .detached)
        #expect(machine.linkSteps == ["detach"])
        #expect(await !runner.egressStatus().restartNeeded)
        try await eventually { networks(coordinator).last == .restricted(mode: .blocked) }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func detachesADirectRunNarrowedToAnAllowlist() async throws {
        let (runner, machine, run, coordinator) = try await running(Self.spec())
        #expect(try await runner.applyEgress(Self.allowlist) == .detachedUntilRestart)
        #expect(machine.linkSteps == ["detach"])
        #expect(await runner.egressStatus().restartNeeded)
        try await eventually { networks(coordinator).last == .detached }
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func reattachesADetachedRunSetBackToOpen() async throws {
        let (runner, machine, run, _) = try await running(Self.spec())
        _ = try await runner.applyEgress(.blocked)
        #expect(try await runner.applyEgress(.open) == .live)
        #expect(machine.linkSteps == ["detach", "attach"])
        #expect(await runner.egressStatus().run == .direct)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func appliesEditsLiveOnAFilteredRun() async throws {
        let (runner, machine, run, _) = try await running(Self.spec(Self.allowlist))
        #expect(try await runner.applyEgress(.blocked) == .live)
        #expect(filter.policies.last == .blocked)
        #expect(machine.linkSteps.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func keepsAFilteredRunSetToOpenFiltered() async throws {
        let (runner, machine, run, _) = try await running(Self.spec(Self.allowlist))
        _ = try await runner.applyEgress(.open)
        let status = await runner.egressStatus()
        #expect(status.run == .filtered)
        #expect(status.pathFollowsPolicy)
        #expect(status.slowUntilRestart)
        machine.finish(with: .stopped)
        await run.value
    }

    // An engine run is filtered on every policy, open too, and a restart does not change that.
    @Test func anOpenEngineRunIsNotSlowUntilRestart() async throws {
        var spec = Self.spec()
        spec.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                processor: .standard))
        let (runner, machine, run, _) = try await running(spec)
        let status = await runner.egressStatus()
        #expect(status.run == .filtered)
        #expect(!status.pathFollowsPolicy)
        #expect(!status.slowUntilRestart)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func restoresSavedMemoryOnItsPathAndDetachesWhenThePolicyFilters() async throws {
        var spec = Self.spec(Self.allowlist)
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .direct
        let (runner, machine, run, _) = try await running(spec)
        #expect(machine.networkPath == .direct)
        #expect(machine.linkSteps == ["restore detached"])
        let status = await runner.egressStatus()
        #expect(status.run == .detached && status.restartNeeded)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func cyclesADetachedSaveResumedOpen() async throws {
        var spec = Self.spec()
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .detached
        let (runner, machine, run, _) = try await running(spec)
        #expect(machine.linkSteps == ["restore detached", "attach"])
        #expect(await runner.egressStatus().run == .direct)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func resumesFilteredMemoryOnTheFilteredPath() async throws {
        var spec = Self.spec()
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .filtered
        let (runner, machine, run, _) = try await running(spec)
        #expect(machine.networkPath == .filtered)
        #expect(machine.linkSteps.isEmpty)
        #expect(await runner.egressStatus().run == .filtered)
        machine.finish(with: .stopped)
        await run.value
    }

    // vm info says what a direct run is on: its own NAT network, or a shared network's attachment.
    @Test func namesTheSharedNetworkARunIsOn() async throws {
        var spec = Fixtures.sharedNetworkSpec()
        spec.egressLog = Self.logFile
        let (runner, machine, run, _) = try await running(spec)
        let status = await runner.egressStatus()
        #expect(status.run == .direct && status.sharedNetwork == "lab")
        machine.finish(with: .stopped)
        await run.value
    }

    // osmatesd names the path from the snapshot's record; memory whose path is not known boots its disk instead.
    @Test func doesNotRestoreSnapshotMemoryWithoutItsPath() async throws {
        var spec = Self.spec()
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))

        await makeRunner(coordinator, spec: spec).run(MachineAssignment(spec: spec))

        #expect(engine.machines.isEmpty)
        #expect(coordinator.reportedStates == [.stopped])
        #expect(coordinator.workerReports.last?.restoreFailure?.contains("network path") == true)
        #expect(filter.stopCount == 1, "a run that made no machine stops its filter too")
    }

    // The worker names the path in the snapshot's reply, as it had it at the save, which the record keeps.
    @Test func aSnapshotWithMemoryNamesItsNetworkPath() async throws {
        let (runner, machine, run, _) = try await running(Self.spec())
        _ = try await runner.applyEgress(.blocked)
        let folder = URL(filePath: "/tmp/snapshot")
        #expect(try await runner.snapshot(into: folder, includingMemory: true).networkPath == .detached)
        #expect(try await runner.snapshot(into: folder, includingMemory: false).networkPath == nil)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func startsNoJoinAndReportsNoNetworkLostForADeliberateDetach() async throws {
        let (runner, machine, run, coordinator) = try await running(Self.spec())
        _ = try await runner.applyEgress(.blocked)
        machine.emit(.networkLost("Internal Network Error"))
        try await Task.sleep(for: .milliseconds(200))
        #expect(machine.reconnections.isEmpty)
        #expect(!networks(coordinator).contains { if case .lost = $0 { true } else { false } })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func keepsADetachedRunDetachedOnADaemonRestartsJoin() async throws {
        let (runner, machine, run, _) = try await running(Self.spec())
        _ = try await runner.applyEgress(.blocked)
        try await runner.joinNetwork(because: .daemonRestarted).value
        #expect(machine.reconnections.count == 1)
        #expect(await runner.egressStatus().run == .detached)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func reportsRestrictedReadinessWithoutANetworkCheck() async throws {
        let (_, machine, run, coordinator) = try await running(Self.spec(Self.allowlist))
        try await eventually { networks(coordinator).last == .restricted(mode: .allowlist) }
        #expect(machine.guest.networkChecks.isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func writesRestrictedRecordsToTheLog() async throws {
        let (_, machine, run, _) = try await running(Self.spec(Self.allowlist))
        filter.send([
            .connection(
                transport: "tcp", source: "192.168.65.2", address: "8.8.8.8", port: 443, decision: .refused,
                reason: .noRule, machine: machine.spec.id)
        ])
        try await eventually { log.records(in: Self.logFile).contains { $0.type == .connection } }
        #expect(log.records(in: Self.logFile).first?.type == .policy)
        machine.finish(with: .stopped)
        await run.value
    }

    // A filtered run set to Open keeps what its filter saw in memory, and the log only its policy changes.
    @Test func keepsOpenActivityInMemory() async throws {
        let (runner, machine, run, _) = try await running(Self.spec(Self.allowlist))
        _ = try await runner.applyEgress(.open)
        #expect(await runner.egressStatus().run == .filtered)
        filter.send([
            .dns("example.com", type: "A", decision: .allowed, reason: .open, machine: machine.spec.id),
            .connection(
                transport: "tcp", source: "192.168.65.2", address: "93.184.215.14", port: 443, decision: .allowed,
                reason: .open, machine: machine.spec.id),
        ])
        try await eventually { await runner.egressActivity().count == 2 }
        #expect(log.records(in: Self.logFile).allSatisfy { $0.type == .policy })
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func coalescesRefusalEvents() async throws {
        let (_, machine, run, coordinator) = try await running(Self.spec(Self.allowlist))
        let refusal = EgressRecord.connection(
            transport: "tcp", source: "192.168.65.2", address: "8.8.8.8", port: 443, decision: .refused,
            reason: .noRule, machine: machine.spec.id)
        filter.send([refusal, refusal, refusal])
        let blocks = { coordinator.events.compactMap { if case .egressBlocked(let block) = $0 { block } else { nil } } }
        try await eventually { !blocks().isEmpty }
        try await Task.sleep(for: .milliseconds(100))
        #expect(blocks().count == 1)
        machine.finish(with: .stopped)
        await run.value
    }

    // A refusal the filter still holds reaches osmatesd before the end of the program that met it (ADR-0242 point 2).
    @Test func aProgramsEndComesAfterTheRefusalsHeldForIt() async throws {
        let (runner, machine, run, coordinator) = try await running(Self.spec(Self.allowlist))
        try await eventually { (try? await runner.waitForAgent(upTo: .zero))?.agent != nil }
        let process = GuestProcessID.makeProcess()
        _ = try await runner.guest(
            .startProcess(GuestProcessRequest(["curl", "example.org"]), id: process, again: false))
        filter.hold([
            .connection(
                transport: "tcp", source: "192.168.65.2", address: "93.184.215.14", port: 443, decision: .refused,
                reason: .noRule, machine: machine.spec.id)
        ])

        let reply = try await runner.guest(.waitForProcess(process: process, wait: .seconds(5)))
        guard case .processState(let state) = reply else { throw ServiceError.controlFailed("no state") }

        #expect(!state.isRunning)
        let blocks = coordinator.events.compactMap { if case .egressBlocked(let block) = $0 { block } else { nil } }
        #expect(blocks.map(\.destination) == ["93.184.215.14"])
        #expect(filter.takePending().isEmpty)
        machine.finish(with: .stopped)
        await run.value
    }

    // A rejoin brings the applied policy, and an answer that has an older one does not take it back.
    @Test func aRejoinBringsTheAppliedPolicy() async throws {
        let (runner, machine, run, coordinator) = try await running(Self.spec())
        _ = try await runner.applyEgress(.blocked)
        coordinator.answerRejoins(with: MachineAssignment(spec: machine.spec))
        await runner.rejoin()
        #expect(coordinator.rejoins.last?.egress == .blocked)
        #expect(await runner.egressStatus().policy == .blocked)
        #expect(await runner.egressStatus().run == .detached)
        machine.finish(with: .stopped)
        await run.value
    }

    // A change sent before a settling applies nothing (ADR-0086 decision 13).
    @Test func refusesAChangeSentBeforeASettling() async throws {
        let (runner, machine, run, _) = try await running(Self.spec())
        #expect(try await runner.applyEgress(.blocked, over: 0) == .detached)
        #expect(try await runner.settleEgress() == AppliedEgress(policy: .blocked, revision: 2))
        await #expect(throws: ServiceError.egressChangedMeanwhile) { try await runner.applyEgress(.open, over: 1) }
        #expect(await runner.egressStatus().policy == .blocked)
        #expect(await runner.egressStatus().run == .detached)
        #expect(try await runner.applyEgress(.open, over: 2) == .live)
        machine.finish(with: .stopped)
        await run.value
    }

    // A settling waits for an attachment on its way, so a narrowing over its revision takes that attachment off.
    @Test func settlesOnlyOnceAnAttachmentOnItsWayIsOn() async throws {
        let (runner, machine, run, _) = try await running(Self.spec())
        #expect(try await runner.applyEgress(.blocked, over: 0) == .detached)
        machine.holdAttaches()
        let opening = Task { try await runner.applyEgress(.open, over: 1) }
        try await eventually { machine.heldAttaches == 1 }
        let settled = Mutex<AppliedEgress?>(nil)
        let narrowing = Task {
            let applied = try await runner.settleEgress()
            settled.withLock { $0 = applied }
            return try await runner.applyEgress(.blocked, over: applied.revision)
        }
        try await eventually { await runner.egressState.turns.waiting == 1 }
        #expect(settled.withLock { $0 } == nil, "the settling waits for the attachment")
        machine.releaseAttaches()
        #expect(try await opening.value == .live)
        #expect(try await narrowing.value == .detached)
        #expect(settled.withLock { $0 } == AppliedEgress(policy: .open, revision: 3))
        #expect(machine.linkSteps == ["detach", "attach", "detach"])
        let status = await runner.egressStatus()
        #expect(status.policy == .blocked)
        #expect(status.run == .detached)
        machine.finish(with: .stopped)
        await run.value
    }

    // A detached save resumed as open stays off when a change during its restore detached it.
    @Test func attachesNoRestoredRunBlockedDuringItsRestore() async throws {
        var spec = Self.spec()
        spec.savedState = .snapshot(URL(filePath: "/tmp/snapshot", directoryHint: .isDirectory))
        spec.savedNetworkPath = .detached
        engine.holdsStarts = true
        let coordinator = FakeWorkerCoordinator(assignment: MachineAssignment(spec: spec))
        let runner = makeRunner(coordinator, spec: spec)
        let run = Task { await runner.run(MachineAssignment(spec: spec)) }
        try await eventually { engine.machines.first?.linkSteps == ["restore detached"] }
        let machine = try #require(engine.machines.first)
        #expect(try await runner.applyEgress(.blocked) == .detached)
        machine.releaseStart()
        try await eventually { coordinator.reportedStates.contains(.running) }
        #expect(machine.linkSteps == ["restore detached", "detach"])
        #expect(await runner.egressStatus().run == .detached)
        machine.finish(with: .stopped)
        await run.value
    }

    // The filter stops once the machine has, and its last records reach the log and the events before the run ends.
    @Test func stopsTheFilterWithTheRunAfterItsLastRecords() async throws {
        let (_, machine, run, coordinator) = try await running(Self.spec(Self.allowlist))
        #expect(filter.stopCount == 0)
        let addresses = ["8.8.8.8", "9.9.9.9", "1.1.1.1"]
        for address in addresses {
            filter.sendAtStop([
                .connection(
                    transport: "tcp", source: "192.168.65.2", address: address, port: 443, decision: .refused,
                    reason: .noRule, machine: machine.spec.id)
            ])
        }
        machine.finish(with: .stopped)
        await run.value
        #expect(filter.stopCount == 1)
        let logged = log.records(in: Self.logFile).filter { $0.type == .connection }.compactMap(\.address)
        #expect(logged == addresses)
        let blocks = coordinator.events.filter { if case .egressBlocked = $0 { true } else { false } }
        #expect(blocks.count == addresses.count)
    }
}

@Suite struct EgressActivityTests {
    static func refusal(_ address: String) -> EgressRecord {
        .connection(
            transport: "tcp", source: "g", address: address, port: 443, decision: .refused, reason: .noRule,
            machine: VirtualMachineID())
    }

    @Test func coalescesPerDestinationAndPerMinute() {
        var activity = EgressActivity()
        let start = Date(timeIntervalSince1970: 0)
        #expect(activity.take([Self.refusal("1.1.1.1")], at: start, logsTraffic: true).events.count == 1)
        #expect(activity.take([Self.refusal("1.1.1.1")], at: start + 10, logsTraffic: true).events.isEmpty)
        let later = activity.take([Self.refusal("1.1.1.1")], at: start + 31, logsTraffic: true).events
        #expect(later.first?.count == 2)
        var many = EgressActivity()
        let events = (0..<30).flatMap { many.take([Self.refusal("10.0.0.\($0)")], at: start, logsTraffic: true).events }
        #expect(events.count == 20)
    }

    // A guest that picks a new destination for every refusal: past the limit they fold into one counted block, which
    // goes out once the per-minute budget allows.
    @Test func foldsRefusalsPastItsLimitIntoOneBlock() {
        var activity = EgressActivity()
        let start = Date(timeIntervalSince1970: 0)
        let records = (0..<1_200).map { Self.refusal("10.0.\($0 / 250).\($0 % 250)") }
        #expect(activity.take(records, at: start, logsTraffic: true).events.count == 20)
        let later = activity.take([], at: start + 61, logsTraffic: true).events
        #expect(later.map(\.destination) == [EgressActivity.otherDestinations])
        #expect(later.first?.count == 1_200 - 20 - EgressActivity.unsentLimit)
    }

    @Test func keepsTheLast1000() {
        var activity = EgressActivity()
        _ = activity.take((0..<1_200).map { _ in Self.refusal("1.1.1.1") }, at: .now, logsTraffic: false)
        #expect(activity.recent.count == 1_000)
        #expect(activity.recent.last?.seq == 1_200)
    }

    @Test func logsPolicyRecordsOnEveryPath() {
        var activity = EgressActivity()
        let policy = EgressRecord.policy(.blocked, path: .direct, machine: VirtualMachineID())
        let logged = activity.take([policy, Self.refusal("1.1.1.1")], at: .now, logsTraffic: false).logged
        #expect(logged.map(\.type) == [.policy])
    }

    // Open keeps activity in memory, but the Mac's loopback refusals reach the log in every mode (ADR-0153 point 12).
    @Test func logsLoopbackRefusalsInEveryMode() {
        var activity = EgressActivity()
        let machine = VirtualMachineID()
        let records: [EgressRecord] = [
            .connection(
                transport: "udp", source: "192.168.64.2", address: "127.0.0.1", port: 53, decision: .refused,
                reason: .loopback, machine: machine),
            .connection(
                transport: "tcp", source: "192.168.64.2", address: "93.184.215.14", port: 443, decision: .allowed,
                reason: .open, machine: machine),
            .connection(
                transport: "udp", source: "192.168.64.2", address: "224.0.0.251", port: 5353, decision: .refused,
                reason: .link, machine: machine),
        ]
        let (events, logged) = activity.take(records, at: .now, logsTraffic: false)
        #expect(logged.map(\.address) == ["127.0.0.1"])
        #expect(activity.recent.count == 3)
        #expect(Set(events.map(\.reason)) == [.loopback, .link])
    }
}
