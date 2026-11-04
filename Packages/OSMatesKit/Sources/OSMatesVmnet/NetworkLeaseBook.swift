import Foundation

// Which names a provider's leases and waiting requests hold. A request counts from the moment it joins a creation
// until it takes its lease, so a release meanwhile does not drop the network it is about to name (ADR-0148).
struct NetworkLeaseBook {
    private var leases: [UUID: String] = [:]
    private var waiting: [String: Int] = [:]

    mutating func wait(for name: String) {
        waiting[name, default: 0] += 1
    }

    mutating func lease(_ id: UUID, name: String) {
        leases[id] = name
    }

    // The name to drop once nothing holds it, as after a creation that failed.
    mutating func endWait(for name: String) -> String? {
        if let count = waiting[name], count > 1 {
            waiting[name] = count - 1
        } else {
            waiting[name] = nil
        }
        return holds(name) ? nil : name
    }

    // The name to drop once its last lease went and no request waits on it.
    mutating func release(_ id: UUID) -> String? {
        guard let name = leases.removeValue(forKey: id) else { return nil }
        return holds(name) ? nil : name
    }

    func name(of id: UUID) -> String? {
        leases[id]
    }

    func waiting(for name: String) -> Int {
        waiting[name] ?? 0
    }

    func holds(_ name: String) -> Bool {
        waiting[name] != nil || leases.values.contains(name)
    }
}
