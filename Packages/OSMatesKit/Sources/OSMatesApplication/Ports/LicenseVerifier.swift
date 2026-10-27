import Foundation
import OSMatesDomain

// A license file's token checked against the issuer's keys this build trusts (ADR-0095 point 4).
public protocol LicenseVerifier: Sendable {
    func verify(_ token: String) throws(LicenseError) -> License
}
