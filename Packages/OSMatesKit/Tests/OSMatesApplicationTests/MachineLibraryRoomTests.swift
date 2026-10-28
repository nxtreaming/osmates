import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Starts, clones and snapshots of a library machine need the room a Virtualization.framework machine keeps, free now
// (ADR-0073), and a snapshot with memory the room to save it (ADR-0064).
@Suite(.timeLimit(.minutes(1))) struct MachineLibraryRoomTests {
    static let gibibyte: UInt64 = 1 << 30
    let store = FakeMachineStore()
    let library: MachineLibrary

    init() {
        library = .fake(store: store)
    }

    // A machine of 8 GiB, as the owner's rule for memory is worked out with (WE-03).
    func machine() async throws -> MachineConfiguration {
        let creation = try await library.beginCreation(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 8 << 30, diskSize: 16 << 30),
            file: nil)
        return try await library.finishLinuxCreation(creation) { _ in }
    }

    func volume(available: UInt64, free: UInt64) -> LibraryVolume {
        LibraryVolume(name: "Macintosh HD", available: available, free: free)
    }

    @Test func refusesToStartWithoutRoom() async throws {
        let machine = try await machine()
        await store.setVolume(volume(available: 20 * Self.gibibyte, free: 6 * Self.gibibyte - 1))

        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 6 << 30, available: 6 * Self.gibibyte - 1, volume: "Macintosh HD", purpose: .start)
        ) {
            try await library.checkRoom(.start, for: machine)
        }
    }

    @Test func startsWithRoom() async throws {
        let machine = try await machine()
        await store.setVolume(volume(available: 6 * Self.gibibyte, free: 6 * Self.gibibyte))

        try await library.checkRoom(.start, for: machine)
    }

    // The space for important use counts what macOS may purge, which a write cannot take.
    @Test func readsFreeSpaceNotImportantUsage() async throws {
        let machine = try await machine()
        await store.setVolume(volume(available: 20 * Self.gibibyte, free: 5 * Self.gibibyte))

        await #expect(throws: ServiceError.self) { try await library.checkRoom(.clone, for: machine) }
    }

    @Test func waitsForTheTrash() async throws {
        let machine = try await machine()
        await store.setVolume(volume(available: 5 * Self.gibibyte, free: 5 * Self.gibibyte))
        await store.setDeletesUnderWay(freeing: volume(available: 7 * Self.gibibyte, free: 7 * Self.gibibyte))

        try await library.checkRoom(.start, for: machine)

        #expect(await store.settledDeletes == 1)
        await store.setVolume(volume(available: 5 * Self.gibibyte, free: 5 * Self.gibibyte))
        await store.setDeletesUnderWay(freeing: volume(available: 5 * Self.gibibyte, free: 5 * Self.gibibyte + 1))
        await #expect(throws: ServiceError.self, "still short after the wait") {
            try await library.checkRoom(.snapshot, for: machine)
        }
        #expect(await store.settledDeletes == 2)
    }

    @Test func needsTheMemoryForASnapshotWithMemory() async throws {
        let machine = try await machine()
        await store.setVolume(volume(available: 9 * Self.gibibyte - 1, free: 10 * Self.gibibyte))
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 9 << 30, available: 9 * Self.gibibyte - 1, volume: "Macintosh HD", purpose: .memory)
        ) {
            try await library.checkRoom(.memory, for: machine)
        }

        await store.setVolume(volume(available: 9 * Self.gibibyte, free: 10 * Self.gibibyte))
        try await library.checkRoom(.memory, for: machine)

        await store.setVolume(volume(available: 20 * Self.gibibyte, free: 5 * Self.gibibyte))
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: 6 << 30, available: 5 * Self.gibibyte, volume: "Macintosh HD", purpose: .snapshot)
        ) {
            try await library.checkRoom(.memory, for: machine)
        }
    }

    // In the Mac's own number format.
    static func size(_ bytes: UInt64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    @Test func saysWhatToFree() {
        let (has, needs, free) = (Self.size(4 * Self.gibibyte), Self.size(6 << 30), Self.size(2 * Self.gibibyte))
        func text(_ purpose: SpacePurpose) -> String {
            ServiceError.insufficientSpace(
                needed: 6 << 30, available: 4 * Self.gibibyte, volume: "Macintosh HD", purpose: purpose
            ).description
        }
        #expect(
            text(.start)
                == "Macintosh HD has \(has) free, not counting purgeable space, and starting the machine needs \(needs) "
                + "so that it does not pause for room. Free \(free) on Macintosh HD, then try again.")
        #expect(
            text(.clone)
                == "Macintosh HD has \(has) free, not counting purgeable space, and cloning the machine needs \(needs), "
                + "since both machines' writes take new room after it. Free \(free) on Macintosh HD, then try again.")
        #expect(
            text(.snapshot)
                == "Macintosh HD has \(has) free, not counting purgeable space, and a snapshot needs \(needs), since the "
                + "machine's writes take new room after it. Free \(free) on Macintosh HD, then try again.")
        #expect(text(.memory).hasPrefix("Macintosh HD has \(has) free, and saving the machine's memory needs up to"))
    }
}
