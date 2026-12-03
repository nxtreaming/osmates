import SwiftUI

// Each index names its entries by their cases with `.settingsItem(_:)`, which comes here.
extension View {
    // The id `scrollTo` looks for, the entry the index test reads, and on a row the focus a result asks for. The id
    // goes outside the focus: a form finds no id under a branch of a modifier's body.
    func settingsEntry<Entry: SettingsIndexEntry>(_ item: Entry) -> some View {
        modifier(SettingsFocusMark(item: AnyHashable(item)))
            .environment(\.settingsItem, AnyHashable(item))
            .preference(key: SettingsItemsKey<Entry>.self, value: [item])
            .id(item)
    }

    // A further section of an entry, which the entry's first section stands for.
    func settingsEntry<Entry: SettingsIndexEntry>(member item: Entry) -> some View {
        environment(\.settingsItem, AnyHashable(item))
    }

    // Rows of an entry that repeat one control per record, as each share's Read Only (ADR-0219).
    public func settingsRecords() -> some View {
        environment(\.settingsRecords, true)
    }
}

// The environment and the focus hold any window's entry; one value can't be generic.
extension EnvironmentValues {
    @Entry var settingsItem: AnyHashable?
    @Entry var settingsRecords = false
    @Entry var settingsFocus: SettingsFocus?
}

struct SettingsFocus {
    let keyboard: FocusState<AnyHashable?>.Binding
    let accessibility: AccessibilityFocusState<AnyHashable?>.Binding
}

struct SettingsItemsKey<Entry: SettingsIndexEntry>: PreferenceKey {
    static var defaultValue: Set<Entry> { [] }

    static func reduce(value: inout Set<Entry>, nextValue: () -> Set<Entry>) {
        value.formUnion(nextValue())
    }
}

// Without the pane's focus, as in a pane drawn alone, the row binds a focus of its own that nothing sets.
private struct SettingsFocusMark: ViewModifier {
    let item: AnyHashable
    @Environment(\.settingsFocus) private var focus
    @FocusState private var keyboard: AnyHashable?
    @AccessibilityFocusState private var accessibility: AnyHashable?

    func body(content: Content) -> some View {
        content
            .focused(focus?.keyboard ?? $keyboard, equals: item)
            .accessibilityFocused(focus?.accessibility ?? $accessibility, equals: item)
    }
}
