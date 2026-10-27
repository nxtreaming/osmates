import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesLicensing
import Testing

// The License key of the app's domain, here a throwaway suite as both the suite and the domain (ADR-0095 point 6).
@Suite struct PreferencesLicenseStoreTests {
    let suite = "com.osmates.tests.license.\(UUID().uuidString)"
    var store: PreferencesLicenseStore { PreferencesLicenseStore(suite: suite, domain: suite) }

    @Test func roundTripsTheToken() throws {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let store: any LicenseStore = store
        #expect(store.token() == nil)
        #expect(!Mirror(reflecting: store).children.contains { $0.value is UserDefaults })

        try store.setToken("a.b.c")

        #expect(
            PreferencesLicenseStore(suite: suite, domain: suite).token()
                == StoredLicense(value: "a.b.c", isManaged: false))
        #expect(UserDefaults(suiteName: suite)?.string(forKey: "License") == "a.b.c")
        try store.setToken("d.e.f")
        #expect(store.token()?.value == "d.e.f")
    }

    @Test func removingClearsTheUsersValue() throws {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        try store.setToken("a.b.c")

        try store.setToken(nil)

        #expect(store.token() == nil)
        #expect(UserDefaults(suiteName: suite)?.object(forKey: "License") == nil)
    }

    @Test func anUnforcedKeyIsNotManaged() throws {
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        #expect(!store.isManaged())
        try store.setToken("a.b.c")
        #expect(!store.isManaged())
        #expect(store.token()?.isManaged == false)
    }
}
