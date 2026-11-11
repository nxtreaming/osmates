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
    // clone is deleted when it stops. A clone that kept the identifier says point 7's warning instead.
    public static func cloneNote(_ clone: some ConfiguredMachine, forAgent: Bool) -> String? {
        if let copy = copyNote(clone, forAgent: forAgent) { return copy }
        guard clone.operatingSystem == .macOS, !clone.isEphemeral, hasICloud(clone.source) else { return nil }
        return forAgent
            ? "iCloud in \(clone.name) may ask the person for their Apple Account again." : cloneNote(name: clone.name)
    }

    // A clone with its source's machine identifier is a copy in Apple's words, and osmatesd starts no machine while
    // another with that identifier runs (ADR-0132 point 7, ADR-0176): an ephemeral clone and an older macOS say so too.
    public static func copyNote(_ clone: some ConfiguredMachine, forAgent: Bool) -> String? {
        guard clone.operatingSystem == .macOS, let origin = clone.origin, origin.keptIdentifier == true else {
            return nil
        }
        return copyNote(
            name: clone.name, source: origin.name, hasICloud: hasICloud(clone.source), forAgent: forAgent)
    }

    // A clone's before it is made, as the creator's form says it.
    public static func copyNote(name: String, source: String, hasICloud: Bool = true, forAgent: Bool = false)
        -> String
    {
        let once = "\(name) keeps the machine identifier of \(source), so only one machine with it runs at a time."
        guard hasICloud else { return once }
        return once + " A second copy running at once would get a new identity, and iCloud in it would ask "
            + (forAgent ? "the person" : "you") + " to sign in again."
    }

    // The note of a clone that gets a new identifier, before it is made.
    public static func cloneNote(name: String) -> String {
        "iCloud in \(name) may ask for your Apple Account again."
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
