import Darwin
import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

// Other suites allocate in this process meanwhile, so each figure is the best of a few tries.
@Suite(.serialized, .timeLimit(.minutes(1))) struct SystemProcessMemoryTests {
    static let size = 64 << 20
    static let tries = 5
    let memory = SystemProcessMemory()

    func current() throws -> UInt64 {
        try #require(memory.footprint()).current
    }

    // Each page touched once, through a pointer the optimizer keeps.
    static func touch(_ base: UnsafeMutableRawPointer, writing: Bool) -> UInt8 {
        let page = Int(getpagesize())
        var sum: UInt8 = 0
        for offset in stride(from: 0, to: size, by: page) {
            let byte = base.advanced(by: offset).assumingMemoryBound(to: UInt8.self)
            if writing {
                byte.pointee = 1
            } else {
                sum &+= byte.pointee
            }
        }
        return sum
    }

    @Test func readsTheAnonymousMemoryItWrites() throws {
        var grown: [Int64] = []
        var fallen: [Int64] = []
        var peaks: [(peak: UInt64, high: UInt64)] = []
        for _ in 0..<Self.tries {
            let mapped = mmap(nil, Self.size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
            let base = try #require(mapped == MAP_FAILED ? nil : mapped)
            let before = try current()
            _ = Self.touch(base, writing: true)
            let written = try #require(memory.footprint())
            munmap(base, Self.size)
            let after = try #require(memory.footprint())
            grown.append(Int64(written.current) - Int64(before))
            fallen.append(Int64(written.current) - Int64(after.current))
            peaks.append((after.peak, written.current))
        }
        #expect((grown.max() ?? 0) >= 60 << 20, "\(grown)")
        #expect((fallen.max() ?? 0) >= 60 << 20, "\(fallen)")
        #expect(peaks.allSatisfy { $0.peak >= $0.high }, "the peak keeps the high mark: \(peaks)")
    }

    // A resident-size reader fails this one: the pages count as resident, not as dirty.
    @Test func leavesOutCleanFileBackedPages() throws {
        let file = FileManager.default.temporaryDirectory.appending(path: "osmates-footprint-\(UUID().uuidString)")
        try Data(repeating: 7, count: Self.size).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let descriptor = open(file.path, O_RDONLY)
        try #require(descriptor >= 0)
        defer { close(descriptor) }
        var grown: [Int64] = []
        for _ in 0..<Self.tries {
            let mapped = mmap(nil, Self.size, PROT_READ, MAP_SHARED, descriptor, 0)
            let base = try #require(mapped == MAP_FAILED ? nil : mapped)
            let before = try current()
            #expect(Self.touch(base, writing: false) == UInt8(truncatingIfNeeded: 7 * (Self.size / Int(getpagesize()))))
            grown.append(Int64(try current()) - Int64(before))
            munmap(base, Self.size)
        }
        #expect((grown.min() ?? .max) < 8 << 20, "\(grown)")
    }

    // ADR-0002's canary: the same ledger as proc_pid_rusage's, read here only, in the test.
    @Test func agreesWithProcPidRusage() throws {
        var gaps: [Int64] = []
        for _ in 0..<Self.tries {
            let read = try current()
            var information = rusage_info_v6()
            let result = withUnsafeMutablePointer(to: &information) {
                $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, $0)
                }
            }
            try #require(result == 0)
            gaps.append(abs(Int64(information.ri_phys_footprint) - Int64(read)))
        }
        #expect((gaps.min() ?? .max) <= 1 << 20, "\(gaps)")
    }

    @Test func readsTheRevisionsTheSDKCounts() {
        #expect(SystemProcessMemory.revision1 == 38 && SystemProcessMemory.revision3 == 84)
    }
}
