import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// What the supervisor tells the recorder and serves it: events, the lease's start, a machine's setting and lease, and
// whether the window says the session is recorded (ADR-0101).
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorRecordingTests {
    let world = AgentWorld()
    let recording = FakeSessionRecording()

    var supervisor: VirtualMachineSupervisor { world.supervisor }

    func holder(_ process: Int32 = 500) -> LeaseHolder {
        world.processes.run(process, startedAt: Date(timeIntervalSince1970: Double(process)), parent: 1)
        let session = world.processes.owner(process) ?? MachineOwner(processIdentifier: process, startedAt: .now)
        return LeaseHolder(session: session, clientKey: "claude", name: "claude", displayName: "“claude”")
    }

    func recorded(_ machine: MachineConfiguration) async throws -> MachineConfiguration {
        var machine = machine
        machine.recording = .on
        try await world.store.update(machine)
        return machine
    }

    @Test func notesStateDeletedSettingsAndControlEvents() async throws {
        await supervisor.record(with: recording)
        let machine = try await world.machine()
        try await world.run(machine)
        _ = try await supervisor.change(.recording(.on), of: machine.name)
        _ = try await supervisor.takeControl(of: machine.id, for: holder())
        try await supervisor.releaseControl(of: machine.id, by: holder().session)
        _ = try await world.machine("web")
        try await supervisor.deleteMachine(named: "web")
        let kinds = recording.notes.map(\.kind)
        #expect(kinds.contains(.created) && kinds.contains(.settingsChanged) && kinds.contains(.deleted))
        #expect(kinds.contains(.controlStarted(holder: "“claude”")))
        #expect(kinds.contains { if case .controlEnded = $0 { true } else { false } })
        #expect(kinds.contains { if case .state = $0 { true } else { false } })
        #expect(kinds.allSatisfy { $0.concernsRecordings }, "\(kinds)")
    }

    @Test func awaitsTheRecorderWhenALeaseStarts() async throws {
        await supervisor.record(with: recording)
        let machine = try await recorded(try await world.machine())
        try await world.run(machine)
        let lease = try await supervisor.takeControl(of: machine.id, for: holder())
        guard
            case .leaseStarted(let started, let screen)? = recording.entries.last(where: {
                if case .leaseStarted = $0 { true } else { false }
            })
        else {
            Issue.record("\(recording.entries)")
            return
        }
        #expect(started == lease && screen)
        let began = try #require(world.control.begunControls.last)
        #expect(began.recorded)

        // A lease that starts paused throws before any screen of OSMates' own.
        try await supervisor.releaseControl(of: machine.id, by: holder().session)
        world.control.personUsedWindowRecently()
        let count = recording.entries.count
        await #expect(throws: ServiceError.self) { try await supervisor.takeControl(of: machine.id, for: holder(501)) }
        #expect(!recording.entries.dropFirst(count).contains { if case .leaseStarted = $0 { true } else { false } })
    }

    @Test func servesTheLeaseOfAMachine() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        #expect(await supervisor.lease(of: machine.id) == nil)
        let lease = try await supervisor.takeControl(of: machine.id, for: holder())
        #expect(await supervisor.lease(of: machine.id) == lease)
    }

    @Test func servesARecordedMachineByNameAfterItStops() async throws {
        let machine = try await recorded(try await world.machine())
        let found = try #require(await supervisor.recorded(AuditMachine(name: machine.name)))
        #expect(
            found.id == machine.id && found.setting == .on && found.width == 1280 && found.engine == .virtualization)
        #expect(await supervisor.recorded(AuditMachine(name: machine.id.description))?.id == machine.id)
        #expect(await supervisor.recorded(AuditMachine(id: machine.id))?.name == machine.name)
        #expect(await supervisor.recorded(AuditMachine(name: "nope")) == nil)
    }

    @Test func sendsTheRecordedFlagInControlState() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        _ = try await supervisor.takeControl(of: machine.id, for: holder())
        #expect(world.control.begunControls.last?.recorded == false)
        _ = try await supervisor.change(.recording(.on), of: machine.name)
        #expect(world.control.shownControls.last??.recorded == true, "the window says it at once")
    }
}
