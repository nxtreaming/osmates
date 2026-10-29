import Foundation
import OSMatesPresentation
import Testing

// ADR-0111: the menu bar extra is off until the person turns it on, in the app's defaults.
@Suite struct MenuBarPreferenceTests {
    let suite = "com.osmates.tests.menubar.\(UUID().uuidString)"

    @Test func offByDefault() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        #expect(!MenuBarPreference(suite: suite).isShown)
    }

    @Test func followsTheDefault() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        UserDefaults(suiteName: suite)?.set(true, forKey: "ShowsMenuBarExtra")
        #expect(MenuBarPreference(suite: suite).isShown)

        UserDefaults(suiteName: suite)?.set(false, forKey: MenuBarPreference.key)
        #expect(!MenuBarPreference(suite: suite).isShown)
    }
}
