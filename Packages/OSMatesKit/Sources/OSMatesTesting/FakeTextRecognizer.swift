import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Answers each read with the next of its scripted answers, the last again once they run out.
public final class FakeTextRecognizer: TextRecognizer {
    public enum Answer: Sendable {
        case lines([ScreenText])
        case failure
        // Answers after the delay, which a read cut at its deadline does not wait for.
        case delayed(Duration, [ScreenText])
        // Answers once `releaseHeldReads()` lets it, later than any wait of the worker's.
        case held([ScreenText])
    }

    public struct RecognitionFailed: Error {}

    private struct State {
        var answers: [Answer]
        var reads = 0
        var preparations = 0
        var holdsReads = true
        var heldReads: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state: Mutex<State>

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    public init(_ lines: [ScreenText] = []) {
        state = Mutex(State(answers: [.lines(lines)]))
    }

    public init(answers: [Answer]) {
        state = Mutex(State(answers: answers.isEmpty ? [.lines([])] : answers))
    }

    // A line of text, as Vision gives it.
    public static func line(_ text: String) -> ScreenText {
        ScreenText(text: text, confidence: 1, x: 0, y: 0, width: 100, height: 20)
    }

    public var answers: [Answer] {
        get { state.withLock { $0.answers } }
        set { state.withLock { $0.answers = newValue.isEmpty ? [.lines([])] : newValue } }
    }

    public var reads: Int {
        state.withLock { $0.reads }
    }

    public var preparations: Int {
        state.withLock { $0.preparations }
    }

    public func recognizeText(in png: Data) async throws -> [ScreenText] {
        let answer = state.withLock { state in
            state.reads += 1
            return state.answers.count > 1 ? state.answers.removeFirst() : state.answers[0]
        }
        switch answer {
        case .lines(let lines):
            return lines
        case .failure:
            throw RecognitionFailed()
        case .delayed(let delay, let lines):
            try await clock.sleep(for: delay)
            return lines
        case .held(let lines):
            let token = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let holds = state.withLock { state in
                        let holds = state.holdsReads && !Task.isCancelled
                        if holds { state.heldReads[token] = continuation }
                        return holds
                    }
                    if !holds { continuation.resume() }
                }
            } onCancel: {
                state.withLock { $0.heldReads.removeValue(forKey: token) }?.resume()
            }
            try Task.checkCancellation()
            return lines
        }
    }

    // The held reads answer, and later ones answer at once.
    public func releaseHeldReads() {
        let held = state.withLock { state in
            state.holdsReads = false
            defer { state.heldReads = [:] }
            return Array(state.heldReads.values)
        }
        for read in held {
            read.resume()
        }
    }

    public func prepare() async {
        state.withLock { $0.preparations += 1 }
    }
}
