import OSMatesDomain
import OSMatesInterface
import SwiftUI

// What the Network, Sharing, Snapshots and Agents panes share until UI-17's part 9 moves them into OSMatesInterface.
struct ErrorText: View {
    let error: (any Error)?

    var body: some View {
        SettingProblem(error)
    }
}

enum SettingsText {
    static func clipboard(_ sharing: ClipboardSharing) -> String {
        switch sharing {
        case .off: String(localized: "Off")
        case .toGuest: String(localized: "Mac to machine")
        case .toMac: String(localized: "Machine to Mac")
        case .both: String(localized: "Both ways")
        }
    }
}
