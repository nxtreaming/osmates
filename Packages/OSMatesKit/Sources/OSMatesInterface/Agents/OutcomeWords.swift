import Foundation
import OSMatesDomain
import OSMatesPresentation

// What came of an agent's call or the person's action, alike in Activity and in a recording (ADR-0107 point 7).
extension ActivityRow.Outcome {
    public var title: String {
        switch self {
        case .ok: String(localized: "OK", bundle: .module)
        case .refused: String(localized: "Refused", bundle: .module)
        case .asked: String(localized: "Asked", bundle: .module)
        case .failed: String(localized: "Failed", bundle: .module)
        case .cancelled: String(localized: "Cancelled", bundle: .module)
        case .changed: String(localized: "Changed", bundle: .module)
        case .unreadable: String(localized: "Unreadable", bundle: .module)
        case .pending: String(localized: "Running", bundle: .module)
        }
    }

    public var symbolName: String {
        switch self {
        case .ok: "checkmark.circle"
        // In multicolor, as problems draw, hand.raised has no colors of its own and takes the accent color.
        case .refused: "xmark.shield"
        case .asked: "questionmark.circle"
        case .failed: "xmark.octagon"
        case .cancelled: "slash.circle"
        case .changed: "exclamationmark.triangle.fill"
        case .unreadable: "doc.badge.ellipsis"
        case .pending: "ellipsis.circle"
        }
    }

    public init(_ result: AuditOutcome.Result) {
        self =
            switch result {
            case .ok: .ok
            case .refused: .refused
            case .asked: .asked
            case .failed: .failed
            case .cancelled: .cancelled
            }
    }
}

extension AuditOutcome.Result {
    public var title: String {
        ActivityRow.Outcome(self).title
    }

    public var symbolName: String {
        ActivityRow.Outcome(self).symbolName
    }
}
