import Foundation

// A notification the center did not take is asked for once more after `wait`; each refusal is reported with the
// request's identifier and whether it is asked for again, so none goes unsaid (ADR-0110, B-D02). A cancelled post asks
// no more.
public enum NotificationPosting {
    public typealias Refused = @MainActor (_ identifier: String, _ error: any Error, _ retries: Bool) -> Void

    @MainActor
    @discardableResult
    public static func post(
        _ identifier: String, retryingAfter wait: Duration, _ add: @MainActor () async throws -> Void,
        refused: Refused
    ) async -> Bool {
        for attempt in 1...2 {
            guard !Task.isCancelled else { return false }
            do {
                try await add()
                return true
            } catch {
                let retries = attempt == 1 && !Task.isCancelled
                refused(identifier, error, retries)
                guard retries else { return false }
                do {
                    try await Task.sleep(for: wait)
                } catch {
                    return false
                }
            }
        }
        return false
    }
}

// The posts under way, by identifier: a withdrawal cancels its post, which then adds nothing, also while it waits for
// `ready` or for its second try. A question's notification goes this way, as one answered or ended meanwhile must not
// show (ADR-0077 point 7).
@MainActor
public final class NotificationPosts {
    private var posting: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    private let retry: Duration
    private let ready: @MainActor () async -> Void

    // `ready` is what comes first, such as the person's answer to the request for permission.
    public init(retryingAfter retry: Duration, after ready: @escaping @MainActor () async -> Void = {}) {
        self.retry = retry
        self.ready = ready
    }

    // One posted again under its identifier takes the earlier one's place.
    @discardableResult
    public func post(
        _ identifier: String, _ add: @escaping @MainActor () async throws -> Void,
        refused: @escaping NotificationPosting.Refused
    ) -> Task<Void, Never> {
        posting.removeValue(forKey: identifier)?.task.cancel()
        let token = UUID()
        let task = Task { [ready, retry] in
            await ready()
            await NotificationPosting.post(identifier, retryingAfter: retry, add, refused: refused)
            if posting[identifier]?.token == token {
                posting[identifier] = nil
            }
        }
        posting[identifier] = (token, task)
        return task
    }

    public func withdraw(_ identifier: String) {
        posting.removeValue(forKey: identifier)?.task.cancel()
    }
}
