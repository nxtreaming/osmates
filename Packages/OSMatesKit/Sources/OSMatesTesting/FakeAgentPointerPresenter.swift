import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// What happened, in the order it happened, as several fakes write it: the order of a takeover's steps (ADR-0085).
public final class EventOrder: Sendable {
    private let entries = Mutex<[String]>([])

    public init() {}

    public func append(_ entry: String) {
        entries.withLock { $0.append(entry) }
    }

    public var all: [String] {
        entries.withLock { $0 }
    }
}

// The machine's window as the runner sees it: what it was asked to show, and an approach held until the test lets it
// go, or never answered; a cancelled approach returns at once.
public final class FakeAgentPointerPresenter: AgentPointerPresenter {
    private struct State {
        var approached: [AgentPointerCue] = []
        var holds = false
        var answers = true
        var delay: Duration = .zero
        var waiting: [UUID: CheckedContinuation<Void, Never>] = [:]
    }

    private let state = Mutex(State())
    public let order: EventOrder?

    public init(order: EventOrder? = nil) {
        self.order = order
    }

    public var approached: [AgentPointerCue] {
        state.withLock { $0.approached }
    }

    // The clock its delays pass on, which tests move.
    public var clock: any Clock<Duration> {
        get { delayClock.withLock { $0 } }
        set { delayClock.withLock { $0 = newValue } }
    }

    private let delayClock = Mutex<any Clock<Duration>>(ContinuousClock())

    // Each approach takes `delay`, as a glide does.
    public func take(_ delay: Duration) {
        state.withLock { $0.delay = delay }
    }

    public func holdApproaches() {
        state.withLock { $0.holds = true }
    }

    public func releaseApproaches() {
        let waiting = state.withLock { state in
            state.holds = false
            defer { state.waiting = [:] }
            return Array(state.waiting.values)
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    // A window that never answers, as one whose main thread is stuck.
    public func neverAnswer() {
        state.withLock { $0.answers = false }
    }

    public func approach(_ cue: AgentPointerCue) async {
        let (delay, holds, answers) = state.withLock { state in
            state.approached.append(cue)
            return (state.delay, state.holds, state.answers)
        }
        order?.append("approach \(cue.point.x),\(cue.point.y)")
        if delay > .zero, cue.animated {
            try? await clock.sleep(for: delay)
        }
        guard holds || !answers else {
            order?.append("arrived \(cue.point.x),\(cue.point.y)")
            return
        }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let resumes = state.withLock { state -> Bool in
                    guard state.holds || !state.answers, !Task.isCancelled else { return true }
                    state.waiting[id] = continuation
                    return false
                }
                if resumes { continuation.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume()
        }
        order?.append("arrived \(cue.point.x),\(cue.point.y)")
    }

    public func performed(_ cue: AgentPointerCue) async {}
}
