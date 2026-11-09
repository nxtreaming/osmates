import Foundation

extension CredentialPlace: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case header, basic, query
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .header: .header
        case .basic: .basic
        case .query: .query
        }
    }
}

extension CredentialExpiry: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case at, machineStop, never
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .at: .at
        case .machineStop: .machineStop
        case .never: .never
        }
    }
}

extension GuestTrustState: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case trusted, awaitingApproval, removed, unavailable
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .trusted: .trusted
        case .awaitingApproval: .awaitingApproval
        case .removed: .removed
        case .unavailable: .unavailable
        }
    }
}
