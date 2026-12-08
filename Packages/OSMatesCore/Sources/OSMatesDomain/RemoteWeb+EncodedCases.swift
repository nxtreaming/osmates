import Foundation

extension TailnetState: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case off, starting, serving, failed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .off: .off
        case .starting: .starting
        case .serving: .serving
        case .failed: .failed
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .off: self = .off
        case .starting: self = .starting
        case .serving: self = .serving(try coded.value("name"))
        case .failed: self = .failed(try coded.value("problem"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .off, .starting: try CaseEncoder.name(encodedCase, to: encoder)
        case .serving(let name):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(name, "name")
        case .failed(let problem):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(problem, "problem")
        }
    }
}

extension TailnetProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case noTailscale, notConnected, httpsOff, certificate, cannotListen, commandFailed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .noTailscale: .noTailscale
        case .notConnected: .notConnected
        case .httpsOff: .httpsOff
        case .certificate: .certificate
        case .cannotListen: .cannotListen
        case .commandFailed: .commandFailed
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .noTailscale: self = .noTailscale
        case .notConnected: self = .notConnected
        case .httpsOff: self = .httpsOff(try coded.value("name"))
        case .certificate: self = .certificate(try coded.value("reason"))
        case .cannotListen: self = .cannotListen(try coded.value("reason"))
        case .commandFailed: self = .commandFailed(try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .noTailscale, .notConnected: try CaseEncoder.name(encodedCase, to: encoder)
        case .httpsOff(let name):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(name, "name")
        case .certificate(let reason), .cannotListen(let reason), .commandFailed(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}
