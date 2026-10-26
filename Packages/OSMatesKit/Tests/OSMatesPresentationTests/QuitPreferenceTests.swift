import Foundation
import OSMatesPresentation
import Testing

// The app's Quit setting, which workers read by the app's bundle identifier (ADR-0091).
@Suite struct QuitPreferenceTests {
    let suite = "com.osmates.tests.quit.\(UUID().uuidString)"

    @Test func readsAskUntilAChoiceIsRemembered() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        #expect(QuitPreference(suite: suite).choice == .ask)

        QuitPreference(suite: suite).remember(.suspend)

        #expect(QuitPreference(suite: suite).choice == .suspend)
        QuitPreference(suite: suite).remember(.shutDown)
        #expect(QuitPreference(suite: suite).choice == .shutDown)
    }

    @Test func readsAnUnknownValueAsAsk() {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        UserDefaults(suiteName: suite)?.set("later", forKey: QuitPreference.key)

        #expect(QuitPreference(suite: suite).choice == .ask)
    }
}
