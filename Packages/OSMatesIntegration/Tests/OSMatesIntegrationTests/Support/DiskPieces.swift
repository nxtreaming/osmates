import Darwin
import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import OSMatesTesting
import Testing

@testable import OSMatesStorage

// A step taken while a machine on a disk in many pieces writes, and what its windows hold the guest's writes to
// (ADR-0053).
struct DiskStep {
    var name: String
    var bounds: DiskStepBounds
    // It copies the running disk, which the worker logs as a hold.
    var copies = false
    var perform: () async throws -> Void

    var deletes: Bool {
        bounds.trash != nil
    }
}

// Disk images in many pieces, as months of clones and snapshots leave them, made on the host while their machine is
// stopped; the guest reads the same bytes (ADR-0053).
extension IntegrationEnvironment {
    static let block = 4096

    // The host's own syncs reach the guest too, with no step running (ADR-0053): a step's mark waits until the load has
    // run 30 seconds with no write of half the step's bound, for up to 5 minutes.
    func waitsForQuietWrites(before step: DiskStep, _ writes: () throws -> [GuestWrite]) async throws {
        let started = ContinuousClock.now
        let quiet = step.bounds.step / 2
        // A load just started may not have logged a second yet.
        var since = (try? writes())?.last?.at
        var stalls: [Int] = []
        while true {
            try await Task.sleep(for: .seconds(10))
            let fresh = try (since == nil ? (try? writes()) ?? [] : writes()).filter { $0.at > since ?? -.infinity }
            if let last = fresh.last(where: { $0.took >= quiet }) {
                stalls += fresh.map(\.took).filter { $0 >= quiet }
                since = last.at
            } else if let first = fresh.first, let last = fresh.last, last.at - (since ?? first.at) >= 30 {
                break
            }
            since = since ?? fresh.first?.at
            guard ContinuousClock.now - started < .seconds(300) else {
                Issue.record("the host did not settle before \(step.name): writes of \(stalls) ms with no step running")
                return
            }
        }
        if !stalls.isEmpty {
            print(
                "Disk writes: before \(step.name) writes took \(stalls) ms with no step running; "
                    + "it waited \(ContinuousClock.now - started) for 30 s with none of \(quiet) ms.")
        }
    }

    func emptiesTheTrash(after step: String) async throws {
        let trash = FileMachineStore.defaultLibrary.appending(
            path: LibraryTrash.folderName, directoryHint: .isDirectory)
        #expect(
            try await eventually(timeout: .seconds(300)) {
                ((try? FileManager.default.contentsOfDirectory(atPath: trash.path)) ?? []).isEmpty
            }, "the trash still holds what \(step) left")
    }

    // Each round clones the image, rewrites `writes` random 4 KiB blocks of its data with their own bytes, which moves
    // them, syncing every second write, and deletes the clone.
    static func fragment(_ url: URL, rounds: Int, writes: Int) throws {
        let clone = url.deletingLastPathComponent().appending(path: ".\(url.lastPathComponent).fragmenting")
        for _ in 0..<rounds {
            try DiskImageFile.copy(url, to: clone)
            defer { unlink(clone.path) }
            try rewrite(url, writes: writes)
        }
    }

    // Writes `writes` random 4 KiB blocks of the file's data again with their own bytes, syncing every second write.
    static func rewrite(_ url: URL, writes: Int) throws {
        try write(url, blocks: writes, inData: true)
    }

    // Writes a pattern into `writes` random 4 KiB blocks anywhere in the file, as random writes into a sparse disk do,
    // syncing every second write.
    static func scatter(_ url: URL, writes: Int) throws {
        try write(url, blocks: writes, inData: false)
    }

    private static func write(_ url: URL, blocks count: Int, inData: Bool) throws {
        let descriptor = open(url.path, O_RDWR)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let size = lseek(descriptor, 0, SEEK_END)
        let runs = inData ? try dataRuns(descriptor) : [0..<size]
        let blocks = runs.map { $0.lowerBound / off_t(block)..<$0.upperBound / off_t(block) }.filter { !$0.isEmpty }
        let total = blocks.reduce(0) { $0 + $1.count }
        try #require(total > 0)
        var bytes = [UInt8](repeating: 0x5A, count: block)
        for index in 0..<count {
            var pick = Int.random(in: 0..<total)
            var chosen: off_t = 0
            for run in blocks {
                if pick < run.count {
                    chosen = run.lowerBound + off_t(pick)
                    break
                }
                pick -= run.count
            }
            let offset = chosen * off_t(block)
            if inData {
                try #require(pread(descriptor, &bytes, block, offset) == block)
            } else {
                bytes[0] = UInt8(truncatingIfNeeded: index)
            }
            try #require(pwrite(descriptor, bytes, block, offset) == block)
            if index % 2 == 1 {
                try #require(fsync(descriptor) == 0)
            }
        }
        try #require(fcntl(descriptor, F_FULLFSYNC) != -1)
    }

    // How long one pwrite of the file's first data block, with its own bytes, takes: the call that waits when APFS
    // charges the file for a clone's data.
    static func timedRewrite(_ url: URL) throws -> Duration {
        let descriptor = open(url.path, O_RDWR)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        let offset = try #require(try dataRuns(descriptor).first).lowerBound
        var bytes = [UInt8](repeating: 0, count: block)
        try #require(pread(descriptor, &bytes, block, offset) == block)
        var written = 0
        let took = ContinuousClock().measure { written = pwrite(descriptor, bytes, block, offset) }
        try #require(written == block)
        return took
    }

    static func timedSync(_ url: URL) throws -> Duration {
        let descriptor = open(url.path, O_RDWR)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var result: Int32 = 0
        let took = ContinuousClock().measure { result = fcntl(descriptor, F_FULLFSYNC) }
        try #require(result != -1)
        return took
    }

    static func extents(of url: URL) async throws -> Int {
        try await DiskImageFile.extents(of: url)
    }

    // As `vm info` sees the image.
    static func usage(of url: URL) async throws -> DiskUsage {
        var status = stat()
        try #require(stat(url.path, &status) == 0)
        return DiskUsage(
            size: UInt64(max(status.st_size, 0)), allocated: UInt64(max(status.st_blocks, 0)) * 512,
            layout: try await DiskImageFile.layout(of: url))
    }

    static func fullClones(of url: URL) throws -> Int {
        try DiskImageFile.fullClones(of: url)
    }

    static func cloneID(of url: URL) throws -> UInt64? {
        try DiskImageFile.cloneID(of: url)
    }

    // As a disk's growth does it (ADR-0088).
    static func grow(_ url: URL, to size: UInt64) throws {
        try DiskImageFile.grow(url, to: size)
    }

    // A stopped machine's partition table, read on the host as osmatesd reads it.
    static func partitionTable(of url: URL) throws -> GUIDPartitionTable {
        let size = try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64 ?? 0
        return try DiskImageFile.partitionTable(of: url, diskSize: size)
    }

    private static func dataRuns(_ descriptor: Int32) throws -> [Range<off_t>] {
        var runs: [Range<off_t>] = []
        var position: off_t = 0
        while true {
            let data = lseek(descriptor, position, SEEK_DATA)
            guard data >= 0 else { return runs }
            let hole = lseek(descriptor, data, SEEK_HOLE)
            runs.append(data..<hole)
            position = hole
        }
    }
}
