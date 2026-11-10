import Testing

@testable import OSMatesGPU

// The host-visible region's bookkeeping: whole 16 KiB pages, inside the region, never over another blob.
@Suite struct GPUMappedRangesTests {
    typealias Refusal = GPUMappedRanges.Refusal

    static let page: UInt64 = 16384

    @Test func refusesWhatTheMacCannotMap() {
        let ranges = GPUMappedRanges(size: 64 * Self.page)
        #expect(ranges.refusal(offset: 0, length: Self.page) == nil)
        #expect(ranges.refusal(offset: 4096, length: Self.page) == .unaligned, "a 4 KiB guest's offset")
        #expect(ranges.refusal(offset: 0, length: 4096) == .unaligned, "a 4 KiB guest's size")
        #expect(ranges.refusal(offset: 0, length: 0) == .empty)
        #expect(ranges.refusal(offset: 63 * Self.page, length: Self.page) == nil, "the last page")
        #expect(ranges.refusal(offset: 63 * Self.page, length: 2 * Self.page) == .outside)
        #expect(ranges.refusal(offset: 64 * Self.page, length: Self.page) == .outside)
        let wraps = UInt64.max - Self.page + 1
        #expect(ranges.refusal(offset: wraps, length: 2 * Self.page) == .outside, "an offset whose end wraps")
        #expect(ranges.refusal(offset: Self.page, length: wraps) == .outside)
    }

    @Test func refusesAnOverlapOnEitherSide() throws {
        var ranges = GPUMappedRanges(size: 64 * Self.page)
        try ranges.insert(resource: 1, offset: 4 * Self.page, length: 4 * Self.page)
        #expect(ranges.refusal(offset: 2 * Self.page, length: 3 * Self.page) == .overlaps(1), "its start")
        #expect(ranges.refusal(offset: 7 * Self.page, length: 2 * Self.page) == .overlaps(1), "its end")
        #expect(ranges.refusal(offset: 5 * Self.page, length: Self.page) == .overlaps(1), "inside it")
        #expect(ranges.refusal(offset: 0, length: 16 * Self.page) == .overlaps(1), "all of it")
        #expect(ranges.refusal(offset: 0, length: 4 * Self.page) == nil, "up to its start")
        #expect(ranges.refusal(offset: 8 * Self.page, length: 4 * Self.page) == nil, "from its end")
        #expect(throws: Refusal.overlaps(1)) {
            try ranges.insert(resource: 2, offset: 6 * Self.page, length: Self.page)
        }
        #expect(ranges.bytes == 4 * Self.page && ranges.resources == [1])
    }

    // Inserted in any order, kept by offset; bytes follow what is in.
    @Test func keepsRangesByOffset() throws {
        var ranges = GPUMappedRanges(size: 64 * Self.page)
        for (resource, page) in [(1, 40), (2, 0), (3, 20), (4, 10), (5, 30)] as [(UInt32, UInt64)] {
            try ranges.insert(resource: resource, offset: page * Self.page, length: 2 * Self.page)
        }
        #expect(ranges.resources == [2, 4, 3, 5, 1])
        #expect(ranges.bytes == 10 * Self.page)
        #expect(ranges.refusal(offset: 21 * Self.page, length: Self.page) == .overlaps(3))
        #expect(ranges.refusal(offset: 22 * Self.page, length: 8 * Self.page) == nil, "between 3 and 5")
        #expect(ranges.remove(resource: 3) == (20 * Self.page)..<(22 * Self.page))
        #expect(ranges.remove(resource: 3) == nil)
        #expect(ranges.refusal(offset: 21 * Self.page, length: Self.page) == nil)
        #expect(ranges.range(of: 5) == (30 * Self.page)..<(32 * Self.page))
        #expect(ranges.bytes == 8 * Self.page)
        ranges.removeAll()
        #expect(ranges.resources.isEmpty && ranges.bytes == 0)
    }
}
