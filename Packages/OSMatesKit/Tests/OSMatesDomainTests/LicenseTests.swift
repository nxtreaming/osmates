import Foundation
import OSMatesDomain
import Testing

// A license file's claims and its standing (ADR-0095 points 3 and 5).
@Suite struct LicenseTests {
    static let periodEnd: Int64 = 1_825_000_000
    static let expiry: Int64 = periodEnd + 30 * 86_400

    static func claims(_ changes: [String: Any?] = [:]) throws -> Data {
        var claims: [String: Any] = [
            "iss": "https://osmates.com", "sub": "5d1c2b7e-4f3a-4e8b-9c6d-0a1b2c3d4e5f", "iat": 1_793_145_600,
            "exp": expiry, "licensee": "Acme Test", "seats": 3, "period_end": periodEnd,
        ]
        for (name, value) in changes {
            claims[name] = value
        }
        return try JSONSerialization.data(withJSONObject: claims)
    }

    static func license() throws -> License {
        try License(claims: claims())
    }

    static func date(_ seconds: Int64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    @Test func readsTheClaims() throws {
        let license = try Self.license()
        #expect(license.id == UUID(uuidString: "5d1c2b7e-4f3a-4e8b-9c6d-0a1b2c3d4e5f"))
        #expect(license.licensee == "Acme Test")
        #expect(license.seats == 3)
        #expect(license.issuedAt == Self.date(1_793_145_600))
        #expect(license.periodEnd == Self.date(Self.periodEnd))
        #expect(license.expiresAt == Self.date(Self.expiry))
    }

    @Test func paidBeforeThePeriodEnds() throws {
        let license = try Self.license()
        #expect(license.standing(at: Self.date(1_793_145_600)) == .paid)
        #expect(license.standing(at: Self.date(Self.periodEnd - 1)) == .paid)
    }

    @Test func graceFromThePeriodEndUntilExpiry() throws {
        let license = try Self.license()
        #expect(license.standing(at: Self.date(Self.periodEnd)) == .grace)
        #expect(license.standing(at: Self.date(Self.expiry - 1)) == .grace)
    }

    @Test func endedOnAndAfterExpiry() throws {
        let license = try Self.license()
        #expect(license.standing(at: Self.date(Self.expiry)) == .ended)
        #expect(license.standing(at: Self.date(Self.expiry + 86_400)) == .ended)
        let ended = try License(claims: Self.claims(["exp": Self.periodEnd]))
        #expect(ended.standing(at: Self.date(Self.periodEnd)) == .ended)
    }

    @Test func refusesAnotherIssuer() throws {
        for issuer in ["https://osmates.com/", "https://example.com", "osmates.com"] {
            #expect(throws: LicenseError.invalidClaims("another issuer signed it")) {
                try License(claims: Self.claims(["iss": issuer]))
            }
        }
        #expect(throws: LicenseError.invalidClaims("they aren't the claims of a license")) {
            try License(claims: Self.claims(["iss": nil]))
        }
    }

    @Test func refusesAnEmptyOverlongControlFormatOrSeparatorLicensee() throws {
        let refused = [
            "", String(repeating: "a", count: 201), "Acme\u{202E}Test", "Acme\u{2028}Test", "Acme\u{2029}Test",
            "Acme\nTest", "Acme\tTest", "Acme\u{0}", "Acme\u{200B}Test", "\u{FEFF}Acme", "Acme\u{85}Test",
        ]
        for licensee in refused {
            #expect(throws: LicenseError.invalidClaims("its licensee isn't a name"), "\(licensee.debugDescription)") {
                try License(claims: Self.claims(["licensee": licensee]))
            }
        }
        for licensee in [String(repeating: "a", count: 200), "Công ty Cổ phần Acme", "株式会社アクメ", "A"] {
            #expect(try License(claims: Self.claims(["licensee": licensee])).licensee == licensee)
        }
        // Scalars, not characters: 100 flags are 200 scalars, and one more is too many.
        let flags = String(repeating: "🇻🇳", count: 100)
        #expect(try License(claims: Self.claims(["licensee": flags])).licensee == flags)
        #expect(throws: LicenseError.self) { try License(claims: Self.claims(["licensee": flags + "a"])) }
    }

    @Test func refusesFewerThanOneSeat() throws {
        for seats in [0, -1] {
            #expect(throws: LicenseError.invalidClaims("it's for fewer than one person")) {
                try License(claims: Self.claims(["seats": seats]))
            }
        }
        #expect(throws: LicenseError.self) { try License(claims: Self.claims(["seats": 2.5])) }
        #expect(throws: LicenseError.self) { try License(claims: Self.claims(["seats": "3"])) }
        #expect(try License(claims: Self.claims(["seats": 1])).seats == 1)
    }

    @Test func refusesAPeriodEndAfterExpiry() throws {
        #expect(throws: LicenseError.invalidClaims("its paid period ends after it expires")) {
            try License(claims: Self.claims(["period_end": Self.expiry + 1]))
        }
        #expect(try License(claims: Self.claims(["period_end": Self.expiry])).periodEnd == Self.date(Self.expiry))
    }

    @Test func refusesASubjectThatIsNotAUUID() throws {
        for subject in ["", "acme", "5D1C2B7E-4F3A-4E8B-9C6D-0A1B2C3D4E5F", "{5d1c2b7e-4f3a-4e8b-9c6d-0a1b2c3d4e5f}"] {
            #expect(throws: LicenseError.invalidClaims("its subject isn't a license's identifier")) {
                try License(claims: Self.claims(["sub": subject]))
            }
        }
    }

    @Test func refusesMissingClaimsAndDatesThatAreNotWholeSeconds() throws {
        for name in ["sub", "iat", "exp", "licensee", "seats", "period_end"] {
            #expect(throws: LicenseError.invalidClaims("they aren't the claims of a license"), "\(name)") {
                try License(claims: Self.claims([name: nil]))
            }
        }
        #expect(throws: LicenseError.self) { try License(claims: Self.claims(["exp": 1.5])) }
        #expect(throws: LicenseError.self) { try License(claims: Data("[]".utf8)) }
        #expect(throws: LicenseError.self) { try License(claims: Data("not json".utf8)) }
    }

    @Test func ignoresUnknownClaims() throws {
        let license = try License(claims: Self.claims(["plan": "team", "nbf": 1, "aud": ["osmates"]]))
        #expect(license == (try Self.license()))
    }

    @Test func base64URLIsCanonicalAndUnpadded() {
        #expect(Base64URL.encode(Data([0xfb, 0xff])) == "-_8")
        #expect(Base64URL.decode("-_8") == Data([0xfb, 0xff]))
        for wrong in ["-_8=", "+/8", "-_9", "a", "ab c", "ab.c"] {
            #expect(Base64URL.decode(wrong) == nil, "\(wrong)")
        }
        #expect(Base64URL.decode("") == Data())
    }
}
