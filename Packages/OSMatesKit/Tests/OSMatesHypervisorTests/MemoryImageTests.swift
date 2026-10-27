import Darwin
import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// ADR-0064: a machine's memory in a file of its blocks of data only, read back into memory nothing has written.
@Suite(.timeLimit(.minutes(1))) final class MemoryImageTests {
    let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-memory-\(UUID())")
    var mappings: [GuestMemory] = []

    init() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        for memory in mappings {
            munmap(memory.pointer, Int(memory.size))
        }
        try? FileManager.default.removeItem(at: folder)
    }

    static let page = MemoryImage.page

    func memory(size: Int) -> GuestMemory {
        let pointer = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0)
        #expect(pointer != MAP_FAILED)
        let memory = GuestMemory(
            base: MemoryMap.ram, size: UInt64(size),
            pointer: pointer ?? UnsafeMutableRawPointer.allocate(byteCount: size, alignment: Self.page))
        mappings.append(memory)
        return memory
    }

    // Each page in `pages` gets bytes of its own; the others stay zero.
    static func fill(_ memory: GuestMemory, pages: [Int]) {
        for page in pages {
            for offset in stride(from: 0, to: Self.page, by: 8) {
                let address = page * Self.page + offset
                memory.pointer.storeBytes(
                    of: UInt64(address) &* 0x9E37_79B9_7F4A_7C15 | 1, toByteOffset: address, as: UInt64.self)
            }
        }
    }

    // The 16 KiB pages of `memory` the host keeps in memory.
    static func residentPages(of memory: GuestMemory) -> Set<Int> {
        let size = Int(memory.size)
        var residency = [CChar](repeating: 0, count: size / Int(getpagesize()))
        #expect(mincore(memory.pointer, size, &residency) == 0)
        let pagesPerPage = Self.page / Int(getpagesize())
        return Set(residency.indices.filter { residency[$0] & CChar(MINCORE_INCORE) != 0 }.map { $0 / pagesPerPage })
    }

    static func dataRegions(of url: URL) -> [Range<Int>] {
        let descriptor = open(url.path, O_RDONLY)
        defer { close(descriptor) }
        var regions: [Range<Int>] = []
        var offset: off_t = 0
        while true {
            let start = lseek(descriptor, offset, SEEK_DATA)
            guard start >= 0 else { break }
            let end = lseek(descriptor, start, SEEK_HOLE)
            regions.append(Int(start)..<Int(end))
            offset = end
        }
        return regions
    }

    static let block = MemoryImage.block
    static let pagesPerBlock = MemoryImage.block / MemoryImage.page

    // The 16 KiB pages of `memory` the host keeps in memory or has paged out.
    static func touchedPages(of memory: GuestMemory) -> Set<Int> {
        let size = Int(memory.size)
        var residency = [CChar](repeating: 0, count: size / Int(getpagesize()))
        #expect(mincore(memory.pointer, size, &residency) == 0)
        let pagesPerPage = Self.page / Int(getpagesize())
        let touched = CChar(MINCORE_INCORE | MINCORE_PAGED_OUT)
        return Set(residency.indices.filter { residency[$0] & touched != 0 }.map { $0 / pagesPerPage })
    }

    static func contents(of url: URL) throws -> Data {
        try Data(contentsOf: url, options: .uncached)
    }

    // Data in blocks 0, 3 and 4, a page of zeros among block 3's, and block 5 with a page of zeros alone.
    @Test func writesWholeMebibytesAndLeavesBlocksWithoutDataAsHoles() throws {
        let size = 8 << 20
        let source = memory(size: size)
        let perBlock = Self.pagesPerBlock
        Self.fill(source, pages: [0, 1, 3 * perBlock + 5, 4 * perBlock + perBlock - 1])
        memset(source.pointer + (3 * perBlock + 10) * Self.page, 0, Self.page)
        memset(source.pointer + (5 * perBlock + 2) * Self.page, 0, Self.page)
        let file = folder.appending(path: "memory.bin")

        let written = try MemoryImage.write(source, to: file)

        #expect(written == 3 * Self.block)
        #expect(Self.dataRegions(of: file) == [0..<Self.block, 3 * Self.block..<5 * Self.block])
        #expect(try Self.contents(of: file) == Data(bytes: source.pointer, count: size))
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    // The rest of each block goes from the buffer of zeros, so the pages the guest never touched stay out of memory.
    @Test func writesUntouchedPagesAsZerosWithoutTouchingThem() throws {
        let size = 4 << 20
        let source = memory(size: size)
        let perBlock = Self.pagesPerBlock
        let pages = [1, perBlock + 7, 2 * perBlock + 30, 3 * perBlock + perBlock - 1]
        Self.fill(source, pages: pages)
        memset(source.pointer + 9 * Self.page, 0, Self.page)
        let file = folder.appending(path: "memory.bin")

        let written = try MemoryImage.write(source, to: file)

        #expect(written == size)
        #expect(Self.touchedPages(of: source) == Set(pages + [9]))
        #expect(try Self.contents(of: file) == Data(bytes: source.pointer, count: size))
    }

    // Data runs across the edge of a 64 MiB stripe, and gaps of one page.
    @Test func readsBackEveryByte() throws {
        let size = MemoryImage.stripe + Self.block
        let source = memory(size: size)
        let edge = MemoryImage.stripe / Self.page
        Self.fill(source, pages: [0, 2, 4] + Array(edge - 3..<edge + 3) + [edge + 10, edge + 63])
        let file = folder.appending(path: "memory.bin")
        _ = try MemoryImage.write(source, to: file)
        let target = memory(size: size)

        let read = try MemoryImage.read(from: file, into: target)

        #expect(read == 3 * Self.block, "blocks 0, 63 and 64")
        #expect(memcmp(source.pointer, target.pointer, size) == 0)
    }

    // A hole is not read, so its pages stay as the mapping made them: zero, and not even in memory.
    @Test func leavesHolesAsZeros() throws {
        let size = 4 << 20
        let source = memory(size: size)
        Self.fill(source, pages: [3])
        let file = folder.appending(path: "memory.bin")
        _ = try MemoryImage.write(source, to: file)
        let target = memory(size: size)

        _ = try MemoryImage.read(from: file, into: target)

        #expect(Self.residentPages(of: target) == Set(0..<Self.pagesPerBlock))
        #expect(memcmp(source.pointer, target.pointer, size) == 0)
    }

    // A run of blocks goes in as few calls as IOV_MAX vectors allow, every other page from the zeros.
    @Test func writesARunOfBlocksInFewCalls() throws {
        let size = 32 << 20
        let source = memory(size: size)
        Self.fill(source, pages: Array(stride(from: 0, to: size / Self.page, by: 2)))
        let file = folder.appending(path: "memory.bin")
        let calls = Atomic(0)

        let written = try MemoryImage.write(source, to: file) { descriptor, vectors, count, offset in
            calls.add(1, ordering: .relaxed)
            return pwritev(descriptor, vectors, count, offset)
        }

        #expect(written == size)
        #expect(calls.load(ordering: .relaxed) == 2, "2048 vectors")
        #expect(try Self.contents(of: file) == Data(bytes: source.pointer, count: size))
    }

    // A write that takes part of its vectors goes on from the byte where it stopped.
    @Test func finishesShortWrites() throws {
        let size = 4 << 20
        let source = memory(size: size)
        Self.fill(source, pages: [0, 1, 5, 70, 71, 200])
        let file = folder.appending(path: "memory.bin")

        let written = try MemoryImage.write(source, to: file) { descriptor, vectors, count, offset in
            var left = 100_003
            var taken: [iovec] = []
            for vector in UnsafeBufferPointer(start: vectors, count: Int(count)) where left > 0 {
                taken.append(iovec(iov_base: vector.iov_base, iov_len: min(left, vector.iov_len)))
                left -= taken[taken.count - 1].iov_len
            }
            return pwritev(descriptor, taken, Int32(taken.count), offset)
        }

        #expect(written == 3 * Self.block, "blocks 0, 1 and 3")
        #expect(try Self.contents(of: file) == Data(bytes: source.pointer, count: size))
    }

    @Test func failsCleanlyWhenAWriteFails() {
        let source = memory(size: 4 << 20)
        Self.fill(source, pages: [0, 2 * Self.pagesPerBlock + 5])
        let file = folder.appending(path: "memory.bin")
        let calls = Atomic(0)

        #expect(throws: HypervisorError.snapshotFailed(MachineHolds.fullVolume(holding: file.path))) {
            try MemoryImage.write(source, to: file) { descriptor, vectors, count, offset in
                guard calls.add(1, ordering: .relaxed).newValue < 2 else {
                    errno = ENOSPC
                    return -1
                }
                return pwritev(descriptor, vectors, count, offset)
            }
        }
        #expect(calls.load(ordering: .relaxed) == 2, "blocks 0 and 2")
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func refusesAnImageOfAnotherSize() throws {
        let file = folder.appending(path: "memory.bin")
        _ = try MemoryImage.write(memory(size: 2 << 20), to: file)

        #expect(throws: HypervisorError.self) {
            try MemoryImage.read(from: file, into: memory(size: 4 << 20))
        }
    }
}
