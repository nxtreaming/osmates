import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0193, amendment of 2026-12-07: every Windows machine on the engine with a display has 3D unless the person turns
// it off, which a shut-down machine takes.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorWindows3DTests {
    let world = UpdateWorld()

    func windows(_ name: String, in other: UpdateWorld? = nil) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "me"),
            lastBuild: FakeInstalledApp.a, windowsDrivers: .setup())
        try await (other ?? world).store.update(machine)
        return machine
    }

    // A machine made before 3D reached Windows has no setting, and its next start has the accelerated GPU, whose memory
    // saves with the GPU stopped (ADR-0248).
    @Test func aMachineWithoutTheSettingStartsWith3D() async throws {
        let machine = try await windows("win")
        #expect(try await world.library.machine(named: "win").acceleratedGraphics == nil)

        _ = try await world.supervisor.startMachine(named: "win")
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())
        #expect(assignment.spec.acceleratedGraphics == true && assignment.spec.hasAcceleratedGraphics)
        #expect(assignment.spec.engineFacts.has.contains(.memorySnapshots))
    }

    @Test func turnsItOffAndOnWhileShutDown() async throws {
        let machine = try await windows("win")

        let control = try await world.run(machine)
        await #expect(throws: ServiceError.settingNeedsStoppedMachine("win")) {
            _ = try await world.supervisor.change(.acceleratedGraphics(false), of: "win")
        }
        #expect(control.appliedChanges.isEmpty)
        world.launcher.exit(7)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        let off = try await world.supervisor.change(.acceleratedGraphics(false), of: "win")
        #expect(off.configuration?.acceleratedGraphics == false && off.configuration?.hasAcceleratedGraphics == false)
        #expect(try await world.library.machine(named: "win").acceleratedGraphics == false)
        let events = try await world.supervisor.events(after: nil, of: "win", waiting: .zero).map(\.kind)
        #expect(events.contains { if case .settingsChanged = $0 { true } else { false } })

        _ = try await world.supervisor.startMachine(named: "win")
        let assignment = try await world.supervisor.checkIn(machine.id, worker: 8, control: FakeMachineControl())
        #expect(!assignment.spec.hasAcceleratedGraphics, "the next start has the 2D GPU")
        world.launcher.exit(8)
        try await world.supervisor.report(.stopped, detail: nil, for: machine.id)

        let on = try await world.supervisor.change(.acceleratedGraphics(true), of: "win")
        #expect(on.configuration?.acceleratedGraphics == true && on.configuration?.hasAcceleratedGraphics == true)
        #expect(try await world.library.machine(named: "win").acceleratedGraphics == nil, "on is the default")
    }

    // A Mac whose GPU aligns a linear texture's rows otherwise than the guest's driver refuses to turn it on, with the
    // reason, and takes it off (ADR-0193, amendment of 2026-11-15).
    @Test func aMacWhoseGPUWouldSkewTheSurfacesRefusesIt() async throws {
        let other = LinearTextureAlignment(format: "R16G16B16A16 float", bytes: 64)
        let skewing = UpdateWorld(
            host: HostCapacity(
                processorCount: 10, memorySize: 32 << 30, virtualization: HostCapacity.fake.virtualization,
                engineLinearTextureAlignments: FakeLinearTextureSupport(aligning: other.format, to: 64).alignments))
        _ = try await windows("win", in: skewing)
        _ = try await skewing.supervisor.change(.acceleratedGraphics(false), of: "win")
        #expect(try await skewing.library.machine(named: "win").acceleratedGraphics == false)

        let refusal = ServiceError.settingOutOfRange(AcceleratedGraphicsError.windowsSurfaceRows(other).description)
        await #expect(throws: refusal) {
            _ = try await skewing.supervisor.change(.acceleratedGraphics(true), of: "win")
        }
        #expect(try await skewing.library.machine(named: "win").acceleratedGraphics == false)
    }

    // Its memory holds the hardware it was saved with (ADR-0064), as with every change of a shut-down machine.
    @Test func aSuspendedMachineKeepsItsGPU() async throws {
        let machine = try await windows("win")
        await world.store.suspend(machine.id, UpdateWorld.suspension)
        await #expect(throws: ServiceError.self) {
            _ = try await world.supervisor.change(.acceleratedGraphics(false), of: "win")
        }
        #expect(try await world.library.machine(named: "win").acceleratedGraphics == nil)
    }
}
