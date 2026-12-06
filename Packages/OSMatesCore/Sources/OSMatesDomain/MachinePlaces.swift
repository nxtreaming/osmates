import Foundation

// Virtualization.framework's limit counts every app's macOS machines and documents no number; macOS' license allows
// two, and OSMates counts its own (ADR-0104).
public enum MacOSSlots {
    public static let count = 2
}

// What holds one of the framework's macOS places: a macOS machine from its worker's launch until it reports stopped,
// failed or suspended. A stopped machine's window let go of its machine (ADR-0048), and a suspended one ran out of its
// worker. A worker that ends with its machine still starting holds it until it exits (ADR-0078).
public enum MachinePlaces {
    public static func holdsOne(state: VirtualMachineState, endingWorkerRuns: Bool) -> Bool {
        endingWorkerRuns || !state.isFinal
    }
}

// A macOS start that waits in osmatesd's line for one of the macOS machines that hold a place to stop (ADR-0104).
public struct StartWait: Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    public var running: [String]
    // 1 for the first in line.
    public var place: Int
    public var since: Date

    public init(running: [String], place: Int, since: Date = .now) {
        self.running = running
        self.place = place
        self.since = since
    }

    public var description: String {
        "Waiting for \(names) to stop: Apple Virtualization runs at most two macOS machines at once\(line)"
    }

    public var text: HostText {
        HostText(host: description)
    }

    // "waiting for mac1 or mac2 to stop, second in line", as a list shows it.
    public var summary: String {
        "waiting for \(names) to stop\(line)"
    }

    private var names: String {
        running.isEmpty ? "a macOS machine" : Self.either(running)
    }

    private var line: String {
        place > 1 ? ", \(Self.ordinal(place)) in line" : ""
    }

    static func either(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " or " + last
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
