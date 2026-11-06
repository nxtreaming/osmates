import Foundation
import OSMatesDomain

// The tools profiles from the least an agent may do to the most, in every picker and list (ADR-0077).
extension AgentProfile {
    public static var ordered: [AgentProfile] {
        allCases.sorted()
    }

    public var title: String {
        switch self {
        case .readOnly: String(localized: "Read Only", bundle: .module)
        case .operator: String(localized: "Operator", bundle: .module)
        case .full: String(localized: "Full", bundle: .module)
        }
    }

    public var detail: String {
        switch self {
        case .readOnly:
            String(localized: "Looks at machines and reads their files, without changing anything.", bundle: .module)
        case .operator:
            String(localized: "Uses the machines there are, without creating or deleting any.", bundle: .module)
        case .full:
            String(localized: "Uses machines, and creates, clones, deletes and runs throwaway ones.", bundle: .module)
        }
    }
}
