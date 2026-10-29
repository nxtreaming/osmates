import Foundation
import OSMatesPresentation
import Testing

// ADR-0106: the welcome is pending until the person closes it, in the app's defaults.
@Suite struct WelcomePreferenceTests {
    let suite = "com.osmates.tests.welcome.\(UUID().uuidString)"

    @Test func anAbsentKeyAndFalseArePending() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        #expect(WelcomePreference(suite: suite).isPending)

        UserDefaults(suiteName: suite)?.set(false, forKey: WelcomePreference.key)

        #expect(WelcomePreference(suite: suite).isPending)
    }

    @Test func aCloseIsKept() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }

        WelcomePreference(suite: suite).markShown()

        #expect(!WelcomePreference(suite: suite).isPending)
        #expect(UserDefaults(suiteName: suite)?.bool(forKey: "WelcomeShown") == true)
    }
}
