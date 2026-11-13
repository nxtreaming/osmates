import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// The person at the Mac, scripted: each question takes the next answer, or waits for the test, which `answer` gives
// and a cancel ends.
public final class FakeSecurityKeyConsent: SecurityKeyConsent, Sendable {
    private struct State {
        var answers: [SecurityKeyAnswer] = []
        var asked: [SecurityKeyQuestion] = []
        var waiting: CheckedContinuation<SecurityKeyAnswer, Never>?
    }

    private let state = Mutex(State())

    // `answers` go to the questions in order; past them, the person never answers.
    public init(_ answers: [SecurityKeyAnswer] = []) {
        state.withLock { $0.answers = answers }
    }

    public var asked: [SecurityKeyQuestion] { state.withLock { $0.asked } }

    public var isAsking: Bool { state.withLock { $0.waiting != nil } }

    public func then(_ answers: SecurityKeyAnswer...) {
        state.withLock { $0.answers += answers }
    }

    // Answers the question that waits.
    public func answer(_ answer: SecurityKeyAnswer) {
        state.withLock { state in
            let waiting = state.waiting
            state.waiting = nil
            return waiting
        }?.resume(returning: answer)
    }

    public func ask(_ question: SecurityKeyQuestion) async -> SecurityKeyAnswer {
        let scripted: SecurityKeyAnswer? = state.withLock { state in
            state.asked.append(question)
            return state.answers.isEmpty ? nil : state.answers.removeFirst()
        }
        if let scripted { return scripted }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled = state.withLock { state in
                    if Task.isCancelled { return true }
                    state.waiting = continuation
                    return false
                }
                if cancelled { continuation.resume(returning: .timedOut) }
            }
        } onCancel: {
            answer(.timedOut)
        }
    }
}
