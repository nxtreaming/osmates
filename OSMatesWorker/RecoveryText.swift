import Foundation
import OSMatesDomain
import OSMatesInterface

// The window's button for each action it performs, in the shared words (ADR-0104, ADR-0047 point 2).
enum RecoveryText {
    static func title(of action: RecoveryAction) -> String {
        action.title()
    }
}
