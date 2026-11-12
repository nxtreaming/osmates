import Foundation

extension CloudState: EncodedCases {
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

extension CloudProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case tailnet, funnelOff, portInUse, funnel, cannotListen
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .tailnet: .tailnet
        case .funnelOff: .funnelOff
        case .portInUse: .portInUse
        case .funnel: .funnel
        case .cannotListen: .cannotListen
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .tailnet: self = .tailnet(try coded.value("problem"))
        case .funnelOff: self = .funnelOff
        case .portInUse: self = .portInUse(try coded.value("reason"))
        case .funnel: self = .funnel(try coded.value("reason"))
        case .cannotListen: self = .cannotListen(try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .funnelOff: try CaseEncoder.name(encodedCase, to: encoder)
        case .tailnet(let problem):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(problem, "problem")
        case .portInUse(let reason), .funnel(let reason), .cannotListen(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}
