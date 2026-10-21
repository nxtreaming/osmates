import Testing

@testable import OSMatesHypervisor

// ADR-0064: the guest's counter goes on from its saved value through one offset for every vCPU.
@Suite struct GuestCounterTests {
    // mach_absolute_time counts from the host's boot, so after a restart it is usually below the saved counter.
    @Test func continuesTheCounterAfterAHostRestart() {
        let saved: UInt64 = 9_000_000_000_000
        let now: UInt64 = 1_000

        let offset = GuestCounter.offset(continuing: saved, at: now)

        #expect(offset > now, "the offset wraps")
        #expect(now &- offset == saved, "CNTVCT_EL0 = mach_absolute_time() - offset")
        #expect((now + 500) &- offset == saved + 500)
    }

    // The restored machine is held until it runs, its counter standing at the saved value, and goes on from there.
    @Test func standsAtTheSavedCounterUntilTheMachineRuns() {
        let saved: UInt64 = 9_000_000_000_000
        var holds = MachineHolds()
        holds.holdForSnapshot()
        holds.continueCounter(from: saved, at: 1_000)

        #expect(holds.guestTicks(at: 1_000) == saved)
        #expect(holds.guestTicks(at: 5_000) == saved)
        holds.releaseSnapshot(at: 6_000)
        #expect(holds.guestTicks(at: 6_000) == saved)
        #expect(holds.guestTicks(at: 6_250) == saved + 250)
        #expect(6_250 &- holds.counterOffset == saved + 250, "a vCPU's counter at that offset reads the same")
    }

    // The time the counter stood still stays a duration, which the guest agent's deadlines leave out, though the offset
    // wraps after a host restart.
    @Test func keepsTheTimeItStoodStillApartFromTheOffset() {
        var holds = MachineHolds()
        holds.holdForSnapshot()
        holds.continueCounter(from: 9_000_000_000_000, at: 1_000)
        holds.releaseSnapshot(at: 6_000)

        #expect(holds.frozenTicks(at: 7_000) == 5_000)
        #expect(MachineGate.duration(ofTicks: holds.frozenTicks(at: 7_000)) < .seconds(1))
        #expect(MachineGate.duration(ofTicks: .max) > .seconds(1), "any count converts")
    }

    @Test func givesEveryVCPUTheSameOffset() throws {
        let log = ProcessorLog()
        let cpus = (0..<4).map { ScriptedCPU(index: $0, log: log) }
        let processors = MachineProcessors(cpus: cpus, interruptController: ScriptedInterruptController(log: log))

        _ = try processors.restore(
            SavedStates.state(cpuCount: 4), on: SavedStates.host(cpuCount: 4), counterOffset: 12_345)

        for cpu in cpus {
            #expect(cpu.restores.map(\.counterOffset) == [12_345])
        }
    }
}
