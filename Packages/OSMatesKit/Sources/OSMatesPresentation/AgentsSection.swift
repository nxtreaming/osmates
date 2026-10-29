import OSMatesDomain

// The Agents window's sections, in the sidebar's order (ADR-0107 point 1).
public enum AgentsSection: String, CaseIterable, Hashable, Sendable {
    // Part 2 adds credentials after permissions.
    case apps, permissions, activity, recordings

    // What a link or a menu asks the window for: a section, for one machine or all.
    public struct Request: Hashable, Sendable {
        public var section: AgentsSection
        public var machine: VirtualMachineID?

        public init(section: AgentsSection, machine: VirtualMachineID? = nil) {
            self.section = section
            self.machine = machine
        }
    }
}
