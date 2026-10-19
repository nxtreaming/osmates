import Darwin
import Foundation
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
}
