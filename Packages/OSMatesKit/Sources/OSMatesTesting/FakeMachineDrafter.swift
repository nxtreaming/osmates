import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// A model session in memory for the setup assistant (ADR-0201): it calls the tools a test scripts, as the model would,
// then answers with the draft or the failure set, or waits until the test releases it or the draft is cancelled.
public final class FakeMachineDrafter: MachineDrafter, Sendable {
    public enum ToolCall: Sendable, Hashable {
        case images(GuestOperatingSystem?)
        case limits(image: String, engine: VirtualMachineEngineKind?)
        case edition
    }

    public enum Answer: Sendable {
        case draft(MachineDraft)
        case failure(SetupAssistantFailure)
    }

    public struct Draft: Sendable {
        public var words: String
        public var facts: MachineDraftFacts
        // What each scripted tool call answered.
        public var toolAnswers: [String]
    }

    private struct State {
        var availability: SetupAssistantAvailability
        var answer: Answer
        var toolCalls: [ToolCall]
        var holds = false
        var waiting: CheckedContinuation<Void, Never>?
        var released = false
        var drafts: [Draft] = []
    }

    private let state: Mutex<State>

    public init(
        availability: SetupAssistantAvailability = .available, answer: Answer = .failure(.failed("No answer set.")),
        toolCalls: [ToolCall] = []
    ) {
        state = Mutex(State(availability: availability, answer: answer, toolCalls: toolCalls))
    }

    public var availability: SetupAssistantAvailability { state.withLock { $0.availability } }
    public var drafts: [Draft] { state.withLock { $0.drafts } }

    public func set(availability: SetupAssistantAvailability) {
        state.withLock { $0.availability = availability }
    }

    public func answer(_ answer: Answer) {
        state.withLock { $0.answer = answer }
    }

    // The next drafts wait for `release()`, or for their task's cancel.
    public func hold() {
        state.withLock {
            $0.holds = true
            $0.released = false
        }
    }

    public func release() {
        let waiting = state.withLock { state in
            state.released = true
            defer { state.waiting = nil }
            return state.waiting
        }
        waiting?.resume()
    }

    public func draft(from words: String, facts: MachineDraftFacts) async throws(SetupAssistantFailure)
        -> MachineDraft
    {
        let calls = state.withLock { $0.toolCalls }
        let answers = calls.map { call in
            switch call {
            case .images(let system): facts.images(for: system)
            case .limits(let image, let engine): facts.limits(image: image, engine: engine)
            case .edition: facts.edition()
            }
        }
        state.withLock { $0.drafts.append(Draft(words: words, facts: facts, toolAnswers: answers)) }
        if state.withLock({ $0.holds && !$0.released }) {
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    let resumeNow = state.withLock { state in
                        guard !state.released, !Task.isCancelled else { return true }
                        state.waiting = continuation
                        return false
                    }
                    if resumeNow { continuation.resume() }
                }
            } onCancel: {
                release()
            }
        }
        if Task.isCancelled { throw .failed("Cancelled.") }
        switch state.withLock({ $0.answer }) {
        case .draft(let draft): return draft
        case .failure(let failure): throw failure
        }
    }
}
