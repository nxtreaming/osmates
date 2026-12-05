import AppKit

// What a copy opened from a disk image or translocated by Gatekeeper asks at launch, before any window: quit, drag
// OSMates to Applications in Finder, which alone ends translocation, and open it there. Both buttons quit; Show in Finder
// selects the original first (ADR-0213, ADR-0236 point 15).
public enum MoveToApplicationsAlert {
    public enum Answer: Sendable {
        case showInFinder
        case quit
    }

    @MainActor
    public static func make() -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Move OSMates to Applications", bundle: .module)
        alert.informativeText = String(
            localized:
                "OSMates is open from its disk image, so it can’t run machines or update itself. Drag OSMates to the Applications folder, then open it from there.",
            bundle: .module)
        alert.addButton(withTitle: String(localized: "Show in Finder", bundle: .module))
        alert.addButton(withTitle: String(localized: "Quit", bundle: .module)).keyEquivalent = "\u{1b}"
        return alert
    }

    @MainActor
    public static func ask() -> Answer {
        make().runModal() == .alertFirstButtonReturn ? .showInFinder : .quit
    }
}
