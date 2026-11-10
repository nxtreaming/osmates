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

extension CredentialPlace {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .header: self = .header(field: try coded.value("field"), prefix: try coded.optional("prefix"))
        case .basic: self = .basic
        case .query: self = .query(parameter: try coded.value("parameter"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .basic: try CaseEncoder.name(encodedCase, to: encoder)
        case .header(let field, let prefix):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(field, "field")
            try values.encodeIfPresent(prefix, "prefix")
        case .query(let parameter):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(parameter, "parameter")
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

extension CredentialExpiry {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .at: self = .at(try coded.value("date"))
        case .machineStop: self = .machineStop
        case .never: self = .never
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .machineStop, .never: try CaseEncoder.name(encodedCase, to: encoder)
        case .at(let date):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(date, "date")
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

extension GuestTrustState {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .trusted: self = .trusted
        case .awaitingApproval: self = .awaitingApproval
        case .removed: self = .removed
        case .unavailable: self = .unavailable(reason: try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .trusted, .awaitingApproval, .removed: try CaseEncoder.name(encodedCase, to: encoder)
        case .unavailable(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}
