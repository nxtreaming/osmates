import Foundation
import OSMatesDomain
import Testing

// The Mac's memory and heat, and what they hold back (ADR-0170).
@Suite struct HostConditionTests {
    @Test func levelsAreOrdered() {
        #expect(MemoryPressureLevel.normal < .warning && MemoryPressureLevel.warning < .critical)
        #expect(ThermalLevel.nominal < .fair && ThermalLevel.fair < .serious && ThermalLevel.serious < .critical)
        #expect(HostCondition.calm == HostCondition(memory: .normal, thermal: .nominal))
    }

    @Test func seriousHeatOrCriticalMemoryHoldsScheduledWork() {
        for memory in MemoryPressureLevel.allCases {
            for thermal in ThermalLevel.allCases {
                let condition = HostCondition(memory: memory, thermal: thermal)
                #expect(
                    condition.holdsScheduledWork == (thermal >= .serious || memory == .critical), "\(condition)")
                #expect((condition.reason != nil) == condition.holdsScheduledWork, "\(condition)")
            }
        }
        #expect(HostCondition(memory: .critical, thermal: .critical).reason == "the Mac is hot and short of memory")
        #expect(HostCondition(memory: .warning, thermal: .serious).reason == "the Mac is hot")
        #expect(HostCondition(memory: .critical, thermal: .fair).reason == "the Mac is short of memory")
        #expect(HostCondition.calm.description == "memory pressure normal, thermal state nominal")
    }

    @Test func ranksHoldersByMemoryThenName() {
        let ranked = MemoryHolder.ranked([
            MemoryHolder(name: "deb", memory: 4 << 30), MemoryHolder(name: "win", memory: 8 << 30),
            MemoryHolder(name: "arch", memory: 4 << 30),
        ])
        #expect(ranked.map(\.name) == ["win", "arch", "deb"])
    }
}
