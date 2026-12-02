import SwiftUI

extension View {
    // The id `scrollTo` looks for, the item the index test reads, and on a row the focus a result asks for. The id goes
    // outside the focus: a form finds no id under a branch of a modifier's body.
    public func settingsItem(_ item: SettingsItem) -> some View {
        modifier(SettingsFocusMark(item: item))
            .environment(\.settingsItem, item)
            .preference(key: SettingsItemsKey.self, value: [item])
            .id(item)
    }

    // A further section of an item, which the item's first section stands for.
    public func settingsItem(member item: SettingsItem) -> some View {
        environment(\.settingsItem, item)
    }
}

extension EnvironmentValues {
    @Entry var settingsItem: SettingsItem?
    @Entry var settingsFocus: SettingsFocus?
}

struct SettingsFocus {
    let keyboard: FocusState<SettingsItem?>.Binding
    let accessibility: AccessibilityFocusState<SettingsItem?>.Binding
}

struct SettingsItemsKey: PreferenceKey {
    static let defaultValue: Set<SettingsItem> = []

    static func reduce(value: inout Set<SettingsItem>, nextValue: () -> Set<SettingsItem>) {
        value.formUnion(nextValue())
    }
}

// Without the pane's focus, as in a pane drawn alone, the row binds a focus of its own that nothing sets.
private struct SettingsFocusMark: ViewModifier {
    let item: SettingsItem
    @Environment(\.settingsFocus) private var focus
    @FocusState private var keyboard: SettingsItem?
    @AccessibilityFocusState private var accessibility: SettingsItem?

    func body(content: Content) -> some View {
        content
            .focused(focus?.keyboard ?? $keyboard, equals: item)
            .accessibilityFocused(focus?.accessibility ?? $accessibility, equals: item)
    }
}
