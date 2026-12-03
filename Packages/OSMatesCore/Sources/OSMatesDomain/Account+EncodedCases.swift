import Foundation

extension AccountProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case unreachable, keychainUnavailable, revokeFailed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .unreachable: .unreachable
        case .keychainUnavailable: .keychainUnavailable
        case .revokeFailed: .revokeFailed
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .unreachable: self = .unreachable(since: try coded.value("since"))
        case .keychainUnavailable: self = .keychainUnavailable
        case .revokeFailed: self = .revokeFailed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .keychainUnavailable, .revokeFailed: try CaseEncoder.name(encodedCase, to: encoder)
        case .unreachable(let since):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(since, "since")
        }
    }
}

extension AccountDeviceCodeOutcome: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case waiting, signedIn, failed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .waiting: .waiting
        case .signedIn: .signedIn
        case .failed: .failed
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .waiting: self = .waiting
        case .signedIn: self = .signedIn(try coded.value("status"))
        case .failed: self = .failed(try coded.value("problem"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .waiting: try CaseEncoder.name(encodedCase, to: encoder)
        case .signedIn(let status):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(status, "status")
        case .failed(let problem):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(problem, "problem")
        }
    }
}

extension AccountSignInProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case denied, expired, cancelled, notOpen, callbackRefused, refused, unreachable
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .denied: .denied
        case .expired: .expired
        case .cancelled: .cancelled
        case .notOpen: .notOpen
        case .callbackRefused: .callbackRefused
        case .refused: .refused
        case .unreachable: .unreachable
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .denied: self = .denied
        case .expired: self = .expired
        case .cancelled: self = .cancelled
        case .notOpen: self = .notOpen
        case .callbackRefused: self = .callbackRefused
        case .refused: self = .refused(code: try coded.value("code"))
        case .unreachable: self = .unreachable
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .denied, .expired, .cancelled, .notOpen, .callbackRefused, .unreachable:
            try CaseEncoder.name(encodedCase, to: encoder)
        case .refused(let code):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(code, "code")
        }
    }
}

extension AccountFileProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case otherMac, expired, damaged, notOSMates
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .otherMac: .otherMac
        case .expired: .expired
        case .damaged: .damaged
        case .notOSMates: .notOSMates
        }
    }

    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .otherMac: self = .otherMac
        case .expired: self = .expired(on: try coded.value("on"))
        case .damaged: self = .damaged
        case .notOSMates: self = .notOSMates
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .otherMac, .damaged, .notOSMates: try CaseEncoder.name(encodedCase, to: encoder)
        case .expired(let on):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(on, "on")
        }
    }
}
