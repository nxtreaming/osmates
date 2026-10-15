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

    @Test(arguments: [GuestOperatingSystem.windows, .linux])
    func shortcutsApplyToConfigurationAndSpec(system: GuestOperatingSystem) throws {
        var machine = Self.machine(system)
        var spec = Self.spec(of: machine)
        #expect(machine.shortcuts == nil && spec.shortcuts == nil, "nothing writes it at create")
        let change = MachineSettingChange.shortcuts(.pc)

        try change.validate(for: spec)
        change.apply(to: &machine)
        change.apply(to: &spec)

        #expect(machine.shortcuts == .pc && spec.shortcuts == .pc)
        #expect(Self.spec(of: machine).shortcuts == .pc, "the spec takes it from the configuration")
        #expect(change.description == "shortcuts pc")
        #expect(change.applied(to: machine.shares) == machine.shares)
        try machine.validate()
    }

    @Test func shortcutsAreRefusedForMacOS() throws {
        var machine = Self.machine(.macOS)
        #expect(throws: ShortcutProfileError.notOnMacOS) {
            try MachineSettingChange.shortcuts(.mac).validate(for: Self.spec(of: machine))
        }
        machine.display = DisplaySpec(width: 1920, height: 1200)
        try machine.validate()
        machine.shortcuts = .mac
        #expect(throws: VirtualMachineSpecError.invalidShortcuts(.notOnMacOS)) { try machine.validate() }
        #expect(ShortcutProfileError.notOnMacOS.description == "macOS machines get the Mac's keys as they are.")
    }

    // A spec file may leave the system out; a macOS boot still runs macOS.
    @Test func aMacOSBootWithoutASystemRefusesShortcuts() throws {
        var machine = Self.machine(.macOS)
        machine.display = DisplaySpec(width: 1920, height: 1200)
        var spec = Self.spec(of: machine)
        spec.guestSystem = nil
        #expect(spec.system == .macOS)
        #expect(ShortcutProfile.effective(spec.shortcuts, for: spec.system) == nil)
        #expect(throws: ShortcutProfileError.notOnMacOS) { try MachineSettingChange.shortcuts(.pc).validate(for: spec) }
        try spec.validate()
        spec.shortcuts = .pc
        #expect(throws: VirtualMachineSpecError.invalidShortcuts(.notOnMacOS)) { try spec.validate() }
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
