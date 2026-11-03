import Darwin
import OSMatesApplication
import OSMatesDomain

// footprint(1)'s and Activity Monitor's ledger; task_info, not libproc, whose header calls it private (ADR-0149).
public struct SystemProcessMemory: ProcessMemory {
    // The REV*_COUNT macros Swift does not import: rev1 ends at min_address, rev3 at limit_bytes_remaining.
    static let revision1 = count(upTo: MemoryLayout<task_vm_info_data_t>.offset(of: \.min_address))
    static let revision3 = count(upTo: MemoryLayout<task_vm_info_data_t>.offset(of: \.limit_bytes_remaining))

    public init() {}

    public func footprint() -> ProcessFootprint? {
        var info = task_vm_info_data_t()
        var count = Self.count(upTo: MemoryLayout<task_vm_info_data_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS, count >= Self.revision1 else { return nil }
        let current = info.phys_footprint
        let peak = count >= Self.revision3 ? UInt64(clamping: info.ledger_phys_footprint_peak) : current
        return ProcessFootprint(current: current, peak: max(peak, current))
    }

    private static func count(upTo offset: Int?) -> mach_msg_type_number_t {
        mach_msg_type_number_t(clamping: (offset ?? .max) / MemoryLayout<integer_t>.size)
    }
}
