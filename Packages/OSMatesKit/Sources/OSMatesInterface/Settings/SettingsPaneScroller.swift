import SwiftUI

// Brings the navigation's target into view once its row is laid out: a pane may first show a spinner, and a section
// may come only with a later state. `scrollPosition(id:)` does nothing on a grouped form, `scrollTo` does.
struct SettingsPaneScroller<Entry: SettingsIndexEntry, Content: View>: View {
    @Environment(SettingsSidebarNavigation<Entry>.self) private var navigation
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focus: AnyHashable?
    @AccessibilityFocusState private var accessibilityFocus: AnyHashable?
    @State private var laidOut: Set<Entry> = []
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ScrollViewReader { proxy in
            content
                .environment(\.settingsFocus, SettingsFocus(keyboard: $focus, accessibility: $accessibilityFocus))
                .onPreferenceChange(SettingsItemsKey<Entry>.self) { items in
                    MainActor.assumeIsolated { laidOut = items }
                }
                .onChange(of: navigation.target, initial: true) { reveal(with: proxy) }
                .onChange(of: laidOut) { reveal(with: proxy) }
        }
    }

    private func reveal(with proxy: ScrollViewProxy) {
        guard let target = navigation.target, laidOut.contains(target) else { return }
        navigation.target = nil
        withAnimation(reduceMotion ? nil : .default) {
            proxy.scrollTo(target, anchor: .center)
        }
        guard navigation.focusTarget == target else { return }
        navigation.focusTarget = nil
        focus = target
        accessibilityFocus = target
    }
}
