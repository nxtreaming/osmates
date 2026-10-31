import Foundation
import OSMatesDomain

// The words osmatesd and the worker answer programs in a guest with, which the agent prints as they came (ADR-0131).
// A program reads them where nothing renders an explanation's actions, so the switch's command is in the words, as
// for the errors only an agent's session gets (ADR-0104 point 2).
enum GuestHostWords {
    static func switchOff(_ machine: String) -> String {
        "Programs in \(machine) may not ask OSMates for snapshots, reverts or restarts. Turn on Programs in This "
            + "Machine in \(machine)'s Settings, Agents pane, or run on the Mac: osmates agents allow guest --vm "
            + "\(machine) --scope snapshots --for always."
    }

    static let notALibraryMachine =
        "Programs in a temporary machine, or one started from a spec file, cannot ask OSMates for snapshots, reverts or "
        + "restarts."

    static func leaseHeld(_ machine: String, by client: String) -> String {
        "\(client) drives \(machine) now; a program in it can revert or restart \(machine) once that session lets go of "
            + "it."
    }

    static func restarting(_ machine: String) -> String {
        "\(machine) is restarting; ask again once it runs."
    }

    static func notRunning(_ machine: String) -> String {
        "\(machine) is not running."
    }

    static func noGuestSnapshot(_ name: String, of machine: String) -> String {
        "No snapshot that programs in \(machine) took is called \(name)."
    }

    static func ambiguous(_ name: String, ids: [UUID]) -> String {
        "\(ids.count) snapshots that programs took are named \(name); name one by its id: "
            + ids.map(\.uuidString).joined(separator: ", ") + "."
    }

    static func nameInUse(_ name: String, of machine: String) -> String {
        "A snapshot that programs in \(machine) took is already named \(name); pick another name."
    }

    static func reverting(_ machine: String, to snapshot: String, savedFirst: Bool) -> String {
        "Reverting \(machine) to \(snapshot)."
            + (savedFirst ? " OSMates saved it first, as its snapshot policy says." : "")
    }

    static func restartingNow(_ machine: String) -> String {
        "Restarting \(machine)."
    }

    static func restartGaveWay(_ machine: String) -> String {
        "\(machine) did not restart: a request from outside it came first."
    }

    static let updating = "OSMates is updating; ask again once it has finished."
    static let notAnswering = "OSMates is not answering; ask again in a moment."

    static func limited(retryAfter: Duration) -> String {
        let seconds = max(1, Int((retryAfter / .seconds(1)).rounded(.up)))
        return "Programs in this machine asked OSMates 10 times in the last minute; ask again in \(seconds) second"
            + (seconds == 1 ? "." : "s.")
    }
}
