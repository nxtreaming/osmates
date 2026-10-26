import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// A growth writes config.json before the image and puts it back when the image did not grow; every start takes the
// image's size, so that a growth cut between the two happened or did not (ADR-0088).
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryDiskGrowthTests {
    static let gibibyte: UInt64 = 1 << 30
    let store = FakeMachineStore()
    let library: MachineLibrary

    init() {
        library = .fake(store: store)
    }

    func machine() async throws -> MachineConfiguration {
        let creation = try await library.beginCreation(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 16 << 30),
            file: nil)
        let machine = try await library.finishLinuxCreation(creation) { _ in }
        await store.setDiskUsage(DiskUsage(size: 16 << 30, allocated: 2 << 30), of: machine.id)
        return machine
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }

    @Test func recordsTheConfigurationBeforeTheImage() async throws {
        let machine = try await machine()
        await store.holdGrowths()
        let growth = Task { try await library.growDisk(of: machine, to: 24 * Self.gibibyte) { _ in } }
        try await eventually { await store.heldGrowthCount == 1 }

        let recorded = await store.configurations[machine.id]
        #expect(recorded?.diskSize == 24 * Self.gibibyte)
        #expect(recorded?.partitionGrowth == .pending(24 * Self.gibibyte))
        await store.releaseGrowths()

        let (result, grown) = try await growth.value
        #expect(result.before == 16 << 30 && result.after == 24 * Self.gibibyte && !result.askedGuestAgain)
        #expect(grown.diskSize == 24 * Self.gibibyte && grown.partitionGrowth == .pending(24 * Self.gibibyte))
        #expect(await store.growths.map(\.plan) == [DiskGrowthPlan(current: 16 << 30, size: 24 * Self.gibibyte)])
    }

    @Test func putsTheConfigurationBackWhenTheImageDidNotGrow() async throws {
        let machine = try await machine()
        struct NoSpace: Error {}
        await store.setGrowthFailure(NoSpace())

        await #expect(throws: ServiceError.self) {
            try await library.growDisk(of: machine, to: 24 * Self.gibibyte) { _ in }
        }

        #expect(await store.configurations[machine.id] == machine)
    }

    @Test func aCancelledGrowthPutsTheConfigurationBack() async throws {
        let machine = try await machine()
        await store.holdGrowths()
        let growth = Task { try await library.growDisk(of: machine, to: 24 * Self.gibibyte) { _ in } }
        try await eventually { await store.heldGrowthCount == 1 }

        growth.cancel()

        await #expect(throws: CancellationError.self) { try await growth.value }
        #expect(await store.configurations[machine.id] == machine)
    }

    @Test func refusesASmallerSizeAndALayoutItCannotGrow() async throws {
        let machine = try await machine()
        await #expect(throws: ServiceError.diskNotGrowable("dev", .smaller(current: 16 << 30))) {
            try await library.growDisk(of: machine, to: 8 * Self.gibibyte) { _ in }
        }
        await store.setGrowthPlanFailure(DiskLayoutProblem.lastPartition("Microsoft basic data"))
        let layout = ServiceError.diskLayoutNotGrowable("dev", reason: "the last partition is Microsoft basic data")
        await #expect(throws: layout) {
            try await library.growDisk(of: machine, to: 24 * Self.gibibyte) { _ in }
        }
        #expect(layout.description == "dev's disk cannot grow: the last partition is Microsoft basic data.")
        await store.setGrowthPlanFailure(DiskLayoutProblem.volumeCannotClone("Archive"))
        await #expect(throws: ServiceError.diskGrowthNeedsClones("dev", volume: "Archive")) {
            try await library.growDisk(of: machine, to: 24 * Self.gibibyte) { _ in }
        }
        #expect(await store.growths.isEmpty)
        #expect(await store.configurations[machine.id] == machine)
    }

    // The growth and what the host writes for it, of the space for important use, after one wait for the trash.
    @Test func needsRoomForTheGrowthAndTheHostsWrites() async throws {
        let machine = try await machine()
        await store.setGrowthHostWrites(1 << 30)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 8 << 30, free: 8 << 30))
        await store.setDeletesUnderWay(
            freeing: LibraryVolume(name: "Macintosh HD", available: 8 << 30, free: 8 << 30))

        let refusal = ServiceError.insufficientSpace(
            needed: 9 << 30, available: 8 << 30, volume: "Macintosh HD", purpose: .diskGrowth)
        await #expect(throws: refusal) {
            try await library.growDisk(of: machine, to: 24 * Self.gibibyte) { _ in }
        }
        #expect(await store.settledDeletes == 1)
        #expect(await store.growths.isEmpty)
        #expect(await store.configurations[machine.id] == machine)

        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 9 << 30, free: 9 << 30))
        _ = try await library.growDisk(of: machine, to: 24 * Self.gibibyte) { _ in }
        #expect(await store.growths.count == 1)
    }

    // Asking for the disk's own size asks the guest again, with no failures, and changes no image.
    @Test func theSameSizeAsksTheGuestAgainWithoutRoom() async throws {
        var machine = try await machine()
        machine.partitionGrowth = PartitionGrowth(
            diskSize: 16 << 30, problem: "growpart exited with 2", retries: false, failures: 3)
        try await store.update(machine)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 0, free: 0))

        let (result, asked) = try await library.growDisk(of: machine, to: 16 << 30) { _ in }

        #expect(result.askedGuestAgain && result.before == 16 << 30 && result.after == 16 << 30)
        #expect(asked.partitionGrowth == .pending(16 << 30))
        #expect(await store.configurations[machine.id]?.partitionGrowth == .pending(16 << 30))
        #expect(await store.growths.isEmpty)
    }

    // config.json was written, and osmatesd stopped before the image grew.
    @Test func aStartTakesTheImagesSizeAndDropsAGrowthItNeverGot() async throws {
        var machine = try await machine()
        machine.diskSize = 24 * Self.gibibyte
        machine.partitionGrowth = .pending(24 * Self.gibibyte)
        try await store.update(machine)

        _ = try await library.startSpec(for: machine)

        let recorded = await store.configurations[machine.id]
        #expect(recorded?.diskSize == 16 << 30 && recorded?.partitionGrowth == nil)
    }

    // The image grew and config.json went back, as when the sync after the growth failed: the start takes the larger
    // image and asks the guest for it, in place of an earlier growth's smaller size.
    @Test(arguments: [nil, PartitionGrowth.pending(16 << 30)])
    func aStartTakesALargerImageAndAsksTheGuestForIt(earlier: PartitionGrowth?) async throws {
        var machine = try await machine()
        machine.partitionGrowth = earlier
        try await store.update(machine)
        await store.setDiskUsage(DiskUsage(size: 24 * Self.gibibyte, allocated: 2 << 30), of: machine.id)

        #expect(try await library.startSpec(for: machine).partitionGrowth == 24 * Self.gibibyte)

        let recorded = await store.configurations[machine.id]
        #expect(recorded?.diskSize == 24 * Self.gibibyte && recorded?.partitionGrowth == .pending(24 * Self.gibibyte))
        #expect(try await library.startSpec(for: machine).partitionGrowth == 24 * Self.gibibyte)
    }

    // Recorded only while the growth the worker was asked for is the pending one.
    @Test func recordsTheGuestsOutcome() async throws {
        var machine = try await machine()
        machine.partitionGrowth = .pending(16 << 30)
        try await store.update(machine)

        #expect(
            try await library.recordPartitionGrowth(
                .toolFailed("growpart exited with 2"), of: machine.id, expected: 16 << 30))
        #expect(await store.configurations[machine.id]?.partitionGrowth?.failures == 1)
        #expect(
            try await !library.recordPartitionGrowth(
                .grown(volume: "/", size: 1, free: 1), of: machine.id, expected: 8 << 30))
        #expect(await store.configurations[machine.id]?.partitionGrowth?.failures == 1, "another growth's outcome")
        #expect(try await !library.recordPartitionGrowth(.failed("LVM"), of: machine.id, expected: 16 << 30))
        #expect(await store.configurations[machine.id]?.partitionGrowth?.retries == false)
        _ = try await library.recordPartitionGrowth(
            .grown(volume: "/", size: 1, free: 1), of: machine.id, expected: 16 << 30)
        #expect(await store.configurations[machine.id]?.partitionGrowth == nil)
    }
}
