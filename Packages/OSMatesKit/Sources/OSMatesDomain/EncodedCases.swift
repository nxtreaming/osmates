import Foundation

// Case names as synthesized Codable writes them (SE-0295); an exhaustive switch makes each new case listed (ADR-0130).
public protocol EncodedCases {
    associatedtype EncodedCase: RawRepresentable, CaseIterable, Hashable, Sendable where EncodedCase.RawValue == String

    var encodedCase: EncodedCase { get }
}
