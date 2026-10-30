import Foundation
import OSMatesDomain
import Testing

// Which machines a login starts, in which order, and which it leaves out for the Mac's memory (ADR-0123 points 8 and
// 9).
@Suite struct StartAtLoginRuleTests {
    static let gib: UInt64 = 1 << 30

    func machine(_ name: String, on: Bool = true, _ change: (inout MachineConfiguration) -> Void = { _ in })
        -> MachineConfiguration
    {
        var machine = MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 4 << 30, diskSize: 16 << 30, network: nil,
            account: GuestAccount(user: "dat"))
        machine.startsAtLogin = on ? true : nil
        change(&machine)
        return machine
    }

    @Test func takesMachinesWithTheSettingInNameOrder() {
        let machines = [
            machine("m10"), machine("m9"), machine("off", on: false), machine("temp") { $0.isEphemeral = true },
            machine("owned") {
                $0.owner = MachineOwner(processIdentifier: 7, startedAt: Date(timeIntervalSince1970: 7))
            },
            machine("alpha"),
        ]

        #expect(StartAtLogin.candidates(machines).map(\.name) == ["alpha", "m9", "m10"])
    }

    @Test func leavesTheMacItsMemoryOnceSomethingRuns() {
        let host = 24 * Self.gib
        #expect(StartAtLogin.leavesTheMacLittle(memory: 8 * Self.gib, running: 16 * Self.gib, host: host))
        #expect(!StartAtLogin.leavesTheMacLittle(memory: 4 * Self.gib, running: 16 * Self.gib, host: host))
        #expect(
            !StartAtLogin.leavesTheMacLittle(memory: 32 * Self.gib, running: 0, host: host),
            "the first machine starts whatever its size")
        #expect(StartAtLogin.leavesTheMacLittle(memory: Self.gib, running: Self.gib, host: 2 * Self.gib))
    }

    @Test func saysWhyAMachineWasLeftOutForMemory() {
        let explanation = StartAtLogin.memoryRefusal(name: "big", running: 16 * Self.gib, host: 24 * Self.gib)

        #expect(
            explanation.description
                == "Starting big at login would leave the Mac less than 4 GiB of memory: running machines take 16 GiB "
                + "of its 24 GiB. Start it once another machine is shut down or suspended, or give it less memory.")
        #expect(explanation.actions == [.start(machine: "big", withoutNetwork: false, queue: false)])
        #expect(explanation.kind == .temporary)
    }
}

// A login session is the same only when its security session, boot and console login all are (ADR-0123 point 4).
@Suite struct LoginSessionTests {
    static let booted = Date(timeIntervalSince1970: 1_790_000_000.25)
    static let loggedIn = Date(timeIntervalSince1970: 1_790_000_090.5)

    @Test func isTheSameOnlyWhenAllThreeAre() {
        let session = LoginSession(session: 100_007, booted: Self.booted, loggedIn: Self.loggedIn)

        #expect(session == LoginSession(session: 100_007, booted: Self.booted, loggedIn: Self.loggedIn))
        #expect(session != LoginSession(session: 100_008, booted: Self.booted, loggedIn: Self.loggedIn))
        #expect(
            session
                != LoginSession(session: 100_007, booted: Self.booted.addingTimeInterval(60), loggedIn: Self.loggedIn),
            "a restart that gave the same session id")
        #expect(
            session
                != LoginSession(session: 100_007, booted: Self.booted, loggedIn: Self.loggedIn.addingTimeInterval(1)),
            "a logout and a login")
        #expect(session != LoginSession(session: 100_007, booted: nil, loggedIn: Self.loggedIn), "nil is no date")
        #expect(
            LoginSession(session: 1, booted: nil, loggedIn: nil) == LoginSession(session: 1, booted: nil, loggedIn: nil)
        )
    }

    @Test func encodesAndDecodes() throws {
        for session in [
            LoginSession(session: 100_007, booted: Self.booted, loggedIn: Self.loggedIn),
            LoginSession(session: 3, booted: nil, loggedIn: nil),
        ] {
            #expect(try JSONDecoder().decode(LoginSession.self, from: try JSONEncoder().encode(session)) == session)
        }
    }
}
