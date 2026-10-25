import Foundation
import OSMatesDomain
import Testing

// WE-17: Windows sees one processor package of identical cores, a core for each vCPU, with each core's level 1 caches
// and one level 2 they share, from the PPTT and SMBIOS's caches, whose level 1 sizes are the socket's totals, and has
// a DBG2 but no IORT (ADR-0076).
extension IntegrationTests.Windows {
    func describesItsProcessors(_ run: WindowsRun) throws {
        let count = try run.configuration().cpuCount
        let caches = try VCPUCaches.current()
        let seen = try WindowsProcessors.read(run.name, in: run.environment)
        let every = count == 64 ? UInt64.max : UInt64(1) << count - 1
        #expect(seen.processors == 1 && seen.cores == count && seen.logicalProcessors == count, "\(seen)")
        #expect(seen.l2CacheSize == caches.l2.kibibytes, "\(seen) \(caches)")
        #expect(
            seen.caches.sorted()
                == [count * caches.l1Data.kibibytes, count * caches.l1Instruction.kibibytes, caches.l2.kibibytes]
                .sorted(),
            "\(seen) \(caches)")

        #expect(seen.packages == [every], "\(seen.relations)")
        let cores = seen.coreRelations
        #expect(cores.count == count, "\(seen.relations)")
        #expect(cores.allSatisfy { $0.flags == 0 && $0.efficiencyClass == 0 }, "\(seen.relations)")
        #expect(Set(cores.map(\.mask)) == Set((0..<count).map { UInt64(1) << $0 }), "\(seen.relations)")
        func cache(_ level: Int, _ type: Int, _ cache: VCPUCaches.Cache, _ mask: UInt64) -> WindowsProcessors.Cache {
            WindowsProcessors.Cache(
                level: level, type: type, size: cache.size, ways: cache.ways, lineSize: cache.lineSize, mask: mask)
        }
        let expected =
            cores.flatMap { [cache(1, 2, caches.l1Data, $0.mask), cache(1, 1, caches.l1Instruction, $0.mask)] }
            + [cache(2, 0, caches.l2, every)]
        let listed = seen.cacheRelations
        #expect(listed.count == expected.count && expected.allSatisfy(listed.contains), "\(seen.relations)")

        #expect(seen.tables.contains("PPTT") && seen.tables.contains("DBG2"), "\(seen.tables)")
        #expect(!seen.tables.contains("IORT"), "\(seen.tables)")
        print(
            "Windows sees \(seen.cores) cores of \(seen.processors) processor, tables \(seen.tables.joined(separator: " "))."
        )
    }
}
