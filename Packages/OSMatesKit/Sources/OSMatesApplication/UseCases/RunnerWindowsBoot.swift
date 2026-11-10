import Foundation
import OSMatesDomain

// A firmware update's steps in Windows, which only osmatesd asks of the worker (ADR-0172).
extension VirtualMachineRunner {
    public func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer {
        try refuseWhilePaused()
        return try await withGuestAgent(throughUpdates: true) { try await $0.bitLocker(request) }
    }

    // While the agent of the app's build is silent, the screen says why: BitLocker's own screen before Windows runs, a
    // stop code, or update work, which keeps the wait going up to the longest a boot gets.
    public func waitForWindowsBoot(timeout: Duration) async throws -> WindowsBootWait {
        let started = SuspendingClock.now
        var deadline = started + timeout
        var updateWorkShown = false
        while true {
            if try await waitForAgent(upTo: timing.windowsBootPoll).agent != nil { return .agentAnswered }
            if let lines = await readScreen().value {
                if WindowsScreen.showsBitLocker(in: lines) { return .bitLockerScreen }
                if let code = WindowsScreen.stopCode(in: lines) { return .stopCode(code) }
                if WindowsScreen.updateWork(in: lines) != nil {
                    updateWorkShown = true
                    deadline = max(deadline, started + timing.windowsLongestBoot)
                }
            }
            if SuspendingClock.now >= deadline { return .noAgent(updateWorkShown: updateWorkShown) }
        }
    }
}
