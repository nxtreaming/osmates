import Testing

@testable import OSMatesHypervisor

@Suite struct GuestRangesTests {
    // The ranges a command's PRPs name, out of order in memory, joined where they follow each other.
    @Test func gathersAndScattersGuestRanges() {
        let memory = UnsafeMutableRawBufferPointer.allocate(byteCount: 16384, alignment: 4096)
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 16384, alignment: 4096)
        defer {
            memory.deallocate()
            buffer.deallocate()
        }
        for index in memory.indices {
            memory[index] = UInt8(truncatingIfNeeded: index * 13 + index / 256)
        }
        guard let base = memory.baseAddress else { return }
        var ranges = GuestRanges()
        ranges.append(base.advanced(by: 8192), count: 4096)
        ranges.append(base.advanced(by: 12288), count: 1000)
        ranges.append(base, count: 3096)
        #expect(ranges.parts.count == 2 && ranges.count == 8192)
        let expected = Array(memory[8192..<13288]) + Array(memory[0..<3096])
        ranges.gather(into: buffer)
        #expect(Array(buffer[0..<8192]) == expected)

        memory.initializeMemory(as: UInt8.self, repeating: 0)
        ranges.scatter(from: UnsafeRawBufferPointer(buffer))
        #expect(Array(memory[8192..<13288]) + Array(memory[0..<3096]) == expected)
        #expect(memory[3096..<8192].allSatisfy { $0 == 0 } && memory[13288...].allSatisfy { $0 == 0 })
    }

    @Test func joinsRangesThatFollowEachOther() {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: 8192, alignment: 4096)
        defer { buffer.deallocate() }
        guard let base = buffer.baseAddress else { return }
        var ranges = GuestRanges()
        ranges.append(base, count: 4096)
        ranges.append(base.advanced(by: 4096), count: 4096)
        #expect(ranges.parts.count == 1 && ranges.count == 8192)
        let rest = ranges.dropping(5000)
        #expect(rest.parts.first?.baseAddress == base.advanced(by: 5000) && rest.count == 3192)
    }
}
