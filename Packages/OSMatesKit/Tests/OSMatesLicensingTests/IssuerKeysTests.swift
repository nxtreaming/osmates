import Foundation
import OSMatesDomain
import OSMatesLicensing
import Testing

// The keys every build trusts, each proven by the file make-license-key printed when it made the key (ADR-0095 point 4).
@Suite struct IssuerKeysTests {
    @Test(arguments: ["osmates-1", "osmates-2"])
    func eachProductionKeyVerifiesItsKeyCheckFile(kid: String) throws {
        let token = try TestIssuer.fixture("key-check-\(kid).osmateslicense")
        let header = try JSONDecoder().decode(
            [String: String].self, from: #require(Base64URL.decode(TestIssuer.parts(of: token)[0])))
        #expect(header["kid"] == kid)

        let license = try SignedLicenseVerifier(keys: IssuerKeys.production).verify(token)

        #expect(license.licensee == "Key check")
        #expect(license.seats == 1)
        #expect(license.standing(at: license.issuedAt) == .ended)
        #expect(throws: LicenseError.unknownKey) {
            try SignedLicenseVerifier(keys: IssuerKeys.production.filter { $0.key != kid }).verify(token)
        }
    }

    @Test func productionHasNoTestKey() {
        #expect(Set(IssuerKeys.production.keys) == ["osmates-1", "osmates-2"])
        #expect(!IssuerKeys.production.values.contains(TestIssuer.x))
        #expect(Set(IssuerKeys.production.values).count == 2)
        for x in IssuerKeys.production.values {
            #expect(Base64URL.decode(x)?.count == 32)
        }
        // The tests run a Debug build, which trusts the test key beside the production ones.
        #expect(IssuerKeys.trusted == IssuerKeys.production.merging(["test": TestIssuer.x]) { $1 })
    }
}
