import Foundation

// Apple's iCloud rules for macOS machines, as OSMates tells them (ADR-0132). OSMates never touches the guest's Apple
// Account, so each sentence says who acts.
public enum MacICloud {
    static let firstVersion = 15

    // Installed from macOS 15 or later. A machine made before its image's version was recorded counts: a note that
    // iCloud may ask where it is absent costs less than none where it is present.
    public static func hasICloud(_ source: ImageSource?) -> Bool {
        guard let version = source?.version,
            let major = version.split(separator: ".", omittingEmptySubsequences: false).first.flatMap({ Int($0) })
        else { return true }
        return major >= firstVersion
    }

    // Apple does not say whether a clone with a new machine identifier is a copy, so the clone may ask. An ephemeral
    // clone is deleted when it stops.
    public static func cloneNote(_ clone: some ConfiguredMachine, forAgent: Bool) -> String? {
        guard clone.operatingSystem == .macOS, !clone.isEphemeral, hasICloud(clone.source) else { return nil }
        return forAgent
            ? "iCloud in \(clone.name) may ask the person for their Apple Account again."
            : "iCloud in \(clone.name) may ask for your Apple Account again."
    }

    // The identity is the Mac's, so a move between this Mac's volumes says nothing; one to a volume that can leave the
    // Mac says what happens if it starts on another (ADR-0132 point 6).
    public static func moveNote(_ machine: some ConfiguredMachine, to volume: MachineVolume) -> String? {
        guard machine.operatingSystem == .macOS, hasICloud(machine.source) else { return nil }
        return moveNote(name: machine.name, to: volume)
    }

    // A new macOS machine's, before it has a configuration.
    public static func moveNote(name: String, to volume: MachineVolume) -> String? {
        guard volume.canLeaveTheMac else { return nil }
        return "If \(name) starts on another Mac, it gets a new identity there, and iCloud in it asks you to sign in "
            + "again."
    }
}
