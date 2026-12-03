import SwiftUI

// A settings window's content: the panes in a sidebar that always shows, with a search field atop it, and the pane's
// form beside it under Back, Forward and the title (ADR-0217, ADR-0218, ADR-0219). The app's Settings and each
// machine's give their panes, their search, the prefix of their identifiers and their title.
struct SettingsSplitView<Entry: SettingsIndexEntry, Pane: View>: View {
    @Environment(SettingsSidebarNavigation<Entry>.self) private var navigation
    @FocusState private var searchFocused: Bool
    let panes: [Entry.Pane]
    let search: SettingsSearch<Entry>
    let identifier: String
    let title: String
    let subtitle: String?
    @ViewBuilder let pane: (Entry.Pane) -> Pane

    var body: some View {
        NavigationSplitView {
            SettingsSidebar(panes: panes, search: search, identifier: identifier, searchFocused: $searchFocused)
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(SettingsWindowSize.sidebar)
        } detail: {
            SettingsPaneScroller<Entry, Pane> { pane(navigation.pane) }
                .id(navigation.pane)
                .navigationTitle(title)
                .modifier(SettingsSubtitle(text: subtitle))
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        SettingsHistoryButtons<Entry>(identifier: identifier)
                    }
                }
        }
        .settingsWindowFrame()
        .focusedSceneValue(\.find, FindAction { searchFocused = true })
        .focusedSceneValue(\.settingsHistory, history)
        .onAppear { navigation.clearHistory() }
    }

    private var history: SettingsHistory {
        SettingsHistory(
            back: navigation.canGoBack ? navigation.goBack : nil,
            forward: navigation.canGoForward ? navigation.goForward : nil)
    }
}

// Machine Settings names the machine in its title and the pane under it; Settings names the pane in its title.
private struct SettingsSubtitle: ViewModifier {
    let text: String?

    func body(content: Content) -> some View {
        if let text {
            content.navigationSubtitle(text)
        } else {
            content
        }
    }
}

// The View menu's Back ⌘[ and Forward ⌘] do the same.
struct SettingsHistoryButtons<Entry: SettingsIndexEntry>: View {
    @Environment(SettingsSidebarNavigation<Entry>.self) private var navigation
    let identifier: String

    var body: some View {
        ControlGroup {
            Button {
                navigation.goBack()
            } label: {
                Label(String(localized: "Back", bundle: .module), systemImage: "chevron.backward")
            }
            .disabled(!navigation.canGoBack)
            .help(String(localized: "See what you viewed before", bundle: .module))
            .accessibilityIdentifier("\(identifier).back")
            Button {
                navigation.goForward()
            } label: {
                Label(String(localized: "Forward", bundle: .module), systemImage: "chevron.forward")
            }
            .disabled(!navigation.canGoForward)
            .help(String(localized: "See what you viewed next", bundle: .module))
            .accessibilityIdentifier("\(identifier).forward")
        }
        .controlGroupStyle(.navigation)
    }
}

// The panes, or while the field has text the results under their panes' names. Selecting a result shows it; Return
// or a double-click also moves the focus to it.
struct SettingsSidebar<Entry: SettingsIndexEntry>: View {
    @Environment(SettingsSidebarNavigation<Entry>.self) private var navigation
    let panes: [Entry.Pane]
    let search: SettingsSearch<Entry>
    let identifier: String
    let searchFocused: FocusState<Bool>.Binding

    var body: some View {
        @Bindable var navigation = navigation
        let results = search.results(for: navigation.query)
        List(selection: $navigation.selection) {
            if navigation.query.isEmpty {
                // In a section of their own: a sidebar list whose rows turn into sections shows those sections
                // collapsed, so the first results would show only their panes' names.
                Section {
                    ForEach(panes, id: \.self) { pane in
                        Label(pane.title, systemImage: pane.symbolName)
                            .tag(SettingsSidebarRow<Entry>.pane(pane))
                            .accessibilityIdentifier("\(identifier).pane.\(pane.rawValue)")
                    }
                }
            } else {
                ForEach(results, id: \.pane) { found in
                    Section(found.pane.title) {
                        ForEach(found.items, id: \.self) { item in
                            Text(item.title)
                                .tag(SettingsSidebarRow<Entry>.item(item))
                                .accessibilityIdentifier("\(identifier).result.\(item.rawValue)")
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("\(identifier).sidebar")
        .overlay {
            if !navigation.query.isEmpty, results.isEmpty {
                ContentUnavailableView.search(text: navigation.query)
                    .accessibilityIdentifier("\(identifier).noResults")
            }
        }
        .contextMenu(forSelectionType: SettingsSidebarRow<Entry>.self) { _ in
        } primaryAction: { rows in
            if case .item(let item) = rows.first {
                navigation.choose(item, focusing: true)
            }
        }
        .searchable(text: $navigation.query, placement: .sidebar, prompt: Text("Search", bundle: .module))
        .searchFocused(searchFocused)
        .onSubmit(of: .search) {
            if let first = results.first?.items.first {
                navigation.choose(first, focusing: true)
            }
        }
    }
}
