import Foundation
import Observation
import SwiftUI

public enum SettingsSidebarRow: Hashable, Sendable {
    case pane(SettingsPane)
    case item(SettingsItem)
}

// The Settings window's pane, search and the setting it brings into view, which any window asks for before it opens
// Settings (ADR-0217). The pane is kept in the user's defaults, where `-SettingsPane <raw value>` also sets it.
@MainActor
@Observable
public final class SettingsNavigation {
    public var pane: SettingsPane {
        didSet { defaults.set(pane.rawValue, forKey: SettingsPane.storageKey) }
    }
    public var query = "" {
        didSet {
            if query.isEmpty {
                chosen = nil
            }
        }
    }
    // The result chosen in the sidebar, which stays selected while the search shows.
    public private(set) var chosen: SettingsItem?
    // What the pane brings into view once its row is laid out, then gives the focus if `focusTarget` names it too.
    public var target: SettingsItem?
    public var focusTarget: SettingsItem?
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        pane = SettingsPane(stored: defaults.string(forKey: SettingsPane.storageKey))
    }

    // The panes while the field is empty, else the chosen result.
    public var selection: SettingsSidebarRow? {
        get { query.isEmpty ? .pane(pane) : chosen.map(SettingsSidebarRow.item) }
        set {
            switch newValue {
            case .pane(let pane): select(pane)
            case .item(let item): choose(item, focusing: false)
            case nil: chosen = nil
            }
        }
    }

    public func select(_ pane: SettingsPane) {
        query = ""
        chosen = nil
        target = nil
        focusTarget = nil
        self.pane = pane
    }

    public func select(_ item: SettingsItem) {
        select(item.pane)
        target = item
    }

    // A result: the search stays, so arrows keep moving through it. Return and a double-click also focus the setting.
    public func choose(_ item: SettingsItem, focusing: Bool) {
        chosen = item
        pane = item.pane
        target = item
        focusTarget = focusing && item.kind == .row ? item : nil
    }

    // `osmates://account` opens the pane at its top; `osmates://account/sign-in` brings the Account section into view.
    public func selectAccount(signingIn: Bool) {
        if signingIn {
            select(.signIn)
        } else {
            select(.account)
        }
    }

    public func show(_ pane: SettingsPane, with openSettings: OpenSettingsAction) {
        select(pane)
        openSettings()
    }

    public func show(_ item: SettingsItem, with openSettings: OpenSettingsAction) {
        select(item)
        openSettings()
    }

    public func showAccount(signingIn: Bool, with openSettings: OpenSettingsAction) {
        selectAccount(signingIn: signingIn)
        openSettings()
    }

    // A shared view drawn outside the app's windows has no navigation and opens Settings at the last pane.
    static func show(_ pane: SettingsPane, in navigation: SettingsNavigation?, with openSettings: OpenSettingsAction) {
        guard let navigation else { return openSettings() }
        navigation.show(pane, with: openSettings)
    }
}
