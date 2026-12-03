import Foundation
import Observation
import SwiftUI

public enum SettingsSidebarRow: Hashable, Sendable {
    case pane(SettingsPane)
    case item(SettingsItem)

    var pane: SettingsPane {
        switch self {
        case .pane(let pane): pane
        case .item(let item): item.pane
        }
    }
}

// The Settings window's pane, search, the setting it brings into view and its Back and Forward, which any window asks
// for before it opens Settings (ADR-0217, ADR-0218). The pane is kept in the user's defaults, where
// `-SettingsPane <raw value>` also sets it.
@MainActor
@Observable
public final class SettingsNavigation {
    public static let windowID = "settings"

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
    // A step is a change of pane; a result in the pane shown takes the current place instead.
    private var place: SettingsSidebarRow
    private var back: [SettingsSidebarRow] = []
    private var forward: [SettingsSidebarRow] = []
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let pane = SettingsPane(stored: defaults.string(forKey: SettingsPane.storageKey))
        self.pane = pane
        place = .pane(pane)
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

    public var canGoBack: Bool { !back.isEmpty }
    public var canGoForward: Bool { !forward.isEmpty }

    public func select(_ pane: SettingsPane) {
        visit(.pane(pane))
        open(.pane(pane))
    }

    public func select(_ item: SettingsItem) {
        visit(.item(item))
        open(.item(item))
    }

    // A result: the search stays, so arrows keep moving through it. Return and a double-click also focus the setting.
    public func choose(_ item: SettingsItem, focusing: Bool) {
        visit(.item(item))
        reveal(item)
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

    public func goBack() {
        guard let previous = back.popLast() else { return }
        forward.append(place)
        go(to: previous)
    }

    public func goForward() {
        guard let next = forward.popLast() else { return }
        back.append(place)
        go(to: next)
    }

    // The window starts its history when it opens, so the pane a request chose before it showed leaves no step.
    public func clearHistory() {
        back.removeAll()
        forward.removeAll()
    }

    public func show(_ pane: SettingsPane, with openWindow: OpenWindowAction) {
        select(pane)
        openWindow(id: Self.windowID)
    }

    public func show(_ item: SettingsItem, with openWindow: OpenWindowAction) {
        select(item)
        openWindow(id: Self.windowID)
    }

    public func showAccount(signingIn: Bool, with openWindow: OpenWindowAction) {
        selectAccount(signingIn: signingIn)
        openWindow(id: Self.windowID)
    }

    // A shared view drawn outside the app's windows has no navigation and opens Settings at the last pane.
    static func show(_ pane: SettingsPane, in navigation: SettingsNavigation?, with openWindow: OpenWindowAction) {
        guard let navigation else { return openWindow(id: windowID) }
        navigation.show(pane, with: openWindow)
    }

    private func visit(_ next: SettingsSidebarRow) {
        if next.pane != place.pane {
            back.append(place)
            forward.removeAll()
        }
        place = next
    }

    // A pane comes back without the search. A setting comes back into view, still selected among the results while
    // the search shows.
    private func go(to next: SettingsSidebarRow) {
        place = next
        if case .item(let item) = next, !query.isEmpty {
            reveal(item)
            focusTarget = nil
        } else {
            open(next)
        }
    }

    private func reveal(_ item: SettingsItem) {
        chosen = item
        pane = item.pane
        target = item
    }

    private func open(_ next: SettingsSidebarRow) {
        query = ""
        chosen = nil
        focusTarget = nil
        switch next {
        case .pane(let pane):
            target = nil
            self.pane = pane
        case .item(let item):
            target = item
            self.pane = item.pane
        }
    }
}

// The View menu's Back and Forward while Settings is in front; each is nil when there's nowhere to go.
public struct SettingsHistory {
    public let back: (@MainActor () -> Void)?
    public let forward: (@MainActor () -> Void)?
}

extension FocusedValues {
    @Entry public var settingsHistory: SettingsHistory?
}
