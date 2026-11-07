import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// The words the Agents pane of Settings and the Remote pane still take from the app: Permissions, the Agent Question
// window, the menu bar extra and the notifications use AgentWords in OSMatesInterface (ADR-0155 point 7).
enum AgentText {
    static func profile(_ profile: AgentProfile) -> String {
        switch profile {
        case .full: String(localized: "Full")
        case .operator: String(localized: "Operator")
        case .readOnly: String(localized: "Read Only")
        }
    }
}
