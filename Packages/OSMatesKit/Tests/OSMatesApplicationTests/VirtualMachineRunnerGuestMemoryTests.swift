import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0177: a macOS guest whose agent says it can use less than half of the machine's memory is an event once a
// connection, and the window's report while it runs. Nothing else follows from the guest's number.
extension VirtualMachineRunnerTests {
    // What Apple's bug leaves of 8 GiB.
    static let bugMemory: UInt64 = 1_879_048_192

    func macOSMachine(usable: UInt64?, system: GuestOperatingSystem = .macOS) async throws
        -> (VirtualMachineRunner, FakeMachine, Task<Void, Never>, FakeWorkerCoordinator)
    {
        var spec = spec
        spec.memorySize = 8 << 30
        spec.display = DisplaySpec(width: 800, height: 600)
        if system == .macOS {
            spec.boot = .macOS(MacOSBoot(hardwareModel: URL(filePath: "/hw"), auxiliaryStorage: URL(filePath: "/aux")))
        }
        spec.guestSystem = system
        return try await runningMachine(
            spec,
            before: {
                $0.identity = FakeGuestAgent.identity(system: system)
                $0.session = GuestSessionState(isGraphical: true, user: "me", usableMemory: usable)
            })
    }

    static func shortfalls(_ coordinator: FakeWorkerCoordinator) -> [MacOSMemoryShortfall] {
        coordinator.events.compactMap { if case .macOSMemoryShort(let memory) = $0 { memory } else { nil } }
    }

    @Test func aMacOSGuestShortOfMemorySaysItOnceAConnection() async throws {
        let (runner, machine, run, coordinator) = try await macOSMachine(usable: Self.bugMemory)
        let short = try #require(MacOSMemoryShortfall(usable: Self.bugMemory, configured: 8 << 30))

        try await eventually { Self.shortfalls(coordinator) == [short] }
        try await eventually { machine.guest.answered.filter { $0 == "session/state" }.count >= 4 }
        #expect(Self.shortfalls(coordinator) == [short], "heartbeats of the same connection add nothing")
        var reports = await runner.reports().makeAsyncIterator()
        #expect(await reports.next()?.memoryShortfall == short)
        machine.finish(with: .stopped)
        await run.value
    }

    @Test(arguments: [UInt64(4 << 30), 7_516_192_768, nil])
    func aMacOSGuestWithHalfOrMoreSaysNothing(usable: UInt64?) async throws {
        let (runner, machine, run, coordinator) = try await macOSMachine(usable: usable)

        try await eventually { machine.guest.answered.filter { $0 == "session/state" }.count >= 3 }
        #expect(Self.shortfalls(coordinator).isEmpty)
        var reports = await runner.reports().makeAsyncIterator()
        #expect(await reports.next()?.memoryShortfall == nil)
        machine.finish(with: .stopped)
        await run.value
    }

    // Only a macOS guest's agent reports it; another's number is not taken.
    @Test func aLinuxGuestIsNotHeard() async throws {
        let (runner, machine, run, coordinator) = try await macOSMachine(usable: Self.bugMemory, system: .linux)

        try await eventually { machine.guest.answered.filter { $0 == "session/state" }.count >= 3 }
        #expect(Self.shortfalls(coordinator).isEmpty)
        var reports = await runner.reports().makeAsyncIterator()
        #expect(await reports.next()?.memoryShortfall == nil)
        machine.finish(with: .stopped)
        await run.value
    }
}
