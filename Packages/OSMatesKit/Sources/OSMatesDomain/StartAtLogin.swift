import Foundation

// A login session as the login job tells one from another: the security session's identifier, utmpx's latest boot
// record and the person's latest console login record. A record not found is nil; two sessions are the same only when
// all three are, since a session identifier can come back after a restart (ADR-0123 point 4).
public struct LoginSession: Codable, Hashable, Sendable {
    public var session: UInt32
    public var booted: Date?
    public var loggedIn: Date?

    public init(session: UInt32, booted: Date?, loggedIn: Date?) {
        self.session = session
        self.booted = booted
        self.loggedIn = loggedIn
    }
}

// Which machines osmatesd starts when the person logs in, and which it leaves out for the Mac's memory (ADR-0123).
public enum StartAtLogin {
    // The login job's record of the session it last ran in, in ~/Library/Application Support/OSMates.
    public static let record = "login-session.json"
    // A machine not running after its start is started once more this long after the round's last start.
    public static let retryAfter = Duration.seconds(30)
    // As the update's bring back waits for each start (ADR-0093 point 10).
    public static let startWait = Duration.seconds(180)

    public static let temporaryRefusal = "A temporary machine is deleted when it stops, so it can't start at login."
    public static let ownedRefusal =
        "This machine stops when the program that made it exits, so it can't start at login."

    // The library's machines with the setting, in name order as the bring back takes them; a temporary machine and one
    // with an owner process never start at login.
    public static func candidates(_ machines: [MachineConfiguration]) -> [MachineConfiguration] {
        machines.filter { $0.startsAtLogin == true && !$0.isEphemeral && $0.owner == nil }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    // By configured sizes, the creator's heuristic (HostCapacity.memoryKeptForTheMac). With nothing running the first
    // machine starts whatever its size, since the creator only warns.
    public static func leavesTheMacLittle(memory: UInt64, running: UInt64, host: UInt64) -> Bool {
        guard running > 0 else { return false }
        return running + memory > host - min(host, HostCapacity.memoryKeptForTheMac)
    }

    public static func memoryRefusal(name: String, running: UInt64, host: UInt64) -> Explanation {
        Explanation(
            problem: "Starting \(name) at login would leave the Mac less than "
                + "\(DiskGrowth.spoken(HostCapacity.memoryKeptForTheMac)) of memory: running machines take "
                + "\(DiskGrowth.spoken(running)) of its \(DiskGrowth.spoken(host)).",
            suggestion: "Start it once another machine is shut down or suspended, or give it less memory.",
            actions: [.start(machine: name, withoutNetwork: false, queue: false)], kind: .temporary)
    }
}
