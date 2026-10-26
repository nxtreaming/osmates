import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Forwards change through the path of every live setting: osmatesd checks the whole request, the worker binds, and
// osmatesd records (ADR-0084).
extension VirtualMachineSupervisorTests {
    static let web = PortForward(hostPort: 18_080, guestPort: 80)
    static let api = PortForward(hostPort: 18_081, guestPort: 81)
    static let dns = PortForward(transport: .udp, hostPort: 15_353, guestPort: 53)

    @Test func recordsAForwardOfAStoppedMachine() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)

        let statuses = try await supervisor.changeForwards(of: "dev", adding: [Self.web], removing: [])

        #expect(statuses == [ForwardStatus(forward: Self.web, state: .stopped)])
        #expect(try await library.machine(named: "dev").forwards == [Self.web])
        #expect(control.appliedChanges.isEmpty, "no worker runs it")
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero)
        #expect(events.last?.kind == .settingsChanged)
    }

    @Test func changesForwardsOfARunningMachineThenRecordsThem() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web], removing: [])
        try await run(machine, in: supervisor)

        let statuses = try await supervisor.changeForwards(
            of: "dev", adding: [Self.dns, Self.api], removing: [Self.web.key])

        #expect(control.appliedChanges == [.unforward(Self.web.key), .forward(Self.dns), .forward(Self.api)])
        #expect(try await library.machine(named: "dev").forwards == [Self.dns, Self.api])
        #expect(statuses.map(\.forward) == [Self.dns, Self.api] && statuses.allSatisfy { $0.state == .listening })
    }

    @Test func doesNotRecordAForwardTheWorkerRefuses() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        try await run(machine, in: supervisor)
        control.busyPorts = [Self.api.key]

        await #expect {
            _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web, Self.api], removing: [])
        } throws: { error in
            guard case ServiceError.forwardUnavailable(let reason) = error else { return false }
            return reason.contains("127.0.0.1:18081 (tcp) is in use")
                && reason.hasSuffix("These went in before it: forward tcp 18080 to localhost:80.")
        }
        #expect(try await library.machine(named: "dev").forwards == [Self.web])

        await #expect(throws: ServiceError.self) {
            _ = try await supervisor.changeForwards(of: "dev", adding: [Self.api], removing: [])
        }
        #expect(try await library.machine(named: "dev").forwards == [Self.web], "the record is as it was")
    }

    // A Mac port serves one machine at a time. Only here: the integration suite runs one guest at a time.
    @Test func refusesAPortAnotherRunningMachineForwards() async throws {
        let supervisor = makeSupervisor()
        let dev = try await createMachine(in: supervisor)
        _ = try await createMachine("lab", in: supervisor)
        _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web], removing: [])
        try await run(dev, in: supervisor)

        await #expect(throws: ServiceError.invalidForward("Mac port 18080 (tcp) already forwards to dev.")) {
            _ = try await supervisor.changeForwards(of: "lab", adding: [Self.web], removing: [])
        }
        _ = try await supervisor.changeForwards(of: "lab", adding: [Self.dns], removing: [])

        await #expect(throws: ServiceError.invalidForward("Mac port 18080 (tcp) already forwards to dev.")) {
            _ = try await supervisor.changeForwards(of: "lab", adding: [Self.api, Self.web], removing: [])
        }
        #expect(try await library.machine(named: "lab").forwards == [Self.dns], "nothing of the request went in")
    }

    @Test func checksTheWholeRequestFirst() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)

        await #expect(throws: ServiceError.invalidForward(PortForwardError.privilegedPort(80).description)) {
            _ = try await supervisor.changeForwards(
                of: "dev", adding: [Self.web, PortForward(hostPort: 80, guestPort: 80)], removing: [])
        }
        await #expect(
            throws: ServiceError.invalidForward(
                PortForwardError.noSuchForward(Self.api.key, machine: "dev").description)
        ) {
            _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web], removing: [Self.api.key])
        }
        let many = (0..<33).map { PortForward(hostPort: 20_000 + UInt16($0), guestPort: 80) }
        await #expect(throws: ServiceError.invalidForward(PortForwardError.tooMany.description)) {
            _ = try await supervisor.changeForwards(of: "dev", adding: many, removing: [])
        }
        let otherTarget = PortForward(hostPort: Self.web.hostPort, guestPort: 81)
        await #expect(throws: ServiceError.invalidForward(PortForwardError.namedTwice(Self.web.key).description)) {
            _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web, otherTarget], removing: [])
        }
        #expect(try await library.machine(named: "dev").forwards == nil, "nothing went in")
    }

    // Each request is checked in its turn, against what the request before it left.
    @Test func checksAQueuedRequestAgainstTheOneBefore() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        let requests = [20_000, 21_000].map { base in
            (0..<20).map { PortForward(hostPort: UInt16(base + $0), guestPort: 80) }
        }

        let tasks = requests.map { adding in
            Task { try await supervisor.changeForwards(of: "dev", adding: adding, removing: []) }
        }
        var refusals: [ServiceError] = []
        for task in tasks {
            if case .failure(let error) = await task.result, let error = error as? ServiceError {
                refusals.append(error)
            }
        }

        #expect(refusals == [.invalidForward(PortForwardError.tooMany.description)])
        #expect(try await library.machine(named: "dev").forwards?.count == 20, "the refused request left nothing")
    }

    @Test func listsWithoutChanges() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web], removing: [])
        #expect(
            try await supervisor.changeForwards(of: "dev", adding: [], removing: [])
                == [ForwardStatus(forward: Self.web, state: .stopped)])

        try await run(machine, in: supervisor)
        let served = [ForwardStatus(forward: Self.web, state: .unavailable("in use"), connections: 0, dropped: 2)]
        control.forwardStatuses = served
        #expect(try await supervisor.changeForwards(of: "dev", adding: [], removing: []) == served)
        #expect(control.appliedChanges.isEmpty)
    }

    @Test func infoListsForwardsRunningAndStopped() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        #expect(try await supervisor.info(of: "dev").forwards == nil)
        _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web], removing: [])
        #expect(try await supervisor.info(of: "dev").forwards == [ForwardStatus(forward: Self.web, state: .stopped)])

        try await run(machine, in: supervisor)
        let served = [ForwardStatus(forward: Self.web, state: .listening, connections: 3)]
        control.forwardStatuses = served
        #expect(try await supervisor.info(of: "dev").forwards == served)
    }

    // A spec file's machine takes forwards through its worker only while it runs (ADR-0084 point 8).
    @Test func changesASpecFileMachineOnlyWhileItRuns() async throws {
        let supervisor = makeSupervisor()
        let spec = Fixtures.spec()
        _ = try await supervisor.start(spec)
        _ = try await supervisor.checkIn(spec.id, worker: 4242, control: control)
        try await supervisor.report(.running, detail: nil, for: spec.id)

        let statuses = try await supervisor.changeForwards(of: spec.name, adding: [Self.web], removing: [])

        #expect(control.appliedChanges == [.forward(Self.web)])
        #expect(statuses.map(\.forward) == [Self.web] && statuses.allSatisfy { $0.state == .listening })
        try await supervisor.report(.stopped, detail: nil, for: spec.id)
        await #expect(throws: ServiceError.noSuchMachine(spec.name)) {
            _ = try await supervisor.changeForwards(of: spec.name, adding: [Self.api], removing: [])
        }
        #expect(control.appliedChanges == [.forward(Self.web)], "a stopped worker is asked nothing")
    }

    // `vm clone` and the clone a throwaway run makes (ADR-0033 points 3 and 7).
    @Test func clonesAndThrowawayRunsGetNoForwards() async throws {
        let supervisor = makeSupervisor()
        _ = try await createMachine(in: supervisor)
        _ = try await supervisor.changeForwards(of: "dev", adding: [Self.web], removing: [])

        let clone = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "dev-copy"))
        let run = try await supervisor.cloneMachine(
            CloneRequest(source: "dev", name: "dev-run", isEphemeral: true, clipboard: .off, shares: []))

        #expect(clone.forwards == nil && run.forwards == nil)
        #expect(try await library.machine(named: "dev-copy").forwards == nil)
        #expect(try await library.machine(named: "dev-run").forwards == nil)
        #expect(try await library.machine(named: "dev").forwards == [Self.web])
    }

    @Test func opensAGuestStreamThroughTheWorker() async throws {
        let supervisor = makeSupervisor()
        let machine = try await createMachine(in: supervisor)
        await #expect(throws: ServiceError.self) { _ = try await supervisor.openGuestStream(of: "dev", port: 22) }
        try await run(machine, in: supervisor)

        let stream = try await supervisor.openGuestStream(of: "dev", port: 22)

        #expect(control.guestStreams == [22])
        var status = stat()
        #expect(fstat(stream.fileDescriptor, &status) == 0 && status.st_mode & S_IFMT == S_IFSOCK)
        control.refuseGuestStreams(with: .guestConnectFailed(.refused, "nothing listens on localhost:22 in the guest"))
        await #expect(throws: ServiceError.guestConnectFailed(.refused, "nothing listens on localhost:22 in the guest"))
        {
            _ = try await supervisor.openGuestStream(of: "dev", port: 22)
        }
    }
}
