import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Installing, replacing and removing the license file, and a managed one (ADR-0095 point 6).
@Suite struct LicensingTests {
    let store = FakeLicenseStore()
    var licensing: Licensing { Licensing(store: store, verifier: FakeLicenseVerifier()) }
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func file(_ license: License) -> Data {
        Data((FakeLicenseVerifier.token(for: license) + "\n").utf8)
    }

    @Test func installingAVerifiedFileStoresIt() throws {
        let license = FakeLicenseVerifier.license()
        #expect(licensing.state(at: now) == LicenseState())

        #expect(try licensing.install(contents: Self.file(license)) == license)

        #expect(store.token()?.value == FakeLicenseVerifier.token(for: license))
        #expect(licensing.state(at: now) == LicenseState(license: license, standing: .paid))
        #expect(licensing.state(at: license.expiresAt).standing == .ended)
    }

    @Test func aFileThatFailsKeepsTheInstalledOne() throws {
        let license = FakeLicenseVerifier.license()
        try licensing.install(contents: Self.file(license))

        #expect(throws: LicenseError.badSignature) { try licensing.install(contents: Data("signed.elsewhere".utf8)) }
        #expect(throws: LicenseError.malformed) { try licensing.install(contents: Data([0xff, 0xfe, 0x00])) }
        var other = FakeLicenseVerifier.license()
        other.seats = 0
        #expect(throws: LicenseError.invalidClaims("it's for fewer than one person")) {
            try licensing.install(contents: Self.file(other))
        }

        #expect(licensing.state(at: now).license == license)
    }

    // By iat alone: the older file here runs longer.
    @Test func anOlderFileOfTheSameLicenseIsRefused() throws {
        let renewed = FakeLicenseVerifier.license(issuedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try licensing.install(contents: Self.file(renewed))
        var stale = renewed
        stale.issuedAt = Date(timeIntervalSince1970: 1_790_000_000)
        stale.periodEnd = renewed.periodEnd.addingTimeInterval(365 * 86_400)
        stale.expiresAt = renewed.expiresAt.addingTimeInterval(365 * 86_400)

        #expect(throws: LicenseError.olderThanInstalled) { try licensing.install(contents: Self.file(stale)) }
        #expect(licensing.state(at: now).license == renewed)
    }

    @Test func aNewerFileOfTheSameLicenseReplacesIt() throws {
        let first = FakeLicenseVerifier.license(issuedAt: Date(timeIntervalSince1970: 1_790_000_000))
        try licensing.install(contents: Self.file(first))
        var moreSeats = first
        moreSeats.issuedAt = Date(timeIntervalSince1970: 1_800_000_000)
        moreSeats.seats = 5

        try licensing.install(contents: Self.file(moreSeats))
        #expect(licensing.state(at: now).license == moreSeats)

        var sameTime = moreSeats
        sameTime.seats = 6
        try licensing.install(contents: Self.file(sameTime))
        #expect(licensing.state(at: now).license == sameTime)

        var shorter = sameTime
        shorter.issuedAt = Date(timeIntervalSince1970: 1_810_000_000)
        shorter.periodEnd = sameTime.periodEnd.addingTimeInterval(-365 * 86_400)
        shorter.expiresAt = sameTime.expiresAt.addingTimeInterval(-365 * 86_400)
        try licensing.install(contents: Self.file(shorter))
        #expect(licensing.state(at: now).license == shorter)
    }

    @Test func anotherLicenseReplacesIt() throws {
        let first = FakeLicenseVerifier.license(issuedAt: Date(timeIntervalSince1970: 1_800_000_000))
        try licensing.install(contents: Self.file(first))
        let other = FakeLicenseVerifier.license(
            licensee: "Other Inc.", issuedAt: Date(timeIntervalSince1970: 1_700_000_000))

        try licensing.install(contents: Self.file(other))

        #expect(licensing.state(at: now).license == other)
    }

    @Test func aManagedLicenseWinsAndCannotBeReplacedOrRemoved() throws {
        let managed = FakeLicenseVerifier.license(licensee: "Managed Inc.")
        store.manage(FakeLicenseVerifier.token(for: managed))
        #expect(licensing.state(at: now) == LicenseState(license: managed, standing: .paid, isManaged: true))

        #expect(throws: LicenseError.managed) {
            try licensing.install(contents: Self.file(FakeLicenseVerifier.license()))
        }
        #expect(throws: LicenseError.managed) { try licensing.remove() }
        #expect(licensing.state(at: now).license == managed)

        // A profile's value pasted from the file, with its newline or indented.
        store.manage(FakeLicenseVerifier.token(for: managed) + "\n")
        #expect(licensing.state(at: now) == LicenseState(license: managed, standing: .paid, isManaged: true))
        store.manage("\n    " + FakeLicenseVerifier.token(for: managed) + "\n  ")
        #expect(licensing.state(at: now) == LicenseState(license: managed, standing: .paid, isManaged: true))

        // A forced value that isn't a token still holds the key.
        store.manage(nil)
        #expect(licensing.state(at: now) == LicenseState(isManaged: true))
        #expect(throws: LicenseError.managed) { try licensing.remove() }
    }

    @Test func anUnreadableStoredFileIsReportedWithItsReason() throws {
        store.replace(with: "signed.elsewhere")
        #expect(licensing.state(at: now) == LicenseState(problem: .badSignature))

        let license = FakeLicenseVerifier.license()
        try licensing.install(contents: Self.file(license))
        #expect(licensing.state(at: now) == LicenseState(license: license, standing: .paid))
    }

    @Test func aStoredValueWithWhitespaceIsStillTheLicense() throws {
        let installed = FakeLicenseVerifier.license(issuedAt: Date(timeIntervalSince1970: 1_800_000_000))
        store.replace(with: " " + FakeLicenseVerifier.token(for: installed) + "\r\n")
        #expect(licensing.state(at: now) == LicenseState(license: installed, standing: .paid))

        var stale = installed
        stale.issuedAt = Date(timeIntervalSince1970: 1_790_000_000)
        #expect(throws: LicenseError.olderThanInstalled) { try licensing.install(contents: Self.file(stale)) }
    }

    @Test func refusesFilesOver16KiBAndTrimsWhitespace() throws {
        let license = FakeLicenseVerifier.license()
        let token = FakeLicenseVerifier.token(for: license)

        #expect(throws: LicenseError.tooLarge) {
            try licensing.install(contents: Data((token + String(repeating: " ", count: 16 * 1024)).utf8))
        }
        #expect(store.token() == nil)

        try licensing.install(contents: Data((" \r\n\t" + token + "\r\n\n").utf8))
        #expect(store.token()?.value == token)
    }

    @Test func removingClearsTheFile() throws {
        try licensing.install(contents: Self.file(FakeLicenseVerifier.license()))

        try licensing.remove()

        #expect(store.token() == nil)
        #expect(licensing.state(at: now) == LicenseState())
    }
}
