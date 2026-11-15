import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// An osmatesd of build A whose bundle a test replaces with build B, as an update does (ADR-0093).
final class UpdateWorld: Sendable {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let restoreImages = FakeRestoreImageCatalog()
    let launcher = FakeWorkerLauncher()
    let networks = FakeNetworkProvider()
    let bundleLock = FakeBundleLock()
    let processes = FakeProcessMonitor(running: [4242])
    let files = FakeHostFileSystem()
    let presenter = FakeApprovalPresenter()
    let gate: UpdateGate
    let app: FakeInstalledApp
    let library: MachineLibrary
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    private let calls = Locked<(exits: Int, exitedAt: ContinuousClock.Instant?)>((0, nil))

    static var timing: VirtualMachineSupervisor.Timing {
        VirtualMachineSupervisor.Timing(rejoinGrace: .milliseconds(50), quickAnswer: .seconds(2))
    }

    init(
        own: OwnBuild = .build(FakeInstalledApp.a),
        rosettaAvailability: @escaping @Sendable () -> RosettaAvailability = { .installed },
        timing: VirtualMachineSupervisor.Timing = UpdateWorld.timing,
        editions: Editions = .everything,
        policy: OrganizationPolicy = .unmanaged,
        host: HostCapacity = .fake
    ) {
        let app = FakeInstalledApp(own: own)
        self.app = app
        gate = UpdateGate(check: { await app.isReplaced() })
        library = .fake(
            store: store, images: images, restoreImages: restoreImages, host: host, bundleLock: bundleLock,
            appBuild: FakeInstalledApp.a,
            hostBuild: "27.0.1 (26A434)", gate: gate)
        supervisor = VirtualMachineSupervisor(
            networks: networks, launcher: launcher, library: library, hostNetwork: FakeHostNetwork(),
            processes: processes, processIdentifier: 100, version: "0.2.0", timing: timing,
            build: FakeInstalledApp.a, gate: gate, rosettaAvailability: rosettaAvailability, editions: editions,
            policy: policy)
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: files, gate: gate)
        gate.nameHolders(running: supervisor, jobs: jobs)
    }

    var opened: Int { presenter.openings }
    var exits: Int { calls.withLock { $0.exits } }
    var exitedAt: ContinuousClock.Instant? { calls.withLock { $0.exitedAt } }

    func host(timing: HostUpdate.Timing = HostUpdate.Timing(poll: .milliseconds(10)), bringsBackAtStart: Bool = false)
        -> HostUpdate
    {
        HostUpdate(
            supervisor: supervisor, library: library, jobs: jobs, gate: gate, app: app, processIdentifier: 100,
            timing: timing, bringsBackAtStart: bringsBackAtStart, presenter: presenter,
            exit: { [calls] in
                calls.withLock { calls in
                    calls.exits += 1
                    calls.exitedAt = .now
                }
            })
    }

    // The swap Sparkle makes, and B at A's path.
    func update() {
        app.replace(with: FakeInstalledApp.b)
    }

    // With a display, so that a snapshot of it running takes a screenshot first, which a test can hold.
    func createMachine(_ name: String = "dev", memory: UInt64 = 2 << 30) async throws -> MachineConfiguration {
        try await supervisor.createMachine(
            MachineRequest(
                name: name, image: "debian-13", cpuCount: 2, memorySize: memory, diskSize: 8 << 30,
                display: DisplaySpec(width: 1280, height: 800)))
    }

    // A library machine running in a worker of this osmatesd, with its own control.
    func run(
        _ machine: MachineConfiguration, worker: Int32 = 7, control: FakeMachineControl = FakeMachineControl(),
        options: StartOptions = StartOptions()
    ) async throws -> FakeMachineControl {
        _ = try await supervisor.startMachine(named: machine.name, options: options)
        _ = try await supervisor.checkIn(machine.id, worker: worker, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
        return control
    }

    static let suspension = Suspension(
        savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 3 << 30, flushed: true,
        networkPath: .direct, discController: false)

    // The worker saves the machine as a suspend does, and reports it suspended.
    func suspends(_ machine: MachineConfiguration, through control: FakeMachineControl, worker: Int32 = 7) {
        let (store, supervisor) = (store, supervisor)
        control.onSuspend = {
            Task {
                await store.suspend(machine.id, Self.suspension)
                try? await supervisor.report(
                    WorkerReport(.suspended, worker: worker, suspension: Self.suspension), for: machine.id)
            }
            return Self.suspension
        }
    }

    // The worker begins a shutdown and reports the machine stopped.
    func shutsDown(_ machine: MachineConfiguration, through control: FakeMachineControl) {
        let supervisor = supervisor
        control.onStop = {
            Task { try? await supervisor.report(.stopped, detail: nil, for: machine.id) }
        }
    }

    func eventually(_ condition: () async throws -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(20)
        while !(try await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }
}

extension UpdatePlan {
    func item(_ id: String) -> Item? {
        items.first { $0.id == id }
    }
}
