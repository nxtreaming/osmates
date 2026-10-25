import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesPlatform

@Suite(.timeLimit(.minutes(1))) struct SystemProcessMonitorTests {
    let monitor = SystemProcessMonitor()

    func child() throws -> Process {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/sleep")
        process.arguments = ["30"]
        try process.run()
        return process
    }

    @Test func theParentOfAChildIsThisProcess() throws {
        let process = try child()
        defer { process.terminate() }
        let owner = try #require(monitor.owner(process.processIdentifier))
        #expect(monitor.parent(of: owner) == monitor.owner(getpid()))
    }

    @Test func theStartTimeIsStable() throws {
        let first = try #require(monitor.owner(getpid()))
        #expect(monitor.owner(getpid()) == first)
        #expect(first.startedAt <= .now)
    }

    @Test func anExitedProcessHasNone() throws {
        let process = try child()
        let owner = try #require(monitor.owner(process.processIdentifier))
        process.terminate()
        process.waitUntilExit()
        #expect(monitor.owner(process.processIdentifier) == nil)
        #expect(monitor.parent(of: owner) == nil)
    }

    @Test func aProcessWithAnotherStartTimeHasNoParent() throws {
        let process = try child()
        defer { process.terminate() }
        let owner = try #require(monitor.owner(process.processIdentifier))
        let reused = MachineOwner(
            processIdentifier: owner.processIdentifier, startedAt: owner.startedAt.addingTimeInterval(-60))
        #expect(monitor.parent(of: reused) == nil)
    }
}
