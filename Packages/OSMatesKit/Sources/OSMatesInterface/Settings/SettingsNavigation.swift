import Foundation
import Observation
import SwiftUI

public enum SettingsSidebarRow<Entry: SettingsIndexEntry>: Hashable, Sendable {
    case pane(Entry.Pane)
    case item(Entry)

    var pane: Entry.Pane {
        switch self {
        case .pane(let pane): pane
        case .item(let item): item.pane
        }
    }
}

// A settings window's pane, search, the setting it brings into view and its Back and Forward (ADR-0217, ADR-0218,
// ADR-0219). The window's owner keeps the pane it shows through `remember`.
@MainActor
@Observable
public final class SettingsSidebarNavigation<Entry: SettingsIndexEntry> {
    public var pane: Entry.Pane {
        didSet { remember(pane) }
    }
    public var query = "" {
        didSet {
            if query.isEmpty {
                chosen = nil
            }
        }
    }
    // The result chosen in the sidebar, which stays selected while the search shows.
    public private(set) var chosen: Entry?
    // What the pane brings into view once its row is laid out, then gives the focus if `focusTarget` names it too.
    public var target: Entry?
    public var focusTarget: Entry?
    // A step is a change of pane; a result in the pane shown takes the current place instead.
    private var place: SettingsSidebarRow<Entry>
    private var back: [SettingsSidebarRow<Entry>] = []
    private var forward: [SettingsSidebarRow<Entry>] = []
    private let remember: @MainActor (Entry.Pane) -> Void

    public init(pane: Entry.Pane, remember: @escaping @MainActor (Entry.Pane) -> Void) {
        self.pane = pane
        place = .pane(pane)
        self.remember = remember
    }

    // The panes while the field is empty, else the chosen result.
    public var selection: SettingsSidebarRow<Entry>? {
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

    public func select(_ pane: Entry.Pane) {
        visit(.pane(pane))
        open(.pane(pane))
    }

    public func select(_ item: Entry) {
        visit(.item(item))
        open(.item(item))
    }

    // A result: the search stays, so arrows keep moving through it. Return and a double-click also focus the setting.
    public func choose(_ item: Entry, focusing: Bool) {
        visit(.item(item))
        reveal(item)
        focusTarget = focusing && item.kind == .row ? item : nil
    }

    // In place of a pane the window doesn't show, with no step. A step beside it to the same pane would change nothing.
    func settle(on pane: Entry.Pane) {
        place = .pane(pane)
        if back.last?.pane == pane {
            back.removeLast()
        }
        if forward.last?.pane == pane {
            forward.removeLast()
        }
        open(.pane(pane))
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

    private func visit(_ next: SettingsSidebarRow<Entry>) {
        if next.pane != place.pane {
            back.append(place)
            forward.removeAll()
        }
        place = next
    }

    // A pane comes back without the search. A setting comes back into view, still selected among the results while
    // the search shows.
    private func go(to next: SettingsSidebarRow<Entry>) {
        place = next
        if case .item(let item) = next, !query.isEmpty {
            reveal(item)
            focusTarget = nil
        } else {
            open(next)
        }
    }

    private func reveal(_ item: Entry) {
        chosen = item
        pane = item.pane
        target = item
    }

    private func open(_ next: SettingsSidebarRow<Entry>) {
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

// The app's Settings window, which any window asks for before it opens it. The pane is kept in the user's defaults,
// where `-SettingsPane <raw value>` also sets it.
public typealias SettingsNavigation = SettingsSidebarNavigation<SettingsItem>

extension SettingsSidebarNavigation where Entry == SettingsItem {
    public static var windowID: String { "settings" }

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(pane: SettingsPane(stored: defaults.string(forKey: SettingsPane.storageKey))) { pane in
            defaults.set(pane.rawValue, forKey: SettingsPane.storageKey)
        }
    }

    // `osmates://account` opens the pane at its top; `osmates://account/sign-in` brings the Account section into view.
    public func selectAccount(signingIn: Bool) {
        if signingIn {
            select(.signIn)
        } else {
            select(.account)
        }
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
}

// The View menu's Back and Forward while a settings window is in front; each is nil when there's nowhere to go.
public struct SettingsHistory {
    public let back: (@MainActor () -> Void)?
    public let forward: (@MainActor () -> Void)?
}

extension FocusedValues {
    @Entry public var settingsHistory: SettingsHistory?
}
