import CoreGraphics
import Darwin
import OSMatesDomain

// Why macOS may draw nothing of a worker's window, from what its public API tells: every display asleep, or another
// user's session on the console. Nothing public says that the screen is locked (ADR-0002, ADR-0071).
enum HostDisplays {
    struct Readings: Sendable, Equatable {
        // Every online display asleep, which CoreGraphics calls not drawable.
        var displaysAsleep: Bool
        // Nil when the session's dictionary does not say.
        var isOnConsole: Bool?
        // The 1-minute load average; nil when getloadavg(3) fails.
        var load: Double?
    }

    static func read() -> Readings {
        var count: UInt32 = 0
        var asleep = false
        if CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 {
            var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
            if CGGetOnlineDisplayList(count, &displays, &count) == .success, count > 0 {
                asleep = displays.prefix(Int(count)).allSatisfy { CGDisplayIsAsleep($0) != 0 }
            }
        }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        var loads = [Double](repeating: 0, count: 1)
        let load = getloadavg(&loads, 1) == 1 ? loads[0] : nil
        return Readings(
            displaysAsleep: asleep, isOnConsole: session?[kCGSessionOnConsoleKey] as? Bool, load: load)
    }

    static func whyUndrawn(_ machine: String, for duration: Duration, readings: Readings) -> String {
        let cause: String
        if readings.displaysAsleep {
            cause = "the Mac's displays are asleep"
        } else if readings.isOnConsole == false {
            cause = "another user's session is on the Mac's screen"
        } else {
            let load = readings.load.map { " (load \(String(format: "%.1f", $0)))" } ?? ""
            cause =
                "the Mac's screen may be locked, which macOS does not tell apps, or the Mac may be too busy to draw"
                + load
        }
        return "macOS drew no frame of \(machine)'s window for \(duration.spoken): \(cause). "
            + "Virtualization.framework shows a machine's display only in its window, so OSMates cannot read it until "
            + "macOS draws again; the guest, its agent and exec keep working."
    }
}
