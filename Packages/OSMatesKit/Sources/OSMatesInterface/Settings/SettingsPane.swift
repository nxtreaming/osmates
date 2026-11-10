import CoreGraphics
import Foundation
import SwiftUI

public enum SettingsPane: String, CaseIterable, Hashable, Sendable {
    public static let storageKey = "SettingsPane"
    // A grouped form's width: its toggles' descriptions wrap below it.
    public static let minimumWidth: CGFloat = 480
    public static let idealWidth: CGFloat = 560

    case general, account, agents, commandLine, remote, updates, privacy

    public var title: String {
        switch self {
        case .general: String(localized: "General", bundle: .module)
        case .account: String(localized: "Account", bundle: .module)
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
        case .account: "person.crop.circle"
        case .agents: "person.badge.key"
        case .commandLine: "terminal"
        case .remote: "network"
        case .updates: "arrow.down.circle"
        case .privacy: "hand.raised"
        }
    }
}

extension SettingsPane {
    // The Settings window keeps its pane in this default, so the window opens on it or turns to it.
    @MainActor
    public static func show(_ pane: SettingsPane, with openSettings: OpenSettingsAction) {
        UserDefaults.standard.set(pane.rawValue, forKey: storageKey)
        openSettings()
    }
}
