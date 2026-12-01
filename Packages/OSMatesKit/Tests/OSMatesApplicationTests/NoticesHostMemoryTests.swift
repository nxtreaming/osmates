import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// The Mac critically short of memory names the library machines that hold it, once the spell outlasts its wait, and
// the notice goes once the Mac is back to normal or nothing holds memory (ADR-0170).
extension NoticesTests {
    static let pressure = Notices.Timing(
        hangWait: .milliseconds(100), roomCheck: .milliseconds(20), pressureWait: .milliseconds(80))

    func holding(
        _ id: VirtualMachineID, _ name: String, _ memory: UInt64, state: VirtualMachineState = .running,
        creator: String? = nil, installing: Bool = false
    ) -> NoticeMachine {
        NoticeMachine(
            id: id, name: name, state: state, isInstalling: installing, creator: creator, worker: 7,
            memorySize: installing ? nil : memory)
    }

    func hostMemory(_ notices: Notices) async throws -> Notice? {
        try await current(notices).first { $0.id == .hostMemory }
    }

    @Test func namesTheMachinesThatHoldTheMemoryLargestFirst() async throws {
        let (win, deb) = (VirtualMachineID(), VirtualMachineID())
        let (agents, installing) = (VirtualMachineID(), VirtualMachineID())
        source.set([
            holding(deb, "deb", 4 << 30), holding(win, "win", 8 << 30),
            holding(agents, "sandbox", 2 << 30, state: .paused, creator: "claude"),
            holding(installing, "win12", 8 << 30, installing: true),
        ])
        let (notices, running) = makeNotices(Self.pressure)
        defer { running.cancel() }

        await notices.hostChanged(HostCondition(memory: .critical))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { try await hostMemory(notices) != nil }

        let notice = try #require(try await hostMemory(notices))
        #expect(
            notice.subject
                == .macLowOnMemory(machines: [
                    MemoryHolder(name: "win", memory: 8 << 30), MemoryHolder(name: "deb", memory: 4 << 30),
                    MemoryHolder(name: "sandbox", memory: 2 << 30),
                ]))
        #expect(!notice.isWithdrawn && notice.thread == "memory")
    }

    @Test func aSpikeShorterThanTheWaitTellsNothing() async throws {
        source.set([holding(VirtualMachineID(), "dev", 4 << 30)])
        let (notices, running) = makeNotices(Self.pressure)
        defer { running.cancel() }

        await notices.hostChanged(HostCondition(memory: .critical))
        await notices.hostChanged(HostCondition(memory: .warning))
        try await Task.sleep(for: .milliseconds(300))
        await notices.hostChanged(HostCondition(memory: .normal, thermal: .critical))
        try await settle(notices)

        #expect(try await hostMemory(notices) == nil)
    }

    @Test func standsThroughWarningAndGoesAtNormal() async throws {
        source.set([holding(VirtualMachineID(), "dev", 4 << 30)])
        let (notices, running) = makeNotices(Self.pressure)
        defer { running.cancel() }

        await notices.hostChanged(HostCondition(memory: .critical))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { try await hostMemory(notices) != nil }
        await notices.hostChanged(HostCondition(memory: .warning))
        await notices.hostChanged(HostCondition(memory: .critical))
        try await Task.sleep(for: .milliseconds(300))
        #expect(seen.filter { $0.id == .hostMemory }.count == 1, "critical again tells nothing new")
        #expect(try await hostMemory(notices)?.isWithdrawn == false, "warning keeps it")

        await notices.hostChanged(HostCondition(memory: .normal))
        #expect(try await hostMemory(notices)?.isWithdrawn == true)
    }

    @Test func goesWhenNoMachineHoldsMemoryAndTheHalfHourHoldsTheNext() async throws {
        let (dev, other) = (VirtualMachineID(), VirtualMachineID())
        source.set([holding(dev, "dev", 4 << 30)])
        let (notices, running) = makeNotices(Self.pressure)
        defer { running.cancel() }
        await notices.hostChanged(HostCondition(memory: .critical))
        try await eventually(timeout: .seconds(10), every: .milliseconds(5)) { try await hostMemory(notices) != nil }

        source.set([NoticeMachine]())
        note(notices, .state(.stopped, detail: nil), dev, "dev")
        try await settle(notices)
        #expect(try await hostMemory(notices)?.isWithdrawn == true)

        // Still critical: a machine that starts now is told at once, within the half hour's rule.
        source.set([holding(other, "other", 2 << 30)])
        note(notices, .state(.running, detail: nil), other, "other")
        try await settle(notices)
        #expect(try await hostMemory(notices)?.isWithdrawn == true, "the half hour holds it back")
    }

    @Test func aMachineThatStartsWhileTheMacIsShortIsTold() async throws {
        let dev = VirtualMachineID()
        let (notices, running) = makeNotices(Self.pressure)
        defer { running.cancel() }
        await notices.hostChanged(HostCondition(memory: .critical))
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await hostMemory(notices) == nil, "nothing holds memory")

        source.set([holding(dev, "dev", 4 << 30)])
        note(notices, .state(.running, detail: nil), dev, "dev")
        try await settle(notices)
        #expect(
            try await hostMemory(notices)?.subject
                == .macLowOnMemory(machines: [MemoryHolder(name: "dev", memory: 4 << 30)]))
    }

    @Test func leavesOutInstallationsAndMachinesFromSpecFiles() async throws {
        source.set([holding(VirtualMachineID(), "win11", 8 << 30, installing: true)])
        let (notices, running) = makeNotices(Self.pressure)
        defer { running.cancel() }

        await notices.hostChanged(HostCondition(memory: .critical))
        try await Task.sleep(for: .milliseconds(300))
        try await settle(notices)
        #expect(try await hostMemory(notices) == nil)
    }
}
