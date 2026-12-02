import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// osmatesd's side of a device's view: a running machine with a display, at most 2 views, the worker's socket handed
// back, and each view's start and end in the trail by the device (ADR-0174 point 1).
extension VirtualMachineSupervisorTests {
    static let studio = DeviceReference(
        id: RemoteDeviceID("mac-0123456789ab") ?? RemoteDeviceID(), name: "Studio",
        fingerprint: DeviceFingerprint(spki: Data("studio".utf8)))

    static let phone = DeviceReference(
        id: RemoteDeviceID("key-0123456789ab") ?? RemoteDeviceID(), name: "iPhone",
        fingerprint: DeviceFingerprint(spki: Data("phone".utf8)))

    func viewingSupervisor(_ audit: FakeAuditRecorder) -> VirtualMachineSupervisor {
        VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100, version: "1.0", audit: audit)
    }

    func viewedMachine(_ supervisor: VirtualMachineSupervisor, display: Bool = true) async throws
        -> MachineConfiguration
    {
        let machine = try await supervisor.createMachine(
            MachineRequest(
                name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                display: display ? DisplaySpec(width: 1280, height: 800) : nil))
        return machine
    }

    func viewSessions(_ audit: FakeAuditRecorder) -> [(opened: Bool, detail: [String: AuditValue])] {
        audit.entries.compactMap { entry in
            guard case .session(let actor, let opened, let detail) = entry, actor == AuditActor(device: Self.studio),
                detail["route"] == AuditValue("/v1/view")
            else { return nil }
            return (opened, detail)
        }
    }

    @Test func aViewOpensOnARunningMachineWithADisplayThroughItsWorker() async throws {
        let audit = FakeAuditRecorder()
        let supervisor = viewingSupervisor(audit)
        let machine = try await viewedMachine(supervisor)
        await #expect(throws: ServiceError.remoteViewUnavailable(machine: "dev", reason: .notRunning)) {
            _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        }
        try await run(machine, in: supervisor)

        let (opened, socket) = try await supervisor.openRemoteView(of: "dev", for: Self.studio)

        var status = stat()
        #expect(fstat(socket.fileDescriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK)
        #expect(control.openedViews.withLock { $0.map(\.0) } == [opened.view])
        #expect(control.openedViews.withLock { $0.map(\.1) } == ["Studio"])
        let sessions = viewSessions(audit)
        #expect(sessions.map(\.opened) == [true])
        #expect(sessions.first?.detail["view"] == AuditValue(opened.view.uuidString))
        #expect(sessions.first?.detail["machineName"] == AuditValue("dev"))
    }

    @Test func aMachineWithoutADisplayIsNotViewed() async throws {
        let supervisor = viewingSupervisor(FakeAuditRecorder())
        let machine = try await viewedMachine(supervisor, display: false)
        try await run(machine, in: supervisor)

        await #expect(throws: ServiceError.remoteViewUnavailable(machine: "dev", reason: .noDisplay)) {
            _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        }
        #expect(control.openedViews.withLock { $0.isEmpty })
    }

    // The slot is taken before the worker answers, so two opens at once never make a third.
    @Test func aMachineHasAtMostTwoViewsAndAnEndedOneGivesItsPlaceBack() async throws {
        let audit = FakeAuditRecorder()
        let supervisor = viewingSupervisor(audit)
        let machine = try await viewedMachine(supervisor)
        try await run(machine, in: supervisor)
        control.holdViews()
        let first = Task { try await supervisor.openRemoteView(of: "dev", for: Self.studio) }
        let second = Task { try await supervisor.openRemoteView(of: "dev", for: Self.studio) }
        try await eventually { await supervisor.remoteViewCount(of: machine.id) == 2 }

        await #expect(throws: ServiceError.remoteViewUnavailable(machine: "dev", reason: .tooManyViews)) {
            _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        }
        control.releaseViews()
        let view = try await first.value.opened.view
        _ = try await second.value

        try await supervisor.remoteViewEnded(view, .closed, worker: 7, for: machine.id)

        #expect(await supervisor.remoteViewCount(of: machine.id) == 1)
        let ends = viewSessions(audit).filter { !$0.opened }
        #expect(ends.count == 1 && ends.first?.detail["end"] == AuditValue("closed"))
        _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        // Another worker's word changes nothing.
        await #expect(throws: ServiceError.self) {
            try await supervisor.remoteViewEnded(view, .closed, worker: 8, for: machine.id)
        }
    }

    // A browser's passkey is a device as a paired Mac is: its view counts toward the machine's 2, recorded by it.
    @Test func aPasskeysViewCountsWithAPairedMacsAndIsRecordedByThePasskey() async throws {
        let audit = FakeAuditRecorder()
        let supervisor = viewingSupervisor(audit)
        let machine = try await viewedMachine(supervisor)
        try await run(machine, in: supervisor)
        _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        let (opened, _) = try await supervisor.openRemoteView(of: "dev", for: Self.phone)

        await #expect(throws: ServiceError.remoteViewUnavailable(machine: "dev", reason: .tooManyViews)) {
            _ = try await supervisor.openRemoteView(of: "dev", for: Self.phone)
        }
        #expect(control.openedViews.withLock { $0.map(\.1) } == ["Studio", "iPhone"])
        try await supervisor.remoteViewEnded(opened.view, .closed, worker: 7, for: machine.id)
        let phone = audit.entries.compactMap { entry -> Bool? in
            guard case .session(let actor, let opened, let detail) = entry, actor == AuditActor(device: Self.phone),
                detail["route"] == AuditValue("/v1/view")
            else { return nil }
            return opened
        }
        #expect(phone == [true, false])
        #expect(viewSessions(audit).map(\.opened) == [true])
    }

    // A stop while the worker opens the view gives the slot back; the trail gets neither the view's start nor its end.
    @Test func aStopWhileTheWorkerOpensTheViewLeavesNoEndWithoutAStart() async throws {
        let audit = FakeAuditRecorder()
        let supervisor = viewingSupervisor(audit)
        let machine = try await viewedMachine(supervisor)
        try await run(machine, in: supervisor)
        control.holdViews()
        let opening = Task { try await supervisor.openRemoteView(of: "dev", for: Self.studio) }
        try await eventually { control.viewHold.withLock { $0.waiting.count } == 1 }

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually { await supervisor.remoteViewCount(of: machine.id) == 0 }
        control.releaseViews()

        await #expect(throws: ServiceError.remoteViewUnavailable(machine: "dev", reason: .notRunning)) {
            _ = try await opening.value
        }
        #expect(viewSessions(audit).isEmpty)
    }

    // Only views the worker opened count, in their order (ADR-0174).
    @Test func whoViewsAMachineIsReadUntilItChanges() async throws {
        let supervisor = viewingSupervisor(FakeAuditRecorder())
        let machine = try await viewedMachine(supervisor)
        try await run(machine, in: supervisor)
        let none = try await supervisor.viewers(after: nil, waiting: .zero)
        #expect(none.machines.isEmpty)

        let (first, _) = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        _ = try await supervisor.openRemoteView(of: "dev", for: Self.phone)
        let both = try await supervisor.viewers(after: none.sequence, waiting: .seconds(5))
        #expect(both.devices(of: machine.id) == [Self.studio, Self.phone])
        #expect(both.sequence > none.sequence)

        let unchanged = try await supervisor.viewers(after: both.sequence, waiting: .milliseconds(200))
        #expect(unchanged == both)

        let waiting = Task { try await supervisor.viewers(after: both.sequence, waiting: .seconds(20)) }
        try await supervisor.remoteViewEnded(first.view, .closed, worker: 7, for: machine.id)
        let after = try await waiting.value
        #expect(after.devices(of: machine.id) == [Self.phone])

        control.holdViews()
        let opening = Task { try await supervisor.openRemoteView(of: "dev", for: Self.studio) }
        try await eventually { await supervisor.remoteViewCount(of: machine.id) == 2 }
        #expect(try await supervisor.viewers(after: nil, waiting: .zero) == after)
        control.releaseViews()
        _ = try await opening.value
        #expect(try await supervisor.viewers(after: nil, waiting: .zero).devices(of: machine.id).count == 2)

        try await supervisor.report(.stopped, detail: nil, for: machine.id)
        try await eventually { try await supervisor.viewers(after: nil, waiting: .zero).machines.isEmpty }
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.viewers(after: nil, waiting: .seconds(31))
        }
    }

    @Test func aRefusedOpenGivesItsSlotBackAndAStopEndsEveryView() async throws {
        let audit = FakeAuditRecorder()
        let supervisor = viewingSupervisor(audit)
        let machine = try await viewedMachine(supervisor)
        try await run(machine, in: supervisor)
        control.viewRefusal.withLock { $0 = .remoteViewUnavailable(machine: "dev", reason: .notRunning) }
        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        }
        #expect(await supervisor.remoteViewCount(of: machine.id) == 0)
        control.viewRefusal.withLock { $0 = nil }
        _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)
        _ = try await supervisor.openRemoteView(of: "dev", for: Self.studio)

        try await supervisor.report(.stopped, detail: nil, for: machine.id)

        try await eventually { viewSessions(audit).filter { !$0.opened }.count == 2 }
        #expect(
            viewSessions(audit).filter { !$0.opened }.allSatisfy { $0.detail["end"] == AuditValue("machineStopped") })
        #expect(await supervisor.remoteViewCount(of: machine.id) == 0)
    }
}
