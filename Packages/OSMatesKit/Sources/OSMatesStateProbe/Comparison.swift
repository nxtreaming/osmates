import Foundation
import Hypervisor

@testable import OSMatesHypervisor

// What differs between the state one process saved and what the other read back after restoring it into a machine
// that had reset `resets` times.
enum Comparison {
    static func mismatches(_ saved: MachineState, _ restored: MachineProcessors.Saved, atReset resets: Int) -> [String]
    {
        var found: [String] = []
        func compare<Value: Equatable>(_ name: String, _ before: Value, _ after: Value) {
            if before != after {
                found.append("\(name): \(before) saved, \(after) restored")
            }
        }
        compare("MIDR_EL1", saved.processor.midr, restored.processor.midr)
        for name in Set(saved.processor.features.keys).union(restored.processor.features.keys).sorted() {
            compare(name, saved.processor.features[name], restored.processor.features[name])
        }
        let distributor = (saved.interruptController.distributor, restored.interruptController.distributor)
        compare("GICD_CTLR", distributor.0.control, distributor.1.control)
        for (name, before, after) in [
            ("GICD_IGROUPR", distributor.0.groups, distributor.1.groups),
            ("GICD_ISENABLER", distributor.0.enabled, distributor.1.enabled),
            ("GICD_ISPENDR", distributor.0.pending, distributor.1.pending),
            ("GICD_ISACTIVER", distributor.0.active, distributor.1.active),
            ("GICD_IPRIORITYR", distributor.0.priorities, distributor.1.priorities),
            ("GICD_ICFGR", distributor.0.configurations, distributor.1.configurations),
            ("GICD_IROUTER", distributor.0.routes, distributor.1.routes),
        ] {
            for index in 0..<max(before.count, after.count) where before[safe: index] != after[safe: index] {
                found.append(
                    "\(name) \(index): \(String(describing: before[safe: index])) saved, "
                        + "\(String(describing: after[safe: index])) restored")
            }
        }
        for (cpu, (before, after)) in zip(
            saved.interruptController.redistributors, restored.interruptController.redistributors
        ).enumerated() {
            compare("vCPU \(cpu) GICR", before, after)
        }
        for (cpu, (before, after)) in zip(saved.cpus, restored.cpus).enumerated() {
            found += mismatches(cpu: cpu, before, after)
            compare(
                "vCPU \(cpu) start", before.power.start(atReset: saved.resets), after.power.start(atReset: resets))
        }
        return found
    }

    private static func mismatches(cpu: Int, _ before: VirtualCPU.SavedState, _ after: VirtualCPU.SavedState)
        -> [String]
    {
        var found: [String] = []
        func compare<Value: Equatable>(_ name: String, _ saved: Value, _ restored: Value) {
            if saved != restored {
                found.append("vCPU \(cpu) \(name): \(saved) saved, \(restored) restored")
            }
        }
        let names = (0..<31).map { "X\($0)" } + ["PC", "CPSR", "FPCR", "FPSR"]
        for (index, name) in names.enumerated() {
            compare(name, before.registers[safe: index], after.registers[safe: index])
        }
        for number in 0..<32 {
            compare("Q\(number)", before.vectors.chunk(number, size: 16), after.vectors.chunk(number, size: 16))
        }
        let restoredRegisters = Dictionary(after.systemRegisters.map { ($0.id, $0.value) }) { first, _ in first }
        for entry in before.systemRegisters {
            compare(
                VirtualCPU.name(of: hv_sys_reg_t(rawValue: UInt16(truncatingIfNeeded: entry.id))), entry.value,
                restoredRegisters[entry.id])
        }
        compare("system registers", before.systemRegisters.map(\.id), after.systemRegisters.map(\.id))
        for (saved, restored) in zip(before.interface, after.interface) {
            compare("ICC register \(String(saved.id, radix: 16))", saved.value, restored.value)
        }
        compare("ICC_RPR_EL1", before.runningPriority, after.runningPriority)
        compare("pending SError", before.hasPendingError, after.hasPendingError)
        compare(
            "SME state", before.matrix.map { [$0.isStreaming, $0.hasArrayStorage] },
            after.matrix.map { [$0.isStreaming, $0.hasArrayStorage] })
        if let saved = before.matrix, let restored = after.matrix {
            for (number, (first, second)) in zip(saved.vectors, restored.vectors).enumerated() {
                compare("Z\(number)", first, second)
            }
            for (number, (first, second)) in zip(saved.predicates, restored.predicates).enumerated() {
                compare("P\(number)", first, second)
            }
            compare("Z registers", saved.vectors.count, restored.vectors.count)
            compare("P registers", saved.predicates.count, restored.predicates.count)
            compare("ZA", saved.array, restored.array)
            compare("ZT0", saved.lookupTable, restored.lookupTable)
        }
        compare("vtimer mask", before.isTimerMasked, after.isTimerMasked)
        compare("timer injected", before.isTimerInjected, after.isTimerInjected)
        return found
    }
}

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

extension Data {
    func chunk(_ number: Int, size: Int) -> Data {
        let start = startIndex + number * size
        return start + size <= endIndex ? self[start..<start + size] : Data()
    }
}
