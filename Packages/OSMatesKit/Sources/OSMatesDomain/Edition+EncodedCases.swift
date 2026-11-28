import Foundation

extension EditionLapse: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case ended, unconfirmed, releaseAfterUpdates, releaseBetweenUpdates, releaseBeforeListedUpdates, unreadable,
            macLimit, removedFromAccount, accountLocked
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .ended: .ended
        case .unconfirmed: .unconfirmed
        case .releaseAfterUpdates: .releaseAfterUpdates
        case .releaseBetweenUpdates: .releaseBetweenUpdates
        case .releaseBeforeListedUpdates: .releaseBeforeListedUpdates
        case .unreadable: .unreadable
        case .macLimit: .macLimit
        case .removedFromAccount: .removedFromAccount
        case .accountLocked: .accountLocked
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
        case .releaseBetweenUpdates:
            self = .releaseBetweenUpdates(ended: try coded.value("ended"), renewed: try coded.value("renewed"))
        case .releaseBeforeListedUpdates: self = .releaseBeforeListedUpdates(from: try coded.value("from"))
        case .unreadable: self = .unreadable
        case .macLimit: self = .macLimit(holders: try coded.value("holders"))
        case .removedFromAccount: self = .removedFromAccount(on: try coded.value("on"))
        case .accountLocked: self = .accountLocked
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .unreadable, .accountLocked: try CaseEncoder.name(encodedCase, to: encoder)
        case .macLimit(let holders):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(holders, "holders")
        case .removedFromAccount(let on):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(on, "on")
        case .ended(let on):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(on, "on")
        case .unconfirmed(let since):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(since, "since")
        case .releaseAfterUpdates(let updatesThrough):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(updatesThrough, "updatesThrough")
        case .releaseBetweenUpdates(let ended, let renewed):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(ended, "ended")
            try values.encode(renewed, "renewed")
        case .releaseBeforeListedUpdates(let from):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(from, "from")
        }
    }
}
