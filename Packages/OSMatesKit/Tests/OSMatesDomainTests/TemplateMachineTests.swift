import Foundation
import OSMatesDomain
import Testing

// A template is marked in its configuration, and its clones by their origin; the listing pairs them (ADR-0161).
@Suite struct TemplateMachineTests {
    static let since = Date(timeIntervalSince1970: 1_800_000_000)

    static func machine(_ name: String, templateSince: Date? = nil, origin: MachineOrigin? = nil)
        -> MachineConfiguration
    {
        MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "dat"), origin: origin, templateSince: templateSince)
    }

    static func listing(_ machines: [MachineConfiguration]) -> LibraryListing {
        LibraryListing(
            machines: machines.map {
                ListedMachine(
                    status: VirtualMachineStatus(id: $0.id, name: $0.name, state: .stopped), configuration: $0)
            })
    }

    @Test func listsEachTemplateWithTheMachinesMadeFromIt() {
        let base = Self.machine("base", templateSince: Self.since)
        let current = Self.machine(
            "web", origin: MachineOrigin(machine: base.id, name: "base", templateSince: Self.since))
        let earlier = Self.machine(
            "old", origin: MachineOrigin(machine: base.id, name: "base", templateSince: Self.since - 3600))
        // Cloned before it was a template, and a plain machine.
        let copy = Self.machine("copy", origin: MachineOrigin(machine: base.id, name: "base"))
        let other = Self.machine("other")

        let templates = Self.listing([base, current, earlier, copy, other]).templates

        #expect(
            templates == [
                TemplateMachine(
                    id: base.id, name: "base", operatingSystem: .linux, engine: .virtualization, since: Self.since,
                    diskSize: 8 << 30,
                    machines: [
                        TemplateMachine.Made(id: current.id, name: "web", current: true),
                        TemplateMachine.Made(id: earlier.id, name: "old", current: false),
                    ])
            ])
        #expect(Self.listing([copy, other]).templates.isEmpty)
    }

    @Test func keepsWholeSecondsAcrossItsConfiguration() throws {
        let machine = Self.machine("base", templateSince: Self.since + 0.75)

        #expect(machine.templateSince == Self.since && machine.isTemplate)
        let decoded = try MachineConfiguration.decode(try machine.encoded())
        #expect(decoded == machine && decoded.isTemplate)
        #expect(!Self.machine("dev").isTemplate)
    }
}
