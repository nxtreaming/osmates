import OSMatesDomain
import Testing

// When a disk is fragmented, and when its compaction may leave it so (ADR-0053).
@Suite struct DiskUsageTests {
    static let layout = DiskLayout(extents: 300_000, compactedSize: 50 << 30)

    @Test func isFragmentedFrom20000ExtentsAndMoreThan4AMiB() {
        let allocated: UInt64 = 10 << 30
        #expect(DiskUsage(size: 64 << 30, allocated: allocated, layout: Self.layout).isFragmented)
        #expect(!DiskUsage(size: 64 << 30, allocated: allocated).isFragmented, "not counted")
        #expect(
            !DiskUsage(size: 64 << 30, allocated: allocated, layout: DiskLayout(extents: 40_960, compactedSize: 0))
                .isFragmented)
        #expect(
            !DiskUsage(size: 64 << 30, allocated: 1 << 30, layout: DiskLayout(extents: 19_999, compactedSize: 0))
                .isFragmented)
    }

    @Test func compactionMayStayFragmentedWithLessThan20GiBLeftAfterTheCopy() {
        func disk(available: UInt64?) -> DiskUsage {
            DiskUsage(size: 64 << 30, allocated: 48 << 30, layout: Self.layout, volumeAvailable: available)
        }
        let roomy = disk(available: (50 << 30) + (20 << 30))
        #expect(roomy.roomAfterCompaction == 20 << 30)
        #expect(!roomy.compactionMayStayFragmented)
        let tight = disk(available: (50 << 30) + (20 << 30) - 1)
        #expect(tight.compactionMayStayFragmented)
        #expect(disk(available: 40 << 30).roomAfterCompaction == 0, "less room than the copy needs")
        #expect(disk(available: 40 << 30).compactionMayStayFragmented)
        #expect(disk(available: nil).roomAfterCompaction == nil)
        #expect(!disk(available: nil).compactionMayStayFragmented, "the volume was not read")
    }

    // Before the count the allocated bytes stand for the data.
    @Test func uncountedDiskCountsItsAllocatedBytes() {
        let disk = DiskUsage(size: 64 << 30, allocated: 48 << 30, volumeAvailable: 60 << 30)
        #expect(disk.roomAfterCompaction == 12 << 30)
        #expect(disk.compactionMayStayFragmented)
    }
}
