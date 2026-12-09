import OSMatesSeamlessWire

// The order a host's windows take on the Mac, front to back: those to bring forward first, then by `order`, and each
// window owned by another right above it, so that a dialog never opens behind its window (ADR-0249 point 9). A window
// and the windows it owns go where the front-most of them is.
enum SeamlessOrder {
    static func frontToBack(_ specs: [HostWindowSpec]) -> [UInt64] {
        let sorted = specs.sorted { key($0) < key($1) }
        let ids = Set(sorted.map(\.id))
        var owned: [UInt64: [UInt64]] = [:]
        var roots: [UInt64] = []
        for spec in sorted {
            if spec.ownedBy != 0, spec.ownedBy != spec.id, ids.contains(spec.ownedBy) {
                owned[spec.ownedBy, default: []].append(spec.id)
            } else {
                roots.append(spec.id)
            }
        }
        // `seen` stops a loop of owners the guest made; windows in one have no root and keep their own order.
        var seen: Set<UInt64> = []
        func group(_ id: UInt64) -> [UInt64] {
            guard seen.insert(id).inserted else { return [] }
            return (owned[id] ?? []).flatMap(group) + [id]
        }
        var groups = roots.map(group)
        groups += sorted.filter { !seen.contains($0.id) }.map { group($0.id) }
        let rank = Dictionary(uniqueKeysWithValues: sorted.enumerated().map { ($1.id, $0) })
        return groups.filter { !$0.isEmpty }
            .sorted { ($0.compactMap { rank[$0] }.min() ?? 0) < ($1.compactMap { rank[$0] }.min() ?? 0) }
            .flatMap { $0 }
    }

    private static func key(_ spec: HostWindowSpec) -> (Int, Int, UInt64) {
        (spec.front ? 0 : 1, spec.order, spec.id)
    }
}
