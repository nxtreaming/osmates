import Foundation
import OSMatesDomain

// A license file's token as this Mac keeps it, and whether an administrator's profile set it (ADR-0095 point 6).
public struct StoredLicense: Hashable, Sendable {
    public var value: String
    public var isManaged: Bool

    public init(value: String, isManaged: Bool) {
        self.value = value
        self.isManaged = isManaged
    }
}

public protocol LicenseStore: Sendable {
    func token() -> StoredLicense?
    // Also when the forced value isn't a token.
    func isManaged() -> Bool
    // Nil removes the person's value; while an administrator's value is forced, it throws `managed`.
    func setToken(_ token: String?) throws(LicenseError)
}
