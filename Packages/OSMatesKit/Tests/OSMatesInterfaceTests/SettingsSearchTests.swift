import Foundation
import Testing

@testable import OSMatesInterface

// The sidebar's search over the index, in US English (ADR-0217).
@Suite struct SettingsSearchTests {
    let search = SettingsSearch(locale: Locale(identifier: "en_US"))

    private func found(_ query: String) -> [SettingsItem] {
        search.results(for: query).flatMap(\.items)
    }

    @Test func everyPaneHasItemsInSidebarOrder() {
        let panes = SettingsItem.allCases.map(\.pane)
        #expect(Set(panes) == Set(SettingsPane.allCases))
        #expect(panes == panes.sorted { $0.index < $1.index })
        #expect(Set(SettingsItem.allCases.map(\.rawValue)).count == SettingsItem.allCases.count)
        #expect(Set(SettingsItem.allCases.map { String(localized: $0.title) }).count == SettingsItem.allCases.count)
    }

    @Test func aWordFindsTheSettingItNames() {
        #expect(found("menu") == [.menuBarExtra])
        #expect(found("time machine") == [.backUpMachines])
        #expect(found("tailscale") == [.tailnetBrowser])
        #expect(found("token") == [.remoteTokens])
        #expect(found("ssh") == [.sshByName])
        #expect(found("downloaded") == [.downloadedImages])
    }

    @Test func aPaneNameListsAllItHolds() {
        #expect(
            found("remote") == [
                .remoteThisMac, .remoteThisNetwork, .pairedMacs, .tailnetBrowser, .cloudClients, .remoteTokens,
            ])
        #expect(found("general") == [.menuBarExtra, .quitChoice, .backgroundService])
        #expect(found("privacy") == [.crashReports, .usageStatistics, .sentReports])
        #expect(
            search.results(for: "updates").first { $0.pane == .updates }?.items == [
                .version, .automaticChecks, .automaticDownloads, .betaVersions, .newerRelease, .checkNow,
            ])
    }

    @Test func aPaneNameNarrowsWithAnotherWord() {
        #expect(found("updates beta") == [.betaVersions])
        #expect(found("privacy usage") == [.usageStatistics])
    }

    @Test func nothingIsFoundForAnUnknownWord() {
        #expect(search.results(for: "zzz").isEmpty)
        #expect(search.results(for: "").isEmpty)
        #expect(search.results(for: "  ").isEmpty)
    }

    // "in" begins "in", "include" and "install", and is inside "settings" and "machines", which don't count.
    @Test func aWordMatchesWordBeginningsOnly() {
        let items = found("in")
        #expect(items.contains(.menuBarExtra))
        #expect(items.contains(.betaVersions))
        #expect(items.contains(.automaticDownloads))
        #expect(!items.contains(.quitChoice))
        #expect(!items.contains(.remoteTokens))
        #expect(found("achines").isEmpty)
    }

    @Test func caseAndDiacriticsAreIgnored() {
        #expect(found("TIME MACHINE") == [.backUpMachines])
        #expect(found("tîme mächine") == [.backUpMachines])
    }

    // The likeliest first is the pane's own order: panes as the sidebar lists them, items as the pane shows them.
    @Test func resultsComeInSidebarOrder() {
        let results = search.results(for: "connect")
        #expect(results.map(\.pane) == [.agents, .remote])
        #expect(results.last?.items == [.remoteThisNetwork, .pairedMacs, .cloudClients])
        let reports = search.results(for: "reports")
        #expect(reports.map(\.pane) == [.privacy])
        #expect(reports.first?.items == [.crashReports, .sentReports])
    }

    @Test func namesKnownAtRunTimeFindTheirItem() {
        let apps = SettingsSearch(extraWords: [.agentApps: ["Cursor", "Zed"]], locale: Locale(identifier: "en_US"))
        #expect(apps.results(for: "cursor").flatMap(\.items) == [.agentApps])
        #expect(found("cursor").isEmpty)
    }
}

extension SettingsPane {
    fileprivate var index: Int {
        Self.allCases.firstIndex(of: self) ?? 0
    }
}
