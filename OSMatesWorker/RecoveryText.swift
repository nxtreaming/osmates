import Foundation
import OSMatesDomain

// The window's button for each action it performs: short, named by its result (ADR-0104).
enum RecoveryText {
    static func title(of action: RecoveryAction) -> String {
        switch action {
        case .start(_, true, _): String(localized: "Start Without Network")
        case .start(_, _, true): String(localized: "Wait to Start")
        case .startFromDisk: String(localized: "Start From Disk…")
        case .changeDiscAnyway(_, .eject): String(localized: "Eject Anyway")
        case .changeDiscAnyway(_, .insert): String(localized: "Change Anyway")
        default: String(localized: "Start")
        }
    }
}
