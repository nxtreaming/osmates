import Foundation

// Virtualization.framework's limit counts every app's macOS machines and documents no number; macOS' license allows
// two, and OSMates counts its own (ADR-0104).
public enum MacOSSlots {
    public static let count = 2

    public static func holdsOne(isMacOS: Bool, state: VirtualMachineState, endingWorkerRuns: Bool) -> Bool {
        isMacOS && MachinePlaces.holdsOne(state: state, endingWorkerRuns: endingWorkerRuns)
    }
}

// What holds one of the places the edition counts, whatever its system (ADR-0164): a machine from its worker's launch
// until it reports stopped, failed or suspended. A stopped machine's window let go of its machine (ADR-0048), and a
// suspended one ran out of its worker. A worker that ends with its machine still starting holds it until it exits
// (ADR-0078).
public enum MachinePlaces {
    public static func holdsOne(state: VirtualMachineState, endingWorkerRuns: Bool) -> Bool {
        endingWorkerRuns || !state.isFinal
    }
}

// What a start waits for: one of Virtualization.framework's two macOS places, or one of the places the edition counts
// (ADR-0104, ADR-0164).
public enum StartLimit: String, Codable, Hashable, Sendable, CaseIterable {
    case macOS
    case edition
}

// A start that waits in osmatesd's line for one of the machines that hold a place to stop.
public struct StartWait: Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    public var limit: StartLimit
    public var running: [String]
    // 1 for the first in line for that limit.
    public var place: Int
    public var since: Date

    public init(limit: StartLimit = .macOS, running: [String], place: Int, since: Date = .now) {
        self.limit = limit
        self.running = running
        self.place = place
        self.since = since
    }

    public var description: String {
        "Waiting for \(names) to stop: \(reason)\(line)"
    }

    public var text: HostText {
        HostText(host: description)
    }

    // "waiting for mac1 or mac2 to stop, second in line", as a list shows it.
    public var summary: String {
        "waiting for \(names) to stop\(line)"
    }

    private var reason: String {
        switch limit {
        case .macOS: "Virtualization.framework runs at most two macOS machines at once"
        case .edition: "OSMates Free runs \(Self.count(Entitlement.freeMachineLimit)) at once"
        }
    }

    private var names: String {
        guard running.isEmpty else { return Self.either(running) }
        return limit == .macOS ? "a macOS machine" : "a machine"
    }

    private var line: String {
        place > 1 ? ", \(Self.ordinal(place)) in line" : ""
    }

    static func either(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " or " + last
    }

    // "two machines".
    public static func count(_ machines: Int) -> String {
        let words = ["no", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten"]
        let number = words.indices.contains(machines) ? words[machines] : "\(machines)"
        return number + (machines == 1 ? " machine" : " machines")
    }

    private static func ordinal(_ place: Int) -> String {
        switch place {
        case 2: "second"
        case 3: "third"
        case 4: "fourth"
        case 5: "fifth"
        default: "number \(place)"
        }
    }
}
