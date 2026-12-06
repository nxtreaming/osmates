import Foundation
import OSMatesExpectations
import Testing

@testable import OSMatesInterface

// Where each request lands in the Settings window, and where Back and Forward go (ADR-0217, ADR-0218).
@MainActor
@Suite struct SettingsNavigationTests {
    let suite = "com.osmates.tests.settings-navigation.\(UUID().uuidString)"

    private func defaults(_ pane: String? = nil) throws -> UserDefaults {
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        if let pane {
            defaults.set(pane, forKey: SettingsPane.storageKey)
        }
        return defaults
    }

    @Test func theLastPaneComesBackAndAGoneOneIsGeneral() throws {
        #expect(SettingsNavigation(defaults: try defaults()).pane == .general)
        #expect(SettingsNavigation(defaults: try defaults("storage")).pane == .storage)
        #expect(SettingsNavigation(defaults: try defaults("license")).pane == .general)
        let stored = try defaults()
        SettingsNavigation(defaults: stored).select(.privacy)
        #expect(stored.string(forKey: SettingsPane.storageKey) == "privacy")
        #expect(SettingsNavigation(defaults: stored).pane == .privacy)
    }

    // The welcome's Connect an Agent…, the Overview's Turn On… and Account Settings….
    @Test func aRequestClearsTheSearchAndNamesWhatToShow() throws {
        let navigation = SettingsNavigation(defaults: try defaults())
        navigation.query = "ssh"
        navigation.select(.agentApps)
        #expect(navigation.query.isEmpty)
        #expect(navigation.pane == .agents)
        #expect(navigation.target == .agentApps)
        #expect(navigation.focusTarget == nil)
        #expect(navigation.selection == .pane(.agents))

        navigation.select(.sshByName)
        #expect(navigation.pane == .commandLine)
        #expect(navigation.target == .sshByName)

        navigation.select(SettingsPane.account)
        #expect(navigation.pane == .account)
        #expect(navigation.target == nil)
    }

    @Test func accountLinksLandOnThePaneOrItsSignIn() throws {
        let navigation = SettingsNavigation(defaults: try defaults("remote"))
        navigation.selectAccount(signingIn: false)
        #expect(navigation.pane == .account)
        #expect(navigation.target == nil)
        navigation.selectAccount(signingIn: true)
        #expect(navigation.pane == .account)
        #expect(navigation.target == .signIn)
    }

    // A result keeps the search, so arrows move on through it; Return focuses a row, a section only scrolls.
    @Test func choosingAResultKeepsTheSearch() throws {
        let navigation = SettingsNavigation(defaults: try defaults())
        navigation.query = "token"
        #expect(navigation.selection == nil)
        navigation.selection = .item(.remoteTokens)
        #expect(navigation.query == "token")
        #expect(navigation.pane == .remote)
        #expect(navigation.target == .remoteTokens)
        #expect(navigation.focusTarget == nil)
        #expect(navigation.selection == .item(.remoteTokens))

        navigation.choose(.remoteTokens, focusing: true)
        #expect(navigation.focusTarget == nil)
        navigation.choose(.betaVersions, focusing: true)
        #expect(navigation.pane == .updates)
        #expect(navigation.focusTarget == .betaVersions)

        navigation.query = ""
        #expect(navigation.selection == .pane(.updates))
        navigation.query = "beta"
        #expect(navigation.selection == nil, "Escape forgets the chosen result")
    }

    @Test func aPaneRowSelectsThePane() throws {
        let navigation = SettingsNavigation(defaults: try defaults())
        navigation.selection = .pane(.storage)
        #expect(navigation.pane == .storage)
        navigation.selection = nil
        #expect(navigation.pane == .storage)
    }

    @Test func aPaneChangeIsAStepAndANewStepClearsForward() throws {
        let navigation = SettingsNavigation(defaults: try defaults())
        #expect(!navigation.canGoBack)
        #expect(!navigation.canGoForward)
        navigation.selection = .pane(.general)
        #expect(!navigation.canGoBack, "the pane shown again is no step")

        navigation.selection = .pane(.storage)
        navigation.selection = .pane(.remote)
        navigation.goBack()
        #expect(navigation.pane == .storage)
        #expect(navigation.selection == .pane(.storage))
        navigation.goBack()
        #expect(navigation.pane == .general)
        #expect(!navigation.canGoBack)
        navigation.goForward()
        #expect(navigation.pane == .storage)
        #expect(navigation.canGoForward)

        navigation.select(.privacy)
        #expect(!navigation.canGoForward)
        navigation.goBack()
        #expect(navigation.pane == .storage)
    }

    // Arrows through the results of one pane leave one step, the last result.
    @Test func aResultInAnotherPaneIsAStepAndOneInThePaneShownIsNot() throws {
        let navigation = SettingsNavigation(defaults: try defaults())
        navigation.query = "images"
        navigation.choose(.backUpMachines, focusing: false)
        navigation.choose(.downloadedImages, focusing: false)
        navigation.goBack()
        #expect(navigation.pane == .general)
        #expect(navigation.query.isEmpty, "a pane comes back without the search")
        #expect(navigation.target == nil)
        #expect(!navigation.canGoBack)

        navigation.goForward()
        #expect(navigation.pane == .storage)
        #expect(navigation.target == .downloadedImages, "the setting comes back into view")
        #expect(navigation.selection == .pane(.storage))
    }

    @Test func aResultComesBackSelectedWhileTheSearchShows() throws {
        let navigation = SettingsNavigation(defaults: try defaults())
        navigation.query = "token"
        navigation.choose(.remoteTokens, focusing: true)
        navigation.choose(.betaVersions, focusing: true)
        navigation.target = nil
        navigation.focusTarget = nil

        navigation.goBack()
        #expect(navigation.query == "token")
        #expect(navigation.pane == .remote)
        #expect(navigation.selection == .item(.remoteTokens))
        #expect(navigation.target == .remoteTokens)
        #expect(navigation.focusTarget == nil, "Back leaves the focus in the sidebar")
    }

    // What `show(_:with:)` asks for before it opens the window, from a link or another window.
    @Test func aRequestIsAStep() throws {
        let navigation = SettingsNavigation(defaults: try defaults("storage"))
        navigation.select(.agentApps)
        navigation.selectAccount(signingIn: true)
        navigation.goBack()
        #expect(navigation.pane == .agents)
        #expect(navigation.target == .agentApps)
        navigation.goBack()
        #expect(navigation.pane == .storage)
        #expect(navigation.target == nil)
    }

    @Test func theHistoryStartsWhenTheWindowOpens() throws {
        let navigation = SettingsNavigation(defaults: try defaults())
        navigation.select(.storage)
        navigation.select(.remote)
        navigation.goBack()
        navigation.clearHistory()
        #expect(!navigation.canGoBack)
        #expect(!navigation.canGoForward)
        #expect(navigation.pane == .storage)

        navigation.select(.privacy)
        navigation.goBack()
        #expect(navigation.pane == .storage)
        #expect(!navigation.canGoBack)
    }

    // The pane's form scrolls to a result's section once laid out, which a mark under a branch of a modifier breaks.
    @Test func aChosenResultComesIntoView() async throws {
        let fixture = try await SettingsWindowFixture()
        let navigation = fixture.navigation
        navigation.query = "token"
        try await SettingsWindowHost.hosted(fixture.view()) { host in
            navigation.choose(.remoteTokens, focusing: false)
            try await SettingsWindowHost.scrolled(host)
        }
        #expect(navigation.target == nil)
        #expect(navigation.selection == .item(.remoteTokens))
    }

    // Back to a result opens its pane scrolled to it again, now that the window opened and started its history.
    @Test func backBringsTheSettingIntoViewAgain() async throws {
        let fixture = try await SettingsWindowFixture()
        let navigation = fixture.navigation
        navigation.select(.general)
        navigation.query = "token"
        try await SettingsWindowHost.hosted(fixture.view()) { host in
            navigation.choose(.remoteTokens, focusing: false)
            try await SettingsWindowHost.scrolled(host)
            navigation.select(.privacy)
            try await eventually(timeout: .seconds(10)) {
                host.layoutSubtreeIfNeeded()
                return !SettingsWindowHost.scrollViews(in: host).contains { $0.contentView.bounds.origin.y > 0 }
            }
            navigation.goBack()
            try await SettingsWindowHost.scrolled(host)
        }
        #expect(navigation.pane == .remote)
        #expect(navigation.target == nil)
        #expect(navigation.canGoBack)
        #expect(navigation.canGoForward)
    }
}
