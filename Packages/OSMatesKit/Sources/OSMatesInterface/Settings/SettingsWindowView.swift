import OSMatesPresentation
import SwiftUI

// As wide as a grouped form's 560 points beside a sidebar that shows "Command Line" whole at the large sidebar size;
// people make it taller, not wider.
public enum SettingsWindowSize {
    public static let sidebar: CGFloat = 220
    public static let pane: CGFloat = 560
    public static let ideal = CGSize(width: sidebar + pane, height: 600)
    public static let minimumHeight: CGFloat = 440
}

// The Settings window's content: the panes in a sidebar that always shows, with a search field atop it, and the
// pane's form beside it under Back, Forward and the pane's title (ADR-0217, ADR-0218). The app gives what only it has:
// the service's buttons, its terms and whether macOS turned notifications off.
public struct SettingsWindowView<ServiceActions: View>: View {
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(AgentAppsModel.self) private var agentApps: AgentAppsModel?
    @FocusState private var searchFocused: Bool
    private let notificationsAreOff: Bool
    private let licenseAgreement: URL
    private let privacyPolicy: URL
    private let serviceActions: () -> ServiceActions

    public init(
        notificationsAreOff: Bool, licenseAgreement: URL, privacyPolicy: URL,
        @ViewBuilder serviceActions: @escaping () -> ServiceActions
    ) {
        self.notificationsAreOff = notificationsAreOff
        self.licenseAgreement = licenseAgreement
        self.privacyPolicy = privacyPolicy
        self.serviceActions = serviceActions
    }

    public var body: some View {
        NavigationSplitView {
            SettingsSidebar(search: search, searchFocused: $searchFocused)
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(SettingsWindowSize.sidebar)
        } detail: {
            SettingsPaneScroller { pane }
                .id(navigation.pane)
                .navigationTitle(navigation.pane.title)
                .toolbar {
                    ToolbarItem(placement: .navigation) {
                        SettingsHistoryButtons()
                    }
                }
        }
        .frame(width: SettingsWindowSize.ideal.width)
        .frame(minHeight: SettingsWindowSize.minimumHeight, maxHeight: .infinity)
        .windowMinimizeBehavior(.disabled)
        .windowFullScreenBehavior(.disabled)
        .focusedSceneValue(\.find, FindAction { searchFocused = true })
        .focusedSceneValue(\.settingsHistory, history)
        .onAppear { navigation.clearHistory() }
        // The apps' names are search words; their files are read once a search starts, unless the Agents pane did.
        .task(id: navigation.query.isEmpty) {
            if !navigation.query.isEmpty, agentApps?.apps.isEmpty == true {
                await agentApps?.refresh()
            }
        }
    }

    private var history: SettingsHistory {
        SettingsHistory(
            back: navigation.canGoBack ? navigation.goBack : nil,
            forward: navigation.canGoForward ? navigation.goForward : nil)
    }

    private var search: SettingsSearch {
        SettingsSearch(extraWords: [.agentApps: agentApps?.apps.map(\.name) ?? []])
    }

    @ViewBuilder private var pane: some View {
        switch navigation.pane {
        case .general: GeneralSettingsView(notificationsAreOff: notificationsAreOff, serviceActions: serviceActions)
        case .account: AccountSettingsView(licenseAgreement: licenseAgreement)
        case .agents: AgentsSettingsView()
        case .commandLine: CommandLineSettingsView()
        case .remote: RemoteSettingsView()
        case .storage: StorageSettingsView()
        case .updates: UpdatesSettingsView()
        case .privacy: PrivacySettingsView(privacyPolicy: privacyPolicy)
        }
    }
}

// The View menu's Back ⌘[ and Forward ⌘] do the same.
struct SettingsHistoryButtons: View {
    @Environment(SettingsNavigation.self) private var navigation

    var body: some View {
        ControlGroup {
            Button {
                navigation.goBack()
            } label: {
                Label(String(localized: "Back", bundle: .module), systemImage: "chevron.backward")
            }
            .disabled(!navigation.canGoBack)
            .help(String(localized: "See what you viewed before", bundle: .module))
            .accessibilityIdentifier("settings.back")
            Button {
                navigation.goForward()
            } label: {
                Label(String(localized: "Forward", bundle: .module), systemImage: "chevron.forward")
            }
            .disabled(!navigation.canGoForward)
            .help(String(localized: "See what you viewed next", bundle: .module))
            .accessibilityIdentifier("settings.forward")
        }
        .controlGroupStyle(.navigation)
    }
}

// The panes, or while the field has text the results under their panes' names. Selecting a result shows it; Return
// or a double-click also moves the focus to it.
struct SettingsSidebar: View {
    @Environment(SettingsNavigation.self) private var navigation
    let search: SettingsSearch
    let searchFocused: FocusState<Bool>.Binding

    var body: some View {
        @Bindable var navigation = navigation
        let results = search.results(for: navigation.query)
        List(selection: $navigation.selection) {
            if navigation.query.isEmpty {
                // In a section of their own: a sidebar list whose rows turn into sections shows those sections
                // collapsed, so the first results would show only their panes' names.
                Section {
                    ForEach(SettingsPane.allCases, id: \.self) { pane in
                        Label(pane.title, systemImage: pane.symbolName)
                            .tag(SettingsSidebarRow.pane(pane))
                            .accessibilityIdentifier("settings.pane.\(pane.rawValue)")
                    }
                }
            } else {
                ForEach(results, id: \.pane) { found in
                    Section(found.pane.title) {
                        ForEach(found.items, id: \.self) { item in
                            Text(item.title)
                                .tag(SettingsSidebarRow.item(item))
                                .accessibilityIdentifier("settings.result.\(item.rawValue)")
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("settings.sidebar")
        .overlay {
            if !navigation.query.isEmpty, results.isEmpty {
                ContentUnavailableView.search(text: navigation.query)
                    .accessibilityIdentifier("settings.noResults")
            }
        }
        .contextMenu(forSelectionType: SettingsSidebarRow.self) { _ in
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
