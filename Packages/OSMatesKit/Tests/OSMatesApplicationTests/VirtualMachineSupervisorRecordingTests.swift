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
        return LeaseHolder(session: .process(session), clientKey: "claude", name: "claude", displayName: "“claude”")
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

    // A running machine's worker records a recording's video and hands back its summary (ADR-0101 point 13).
    @Test func forwardsARecordingsVideoToTheWorker() async throws {
        let machine = try await world.machine()
        let session = holder().session
        let file = URL(filePath: "/Recordings/m/rec-0123456789ab/video-1.mp4")
        let limits = VideoLimits(maxBytes: 1 << 30)
        #expect(
            try await supervisor.startVideo(of: machine.id, into: file, session: session, limits: limits) == false,
            "a machine that does not run")
        #expect(await supervisor.stopVideo(of: machine.id, session: session) == nil)
        try await world.run(machine)
        #expect(try await supervisor.startVideo(of: machine.id, into: file, session: session, limits: limits))
        #expect(world.control.videoStarts.map(\.file) == [file] && world.control.videoStarts.first?.limits == limits)
        #expect(await supervisor.stopVideo(of: machine.id, session: session)?.frames == 5)
        #expect(world.control.videoStops == [session])
        let refusal = ServiceError.videoRefused("This Mac has no hardware HEVC encoder.")
        world.control.refuseVideos(refusal)
        await #expect(throws: refusal) {
            try await supervisor.startVideo(of: machine.id, into: file, session: session, limits: limits)
        }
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

    // The recorder's lookup of a request's machine reads its configuration alone (ADR-0074 point 14).
    @Test func findsARecordedMachineByItsIdentifier() async throws {
        let machine = try await recorded(try await world.machine())
        var spec = VirtualMachineSpec(
            name: "test-guest", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/Image"), commandLine: "")))
        spec.id = VirtualMachineID()
        _ = try await supervisor.start(spec)
        func reads(_ body: () async -> Void) async -> (listings: Int, configurations: Int) {
            let before = (await world.store.listings, await world.store.configurationReads)
            await body()
            return (await world.store.listings - before.0, await world.store.configurationReads - before.1)
        }

        var ofLibrary: RecordedMachine?
        var ofSpecFile: RecordedMachine?
        let library = await reads { ofLibrary = await supervisor.recorded(AuditMachine(id: machine.id)) }
        let specFile = await reads { ofSpecFile = await supervisor.recorded(AuditMachine(id: spec.id)) }
        let byName = await reads { _ = await supervisor.recorded(AuditMachine(name: machine.name)) }

        #expect(ofLibrary?.id == machine.id && ofLibrary?.setting == .on)
        #expect(ofSpecFile == nil)
        #expect(library == (0, 1))
        #expect(specFile == (0, 1))
        #expect(byName == (1, 0))
    }

    @Test func sendsTheRecordedFlagInControlState() async throws {
        let machine = try await world.machine()
        try await world.run(machine)
        _ = try await supervisor.takeControl(of: machine.id, for: holder())
        #expect(world.control.begunControls.last?.recorded == false)
        _ = try await supervisor.change(.recording(.on), of: machine.name)
        #expect(world.control.shownControls.last??.recorded == true, "the window says it at once")
    }

    // ADR-0074 point 15: the session's end while the recorder takes the lease's first screen fails the input.
    @Test func aLeaseWhoseSessionEndsWhileItIsRecordedIsNotUsed() async throws {
        await supervisor.record(with: recording)
        let machine = try await recorded(try await world.machine())
        try await world.run(machine)
        try await world.grant([.input], on: .machine("dev"))
        let gate = world.gate(try await world.session())
        recording.holdLeaseStarts()
        let input = Task { try await gate.perform([.press(Keystroke(.shift))], on: machine.id, by: .agent, frame: nil) }
        let deadline = ContinuousClock.now + .seconds(10)
        while recording.heldLeaseStarts == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(recording.heldLeaseStarts == 1)

        world.processes.exit(500)
        while try await supervisor.info(of: "dev").control != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        recording.releaseLeaseStarts()

        await #expect(throws: ServiceError.controlEnded(machine: "dev", interruptedInput: false)) {
            try await input.value
        }
        #expect(world.control.performers.isEmpty)
    }
}
