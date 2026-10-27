import Foundation
import OSMatesApplication
import OSMatesDomain

// Takes "fake." and the claims in base64url, which License(claims:) checks as the real verifier does after the
// signature; anything else is a bad signature.
public struct FakeLicenseVerifier: LicenseVerifier {
    public init() {}

    public func verify(_ token: String) throws(LicenseError) -> License {
        guard token.hasPrefix("fake."), let claims = Base64URL.decode(token.dropFirst(5)) else { throw .badSignature }
        return try License(claims: claims)
    }

    public static func token(for license: License) -> String {
        "fake." + Base64URL.encode(claims(of: license))
    }

    public static func claims(of license: License) -> Data {
        let claims: [String: Any] = [
            "iss": License.issuer,
            "sub": license.id.uuidString.lowercased(),
            "iat": Int64(license.issuedAt.timeIntervalSince1970),
            "exp": Int64(license.expiresAt.timeIntervalSince1970),
            "licensee": license.licensee,
            "seats": license.seats,
            "period_end": Int64(license.periodEnd.timeIntervalSince1970),
        ]
        return (try? JSONSerialization.data(withJSONObject: claims, options: .sortedKeys)) ?? Data()
    }

    // Paid until 2099, valid 30 days more; whole seconds, as the claims carry them.
    public static func license(
        id: UUID = UUID(), licensee: String = "Acme Test", seats: Int = 3,
        issuedAt: Date = Date(timeIntervalSince1970: 1_793_145_600),
        periodEnd: Date = Date(timeIntervalSince1970: 4_070_908_800)
    ) -> License {
        License(
            id: id, licensee: licensee, seats: seats, issuedAt: issuedAt, periodEnd: periodEnd,
            expiresAt: periodEnd.addingTimeInterval(30 * 86_400))
    }
}
