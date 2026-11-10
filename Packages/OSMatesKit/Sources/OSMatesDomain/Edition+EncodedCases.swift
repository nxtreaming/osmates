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

extension EditionLapse {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .ended: self = .ended(on: try coded.value("on"))
        case .unconfirmed: self = .unconfirmed(since: try coded.value("since"))
        case .releaseAfterUpdates: self = .releaseAfterUpdates(updatesThrough: try coded.value("updatesThrough"))
        case .unreadable: self = .unreadable
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .unreadable: try CaseEncoder.name(encodedCase, to: encoder)
        case .ended(let on):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(on, "on")
        case .unconfirmed(let since):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(since, "since")
        case .releaseAfterUpdates(let updatesThrough):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(updatesThrough, "updatesThrough")
        }
    }
}
