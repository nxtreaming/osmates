import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// One of every model Settings reads, over the fakes the panes' own suites use.
@MainActor
struct SettingsWindowFixture {
    let navigation: SettingsNavigation
    let settings: SettingsFixtures
    let account: AccountModel
    let agents: AgentAppsFixtures
    let remote: RemoteFixtures
    let updates = SettingsFixtures.Updates(channel: nil)
    let privacy: SettingsFixtures.Privacy

    init() async throws {
        let suite = "com.osmates.tests.settings-window.\(UUID().uuidString)"
        navigation = SettingsNavigation(defaults: try #require(UserDefaults(suiteName: suite)))
        settings = try await SettingsFixtures(commandLine: .on, ssh: true)
        await settings.commandLineModel.refresh()
        let (_, status, entitlement) = try #require(AccountFixtures.states.first { $0.0 == "pro" })
        account = await AccountFixtures.model(status, entitlement)
        agents = try await AgentAppsFixtures(apps: AgentAppsFixtures.installed)
        remote = try await RemoteFixtures(local: true, network: true, tokens: true, paired: true)
        await remote.settings.reload()
        privacy = try SettingsFixtures.Privacy(on: true)
        await privacy.model.reload()
    }

    func view() -> some View {
        SettingsWindowView(
            notificationsAreOff: false,
            licenseAgreement: URL(string: "https://osmates.com/terms") ?? URL(filePath: "/"),
            privacyPolicy: URL(string: "https://osmates.com/privacy") ?? URL(filePath: "/")
        )
        .environment(navigation)
        .environment(settings.library)
        .environment(settings.registration)
        .environment(settings.commandLineModel)
        .environment(account)
        .environment(agents.model)
        .environment(remote.settings)
        .environment(remote.pairing)
        .environment(remote.nearbyMacs)
        .environment(updates.updater)
        .environment(privacy.model)
    }
}
