import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0064: the VM Generation ID a Windows machine's guest sees, which changes whenever the machine may run again from
// a state it ran from before.
extension MachineLibraryTests {
    func windowsMachine(_ name: String = "win") async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "dat"))
        try await store.update(machine)
        return machine
    }

    func stored(_ machine: MachineConfiguration) async throws -> MachineConfiguration {
        try #require(try await store.machines().first { $0.id == machine.id })
    }

    @Test func givesAWindowsMachineAGenerationOnItsVolume() async throws {
        let machine = try await windowsMachine()
        let spec = try await library.startSpec(for: machine)
        let generation = try #require(spec.generation)
        #expect(generation.volume == (await store.volumeUUID))
        #expect(try await stored(machine).generation == generation, "kept in the configuration")
    }

    @Test func keepsTheGenerationFromStartToStart() async throws {
        let machine = try await windowsMachine()
        let first = try await library.startSpec(for: machine).generation
        let second = try await library.startSpec(for: try await stored(machine)).generation
        #expect(first != nil && first == second)
    }

    @Test func givesANewGenerationOnAnotherVolume() async throws {
        let machine = try await windowsMachine()
        let first = try #require(try await library.startSpec(for: machine).generation)
        await store.setVolumeUUID("9D0E5A1B-0000-4000-8000-000000000002")
        let moved = try #require(try await library.startSpec(for: try await stored(machine)).generation)
        #expect(moved.value != first.value)
        #expect(moved.volume == "9D0E5A1B-0000-4000-8000-000000000002")
    }

    @Test func givesANewGenerationAtEveryRevertAndClone() async throws {
        let machine = try await windowsMachine()
        let first = try #require(try await library.startSpec(for: machine).generation)
        for includesMemory in [true, false] {
            let snapshot = SnapshotRecord(
                name: "before \(includesMemory)", includesMemory: includesMemory, hardware: machine.hardware)
            let reverted = try await library.revert(try await stored(machine), to: snapshot)
            #expect(reverted.generation != nil && reverted.generation?.value != first.value)
            #expect(try await stored(machine).generation == reverted.generation)
        }
        let source = try await stored(machine)
        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "win-copy", isEphemeral: false, owner: nil)
        #expect(clone.generation != nil && clone.generation?.value != source.generation?.value)
    }

    @Test func refusesToStartOrRevertWhenItsVolumeCannotBeRead() async throws {
        struct Unreadable: Error {}
        let machine = try await windowsMachine()
        let first = try #require(try await library.startSpec(for: machine).generation)
        await store.setFailure(Unreadable())
        await #expect(throws: ServiceError.self) { try await library.startSpec(for: try await stored(machine)) }
        await #expect(throws: ServiceError.self) {
            try await library.revert(
                try await stored(machine),
                to: SnapshotRecord(name: "a", includesMemory: true, hardware: .test, networkPath: .direct))
        }
        #expect(await store.reverts.isEmpty, "no files go back without a new generation")
        await store.setFailure(nil)
        #expect(try await stored(machine).generation == first)
    }

    @Test func givesNoGenerationToLinuxMachines() async throws {
        let machine = try await create(request())
        #expect(try await library.startSpec(for: machine).generation == nil)
        let reverted = try await library.revert(
            machine, to: SnapshotRecord(name: "a", includesMemory: false, hardware: .test))
        #expect(reverted.generation == nil)
    }
}
