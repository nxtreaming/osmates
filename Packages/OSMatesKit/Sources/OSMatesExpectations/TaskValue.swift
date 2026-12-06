import OSMatesApplication
import Testing

// A time limit cancels the test, not a task it made: at `limit` or the test's cancel, the task is cancelled and left.
public func value<Success: Sendable, Failure: Error>(
    of task: Task<Success, Failure>, within limit: Duration = .seconds(30), _ comment: Comment? = nil,
    sourceLocation: SourceLocation = #_sourceLocation
) async throws -> Success {
    let value: Success?
    do {
        value = try await withDeadline(limit) { try await task.value }
    } catch is DeadlineExceeded {
        task.cancel()
        value = nil
    } catch {
        task.cancel()
        throw error
    }
    return try #require(
        value, comment ?? Comment(rawValue: "The task did not finish within \(limit)."), sourceLocation: sourceLocation)
}
