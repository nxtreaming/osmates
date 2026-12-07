import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// What osmatesd answers programs in a guest, in decision 9's order (ADR-0131).
@Suite(.timeLimit(.minutes(1))) struct GuestHostRequestsTests {
    let world = AgentWorld()
    let audit = FakeAuditRecorder()

    var supervisor: VirtualMachineSupervisor { world.supervisor }

    func requests(
        summary: Duration = .milliseconds(50), followers: Duration = .seconds(10),
        clock: any Clock<Duration> = ContinuousClock()
    ) async -> GuestHostRequests {
        let requests = GuestHostRequests(
            supervisor: supervisor, library: world.library, gate: world.updateGate, access: world.access, audit: audit,
            timing: GuestHostRequests.Timing(
                answerWait: .seconds(3), followersWait: followers, refusalSummary: summary, clock: clock))
        await supervisor.answerGuests(with: requests)
        return requests
    }

    static func call(_ action: GuestHostAction, account: String = "root") -> GuestHostCall {
        let id = String(UUID().uuidString.filter(\.isHexDigit).prefix(32))
        return GuestHostCall(
            id: GuestHostCallID(id)!, action: action,
            caller: GuestCaller(account: account, accountID: "0", processID: 4120, image: "tool", isAdministrator: true)
        )
    }

    func running() async throws -> MachineConfiguration {
        let machine = try await world.machine()
        try await world.run(machine)
        return machine
    }

    func allow() async throws {
        _ = try await world.person.grant(
            GrantRequest(client: GuestClient.name, target: .machine("dev"), scopes: [.snapshots], duration: .always))
    }

    func ask(_ action: GuestHostAction, worker: Int32 = 7, on machine: MachineConfiguration) async throws
        -> GuestHostAnswer?
    {
        try await supervisor.guestAsks(Self.call(action), worker: worker, for: machine.id)
    }

    func events(of machine: MachineConfiguration) async throws -> [VirtualMachineEvent.Kind] {
        try await supervisor.events(after: nil, of: machine.name, waiting: .zero).map(\.kind)
    }

    // What a refusal of osmatesd's says, as the program reads it.
    static func refusal(_ error: ServiceError) -> GuestHostAnswer {
        .refused(GuestHostRequests.words(of: error))
    }

    static let updating = refusal(.updatePending("what it runs"))

    func restartEvents(of machine: MachineConfiguration) async throws -> [String] {
        try await events(of: machine).compactMap {
            if case .guestRequest("restart", _, let outcome) = $0 { outcome } else { nil }
        }
    }

    // A restart the program was answered for, stopped and waiting for its worker to end.
    func restartAsked(on machine: MachineConfiguration) async throws {
        #expect(try await ask(.restart, on: machine) == nil)
        #expect(world.control.guestAnswers.withLock { $0.last?.1 } == GuestHostAnswer(.done, "Restarting dev."))
        try await eventually(timeout: .seconds(10)) { world.control.stopCount > 0 }
    }

    @Test func aCallFromAWorkerThatIsNotTheMachinesIsRejected() async throws {
        _ = await requests()
        let machine = try await running()
        await #expect(throws: ServiceError.self) { try await ask(.status, worker: 8, on: machine) }
    }

    @Test func statusWithTheSwitchOffAnswersAllowedFalseWithTheStrippedNoticeAndRecordsNothing() async throws {
        _ = await requests()
        let machine = try await running()
        let revert = GuestNotice.Revert(
            snapshot: UUID(), name: "secret", takenAt: .now, includesMemory: false, at: .now, by: .person, booted: true)
        _ = try await world.library.changeGuestNotice(of: machine.id) { $0.reverted(revert) }

        let answer = try #require(try await ask(.status, on: machine))

        #expect(answer.status == .done && answer.result?.allowed == false)
        #expect(answer.result?.notice?.revert?.name == nil && answer.result?.notice?.revert?.snapshot == nil)
        #expect(answer.result?.notice?.sequence == 1)
        #expect(!answer.message.contains("secret"))
        #expect(audit.entries.isEmpty)
    }

    // The summary's wait passes on a clock only the test moves.
    @Test func withTheSwitchOffTenRefusalsWriteNoCallAndOneEvent() async throws {
        let clock = ManualClock()
        _ = await requests(clock: clock)
        let machine = try await running()
        for _ in 0..<10 {
            let answer = try #require(try await ask(.snapshot(name: "t1", memory: false), on: machine))
            #expect(answer == .refused(GuestHostWords.switchOff("dev")))
        }
        try await eventually { clock.sleepers == 1 }
        clock.advance(by: .milliseconds(49))
        #expect(clock.sleepers == 1, "not before the summary's time")
        clock.advance(by: .milliseconds(1))
        try await eventually(timeout: .seconds(10)) {
            try await events(of: machine).contains { $0 == .guestRequestsRefused(count: 10) }
        }
        #expect(audit.calls.isEmpty)
        #expect(
            try await events(of: machine).filter { if case .guestRequestsRefused = $0 { true } else { false } }.count
                == 1)
    }

    @Test func aSpecFilesMachineRefusesAsATemporaryOneDoes() async throws {
        _ = await requests()
        var spec = VirtualMachineSpec(
            name: "dev", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")),
            display: DisplaySpec(width: 1024, height: 768))
        spec.id = VirtualMachineID()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 7, control: world.control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        let snapshot = try await supervisor.guestAsks(
            Self.call(.snapshot(name: "t1", memory: false)), worker: 7, for: spec.id)
        let status = try #require(try await supervisor.guestAsks(Self.call(.status), worker: 7, for: spec.id))

        #expect(snapshot == .refused(GuestHostWords.notALibraryMachine))
        #expect(status.result?.allowed == false && status.result?.notice == nil)
        #expect(audit.calls.isEmpty)
    }

    @Test func temporaryAndSpecFileMachinesRefuseTheSameWay() async throws {
        _ = await requests()
        var machine = try await running()
        machine.isEphemeral = true
        try await world.store.update(machine)
        #expect(try await ask(.list, on: machine) == .refused(GuestHostWords.notALibraryMachine))
        await #expect(throws: ServiceError.self) {
            try await world.person.grant(
                GrantRequest(client: GuestClient.name, target: .machine("dev"), scopes: [.snapshots], duration: .always)
            )
        }
        #expect(audit.calls.isEmpty)
    }

    @Test func listIsNotRecordedAndShowsOnlyTheGuests() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await supervisor.createSnapshot(of: "dev", named: "person", includingMemory: false)
        let taken = try #require(try await ask(.snapshot(name: "t1", memory: false), on: machine))
        #expect(taken.status == .done, "\(taken.message)")
        let calls = audit.calls.count

        let listed = try #require(try await ask(.list, on: machine))

        #expect(listed.result?.snapshots?.map(\.name) == ["t1"])
        #expect(audit.calls.count == calls)
    }

    @Test func aTrailFailureRefusesWithAuditUnavailable() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        audit.refuseAgents("the disk is full")
        let answer = try #require(try await ask(.snapshot(name: "t1", memory: false), on: machine))
        #expect(answer.status == .refused && answer.message.contains("the disk is full"))
        #expect(try await supervisor.snapshotRecords(of: "dev").isEmpty)
    }

    @Test func recordsTheCallByTheGuestWithItsProcessAndNoSession() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await ask(.snapshot(name: "t1", memory: false), on: machine)
        let call = try #require(audit.calls.first)
        #expect(call.by.kind == .guest && call.by.client == "root" && call.by.session == nil)
        #expect(call.call.op == "guest.snapshot" && call.call.detail["guestProcess"] == AuditValue("tool (4120)"))
        #expect(audit.results.first?.result == .ok)
        #expect(try await events(of: machine).contains { if case .guestRequest = $0 { true } else { false } })
    }

    @Test func aHeldLeaseRefusesRevertAndRestartNamingTheClientAndLetsSnapshotThrough() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        world.processes.run(500, startedAt: Date(timeIntervalSince1970: 500), parent: 1)
        let holder = LeaseHolder(
            session: .process(world.processes.owner(500)!), clientKey: "k", name: "claude-code",
            displayName: "“claude-code” by Anthropic PBC")
        _ = try await supervisor.takeControl(of: machine.id, for: holder, takingSnapshot: false)

        let words = GuestHostWords.leaseHeld("dev", by: "“claude-code” by Anthropic PBC")
        #expect(try await ask(.revert(snapshot: "t1"), on: machine) == .refused(words))
        #expect(try await ask(.restart, on: machine) == .refused(words))
        #expect(try await ask(.snapshot(name: "t1", memory: false), on: machine)?.status == .done)
    }

    @Test func aPersonsSnapshotIsNotTheGuestsAndItsNameIsFree() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        let persons = try await supervisor.createSnapshot(of: "dev", named: "t1", includingMemory: false)

        #expect(
            try await ask(.revert(snapshot: persons.id.uuidString), on: machine)
                == .refused(GuestHostWords.noGuestSnapshot(persons.id.uuidString, of: "dev")))
        #expect(try await ask(.snapshot(name: "t1", memory: false), on: machine)?.status == .done)
        #expect(
            try await ask(.snapshot(name: "t1", memory: false), on: machine)
                == .refused(GuestHostWords.nameInUse("t1", of: "dev")))
    }

    @Test func aSnapshotTakesOriginGuestAndPrunesOnlyGuestsPastKeep() async throws {
        _ = await requests()
        var machine = try await running()
        try await allow()
        machine = try await world.library.machine(named: "dev")
        machine.snapshotPolicy.keep = 1
        try await world.store.update(machine)
        let persons = try await supervisor.createSnapshot(of: "dev", named: "person", includingMemory: false)

        _ = try await ask(.snapshot(name: "a", memory: false), on: machine)
        let second = try #require(try await ask(.snapshot(name: nil, memory: false), on: machine))

        let records = try await supervisor.snapshotRecords(of: "dev")
        #expect(records.contains { $0.id == persons.id })
        #expect(records.takenByGuest.count == 1)
        #expect(records.takenByGuest.first?.name.hasPrefix("Asked by root, ") == true)
        #expect(records.takenByGuest.first?.origin == .guest(account: "root"))
        #expect(second.result?.deleted?.map(\.name) == ["a"])
    }

    @Test func theRoomRuleRefuses() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        await world.store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 40 << 30), of: machine.id)
        await world.store.setVolume(LibraryVolume(name: "Macintosh HD", available: 50 << 30, free: 44 << 30))
        let answer = try #require(try await ask(.snapshot(name: "t1", memory: false), on: machine))
        #expect(answer.status == .refused && answer.message.contains("dev's disk as it is now (40 GiB)"))
    }

    @Test func aStartingMachineIsNotRunning() async throws {
        _ = await requests()
        let machine = try await world.machine()
        try await allow()
        _ = try await supervisor.startMachine(named: "dev")
        _ = try await supervisor.checkIn(machine.id, worker: 7, control: world.control)
        let answer = try #require(try await ask(.snapshot(name: "t1", memory: false), on: machine))
        #expect(answer == .refused(GuestHostWords.notRunning("dev")), "starting is not running")
    }

    @Test func aMachineTheSupervisorRevertsRefuses() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await supervisor.createSnapshot(of: "dev", named: "p1", includingMemory: false)
        let revert = Task { try await supervisor.revert("dev", to: "p1") }
        try await eventually(timeout: .seconds(10)) { world.control.powerOffCount > 0 }

        #expect(
            try await ask(.snapshot(name: "t1", memory: false), on: machine)
                == Self.refusal(.machineBeingReverted("dev")))

        world.launcher.exit(7)
        _ = try await revert.value
    }

    @Test func aRestartUnderWayRefusesTheNextRequestThenRecordsItsRestart() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        try await restartAsked(on: machine)

        #expect(
            try await ask(.snapshot(name: "t1", memory: false), on: machine)
                == .refused(GuestHostWords.restarting("dev")))

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)
        try await eventually(timeout: .seconds(10)) { try await restartEvents(of: machine) == ["restarted"] }
        #expect(world.launcher.launched.count == 2)
    }

    @Test func anUpdateRefusesRevertAndRestartBeforeTheirAnswerAndLetsASnapshotThrough() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await ask(.snapshot(name: "t1", memory: false), on: machine)
        world.updateGate.startDraining()

        #expect(try await ask(.revert(snapshot: "t1"), on: machine) == Self.updating)
        #expect(try await ask(.restart, on: machine) == Self.updating)
        #expect(try await ask(.snapshot(name: "t2", memory: false), on: machine)?.status == .done)
        #expect(world.control.guestAnswers.withLock { $0.isEmpty })
        #expect(world.control.stopCount == 0 && world.control.powerOffCount == 0)
        #expect(try await restartEvents(of: machine).isEmpty, "nothing failed after an answer")
    }

    @Test func aRestartWhoseStartIsRefusedAfterItsAnswerSaysWhyInAnEvent() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        try await restartAsked(on: machine)
        world.updateGate.startDraining()

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)

        try await eventually(timeout: .seconds(10)) {
            try await restartEvents(of: machine) == ["its start failed: \(Self.updating.message)"]
        }
        #expect(world.launcher.launched.count == 1)
        #expect(audit.results.last?.result == .ok, "the call had its answer")
    }

    @Test func aRestartAnotherRequestCancelsAfterItsAnswerRecordsNoRestart() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        try await restartAsked(on: machine)

        _ = try? await supervisor.stop(machine.id, force: true, workspace: .take, discardingMemory: false)
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)

        try await Task.sleep(for: .milliseconds(600))
        #expect(try await restartEvents(of: machine).isEmpty)
        #expect(world.launcher.launched.count == 1)
    }

    @Test func aRevertsRequestReturnsOnceTheAnswerIsDeliveredWhileTheRevertGoesOn() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await ask(.snapshot(name: "t1", memory: false), on: machine)

        let answer = try await ask(.revert(snapshot: "t1"), on: machine)

        #expect(answer == nil)
        let delivered = try #require(world.control.guestAnswers.withLock { $0.last?.1 })
        #expect(delivered.message.hasPrefix("Reverting dev to t1."))
        world.launcher.exit(7)
        try await eventually(timeout: .seconds(10)) {
            try await world.library.machine(named: "dev").guestNotice?.revert?.by == .guest
        }
        let records = try await supervisor.snapshotRecords(of: "dev")
        #expect(records.contains { $0.origin.kind == .beforeGuestRevert })
    }

    @Test func aRevertReturnsTheRefusalWhenTheSaveFirstFails() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await ask(.snapshot(name: "t1", memory: false), on: machine)
        await world.store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 40 << 30), of: machine.id)
        await world.store.setVolume(LibraryVolume(name: "Macintosh HD", available: 50 << 30, free: 44 << 30))

        let answer = try #require(try await ask(.revert(snapshot: "t1"), on: machine))

        #expect(answer.status == .refused && answer.message.contains("could not be saved first"))
        #expect(world.control.guestAnswers.withLock { $0.isEmpty })
        #expect(world.control.powerOffCount == 0)
    }

    // `sh` running `command`, followed from the Mac to its exit as `vm exec --json` follows it.
    func follow(_ command: String, on machine: MachineConfiguration) async throws
        -> (program: String, follower: Task<GuestCommandResult, any Error>)
    {
        world.control.guest.endless = ["sh"]
        let followed = try await supervisor.startFollowing(
            GuestProcessRequest(["sh", "-c", command]), in: machine.id, machine: machine.name)
        let program = try #require(world.control.guest.startedProcesses.last)
        return (program, Task { try await followed.complete(input: nil, outputLimit: 1024) })
    }

    // A follower whose program goes with the machine hears why.
    func expectLost(_ follower: Task<GuestCommandResult, any Error>) async {
        let error = await #expect(throws: ServiceError.self) { _ = try await follower.value }
        switch error {
        case .machineStopping?, .guestProcessLost?:
            break
        default:
            Issue.record("\(String(describing: error))")
        }
    }

    @Test func aRevertLetsTheProgramThatAskedReportItsExit() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await ask(.snapshot(name: "t1", memory: false), on: machine)
        let (program, follower) = try await follow("sudo osmates-agent host revert t1", on: machine)

        #expect(try await ask(.revert(snapshot: "t1"), on: machine) == nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(world.control.powerOffCount == 0, "the machine went while its program ran")
        world.control.guest.end(program, exitCode: 0, output: Data("Reverting dev to t1.".utf8))

        let result = try await follower.value
        let exited = ContinuousClock.now
        #expect(result.exitCode == 0 && result.standardOutput == Data("Reverting dev to t1.".utf8))
        try await eventually(timeout: .seconds(10)) { world.control.powerOffCount == 1 }
        #expect(ContinuousClock.now - exited < .seconds(2), "the revert waited on for a program whose exit was read")
        let order = world.control.guestOrder.withLock { $0 }
        #expect(order.suffix(2) == ["answerGuest", "powerOff"], "\(order)")
        world.launcher.exit(7)
        try await eventually(timeout: .seconds(10)) {
            try await world.library.machine(named: "dev").guestNotice?.revert?.by == .guest
        }
    }

    @Test func aRestartLetsTheProgramThatAskedReportItsExit() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        let (program, follower) = try await follow("sudo osmates-agent host restart", on: machine)

        #expect(try await ask(.restart, on: machine) == nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(world.control.stopCount == 0, "the machine stopped while its program ran")
        world.control.guest.end(program, exitCode: 0, output: Data("Restarting dev.".utf8))

        #expect(try await follower.value.exitCode == 0)
        let exited = ContinuousClock.now
        try await eventually(timeout: .seconds(10)) { world.control.stopCount > 0 }
        #expect(ContinuousClock.now - exited < .seconds(2), "the restart waited on for a program whose exit was read")
        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        world.launcher.exit(7)
        try await eventually(timeout: .seconds(10)) { try await restartEvents(of: machine) == ["restarted"] }
    }

    @Test func aProgramThatRunsOnHoldsTheRevertOnlyToItsBound() async throws {
        _ = await requests(followers: .milliseconds(300))
        let machine = try await running()
        try await allow()
        _ = try await ask(.snapshot(name: "t1", memory: false), on: machine)
        let (_, follower) = try await follow("sleep infinity", on: machine)

        let asked = ContinuousClock.now
        #expect(try await ask(.revert(snapshot: "t1"), on: machine) == nil)
        try await eventually(timeout: .seconds(10)) { world.control.powerOffCount == 1 }
        let held = ContinuousClock.now - asked
        #expect(held >= .milliseconds(300) && held < .seconds(2), "the machine went \(held) after the call")
        await expectLost(follower)
        world.launcher.exit(7)
        try await eventually(timeout: .seconds(10)) {
            try await world.library.machine(named: "dev").guestNotice?.revert?.by == .guest
        }
    }

    // Without the answer the caller never ends, so nothing is waited for.
    @Test func anAnswerThatWasNotDeliveredWaitsForNoProgram() async throws {
        _ = await requests()
        let machine = try await running()
        try await allow()
        _ = try await ask(.snapshot(name: "t1", memory: false), on: machine)
        world.control.guestAnswerDelivers.withLock { $0 = false }
        let (_, follower) = try await follow("sleep infinity", on: machine)

        #expect(try await ask(.revert(snapshot: "t1"), on: machine) == nil)
        let answered = ContinuousClock.now
        try await eventually(timeout: .seconds(10)) { world.control.powerOffCount == 1 }
        #expect(ContinuousClock.now - answered < .seconds(2))
        await expectLost(follower)
        world.launcher.exit(7)
        try await eventually(timeout: .seconds(10)) {
            try await world.library.machine(named: "dev").guestNotice?.revert?.by == .guest
        }
    }
}
