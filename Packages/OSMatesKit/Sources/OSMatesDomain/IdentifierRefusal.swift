import Foundation

// Why a clone can't keep its source's machine identifier (ADR-0176).
public enum IdentifierRefusal: String, Codable, Hashable, Sendable, CaseIterable {
    // Only a macOS machine's identifier is what Xcode's provisioning UDID comes from.
    case notMacOS
    // The source never started, and its first start makes one.
    case notMadeYet
}
