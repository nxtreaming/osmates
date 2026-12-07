import Darwin
import Foundation
import OSMatesExpectations
import OSMatesPlatform
import Testing

// A process identifier may name another app by the time osmatesd acts on it (ADR-0063).
@Suite(.timeLimit(.minutes(1))) struct WorkspaceWorkerLauncherTests {
    // An app other than this test's, which stands in for the worker.
    let launcher = WorkspaceWorkerLauncher(workerApplication: URL(filePath: "/System/Applications/Calculator.app"))

    @Test func noProcessIdentifierBelowOneRuns() {
        #expect(!launcher.isRunning(0))
        #expect(!launcher.isRunning(-1))
        #expect(launcher.isRunning(getpid()))
    }

    @Test func forceQuitsOnlyAWorker() async {
        #expect(await !launcher.forceTerminate(getpid()), "this process is not the worker app")
        #expect(await !launcher.forceTerminate(0))
    }

    // The kernel's exit event ends a wait for a process that runs, and a process gone already is no wait at all.
    @Test func hearsAProcessExit() async throws {
        let sleeper = Process()
        sleeper.executableURL = URL(filePath: "/bin/sleep")
        sleeper.arguments = ["30"]
        try sleeper.run()
        let worker = sleeper.processIdentifier
        let exited = Task { [launcher] in await launcher.exited(worker) }

        sleeper.terminate()
        try await value(of: exited)
        try await eventually { !sleeper.isRunning }
        try await value(of: Task { [launcher] in await launcher.exited(worker) })
        try await value(of: Task { [launcher] in await launcher.exited(0) })
        #expect(!launcher.isRunning(worker))
    }
}
