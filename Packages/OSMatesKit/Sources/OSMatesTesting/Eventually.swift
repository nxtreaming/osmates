import Testing

// Looks once more after the deadline, never again after a look that held: a condition may consume what it saw.
public func eventually(
    _ comment: Comment? = nil, timeout: Duration = .seconds(30), every interval: Duration = .milliseconds(10),
    isolation: isolated (any Actor)? = #isolation, sourceLocation: SourceLocation = #_sourceLocation,
    _ condition: () async throws -> Bool
) async throws {
    let deadline = ContinuousClock.now + timeout
    var holds = try await condition()
    while !holds, ContinuousClock.now < deadline {
        try await Task.sleep(for: interval)
        holds = try await condition()
    }
    try #require(
        holds, comment ?? Comment(rawValue: "The condition did not hold within \(timeout)."),
        sourceLocation: sourceLocation)
}
