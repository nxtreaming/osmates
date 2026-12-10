import Foundation
import LightweightCodeRequirements
import OSMatesSeamlessWire
import Synchronization
import XPC

// The one request a launcher makes of osmatesd, whose launcher service may start the machine before it answers
// (ADR-0249 point 13). Only osmatesd of OSMates' team answers, so that no other program gets the person's keys. It goes
// through XPC's coder, as osmatesd checks each sender's code and takes no dictionary.
nonisolated enum LauncherService {
    enum Outcome: Sendable {
        case endpoint(XPCEndpoint)
        case rewritten
        case refused(String)
        // No osmatesd answered: none is installed, or it did not start.
        case unreachable(String)
    }

    // A machine that was off starts and signs in first.
    static let wait = Duration.seconds(300)

    static func connect(_ request: LauncherRequest, team: String?) async -> Outcome {
        let message: LauncherMessage
        let session: XPCSession
        do {
            message = try LauncherMessage(request)
            session = try XPCSession(
                machService: WireKeys.launcherService,
                requirement: requirement(signingIdentifier: WireKeys.daemonIdentifier, team: team))
        } catch {
            return .unreachable(String(describing: error))
        }
        defer { session.cancel(reason: "The launcher has its answer.") }
        let answer = Answer()
        return await withCheckedContinuation { continuation in
            answer.wait(continuation)
            let limit = Task {
                try await Task.sleep(for: wait)
                answer.give(.unreachable("osmatesd did not answer within \(wait)"))
            }
            do {
                try session.send(message) { (result: Result<LauncherReply, any Error>) in
                    limit.cancel()
                    switch result {
                    case .success(let reply):
                        answer.give(outcome(of: reply))
                    case .failure(let error):
                        answer.give(.unreachable(String(describing: error)))
                    }
                }
            } catch {
                limit.cancel()
                answer.give(.unreachable(String(describing: error)))
            }
        }
    }

    // OSMates' team and the program's identifier; an unsigned build has no team to hold it to.
    static func requirement(signingIdentifier: String, team: String?) throws -> XPCPeerRequirement {
        guard let team else {
            return .codeRequirement(try ProcessCodeRequirement.allOf { SigningIdentifier(signingIdentifier) })
        }
        return .codeRequirement(
            try ProcessCodeRequirement.allOf {
                TeamIdentifier(team)
                SigningIdentifier(signingIdentifier)
            })
    }

    private static func outcome(of reply: LauncherReply) -> Outcome {
        do {
            let (answer, endpoint) = try reply.answer()
            switch answer {
            case .endpoint:
                guard let endpoint else { return .refused("osmatesd sent no endpoint") }
                return .endpoint(endpoint)
            case .rewritten:
                return .rewritten
            case .refused(let reason):
                return .refused(reason)
            }
        } catch {
            return .refused("osmatesd's answer is out of bounds: \(error)")
        }
    }
}

// Resumes its caller once, with the answer or the deadline, whichever comes first.
nonisolated private final class Answer: Sendable {
    private let state = Mutex<(CheckedContinuation<LauncherService.Outcome, Never>?, LauncherService.Outcome?)>(
        (nil, nil))

    func wait(_ continuation: CheckedContinuation<LauncherService.Outcome, Never>) {
        let given = state.withLock { state -> LauncherService.Outcome? in
            guard let outcome = state.1 else {
                state.0 = continuation
                return nil
            }
            return outcome
        }
        if let given {
            continuation.resume(returning: given)
        }
    }

    func give(_ outcome: LauncherService.Outcome) {
        let continuation = state.withLock { state -> CheckedContinuation<LauncherService.Outcome, Never>? in
            guard state.1 == nil else { return nil }
            state.1 = outcome
            defer { state.0 = nil }
            return state.0
        }
        continuation?.resume(returning: outcome)
    }
}
