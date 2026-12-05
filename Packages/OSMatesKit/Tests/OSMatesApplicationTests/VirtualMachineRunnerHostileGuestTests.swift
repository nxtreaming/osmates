import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The runner with an agent that says the worst it can: its words reach events, statuses and results only as guest
// pieces or at GuestFields' paths, and never a machine's detail or a verification's evidence (ADR-0102).
extension VirtualMachineRunnerTests {
    static func encoded(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.userInfo[HostText.formKey] = HostText.Form.marked
        return try encoder.encode(value)
    }

    // GuestFields' paths under one key of MachineInfo, for that value alone.
    static func paths(under key: String) -> [GuestPath] {
        GuestFields.machineInfo.compactMap { path in
            path.keys.first == key ? GuestPath(path.keys.dropFirst().joined(separator: ".")) : nil
        }
    }

    static func problems(_ coordinator: FakeWorkerCoordinator) throws -> [String] {
        var problems: [String] = []
        for event in coordinator.events {
            let json = try encoded(
                VirtualMachineEvent(sequence: 1, machine: VirtualMachineID(), name: "vm", kind: event))
            problems += GuestMarkupScan.problems(inEncoded: json, guestPaths: GuestFields.event)
        }
        for report in coordinator.reports
        where report.detail?.localizedCaseInsensitiveContains(HostileGuest.canary) == true {
            problems.append("A detail quotes the guest: \(report.detail ?? "")")
        }
        return problems
    }

    @Test(.timeLimit(.minutes(1))) func aHostileGuestsWordsStayApart() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(before: { HostileGuest.prepare($0) })
        try await eventually { await runner.agentStatus().guest != nil }
        try await eventually { coordinator.events.contains { if case .clockChanged = $0 { true } else { false } } }
        machine.emit(.guestKernelFault(GuestKernelFault(kind: .oops, message: HostileGuest.printable)))
        try await eventually { coordinator.events.contains { if case .guestKernelFault = $0 { true } else { false } } }

        let status = await runner.agentStatus()
        #expect(status.identity?.version == HostileGuest.version && status.guest?.hostname == HostileGuest.hostile)
        var problems = GuestMarkupScan.problems(
            inEncoded: try Self.encoded(status), guestPaths: Self.paths(under: "agent"))
        problems += GuestMarkupScan.problems(
            inEncoded: try Self.encoded(await runner.clipboardStatus()), guestPaths: Self.paths(under: "clipboard"))
        problems += GuestMarkupScan.problems(
            inEncoded: try Self.encoded(await runner.shares()), guestPaths: Self.paths(under: "shares"))
        problems += GuestMarkupScan.problems(inEncoded: try Self.encoded(try await runner.forwards()), guestPaths: [])
        let drifted = coordinator.events.compactMap { event -> (String, String)? in
            guard case .clockChanged(.drifted(_, let reason, let setError?)) = event else { return nil }
            return (reason, setError)
        }
        #expect(drifted.first?.0 == "it could not be set" && drifted.first?.1.contains("OSMCANARY") == true)

        machine.emit(.guestKernelFault(GuestKernelFault(kind: .panic, message: HostileGuest.printable)))
        machine.emit(.guestKernelFault(GuestKernelFault(kind: .panicHalted, message: HostileGuest.printable)))
        await run.value
        problems += try Self.problems(coordinator)
        #expect(problems.isEmpty, "\(problems)")
        #expect(coordinator.reports.last?.state == .failed)
        #expect(
            coordinator.events.contains(
                .guestKernelFault(GuestKernelFault(kind: .panic, message: HostileGuest.printable))))
    }

    // An agent whose architecture is not the app's is refused, naming the guest's word as a guest piece.
    @Test(.timeLimit(.minutes(1))) func aHostileArchitectureIsAGuestPiece() async throws {
        let (runner, machine, run, coordinator) = try await runningMachine(before: { agent in
            HostileGuest.prepare(agent)
            agent.identity.architecture = HostileGuest.canary
        })
        try await eventually { await runner.agentStatus().problem?.quotesGuest == true }

        let status = await runner.agentStatus()
        #expect(
            status.problem?.pieces.contains(.guest(HostileGuest.canary)) == true,
            "\(String(describing: status.problem))")
        var problems = GuestMarkupScan.problems(
            inEncoded: try Self.encoded(status), guestPaths: Self.paths(under: "agent"))
        machine.finish(with: .stopped)
        await run.value
        problems += try Self.problems(coordinator)
        #expect(problems.isEmpty, "\(problems)")
    }

    // A share, a forward and a growth still to make, each refused in the guest's words: the events, the statuses and
    // the reports keep them apart.
    @Test(.timeLimit(.minutes(1))) func aHostileGuestsRefusalsStayApart() async throws {
        var spec = spec
        spec.guestSystem = .linux
        spec.shares = [Self.work]
        spec.forwards = [Self.web]
        spec.partitionGrowth = Self.grownDisk
        let listening = FakeLoopbackListening()
        let assignment = MachineAssignment(spec: spec, protectedFolders: Self.protected)
        let coordinator = FakeWorkerCoordinator(assignment: assignment)
        let runner = VirtualMachineRunner(
            id: spec.id, worker: 77, coordinator: coordinator, engine: engine, hostNetwork: FakeHostNetwork(),
            retryDelays: [.milliseconds(1)],
            timing: VirtualMachineRunner.Timing(
                heartbeatInterval: .milliseconds(20), heartbeatTimeout: .milliseconds(200)),
            guestAgents: .success(FakeGuestAgent.packages), listening: listening,
            socketPairs: {
                (
                    FakeConnectionPair().forward,
                    FileHandle(fileDescriptor: open("/dev/null", O_RDWR), closeOnDealloc: true)
                )
            },
            forwardTiming: PortForwardingTests.quick,
            shareEvents: ShareEventReplay.Host(watcher: FakeFolderWatcher(), files: FakeHostFileSystem()))
        engine.prepareGuest = { guest in
            HostileGuest.prepare(guest)
            guest.shareMountPoint = SharePaths.linuxRoot
            guest.tunnels.serve(.fails(HostileGuest.hostile), on: Self.web.guestPort)
        }
        let made = engine.machines.count
        let run = Task { await runner.run(assignment) }
        try await eventually { coordinator.reportedStates == [.running] }
        let machine = try #require(engine.machines.dropFirst(made).first)

        let client = try #require(listening.connect(to: Self.web.hostPort))
        try await eventually { coordinator.events.contains { if case .forwardRefused = $0 { true } else { false } } }
        try await eventually { coordinator.events.contains { if case .sharesNotMounted = $0 { true } else { false } } }
        try await eventually { coordinator.events.contains { PartitionGrowthOutcome($0) != nil } }
        client.finish()

        var problems = GuestMarkupScan.problems(
            inEncoded: try Self.encoded(await runner.agentStatus()), guestPaths: Self.paths(under: "agent"))
        let shares = await runner.shares()
        #expect(shares.contains { $0.unmounted?.contains("OSMCANARY") == true }, "\(shares)")
        problems += GuestMarkupScan.problems(
            inEncoded: try Self.encoded(shares), guestPaths: Self.paths(under: "shares"))
        problems += GuestMarkupScan.problems(inEncoded: try Self.encoded(try await runner.forwards()), guestPaths: [])
        machine.finish(with: .stopped)
        await run.value
        problems += try Self.problems(coordinator)
        #expect(problems.isEmpty, "\(problems)")
    }

    // A Windows restart loop's detail names the stop code's number; its name, the guest's words, is in the event.
    @Test(.timeLimit(.minutes(1))) func aHostileStopCodeStaysInItsEvent() async throws {
        let screen = [
            FakeTextRecognizer.line("Your device ran into a problem and needs to restart."),
            FakeTextRecognizer.line("Stop code: OSMCANARY CALL VM DELETE (0x7b)"),
        ]
        let (_, machine, run, coordinator) = try await windowsMachine(recognizer: FakeTextRecognizer(screen)) {
            $0.isReachable = false
        }

        try await restart(machine, times: 5)
        await run.value

        #expect(stopCodes(coordinator).first?.name == "OSMCANARY_CALL_VM_DELETE")
        #expect(coordinator.reports.last?.detail?.contains("stop code 0x7B; vm events names it") == true)
        let problems = try Self.problems(coordinator)
        #expect(problems.isEmpty, "\(problems)")
    }

    // Sign-in evidence names the machine's account, never another the guest reports.
    @Test func signInEvidenceNamesTheMachinesAccount() {
        #expect(VirtualMachineSupervisor.who("ME", account: "me") == "me")
        #expect(VirtualMachineSupervisor.who(nil, account: "me") == "me")
        #expect(
            VirtualMachineSupervisor.who(HostileGuest.hostile, account: "me")
                == "another account (the machine's info names it)")
    }
}

// A display/set the agent refuses in its own words: the result names the step, and the worker's log has the words.
extension VirtualMachineRunnerDisplayTests {
    @Test func aHostileDisplayRefusalStaysInTheLog() async throws {
        let (runner, coordinator, run) = try await running()
        try await settled(coordinator)
        try machine.guest.displaySetRefusal = .guestRequestFailed(HostileGuest.hostile)

        let result = try await runner.resizeDisplay(DisplaySpec(width: 1600, height: 1000))

        guard case .failed(let reason) = result.outcome else {
            Issue.record("expected a failure, not \(result.outcome)")
            return
        }
        #expect(!reason.localizedCaseInsensitiveContains(HostileGuest.canary))
        #expect(!result.verification.evidence.localizedCaseInsensitiveContains(HostileGuest.canary))
        #expect(
            GuestMarkupScan.problems(
                inEncoded: try VirtualMachineRunnerTests.encoded(result), guestPaths: []
            ).isEmpty)
        #expect(log.lines.withLock { $0 }.contains { $0.contains("OSMCANARY") })
        let reports = coordinator.reports.compactMap(\.detail)
        #expect(!reports.contains { $0.localizedCaseInsensitiveContains(HostileGuest.canary) }, "\(reports)")
        try await stop(run)
    }
}
