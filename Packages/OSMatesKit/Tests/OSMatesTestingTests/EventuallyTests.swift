import OSMatesExpectations
import OSMatesTesting
import Testing

@Suite(.timeLimit(.minutes(1))) struct EventuallyTests {
    @Test func returnsOnceTheConditionHolds() async throws {
        let checks = Locked(0)
        try await eventually(every: .milliseconds(1)) {
            checks.withLock {
                $0 += 1
                return $0
            } >= 3
        }

        #expect(checks.value == 3, "no look after the one that held")
    }

    @Test func failsAtTheCallersLineAndStopsThere() async throws {
        let line = #_sourceLocation.line + 3
        let wentOn = Locked(false)
        try await withKnownIssue {
            try await eventually("never", timeout: .milliseconds(20), every: .milliseconds(5)) { false }
            wentOn.withLock { $0 = true }
        } matching: { issue in
            issue.error is ExpectationFailedError
                || (issue.comments.contains("never") && issue.sourceLocation?.line == line)
        }

        #expect(!wentOn.value)
    }

    @Test func passesOnTheConditionsError() async throws {
        struct Refused: Error {}
        await #expect(throws: Refused.self) {
            try await eventually { throw Refused() }
        }
    }
}
