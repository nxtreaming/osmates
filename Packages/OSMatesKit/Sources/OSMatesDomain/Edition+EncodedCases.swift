import Foundation

extension EditionLapse: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case ended, unconfirmed, releaseAfterUpdates, unreadable
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .ended: .ended
        case .unconfirmed: .unconfirmed
        case .releaseAfterUpdates: .releaseAfterUpdates
        case .unreadable: .unreadable
        }
    }
}
