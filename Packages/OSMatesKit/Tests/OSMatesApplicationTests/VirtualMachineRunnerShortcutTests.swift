import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The window follows the machine's keyboard shortcuts from the runner's reports (ADR-0054).
extension VirtualMachineRunnerTests {
    @Test func shortcutsChangeReachesTheReports() async throws {
        var spec = spec
        spec.guestSystem = .windows
        let (runner, machine, run, _) = try await runningMachine(spec)
        var reports = await runner.reports().makeAsyncIterator()
        #expect(await reports.next()?.shortcuts == .mac, "unset is Mac Style")

        try await runner.apply(.shortcuts(.pc))

        #expect(await reports.next()?.shortcuts == .pc)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test func aMacOSGuestReportsNoShortcuts() async throws {
        var spec = spec
        spec.guestSystem = .macOS
        let (runner, machine, run, _) = try await runningMachine(spec)
        #expect(await runner.reports().first { _ in true }?.shortcuts == nil)
        machine.finish(with: .stopped)
        await run.value
    }
}
