import Foundation

// A template, a stopped library machine that never starts or changes, and the library machines made from it, as
// `template list`, vm_list and the library show them (ADR-0161). Not a creator's `MachineTemplate`, which is an image.
public struct TemplateMachine: Codable, Hashable, Sendable, Identifiable {
    public struct Made: Codable, Hashable, Sendable {
        public var id: VirtualMachineID
        public var name: String
        // False for a machine made before the template last changed: turned back into a machine, run and made again.
        public var current: Bool

        public init(id: VirtualMachineID, name: String, current: Bool) {
            self.id = id
            self.name = name
            self.current = current
        }
    }

    public var id: VirtualMachineID
    public var name: String
    public var operatingSystem: GuestOperatingSystem
    public var engine: VirtualMachineEngineKind
    public var since: Date
    public var diskSize: UInt64
    public var machines: [Made]

    public init(
        id: VirtualMachineID, name: String, operatingSystem: GuestOperatingSystem, engine: VirtualMachineEngineKind,
        since: Date, diskSize: UInt64, machines: [Made] = []
    ) {
        self.id = id
        self.name = name
        self.operatingSystem = operatingSystem
        self.engine = engine
        self.since = since
        self.diskSize = diskSize
        self.machines = machines
    }

    // Nil for a machine that is not a template.
    public init?(_ template: MachineConfiguration, among machines: [MachineConfiguration]) {
        guard let since = template.templateSince else { return nil }
        self.init(
            id: template.id, name: template.name, operatingSystem: template.operatingSystem, engine: template.engine,
            since: since, diskSize: template.diskSize,
            machines: machines.compactMap { machine in
                guard let origin = machine.origin, origin.machine == template.id, let made = origin.templateSince
                else { return nil }
                return Made(id: machine.id, name: machine.name, current: made == since)
            })
    }
}

// Why a machine cannot become a template now (ADR-0161).
public enum TemplateRefusal: String, Codable, Hashable, Sendable, CaseIterable {
    // Starting, running, paused, stopping or waiting to start.
    case running
    // Its saved memory belongs to a disk the template would never run again.
    case suspended
    // Deleted once it stops.
    case temporary
    // Stopped once the program that owns it exits.
    case owned
}

extension LibraryListing {
    // In the listing's order, with the machines made from each in theirs.
    public var templates: [TemplateMachine] {
        let configurations = machines.compactMap(\.configuration)
        return configurations.compactMap { TemplateMachine($0, among: configurations) }
    }
}
