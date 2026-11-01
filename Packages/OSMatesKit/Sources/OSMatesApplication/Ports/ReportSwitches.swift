import Foundation
import OSMatesDomain

// The person's two switches, both off until they turn one on (ADR-0126 point 1).
public enum ReportSwitch: String, Hashable, Sendable, CaseIterable {
    case crashReports, usageStatistics

    public init(_ kind: ReportKind) {
        switch kind {
        case .crash, .hang: self = .crashReports
        case .usage: self = .usageStatistics
        }
    }

    public var kinds: [ReportKind] {
        switch self {
        case .crashReports: [.crash, .hang]
        case .usageStatistics: [.usage]
        }
    }
}

public protocol ReportSwitches: Sendable {
    // When the person turned it on; nil while it is off or a profile turns reports off.
    func since(_ which: ReportSwitch) -> Date?
    // False once a configuration profile forces AllowsReports to false.
    var isAllowed: Bool { get }
    // On only while allowed; off deletes its keys, so a profile that went turns nothing back on.
    func set(_ which: ReportSwitch, on: Bool, at date: Date)
}
