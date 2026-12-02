import Foundation
import Testing

@testable import OSMatesInterface

// Where each request lands in the Settings window (ADR-0217).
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
}
