import Foundation
import Testing

/// Registers `osmatesd` for the duration of a suite, if it is not registered already, and unregisters it
/// afterwards. macOS may show a "Background Items Added" notification.
struct RegisteredDaemonTrait: SuiteTrait, TestScoping {
    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        guard let environment = IntegrationEnvironment.current else {
            try await function()
            return
        }
        let wasRegistered = environment.isDaemonRegistered
        if !wasRegistered {
            try environment.run(environment.appExecutable, "--register-daemon")
        }
        defer {
            if !wasRegistered {
                _ = try? environment.run(environment.appExecutable, "--unregister-daemon")
            }
        }
        try await function()
    }
}

extension Trait where Self == RegisteredDaemonTrait {
    static var registeredDaemon: Self { Self() }
}

extension Trait where Self == ConditionTrait {
    /// Skips the suite unless `make integration` provided a signed build and the test guest.
    static var requiresIntegrationEnvironment: Self {
        .enabled(if: IntegrationEnvironment.isAvailable, "Run with `make integration`.")
    }
}
