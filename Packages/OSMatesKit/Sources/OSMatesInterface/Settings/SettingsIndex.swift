import Foundation

// A pane of a window that searches what it holds: the app's Settings and each machine's (ADR-0217, ADR-0219).
public protocol SettingsIndexPane: Hashable, CaseIterable, RawRepresentable<String>, Sendable {
    var title: String { get }
    var symbolName: String { get }
}

// A row takes the focus a result asks for; a section only comes into view.
public enum SettingsEntryKind: Sendable {
    case row, section
}

// What a window's search finds: a setting, or a section of them, in its pane's order.
public protocol SettingsIndexEntry: Hashable, CaseIterable, RawRepresentable<String>, Sendable {
    associatedtype Pane: SettingsIndexPane

    var pane: Pane { get }
    var kind: SettingsEntryKind { get }
    var title: LocalizedStringResource { get }
    var keywords: [LocalizedStringResource] { get }
}
