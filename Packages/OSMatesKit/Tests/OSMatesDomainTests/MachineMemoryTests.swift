import Foundation
import OSMatesDomain
import Testing

// A running machine's budget from its spec, and the words every surface shows (ADR-0149 points 2 and 5).
@Suite struct MachineMemoryTests {
    static func spec(_ engine: VirtualMachineEngineKind, memory: UInt64) -> VirtualMachineSpec {
        let boot: BootMethod =
            switch engine {
            case .hypervisor:
                .firmware(
                    FirmwareBoot(code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/vars.fd")))
            case .virtualization:
                .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/guest/Image"), commandLine: ""))
            }
        return VirtualMachineSpec(name: "dev", cpuCount: 4, memorySize: memory, boot: boot)
    }

    struct Budgeted: Sendable, CustomTestStringConvertible {
        var engine: VirtualMachineEngineKind
        var memory: UInt64
        var allowance: UInt64?
        var bytes: UInt64
        var shownAllowance: UInt64

        var testDescription: String { "\(engine) \(memory >> 20) MiB, allowance \(allowance.map(String.init) ?? "-")" }
    }

    @Test(arguments: [
        Budgeted(
            engine: .hypervisor, memory: 8 << 30, allowance: nil, bytes: (8 << 30) + (768 << 20),
            shownAllowance: 768 << 20),
        Budgeted(
            engine: .hypervisor, memory: 6 << 30, allowance: nil, bytes: (6 << 30) + (768 << 20),
            shownAllowance: 768 << 20),
        Budgeted(engine: .virtualization, memory: 4 << 30, allowance: nil, bytes: 512 << 20, shownAllowance: 512 << 20),
        Budgeted(engine: .virtualization, memory: 8 << 30, allowance: nil, bytes: 512 << 20, shownAllowance: 512 << 20),
        Budgeted(
            engine: .hypervisor, memory: 4 << 30, allowance: 16 << 20, bytes: (4 << 30) + (16 << 20),
            shownAllowance: 16 << 20),
        Budgeted(
            engine: .virtualization, memory: 4 << 30, allowance: 16 << 20, bytes: 16 << 20, shownAllowance: 16 << 20),
    ])
    func budgetsTheGuestAndTheAllowance(_ row: Budgeted) {
        let budget = MemoryBudget(for: Self.spec(row.engine, memory: row.memory), allowance: row.allowance)
        #expect(budget.bytes == row.bytes)
        #expect(budget.allowance == row.shownAllowance)
        #expect(budget.guestMemory == row.memory)
        #expect(budget.engine == row.engine)
    }

    @Test func aHugeGuestDoesNotWrapItsBudget() {
        let budget = MemoryBudget(for: Self.spec(.hypervisor, memory: .max - 1))
        #expect(budget.bytes == .max)
    }

    static func shown(_ bytes: UInt64) -> String {
        Int64(bytes).formatted(.byteCount(style: .memory))
    }

    static let engine = MemoryBudget(for: spec(.hypervisor, memory: 6 << 30))
    static let virtualization = MemoryBudget(for: spec(.virtualization, memory: 4 << 30))

    @Test func wordsTheMemory() {
        let within = MachineMemory(
            footprint: 6_871_947_673, peak: 6_979_321_856, budget: Self.engine, isOverBudget: false)
        let budget = Self.shown(Self.engine.bytes)
        #expect(
            within.text
                == "Memory: \(Self.shown(6_871_947_673)) on the Mac, within its \(budget) budget; at most "
                + "\(Self.shown(6_979_321_856)) since it started.")
        let over = MachineMemory(
            footprint: 7_730_941_132, peak: 7_730_941_132, budget: Self.engine, isOverBudget: true)
        let overLine =
            "\(Self.shown(7_730_941_132)) on the Mac, over its \(budget) budget (the guest's \(Self.shown(6 << 30)) "
            + "and \(Self.shown(768 << 20)) for OSMates). Shut it down and start it again to give the memory back."
        #expect(over.text == "Memory: " + overLine)
        #expect(over.noticeBody == overLine)

        let worker = MachineMemory(
            footprint: 84 << 20, peak: 90 << 20, budget: Self.virtualization, isOverBudget: false)
        #expect(
            worker.text
                == "Memory: OSMates' process for it takes \(Self.shown(84 << 20)), within its \(Self.shown(512 << 20)) "
                + "budget; Virtualization.framework holds the guest's \(Self.shown(4 << 30)) in a process of its own, "
                + "which Activity Monitor lists by the machine's name.")
        let leaking = MachineMemory(
            footprint: 600 << 20, peak: 600 << 20, budget: Self.virtualization, isOverBudget: true)
        let leakingLine =
            "OSMates' process for it takes \(Self.shown(600 << 20)), over its \(Self.shown(512 << 20)) budget. Shut it "
            + "down and start it again to give the memory back."
        #expect(leaking.text == "Memory: " + leakingLine)
        #expect(leaking.noticeBody == leakingLine)

        #expect(
            over.eventText == "it takes \(Self.shown(7_730_941_132)) of the Mac's memory, over its \(budget) budget")
        #expect(
            within.eventText
                == "it takes \(Self.shown(6_871_947_673)) of the Mac's memory, back within its \(budget) budget")
        #expect(
            leaking.eventText
                == "OSMates' process for it takes \(Self.shown(600 << 20)), over its \(Self.shown(512 << 20)) budget")
        #expect(
            worker.eventText
                == "OSMates' process for it takes \(Self.shown(84 << 20)), back within its \(Self.shown(512 << 20)) "
                + "budget")

        #expect(over.actions(for: "dev") == [.shutDown(machine: "dev")])
        #expect(leaking.actions(for: "dev") == [.shutDown(machine: "dev")])
        #expect(within.actions(for: "dev").isEmpty && worker.actions(for: "dev").isEmpty)
    }

    // A read above the budget that the watch has not told yet is no "within", and gives no advice yet.
    @Test func aReadAboveTheBudgetBeforeTheWarningSaysOver() {
        let early = MachineMemory(
            footprint: 7_730_941_132, peak: 7_730_941_132, budget: Self.engine, isOverBudget: false)
        #expect(early.text.contains(", over its \(Self.shown(Self.engine.bytes)) budget; at most "), "\(early.text)")
        #expect(!early.text.contains("Shut it down") && early.actions(for: "dev").isEmpty)
    }

    // Under the budget but still counted over, as a rejoin may record it, is no "within".
    @Test(arguments: [MachineMemoryTests.engine, MachineMemoryTests.virtualization])
    func aReadInTheBandStillWarns(_ budget: MemoryBudget) {
        for footprint in [budget.bytes - (64 << 20), 100 << 20] {
            let memory = MachineMemory(footprint: footprint, peak: budget.bytes + 1, budget: budget, isOverBudget: true)
            let limit = "under its \(Self.shown(budget.bytes)) budget, which it passed"
            #expect(memory.noticeBody.contains(Self.shown(footprint)), "\(memory.noticeBody)")
            #expect(memory.noticeBody.contains(", \(limit)"), "\(memory.noticeBody)")
            #expect(memory.noticeBody.hasSuffix(MachineMemory.giveItBack) && !memory.text.contains("within"))
            #expect(memory.eventText.hasSuffix(", \(limit)"), "\(memory.eventText)")
            #expect(!memory.eventText.contains("within") && !memory.eventText.contains("over its"))
            #expect(memory.actions(for: "dev") == [.shutDown(machine: "dev")])
        }
    }

    @Test func encodesWithItsBudget() throws {
        let memory = MachineMemory(
            footprint: 84 << 20, peak: 90 << 20, budget: Self.virtualization, isOverBudget: false)
        let data = try JSONEncoder().encode(memory)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(object.keys) == ["footprint", "peak", "budget", "isOverBudget"])
        let budget = try #require(object["budget"] as? [String: Any])
        #expect(Set(budget.keys) == ["bytes", "allowance", "guestMemory", "engine"])
        #expect(budget["engine"] as? String == "virtualization")
        #expect(try JSONDecoder().decode(MachineMemory.self, from: data) == memory)
    }
}

// Three reads in a row tell, once each way (ADR-0149 point 3).
@Suite struct MemoryWatchTests {
    static let budget: UInt64 = 1 << 30
    static let over: UInt64 = budget + (100 << 20)

    func changes(_ reads: [UInt64?], budget: UInt64 = budget, watch: inout MemoryWatch) -> [MemoryWatch.Change?] {
        reads.map { watch.take($0, budget: budget) }
    }

    func changes(_ reads: [UInt64?], budget: UInt64 = budget) -> [MemoryWatch.Change?] {
        var watch = MemoryWatch()
        return changes(reads, budget: budget, watch: &watch)
    }

    @Test func tellsAfterThreeReadsOver() {
        #expect(changes([900 << 20, Self.over, Self.over, Self.over]) == [nil, nil, nil, .over])
    }

    @Test func aSpikeTellsNothing() {
        let under: UInt64 = 900 << 20
        #expect(changes([Self.over, Self.over, under, Self.over, Self.over]) == [nil, nil, nil, nil, nil])
    }

    @Test func exactlyTheBudgetIsNotOver() {
        #expect(changes(Array(repeating: Self.budget, count: 6)).allSatisfy { $0 == nil })
    }

    @Test func tellsOnce() {
        #expect(changes(Array(repeating: Self.over, count: 6)) == [nil, nil, .over, nil, nil, nil])
    }

    @Test func comesBackBelowTheBand() {
        var watch = MemoryWatch()
        #expect(changes([Self.over, Self.over, Self.over], watch: &watch) == [nil, nil, .over])
        #expect(watch.isOver)
        let inTheBand = Self.budget - (64 << 20)
        #expect(changes([inTheBand, inTheBand, inTheBand], watch: &watch) == [nil, nil, nil])
        let atTheBand = Self.budget - MemoryWatch.band
        #expect(changes([atTheBand, atTheBand, atTheBand], watch: &watch) == [nil, nil, .within])
        #expect(!watch.isOver)
    }

    @Test func tellsAgainAfterComingBack() {
        let under = Self.budget - (256 << 20)
        let reads = [Self.over, Self.over, Self.over, under, under, under, Self.over, Self.over, Self.over]
        #expect(changes(reads).compactMap(\.self) == [.over, .within, .over])
    }

    @Test func aFailedReadKeepsTheCount() {
        #expect(changes([Self.over, Self.over, nil, Self.over]) == [nil, nil, nil, .over])
    }

    @Test func aBudgetUnderTheBandDoesNotWrap() {
        let small: UInt64 = 16 << 20
        var watch = MemoryWatch()
        #expect(changes([small + 1, small + 1, small + 1], budget: small, watch: &watch) == [nil, nil, .over])
        #expect(changes([0, 0, 0], budget: small, watch: &watch) == [nil, nil, .within])
        #expect(changes([1, 1, 1], budget: small, watch: &watch) == [nil, nil, nil])
    }
}
