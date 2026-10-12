import Foundation
import OSMatesDomain
import Testing

@Suite struct MachineSettingChangeTests {
    static func machine(_ system: GuestOperatingSystem) -> MachineConfiguration {
        MachineConfiguration(
            name: "vm", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "dat"))
    }

    static func spec(of machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    @Test func appliesClipboardToConfigurationAndSpec() throws {
        var machine = Self.machine(.windows)
        var spec = Self.spec(of: machine)
        let change = MachineSettingChange.clipboard(.toMac)

        try change.validate(for: spec)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(machine.clipboard == .toMac && spec.clipboard == .toMac)
        #expect(change.description == "clipboard to-mac")
    }

    @Test(arguments: [GuestOperatingSystem.linux, .macOS])
    func refusesSharingOnOtherGuests(system: GuestOperatingSystem) throws {
        let spec = Self.spec(of: Self.machine(system))
        #expect(throws: ClipboardError.notOnThisGuest(system)) {
            try MachineSettingChange.clipboard(.both).validate(for: spec)
        }
        try MachineSettingChange.clipboard(.off).validate(for: spec)
        var unknown = spec
        unknown.guestSystem = nil
        #expect(throws: ClipboardError.notOnThisGuest(nil)) {
            try MachineSettingChange.clipboard(.toGuest).validate(for: unknown)
        }
    }

    @Test func addsReplacesAndRemovesShares() throws {
        var machine = Self.machine(.windows)
        let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))
        let add = MachineSettingChange.share(work)
        try add.validate(for: Self.spec(of: machine))
        add.apply(to: &machine)
        #expect(machine.shares == [work])
        #expect(add.description == "share work at /Users/dat/work")

        // The same name, ignoring case, replaces the share in its place.
        let readOnly = SharedFolder(name: "Work", folder: URL(filePath: "/Users/dat/work"), readOnly: true)
        MachineSettingChange.share(SharedFolder(name: "docs", folder: URL(filePath: "/Users/dat/docs")))
            .apply(to: &machine)
        let replace = MachineSettingChange.share(readOnly)
        try replace.validate(for: Self.spec(of: machine))
        replace.apply(to: &machine)
        #expect(machine.shares.map(\.name) == ["Work", "docs"] && machine.shares[0].readOnly)
        #expect(replace.description == "share Work at /Users/dat/work, read-only")

        var spec = Self.spec(of: machine)
        let remove = MachineSettingChange.unshare(name: "WORK")
        try remove.validate(for: spec)
        remove.apply(to: &machine)
        remove.apply(to: &spec)
        #expect(machine.shares.map(\.name) == ["docs"] && spec.shares?.map(\.name) == ["docs"])
        #expect(throws: SharedFolderError.noSuchShare("work")) {
            try MachineSettingChange.unshare(name: "work").validate(for: spec)
        }
    }

    @Test func refusesASharedFolderThatOverlapsAnother() throws {
        var machine = Self.machine(.windows)
        machine.shares = [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))]
        let inside = MachineSettingChange.share(
            SharedFolder(name: "inner", folder: URL(filePath: "/Users/dat/Work/inner")))
        #expect(throws: SharedFolderError.overlapping("work", "inner")) {
            try inside.validate(for: Self.spec(of: machine))
        }
    }

    // Until DV-02 brings shares to Virtualization.framework.
    @Test(arguments: [GuestOperatingSystem.linux, .macOS])
    func refusesSharesOnVirtualizationMachines(system: GuestOperatingSystem) {
        let share = MachineSettingChange.share(SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work")))
        #expect(throws: SharedFolderError.notOnThisEngine) {
            try share.validate(for: Self.spec(of: Self.machine(system)))
        }
    }
}
