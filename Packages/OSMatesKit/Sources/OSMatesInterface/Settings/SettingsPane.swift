import CoreGraphics
import Foundation

public enum SettingsPane: String, CaseIterable, Hashable, Sendable {
    public static let storageKey = "SettingsPane"
    // A grouped form's width: its toggles' descriptions wrap below it.
    public static let minimumWidth: CGFloat = 480
    public static let idealWidth: CGFloat = 560

    case general, agents, commandLine, remote, updates, privacy

    public var title: String {
        switch self {
        case .general: String(localized: "General", bundle: .module)
        case .agents: String(localized: "Agents", bundle: .module)
        case .commandLine: String(localized: "Command Line", bundle: .module)
        case .remote: String(localized: "Remote", bundle: .module)
        case .updates: String(localized: "Updates", bundle: .module)
        case .privacy: String(localized: "Privacy", bundle: .module)
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .agents: "person.badge.key"
        case .commandLine: "terminal"
        case .remote: "network"
        case .updates: "arrow.down.circle"
        case .privacy: "hand.raised"
        }
    }
}
