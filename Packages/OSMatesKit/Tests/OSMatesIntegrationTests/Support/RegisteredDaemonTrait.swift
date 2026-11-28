import Foundation
import Testing

// Registers `osmatesd` for the suite, if it is not registered already, and unregisters it afterwards, once no other
// run holds the integration lock. macOS may show a "Background Items Added" notification. A library machine set to
// start at login refuses the run, since a registration runs the login job (ADR-0123).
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
        try await IntegrationLock.acquire()
        try environment.refuseMachinesStartingAtLogin()
        let wasRegistered = environment.isDaemonRegistered
        if !wasRegistered {
            try environment.registerDaemon()
        }
        let edition = environment.editionBeforeRun
        defer { environment.putBackEdition(edition) }
        try environment.ensureDaemonRunsFromApp()
        defer {
            if !wasRegistered {
                _ = try? environment.unregisterDaemon()
            }
        }
        try await function()
    }
}

extension Trait where Self == RegisteredDaemonTrait {
    static var registeredDaemon: Self { Self() }
}

extension Trait where Self == ConditionTrait {
    // Skips the suite unless `make integration` provided a signed build and the test guest.
    static var requiresIntegrationEnvironment: Self {
        .enabled(if: IntegrationEnvironment.isAvailable, "Run with `make integration`.")
    }
}
