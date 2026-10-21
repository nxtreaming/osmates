import Darwin
import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// ADR-0064: a machine's memory in a file of its data only, read back into memory nothing has written.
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

    @Test func writesOnlyPagesWithData() throws {
        let size = 8 << 20
        let source = memory(size: size)
        Self.fill(source, pages: [0, 1, 2, 7, 100, 101, 511])
        let file = folder.appending(path: "memory.bin")

        let written = try MemoryImage.write(source, to: file)

        #expect(written == 7 * Self.page)
        #expect(
            Self.dataRegions(of: file) == [
                0..<3 * Self.page, 7 * Self.page..<8 * Self.page, 100 * Self.page..<102 * Self.page,
                511 * Self.page..<512 * Self.page,
            ])
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
    }

    // Data runs across the edge of a 64 MiB stripe, and gaps of one page.
    @Test func readsBackEveryByte() throws {
        let size = MemoryImage.stripe + 64 * Self.page
        let source = memory(size: size)
        let edge = MemoryImage.stripe / Self.page
        let pages = [0, 2, 4] + Array(edge - 3..<edge + 3) + [edge + 10, edge + 63]
        Self.fill(source, pages: pages)
        let file = folder.appending(path: "memory.bin")
        _ = try MemoryImage.write(source, to: file)
        let target = memory(size: size)

        let read = try MemoryImage.read(from: file, into: target)

        #expect(read == pages.count * Self.page)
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

        #expect(Self.residentPages(of: target) == [3])
        #expect(memcmp(source.pointer, target.pointer, size) == 0)
    }

    // A page the guest never touched is not read either, which would have the host give it memory.
    @Test func leavesUntouchedPagesOutOfMemory() throws {
        let source = memory(size: 4 << 20)
        Self.fill(source, pages: [5, 6])
        memset(source.pointer + 9 * Self.page, 0, Self.page)
        let file = folder.appending(path: "memory.bin")

        let written = try MemoryImage.write(source, to: file)

        #expect(written == 2 * Self.page)
        #expect(Self.residentPages(of: source) == [5, 6, 9])
    }

    @Test func failsCleanlyWhenAWriteFails() {
        let source = memory(size: 2 << 20)
        Self.fill(source, pages: [0, 10, 20])
        let file = folder.appending(path: "memory.bin")
        let calls = Atomic(0)

        #expect(throws: HypervisorError.snapshotFailed(MachineHolds.fullVolume(holding: file.path))) {
            try MemoryImage.write(source, to: file) { descriptor, bytes, count, offset in
                guard calls.add(1, ordering: .relaxed).newValue < 2 else {
                    errno = ENOSPC
                    return -1
                }
                return pwrite(descriptor, bytes, count, offset)
            }
        }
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
