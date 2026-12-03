import Foundation

// A machine's watchdog, off by default (ADR-0158).
public enum Watchdog {
    public static let silence = Duration.seconds(180)
    // The worker reports the agent lost 10 seconds into a silence (ADR-0071 point 4).
    public static let afterLoss = Duration.seconds(170)
    public static let restartsPerHour = 3
    public static let hour: TimeInterval = 60 * 60
    // osmatesd's record of each machine's restarts in the hour, in ~/Library/Application Support/OSMates.
    public static let record = "watchdog-restarts.json"

    public static let temporaryRefusal =
        "A temporary machine is deleted when it stops, so its watchdog can't start it again."

    public static func leftStopped(name: String) -> Explanation {
        Explanation(
            problem: "\(name)'s guest agent didn't answer for 3 minutes a fourth time within an hour. OSMates "
                + "restarted it 3 times, then shut it down and left it stopped.",
            suggestion: "Start it once you know why its guest agent stops answering; its events say when it did.",
            actions: [.start(machine: name, withoutNetwork: false, queue: false)])
    }

    // With the start's own suggestion and actions, or Start when it has none.
    public static func notStarted(name: String, _ failure: Explanation) -> Explanation {
        let shutDown: HostText =
            "\(host: name)'s guest agent didn't answer for 3 minutes, so OSMates shut it down to restart it, and it "
            + "didn't start: "
        let start = RecoveryAction.start(machine: name, withoutNetwork: false, queue: false)
        return Explanation(
            code: failure.code, problem: shutDown + failure.problem, suggestion: failure.suggestion,
            actions: failure.actions.isEmpty ? [start] : failure.actions, kind: failure.kind)
    }
}

// The watchdog's restarts of one machine in the hour before now.
public struct WatchdogRestarts: Codable, Hashable, Sendable {
    public private(set) var dates: [Date] = []

    public init(dates: [Date] = []) {
        self.dates = dates
    }

    // None left in the hour before now.
    public func isOver(at now: Date) -> Bool {
        dates.allSatisfy { now.timeIntervalSince($0) >= Watchdog.hour }
    }

    // The restart's number in the hour, or nil for a fourth time, which stops the machine instead.
    public mutating func take(at now: Date) -> Int? {
        dates.removeAll { now.timeIntervalSince($0) >= Watchdog.hour }
        guard dates.count < Watchdog.restartsPerHour else { return nil }
        dates.append(now)
        return dates.count
    }

    // A restart refused before its stop is none.
    public mutating func forget(_ date: Date) {
        dates.removeAll { $0 == date }
    }
}
