import Foundation
import OSMatesDomain

// Machines by name as Finder sorts names, "dev-2" before "dev-10", and by identifier where two names compare the same,
// so that a list keeps one order.
public enum MachineOrder {
    public typealias Key = (name: String, id: VirtualMachineID)

    public static func precedes(_ lhs: Key, _ rhs: Key) -> Bool {
        switch lhs.name.localizedStandardCompare(rhs.name) {
        case .orderedAscending: true
        case .orderedDescending: false
        case .orderedSame: lhs.id.rawValue < rhs.id.rawValue
        }
    }

    public static func sorted<Element>(
        _ elements: some Sequence<Element>, name: (Element) -> String, id: (Element) -> VirtualMachineID
    ) -> [Element] {
        elements.sorted { precedes((name($0), id($0)), (name($1), id($1))) }
    }
}
