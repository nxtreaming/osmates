import Foundation

public enum SettingsPane: String, CaseIterable, Hashable, Sendable {
    public static let storageKey = "SettingsPane"

    case general, account, agents, commandLine, remote, storage, updates, privacy

    public var title: String {
        switch self {
        case .general: String(localized: "General", bundle: .module)
        case .account: String(localized: "Account", bundle: .module)
        case .agents: String(localized: "Agents", bundle: .module)
        case .commandLine: String(localized: "Command Line", bundle: .module)
        case .remote: String(localized: "Remote", bundle: .module)
        case .storage: String(localized: "Storage", bundle: .module)
        case .updates: String(localized: "Updates", bundle: .module)
        case .privacy: String(localized: "Privacy", bundle: .module)
        }
    }

    public var symbolName: String {
        switch self {
        case .general: "gearshape"
        case .account: "person.crop.circle"
        case .agents: "person.badge.key"
        case .commandLine: "terminal"
        case .remote: "network"
        case .storage: "internaldrive"
        case .updates: "arrow.down.circle"
        case .privacy: "hand.raised"
        }
    }

    public init(stored value: String?) {
        self = value.flatMap(Self.init(rawValue:)) ?? .general
    }
}
