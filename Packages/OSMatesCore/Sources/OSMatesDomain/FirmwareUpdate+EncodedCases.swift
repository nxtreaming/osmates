import Foundation

extension BitLockerStep: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case suspendedAndResumed, alreadySuspended, notNeeded, notAsked, notResumed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .suspendedAndResumed: .suspendedAndResumed
        case .alreadySuspended: .alreadySuspended
        case .notNeeded: .notNeeded
        case .notAsked: .notAsked
        case .notResumed: .notResumed
        }
    }
}

extension BitLockerStep {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .suspendedAndResumed: self = .suspendedAndResumed
        case .alreadySuspended: self = .alreadySuspended(reboots: try coded.value("reboots"))
        case .notNeeded: self = .notNeeded(try coded.value("reason"))
        case .notAsked: self = .notAsked
        case .notResumed: self = .notResumed
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .suspendedAndResumed, .notAsked, .notResumed: try CaseEncoder.name(encodedCase, to: encoder)
        case .alreadySuspended(let reboots):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reboots, "reboots")
        case .notNeeded(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}

extension FirmwareUpdateProblem: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case notWindowsOnTheEngine, temporary, running, updating, codeSize, storeLayout, notSaved, agentSilent
        case stopCode, preBootScreen, notSuspended, didNotBoot, notResumed, notFinished
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .notWindowsOnTheEngine: .notWindowsOnTheEngine
        case .temporary: .temporary
        case .running: .running
        case .updating: .updating
        case .codeSize: .codeSize
        case .storeLayout: .storeLayout
        case .notSaved: .notSaved
        case .agentSilent: .agentSilent
        case .stopCode: .stopCode
        case .preBootScreen: .preBootScreen
        case .notSuspended: .notSuspended
        case .didNotBoot: .didNotBoot
        case .notResumed: .notResumed
        case .notFinished: .notFinished
        }
    }
}
