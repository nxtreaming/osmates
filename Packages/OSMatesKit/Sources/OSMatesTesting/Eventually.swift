import Testing

// Requires the condition once more after the wait, so a failure lands on the caller's line and ends the test.
public func eventually(
    _ comment: Comment? = nil, timeout: Duration = .seconds(30), every interval: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation, sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    while try await !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: interval)
    }
    try #require(
        try await condition(), comment ?? Comment(rawValue: "The condition did not hold within \(timeout)."),
        sourceLocation: sourceLocation)
}
