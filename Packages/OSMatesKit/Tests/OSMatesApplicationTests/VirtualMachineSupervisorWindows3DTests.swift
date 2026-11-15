import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0193, amendment of 2026-11-14.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorWindows3DTests {
    let world = UpdateWorld()
    static let refusal = ServiceError.settingOutOfRange(AcceleratedGraphicsError.notOnThisMachine.description)

    func windows(_ name: String, origin: MachineOrigin? = nil, in other: UpdateWorld? = nil) async throws
        -> MachineConfiguration
    {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "dat"),
            origin: origin, lastBuild: FakeInstalledApp.a, windowsDrivers: .setup())
        try await (other ?? world).store.update(machine)
        return machine
    }

    // A machine that is no clone refuses it in either build, with the words a Release build gives every one.
    @Test func aWindowsBaseRefusesIt() async throws {
        let base = try await windows("winbase")
        await #expect(throws: Self.refusal) {
            _ = try await world.supervisor.change(.acceleratedGraphics(true), of: "winbase")
        }
        #expect(try await world.library.machine(named: "winbase").acceleratedGraphics == nil)
        #expect(base.origin == nil)
    }

    #if DEBUG
        @Test func aDebugBuildTurnsItOnAndOffOnAShutDownClone() async throws {
            let base = try await windows("winbase")
            let clone = try await windows("gpu3d-dev", origin: MachineOrigin(machine: base.id, name: "winbase"))

            let control = try await world.run(clone)
            await #expect(throws: ServiceError.settingNeedsStoppedMachine("gpu3d-dev")) {
                _ = try await world.supervisor.change(.acceleratedGraphics(true), of: "gpu3d-dev")
            }
            #expect(control.appliedChanges.isEmpty)
            world.launcher.exit(7)
            try await world.supervisor.report(.stopped, detail: nil, for: clone.id)

            let info = try await world.supervisor.change(.acceleratedGraphics(true), of: "gpu3d-dev")
            #expect(info.configuration?.acceleratedGraphics == true)
            #expect(info.configuration?.hasAcceleratedGraphics == true)
            let events = try await world.supervisor.events(after: nil, of: "gpu3d-dev", waiting: .zero).map(\.kind)
            #expect(events.contains { if case .settingsChanged = $0 { true } else { false } })

            _ = try await world.supervisor.startMachine(named: "gpu3d-dev")
            let assignment = try await world.supervisor.checkIn(clone.id, worker: 8, control: FakeMachineControl())
            #expect(assignment.spec.hasAcceleratedGraphics, "the next start has the accelerated GPU")
            world.launcher.exit(8)
            try await world.supervisor.report(.stopped, detail: nil, for: clone.id)

            _ = try await world.supervisor.change(.acceleratedGraphics(false), of: "gpu3d-dev")
            let off = try await world.library.machine(named: "gpu3d-dev")
            #expect(off.acceleratedGraphics == nil && !off.hasAcceleratedGraphics)
            #expect(try await world.library.machine(named: "winbase").acceleratedGraphics == nil, "the base stays")
        }

        // A Mac whose GPU aligns a linear texture's rows otherwise than the guest's driver refuses to turn it on, with the
        // reason, and takes it off a clone that has it from its source or another Mac (ADR-0193, amendment of
        // 2026-11-15).
        @Test func aMacWhoseGPUWouldSkewTheSurfacesRefusesIt() async throws {
            let other = LinearTextureAlignment(format: "R16G16B16A16 float", bytes: 64)
            let skewing = UpdateWorld(
                host: HostCapacity(
                    processorCount: 10, memorySize: 32 << 30, virtualization: HostCapacity.fake.virtualization,
                    engineLinearTextureAlignments: FakeLinearTextureSupport(aligning: other.format, to: 64).alignments))
            var clone = try await windows(
                "gpu3d-dev", origin: MachineOrigin(machine: VirtualMachineID(), name: "winbase"), in: skewing)
            let refusal = ServiceError.settingOutOfRange(AcceleratedGraphicsError.windowsSurfaceRows(other).description)
            await #expect(throws: refusal) {
                _ = try await skewing.supervisor.change(.acceleratedGraphics(true), of: "gpu3d-dev")
            }
            #expect(try await skewing.library.machine(named: "gpu3d-dev").acceleratedGraphics == nil)

            clone.acceleratedGraphics = true
            try await skewing.store.update(clone)
            await #expect(throws: refusal) {
                _ = try await skewing.supervisor.change(.acceleratedGraphics(true), of: "gpu3d-dev")
            }
            _ = try await skewing.supervisor.change(.acceleratedGraphics(false), of: "gpu3d-dev")
            #expect(try await skewing.library.machine(named: "gpu3d-dev").acceleratedGraphics == nil)
        }

        // Its memory holds the hardware it was saved with (ADR-0064), as with every change of a shut-down machine.
        @Test func aSuspendedCloneKeepsItsGPU() async throws {
            let clone = try await windows(
                "gpu3d-dev", origin: MachineOrigin(machine: VirtualMachineID(), name: "winbase"))
            await world.store.suspend(clone.id, UpdateWorld.suspension)
            await #expect(throws: ServiceError.self) {
                _ = try await world.supervisor.change(.acceleratedGraphics(true), of: "gpu3d-dev")
            }
            #expect(try await world.library.machine(named: "gpu3d-dev").acceleratedGraphics == nil)
        }
    #endif
}
