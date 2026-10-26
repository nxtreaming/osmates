import Foundation
import Synchronization
import Testing

// With OSMATES_KEEP_FAILED_MACHINES=1, the library machines a test removes go when it ends, and stay when it failed, so
// that a guest's crash dump can be read; a forced stop leaves the next test's guest alone (CONTRIBUTING).
struct KeepsFailedMachinesTrait: SuiteTrait, TestTrait, TestScoping {
    final class Machines: Sendable {
        private let state = Mutex((failed: false, names: [String]()))

        func fail() {
            state.withLock { $0.failed = true }
        }

        func removeAtEnd(_ name: String) {
            state.withLock { $0.names.append(name) }
        }

        func end(in environment: IntegrationEnvironment) {
            let (failed, names) = state.withLock { ($0.failed, $0.names) }
            for name in names {
                if failed {
                    environment.stop(named: name)
                    print("Kept \(name) stopped, as its test failed; delete it with `osmates vm delete \(name)`.")
                } else {
                    environment.delete(name)
                }
            }
        }
    }

    @TaskLocal static var current: Machines?

    static let isEnabled = IntegrationEnvironment.setting("OSMATES_KEEP_FAILED_MACHINES") == "1"

    var isRecursive: Bool { true }

    func provideScope(
        for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void
    ) async throws {
        guard Self.isEnabled, testCase != nil, let environment = IntegrationEnvironment.current else {
            return try await function()
        }
        let machines = Machines()
        let noting = IssueHandlingTrait.compactMapIssues { issue in
            if issue.isFailure {
                machines.fail()
            }
            return issue
        }
        let outcome: Result<Void, any Error>
        do {
            try await Self.$current.withValue(machines) {
                try await noting.provideScope(for: test, testCase: testCase, performing: function)
            }
            outcome = .success(())
        } catch {
            machines.fail()
            outcome = .failure(error)
        }
        machines.end(in: environment)
        try outcome.get()
    }
}

extension Trait where Self == KeepsFailedMachinesTrait {
    static var keepsFailedMachines: Self { Self() }
}
