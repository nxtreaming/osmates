import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0167 decisions 3 and 4: Secure Boot changes only while a Linux machine is shut down, and a creation refused for
// an unsigned loader goes, with its name free and its image cached.
@Suite(.timeLimit(.minutes(1))) struct VirtualMachineSupervisorSecureBootTests {
    let world = UpdateWorld()

    @Test func changesOnlyWhileTheMachineIsShutDown() async throws {
        let dev = try await world.createMachine("dev")
        let control = try await world.run(dev)
        await #expect(throws: ServiceError.settingNeedsStoppedMachine("dev")) {
            _ = try await world.supervisor.change(.secureBoot(true), of: "dev")
        }
        #expect(control.appliedChanges.isEmpty)
        world.launcher.exit(7)
        try await world.supervisor.report(.stopped, detail: nil, for: dev.id)

        let info = try await world.supervisor.change(.secureBoot(false), of: "dev")
        #expect(info.configuration?.secureBoot == false)
        #expect(try await world.library.machine(named: "dev").secureBoot == false)
        let events = try await world.supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains { if case .settingsChanged = $0 { true } else { false } })
        _ = try await world.supervisor.change(.secureBoot(true), of: "dev")
        #expect(try await world.library.machine(named: "dev").secureBoot == true)
    }

    @Test func aStartTakesTheSettingInItsSpec() async throws {
        let dev = try await world.createMachine("dev")
        _ = try await world.supervisor.change(.secureBoot(true), of: "dev")
        _ = try await world.supervisor.startMachine(named: dev.name)
        let assignment = try await world.supervisor.checkIn(dev.id, worker: 7, control: FakeMachineControl())
        guard case .uefi(let boot) = assignment.spec.boot else {
            Issue.record("a Linux machine boots UEFI")
            return
        }
        #expect(boot.secureBoot == true)
    }

    @Test func aWindowsMachineRefusesIt() async throws {
        let machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 4 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "dat"))
        try await world.store.update(machine)
        await #expect(throws: ServiceError.settingOutOfRange(SecureBootError.notOnThisMachine.description)) {
            _ = try await world.supervisor.change(.secureBoot(true), of: "win")
        }
    }

    #if DEBUG
        // ADR-0193 point 11: a Debug build turns Secure Boot off on a shut-down Windows clone, in its variable store,
        // so that a test-signed driver loads; a suspended clone keeps its store, as its memory holds the firmware's.
        @Test func aDebugBuildTurnsItOffOnAWindowsClone() async throws {
            let clone = MachineConfiguration(
                name: "gpu3d-dev", operatingSystem: .windows, cpuCount: 4, memorySize: 4 << 30, diskSize: 64 << 30,
                network: .nat(macAddress: MACAddress.randomLocallyAdministered()), account: GuestAccount(user: "dat"),
                origin: MachineOrigin(machine: VirtualMachineID(), name: "winbase"))
            try await world.store.update(clone)
            let info = try await world.supervisor.change(.secureBoot(false), of: "gpu3d-dev")
            #expect(await world.store.secureBootEnable[clone.id] == false)
            #expect(info.configuration?.secureBoot == false)
            _ = try await world.supervisor.change(.secureBoot(true), of: "gpu3d-dev")
            #expect(await world.store.secureBootEnable[clone.id] == true)

            await world.store.suspend(clone.id, UpdateWorld.suspension)
            await #expect(throws: ServiceError.self) {
                _ = try await world.supervisor.change(.secureBoot(false), of: "gpu3d-dev")
            }
            #expect(await world.store.secureBootEnable[clone.id] == true)
        }
    #endif

    @Test func aCreationRefusedForAnUnsignedLoaderIsDiscarded() async throws {
        let loader = "\\EFI\\BOOT\\BOOTAA64.EFI on partition 1 (EFI system)"
        await world.images.setDiskImageInfo(
            DiskImageInfo(format: .qcow2, virtualSize: 4 << 30, bootLoader: loader, loaderSigners: []))
        var request = MachineRequest(template: .linuxImage, name: "alpine-sb")
        request.imageURL = URL(string: "https://dl.example/alpine/generic-arm64.qcow2")
        request.checksum = .digest(FileDigest(algorithm: .sha256, hex: String(repeating: "a", count: 64)))
        request.secureBoot = true
        await #expect(throws: ServiceError.secureBootNeedsSignedLoader(loader: loader)) {
            _ = try await world.supervisor.createMachine(request)
        }
        #expect(try await world.library.creations().isEmpty, "no interrupted creation")
        #expect(await world.store.staged.isEmpty, "no staging bundle")
        #expect(await world.images.removedPartials.isEmpty, "the image stays")
        let events = try await world.supervisor.events(after: nil, of: nil, waiting: .zero)
        #expect(events.contains { $0.name == "alpine-sb" && $0.kind == .deleted })

        request.secureBoot = nil
        let machine = try await world.supervisor.createMachine(request)
        #expect(machine.name == "alpine-sb" && machine.secureBoot == nil)
    }
}
