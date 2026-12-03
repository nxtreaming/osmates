import OSMatesPresentation
import SwiftUI

// As wide as a grouped form's 560 points beside a sidebar that shows "Command Line" whole at the large sidebar size;
// people make it taller, not wider. Settings and Machine Settings both take it.
public enum SettingsWindowSize {
    public static let sidebar: CGFloat = 220
    public static let pane: CGFloat = 560
    public static let ideal = CGSize(width: sidebar + pane, height: 600)
    public static let minimumHeight: CGFloat = 440
}

extension View {
    // A settings window neither minimizes nor fills the screen.
    func settingsWindowFrame() -> some View {
        frame(width: SettingsWindowSize.ideal.width)
            .frame(minHeight: SettingsWindowSize.minimumHeight, maxHeight: .infinity)
            .windowMinimizeBehavior(.disabled)
            .windowFullScreenBehavior(.disabled)
    }
}

// The Settings window's content, the pane's title in the toolbar (ADR-0217, ADR-0218). The app gives what only it
// has: the service's buttons, its terms and whether macOS turned notifications off.
public struct SettingsWindowView<ServiceActions: View>: View {
    @Environment(SettingsNavigation.self) private var navigation
    @Environment(AgentAppsModel.self) private var agentApps: AgentAppsModel?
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
        SettingsSplitView(
            panes: Array(SettingsPane.allCases), search: search, identifier: "settings",
            title: navigation.pane.title, subtitle: nil, pane: pane)
            // The apps' names are search words; their files are read once a search starts, unless the Agents pane did.
            .task(id: navigation.query.isEmpty) {
                if !navigation.query.isEmpty, agentApps?.apps.isEmpty == true {
                    await agentApps?.refresh()
                }
            }
    }

    private var search: SettingsSearch<SettingsItem> {
        SettingsSearch(extraWords: [.agentApps: agentApps?.apps.map(\.name) ?? []])
    }

    @ViewBuilder private func pane(_ pane: SettingsPane) -> some View {
        switch pane {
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
