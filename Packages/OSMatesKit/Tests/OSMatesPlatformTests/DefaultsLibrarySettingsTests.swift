import Foundation
import OSMatesPlatform
import Testing

// ADR-0124: whether machines go into backups, in osmatesd's defaults; a suite of its own, never osmatesd's real one.
@Suite struct DefaultsLibrarySettingsTests {
    @Test func isOffUntilSetAndKeepsWhatWasSet() throws {
        let suite = "com.osmates.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DefaultsLibrarySettings(suite: suite)
        #expect(!settings.backsUpMachines)

        settings.setBacksUpMachines(true)

        #expect(settings.backsUpMachines)
        #expect(DefaultsLibrarySettings(suite: suite).backsUpMachines, "another reader of the domain")
        #expect(defaults.bool(forKey: "BacksUpMachines"))
        settings.setBacksUpMachines(false)
        #expect(!DefaultsLibrarySettings(suite: suite).backsUpMachines)
    }
}
