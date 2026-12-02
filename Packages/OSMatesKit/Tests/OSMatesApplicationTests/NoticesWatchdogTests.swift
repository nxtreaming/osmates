import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// No hang notice for a machine with the watchdog while it can act; one it left stopped is told until it starts
// (ADR-0158).
extension NoticesTests {
    @Test func aMachineWithAWatchdogGetsNoHangNotice() async throws {
        let id = VirtualMachineID()
        var machine = listed(id, "server")
        machine.watchdog = true
        source.set([machine])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "server")
        try await Task.sleep(for: Self.short.hangWait * 3)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    // The hang it held back is due by the refusal, as the watchdog acts a minute after it.
    @Test func aMachineWhoseWatchdogCannotActGetsTheHangNotice() async throws {
        let id = VirtualMachineID()
        var machine = listed(id, "server")
        machine.watchdog = true
        source.set([machine])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .guestUnresponsive, id, "server")
        try await Task.sleep(for: Self.short.hangWait * 3)
        try await settle(notices)
        #expect(seen.isEmpty)
        note(notices, .watchdogRefused(Explanation(problem: "OSMates is updating.")), id, "server")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.contains { $0.id == .hang(id) } }

        #expect(seen.map(\.id) == [.hang(id)])
        #expect(seen.first?.subject == .notResponding(machine: id, name: "server", hasDisplay: true, worker: 77))
    }

    @Test func aRefusalWithoutAStillScreenWaitsForOne() async throws {
        let id = VirtualMachineID()
        var machine = listed(id, "server")
        machine.watchdog = true
        source.set([machine])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .watchdogRefused(Explanation(problem: "OSMates is updating.")), id, "server")
        try await Task.sleep(for: Self.short.hangWait * 3)
        try await settle(notices)
        #expect(seen.isEmpty, "a guest whose screen moves is not reported hung")

        let noted = ContinuousClock.now
        note(notices, .guestUnresponsive, id, "server")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { seen.contains { $0.id == .hang(id) } }
        #expect(ContinuousClock.now - noted >= Self.short.hangWait)
    }

    @Test func theAgentsAnswerEndsTheRefusal() async throws {
        let id = VirtualMachineID()
        var machine = listed(id, "server")
        machine.watchdog = true
        source.set([machine])
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .watchdogRefused(Explanation(problem: "OSMates is updating.")), id, "server")
        note(notices, .agentConnected(agent: "1.0"), id, "server")
        note(notices, .guestUnresponsive, id, "server")
        try await Task.sleep(for: Self.short.hangWait * 3)
        try await settle(notices)

        #expect(seen.isEmpty)
    }

    @Test func noticesAMachineItsWatchdogLeftStoppedUntilItStarts() async throws {
        let (dev, ci) = (VirtualMachineID(), VirtualMachineID())
        let fourth = Watchdog.leftStopped(name: "dev")
        let (notices, running) = makeNotices()
        defer { running.cancel() }

        note(notices, .state(.stopped, detail: nil), dev, "dev")
        note(notices, .watchdogLeftStopped(fourth), dev, "dev")
        note(notices, .watchdogLeftStopped(Explanation(problem: "ci didn't start.")), ci, "ci")
        try await settle(notices)
        #expect(seen.map(\.id) == [.watchdog(dev), .watchdog(ci)])
        let notice = try #require(seen.first)
        #expect(notice.subject == .stoppedByWatchdog(machine: dev, name: "dev", explanation: fourth))
        #expect(notice.title == "dev stopped responding")
        #expect(notice.body == fourth.description)
        #expect(notice.category == "notice.start" && notice.thread == "machine-\(dev)")
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { presenter.openings.count == 1 }

        note(notices, .state(.starting, detail: nil), dev, "dev")
        note(notices, .deleted, ci, "ci")
        try await settle(notices)
        #expect(try await current(notices).allSatisfy(\.isWithdrawn))

        // Announced while the machine runs again, as after a restart someone else started.
        let before = seen.count
        note(notices, .state(.running, detail: nil), dev, "dev")
        note(notices, .watchdogLeftStopped(fourth), dev, "dev")
        try await settle(notices)
        #expect(seen.count == before, "nothing published")
    }
}
