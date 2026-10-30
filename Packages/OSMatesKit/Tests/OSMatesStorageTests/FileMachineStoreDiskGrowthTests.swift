import CryptoKit
import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesStorage

// A stopped machine's RAW disk grows in place; a macOS disk grows in a clone whose recovery container moves to the new
// end, which then takes the disk's place (ADR-0088).
extension FileMachineStoreTests {
    static let gibibyte: UInt64 = 1 << 30
    static let macOSDisk: UInt64 = 64 << 30

    static let recoveryRuns = (0..<6).map { UInt64($0) * (3 << 20) }

    // Sparse, with 1 MiB runs at `runs` in the recovery container so a move must keep its holes.
    func macOSMachine(runs: [UInt64] = recoveryRuns, recovery hasRecovery: Bool = true) async throws
        -> (MachineConfiguration, MachineBundle, GUIDPartitionTable)
    {
        var configuration = configuration(name: "mac")
        configuration.operatingSystem = .macOS
        configuration.diskSize = Self.macOSDisk
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try FileManager.default.removeItem(at: bundle.rootDisk)
        let entries = SyntheticGPT.appleSilicon(diskSize: Self.macOSDisk)
        let descriptor = open(bundle.rootDisk.path, O_RDWR | O_CREAT, 0o644)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        try #require(ftruncate(descriptor, off_t(Self.macOSDisk)) == 0)
        let laid = hasRecovery ? entries : Array(entries.dropLast())
        for write in SyntheticGPT.writes(diskSize: Self.macOSDisk, entries: laid) {
            try #require(
                pwrite(descriptor, [UInt8](write.bytes), write.bytes.count, off_t(write.offset)) == write.bytes.count)
        }
        let recovery = entries[2].first * 512
        for (run, offset) in runs.enumerated() {
            let bytes = Self.pattern(run)
            try #require(pwrite(descriptor, bytes, bytes.count, off_t(recovery + offset)) == bytes.count)
        }
        // APFS may fill a short gap between writes; the holes are punched as a guest's TRIM leaves them.
        for offset in runs {
            let gap = recovery + offset + (1 << 20)
            var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(gap), fp_length: off_t(2 << 20))
            try #require(fcntl(descriptor, F_PUNCHHOLE, &hole) == 0)
        }
        let system = Array("SYSTEM".utf8)
        try #require(pwrite(descriptor, system, system.count, off_t(entries[1].first * 512 + (4 << 30))) == 6)
        try #require(fcntl(descriptor, F_FULLFSYNC) != -1)
        let table = try DiskImageFile.partitionTable(of: bundle.rootDisk, diskSize: Self.macOSDisk)
        return (configuration, bundle, table)
    }

    static func pattern(_ run: Int) -> [UInt8] {
        (0..<(1 << 20)).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ run &+ 7) }
    }

    func bytes(_ count: Int, at offset: UInt64, of url: URL) throws -> [UInt8] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        return [UInt8](try handle.read(upToCount: count) ?? Data())
    }

    func dataRuns(of url: URL, in range: Range<UInt64>) throws -> [Range<UInt64>] {
        let descriptor = open(url.path, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        return try DiskImageFile.dataRuns(descriptor, path: url.path, in: range)
    }

    func size(of url: URL) throws -> UInt64 {
        try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 ?? 0
    }

    func allocatedBlocks(of url: URL) -> Int64 {
        var status = stat()
        return stat(url.path, &status) == 0 ? status.st_blocks : -1
    }

    func dotFiles(in bundle: MachineBundle) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: bundle.url.path).filter { $0.hasPrefix(".") }
    }

    // A growth of a disk that shares its data with a snapshot: the new range is a hole, and the snapshot keeps its size.
    @Test func growsARawDiskInPlace() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try write("BLOCKS", at: 5 << 30, to: bundle.rootDisk)
        let record = try await snapshot("before", of: configuration.id)
        let blocks = allocatedBlocks(of: bundle.rootDisk)

        let plan = try await store.growthPlan(of: configuration.id, to: 12 * Self.gibibyte, system: .linux)
        #expect(plan == DiskGrowthPlan(current: 8 << 30, size: 12 * Self.gibibyte))
        try await store.growDisk(of: configuration.id, plan) { _ in }

        #expect(try size(of: bundle.rootDisk) == 12 * Self.gibibyte)
        #expect(try read(4, from: bundle.rootDisk) == "BOOT")
        #expect(try read(6, at: 5 << 30, from: bundle.rootDisk) == "BLOCKS")
        #expect(try dataRuns(of: bundle.rootDisk, in: 8 << 30..<12 * Self.gibibyte).isEmpty)
        #expect(allocatedBlocks(of: bundle.rootDisk) == blocks, "the new range takes no room")
        #expect(try size(of: bundle.snapshot(record.id).rootDisk) == 8 << 30)
        #expect(await store.diskUsage(of: configuration.id)?.size == 12 * Self.gibibyte)
    }

    // By 16 GiB the ranges are apart. By 1 GiB they overlap: runs lie a GiB into the container and near its end, where
    // a copy that ran forwards would write over runs it had yet to read.
    @Test(arguments: [UInt64(16), 1])
    func movesMacOSRecoveryContainerToTheNewEnd(growth: UInt64) async throws {
        let container: UInt64 = 5_368_664_064
        let runs =
            growth == 1
            ? Self.recoveryRuns + [1 << 30, (1 << 30) + (3 << 20), (container - (3 << 20)) / 4096 * 4096]
            : Self.recoveryRuns
        let (configuration, bundle, table) = try await macOSMachine(runs: runs)
        let record = try await snapshot("before", of: configuration.id)
        let grown = Self.macOSDisk + growth * Self.gibibyte
        let from = table.partitions[2].first * 512
        let progress = GrowthProgress()

        let plan = try await store.growthPlan(of: configuration.id, to: grown, system: .macOS)
        let layout = try #require(plan.macOS)
        let move = try #require(layout.move)
        #expect(move.from.lowerBound == from)
        #expect(move.to.lowerBound - move.from.lowerBound == growth * Self.gibibyte)
        // The container's data as SEEK_DATA finds it, to APFS's blocks, and both copies of the partition array.
        let data = UInt64(runs.count) << 20
        #expect(plan.hostWrites >= data + 2 * 16_384 && plan.hostWrites < data + (1 << 20), "\(plan.hostWrites)")
        try await store.growDisk(of: configuration.id, plan) { progress.add($0) }

        let disk = bundle.rootDisk
        #expect(try size(of: disk) == grown)
        for (run, offset) in runs.enumerated() {
            #expect(try bytes(1 << 20, at: move.to.lowerBound + offset, of: disk) == Self.pattern(run), "run \(run)")
        }
        // What the container held where it is now, before the move, reads as holes or zeros.
        let copied = runs.map { move.to.lowerBound + $0..<move.to.lowerBound + $0 + (1 << 20) }
        for run in try dataRuns(of: disk, in: move.to) {
            for byte in stride(from: run.lowerBound, to: run.upperBound, by: 4096)
            where !copied.contains(where: { $0.contains(byte) }) {
                #expect(try bytes(4096, at: byte, of: disk).allSatisfy { $0 == 0 }, "\(byte)")
            }
        }
        let allocated = try dataRuns(of: disk, in: move.to).reduce(0) { $0 + $1.count }
        #expect(allocated <= Int(data) + (64 << 10), "the container's gaps stay holes: \(allocated) bytes")
        #expect(try bytes(6, at: table.partitions[1].first * 512 + (4 << 30), of: disk) == Array("SYSTEM".utf8))
        let moved = try DiskImageFile.partitionTable(of: disk, diskSize: grown)
        #expect(moved.partitions == layout.table.partitions)
        #expect(moved.partitions[2].first * 512 == move.to.lowerBound)
        #expect(moved.partitions[2].id == table.partitions[2].id)
        for write in layout.table.encoded(diskSize: grown) {
            #expect(try bytes(write.bytes.count, at: write.offset, of: disk) == [UInt8](write.bytes))
        }
        let left = move.to.lowerBound > move.from.upperBound ? [move.from] : [move.from.lowerBound..<move.to.lowerBound]
        // Holes, but for what APFS keeps of a block at their edges, which reads zeros.
        for range in left + [layout.oldBackup] {
            let runs = try dataRuns(of: disk, in: range)
            #expect(runs.reduce(0) { $0 + $1.count } <= 32 << 10, "\(runs) of \(range)")
            for run in runs {
                #expect(try bytes(Int(run.count), at: run.lowerBound, of: disk).allSatisfy { $0 == 0 }, "\(run)")
            }
        }
        #expect(progress.fractions.last == 1)

        let kept = bundle.snapshot(record.id).rootDisk
        #expect(try size(of: kept) == Self.macOSDisk)
        #expect(try bytes(1 << 20, at: from, of: kept) == Self.pattern(0))
        #expect(try DiskImageFile.partitionTable(of: kept, diskSize: Self.macOSDisk) == table)
        #expect(try dotFiles(in: bundle).isEmpty)
        await store.trash.settle()
    }

    // The plan read one table; a disk that holds another by the time it grows is left alone.
    @Test func refusesATableThatChangedSinceThePlan() async throws {
        let (configuration, bundle, _) = try await macOSMachine()
        let plan = try await store.growthPlan(of: configuration.id, to: 80 * Self.gibibyte, system: .macOS)
        var entries = SyntheticGPT.appleSilicon(diskSize: Self.macOSDisk)
        entries[2].attributes = 1
        let descriptor = open(bundle.rootDisk.path, O_RDWR)
        try #require(descriptor >= 0)
        for write in SyntheticGPT.writes(diskSize: Self.macOSDisk, entries: entries) {
            _ = pwrite(descriptor, [UInt8](write.bytes), write.bytes.count, off_t(write.offset))
        }
        close(descriptor)
        let before = try bytes(64 << 10, at: 0, of: bundle.rootDisk)

        await #expect(throws: StorageError.self) {
            try await store.growDisk(of: configuration.id, plan) { _ in }
        }

        #expect(try size(of: bundle.rootDisk) == Self.macOSDisk)
        #expect(try bytes(64 << 10, at: 0, of: bundle.rootDisk) == before)
        #expect(try dotFiles(in: bundle).isEmpty)
        await store.trash.settle()
    }

    // Cancelled while the recovery container moves: the disk is as it was and its copy goes.
    @Test func aCancelLeavesTheDiskAsItWas() async throws {
        let (configuration, bundle, table) = try await macOSMachine()
        let plan = try await store.growthPlan(of: configuration.id, to: 80 * Self.gibibyte, system: .macOS)
        let progress = GrowthProgress()
        let proceed = DispatchSemaphore(value: 0)
        let store = self.store
        let growth = Task {
            try await store.growDisk(of: configuration.id, plan) { fraction in
                if progress.add(fraction) { proceed.wait() }
            }
        }
        while progress.fractions.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        growth.cancel()
        proceed.signal()

        await #expect(throws: CancellationError.self) { try await growth.value }
        #expect(try size(of: bundle.rootDisk) == Self.macOSDisk)
        #expect(try DiskImageFile.partitionTable(of: bundle.rootDisk, diskSize: Self.macOSDisk) == table)
        #expect(try bytes(1 << 20, at: table.partitions[2].first * 512, of: bundle.rootDisk) == Self.pattern(0))
        #expect(try dotFiles(in: bundle).isEmpty)
        await store.trash.settle()
    }

    @Test func reclaimsALeftoverGrowth() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try Data(repeating: 3, count: 8192).write(to: bundle.url.appending(path: ".disk.img.growing"))

        await store.reclaim(leftBefore: try await startedAfter())
        await store.trash.settle()

        #expect(try dotFiles(in: bundle).isEmpty)
        #expect(try read(4, from: bundle.rootDisk) == "BOOT")
    }

    // The system container last grows without a move: both tables at the new end, the old backup cleared.
    @Test func growsAMacOSDiskWhoseSystemContainerIsLast() async throws {
        let (configuration, bundle, table) = try await macOSMachine(runs: [], recovery: false)
        let grown = 80 * Self.gibibyte

        let plan = try await store.growthPlan(of: configuration.id, to: grown, system: .macOS)
        let layout = try #require(plan.macOS)
        #expect(layout.move == nil && plan.hostWrites == 2 * 16_384)
        try await store.growDisk(of: configuration.id, plan) { _ in }

        let disk = bundle.rootDisk
        #expect(try size(of: disk) == grown)
        let read = try DiskImageFile.partitionTable(of: disk, diskSize: grown)
        #expect(read.partitions == table.partitions)
        #expect(read.lastUsable == (80 << 21) - 34 && read.alternate == (80 << 21) - 1)
        for write in layout.table.encoded(diskSize: grown) {
            #expect(try bytes(write.bytes.count, at: write.offset, of: disk) == [UInt8](write.bytes))
        }
        #expect(try bytes(6, at: table.partitions[1].first * 512 + (4 << 30), of: disk) == Array("SYSTEM".utf8))
        #expect(
            try bytes(Int(layout.oldBackup.count), at: layout.oldBackup.lowerBound, of: disk).allSatisfy { $0 == 0 })
        #expect(try dotFiles(in: bundle).isEmpty)
        await store.trash.settle()
    }

    @Test func refusesAMacOSLayoutItCannotGrow() async throws {
        let (configuration, bundle, _) = try await macOSMachine(runs: [])
        let descriptor = open(bundle.rootDisk.path, O_RDWR)
        try #require(descriptor >= 0)
        let entries =
            Array(SyntheticGPT.appleSilicon(diskSize: Self.macOSDisk).prefix(2)) + [
                SyntheticGPT.Entry(type: PartitionType.basicData, first: 125_000_000, last: 125_100_000)
            ]
        for write in SyntheticGPT.writes(diskSize: Self.macOSDisk, entries: entries) {
            _ = pwrite(descriptor, [UInt8](write.bytes), write.bytes.count, off_t(write.offset))
        }
        close(descriptor)

        await #expect(throws: DiskLayoutProblem.lastPartition("Microsoft basic data")) {
            try await store.growthPlan(of: configuration.id, to: 80 * Self.gibibyte, system: .macOS)
        }
        try write("NOTGPT", at: 512, to: bundle.rootDisk)
        await #expect(throws: DiskLayoutProblem.table(.notGPT)) {
            try await store.growthPlan(of: configuration.id, to: 80 * Self.gibibyte, system: .macOS)
        }
        #expect(try size(of: bundle.rootDisk) == Self.macOSDisk)
    }

    // The move is made in a clone, which a volume of another file system cannot make at once (ST-02).
    @Test func refusesAMacOSDiskOnAVolumeThatCannotClone() async throws {
        let volume = try AttachedVolume(in: root, size: "32m", fileSystem: "ExFAT")
        defer { volume.detach() }
        let store = FileMachineStore(
            library: volume.mountPoint.appending(path: "Machines", directoryHint: .isDirectory),
            sshConfiguration: root.appending(path: "SSH/config"))
        let id = VirtualMachineID()
        let bundle = store.bundle(for: id)
        try FileManager.default.createDirectory(at: bundle.url, withIntermediateDirectories: true)
        try Data(repeating: 0, count: 1 << 20).write(to: bundle.rootDisk)

        await #expect(throws: DiskLayoutProblem.volumeCannotClone(AttachedVolume.name)) {
            try await store.growthPlan(of: id, to: 2 << 20, system: .macOS)
        }
        let plan = try await store.growthPlan(of: id, to: 2 << 20, system: .linux)
        #expect(plan.macOS == nil && plan.current == 1 << 20)
    }
}

final class GrowthProgress: Sendable {
    private let recorded = Mutex<[Double]>([])

    // True for the first.
    @discardableResult
    func add(_ fraction: Double) -> Bool {
        recorded.withLock { recorded in
            recorded.append(fraction)
            return recorded.count == 1
        }
    }

    var fractions: [Double] { recorded.withLock { $0 } }
}
