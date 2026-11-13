import Foundation
import OSMatesDomain
import Testing

// ADR-0205: one setting for both engines, off by default, offered where this Mac's engine gives it and never for macOS.
@Suite struct NestedVirtualizationSettingTests {
    static func machine(_ system: GuestOperatingSystem, engine: VirtualMachineEngineKind? = nil) -> MachineConfiguration
    {
        MachineConfiguration(
            name: "vm", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "dat"), engine: engine)
    }

    static func spec(of machine: MachineConfiguration) -> VirtualMachineSpec {
        machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    static func limits(_ nested: Bool) -> ResourceLimits {
        ResourceLimits(
            cpuCounts: 1...10, memorySizes: (1 << 30)...(16 << 30), hostProcessors: 12, hostMemory: 24 << 30,
            nestedVirtualization: nested)
    }

    @Test func isOffOnANewMachine() {
        let machine = Self.machine(.windows)
        #expect(machine.nestedVirtualization == nil && Self.spec(of: machine).nestedVirtualization == nil)
        #expect(MachineDetails(machine).nestedVirtualization == nil)
    }

    @Test func turnsOnWhileStoppedAndReachesTheNextStart() throws {
        var machine = Self.machine(.windows)
        var spec = Self.spec(of: machine)
        let before = spec
        let on = MachineSettingChange.nestedVirtualization(true)

        try on.validate(for: spec, limits: Self.limits(true))
        on.apply(to: &machine)
        on.apply(to: &spec)

        #expect(on.timing == .whileStopped)
        #expect(machine.nestedVirtualization == true && spec == before, "a running machine's spec never takes it")
        #expect(Self.spec(of: machine).nestedVirtualization == true, "the next start has it")
        #expect(on.description == "nested virtualization on")
        let off = MachineSettingChange.nestedVirtualization(false)
        off.apply(to: &machine)
        #expect(machine.nestedVirtualization == nil, "off is absent")
        #expect(off.description == "nested virtualization off")
    }

    @Test(arguments: [
        (GuestOperatingSystem.windows, VirtualMachineEngineKind.hypervisor),
        (.linux, .hypervisor),
        (.linux, .virtualization),
    ])
    func takesWindowsAndLinuxOnEitherEngine(_ system: GuestOperatingSystem, _ engine: VirtualMachineEngineKind) throws {
        let machine = Self.machine(system, engine: engine)
        #expect(engine.has(.nestedVirtualization, for: system) && machine.takesNestedVirtualization)
        try MachineSettingChange.nestedVirtualization(true).validate(
            for: Self.spec(of: machine), limits: Self.limits(true))
    }

    @Test func refusesAMacOSMachine() {
        let machine = Self.machine(.macOS)
        #expect(!VirtualMachineEngineKind.virtualization.has(.nestedVirtualization, for: .macOS))
        #expect(!machine.takesNestedVirtualization)
        #expect(throws: NestedVirtualizationError.notOnMacOS) {
            try MachineSettingChange.nestedVirtualization(true).validate(
                for: Self.spec(of: machine), limits: Self.limits(true))
        }
        #expect(
            NestedVirtualizationError.notOnMacOS.description
                == "Apple offers no nested virtualization for macOS machines.")
    }

    // A bundle moved to a Mac without it can still turn it off.
    @Test func refusesTurningItOnWhereThisMacLacksIt() throws {
        let spec = Self.spec(of: Self.machine(.windows))
        #expect(throws: NestedVirtualizationError.notOnThisMac) {
            try MachineSettingChange.nestedVirtualization(true).validate(for: spec, limits: Self.limits(false))
        }
        try MachineSettingChange.nestedVirtualization(false).validate(for: spec, limits: Self.limits(false))
        #expect(
            NestedVirtualizationError.notOnThisMac.description
                == "This Mac doesn't offer nested virtualization, which needs an M3 chip or later.")
    }

    @Test func aSpecFileCannotTurnItOnForMacOS() throws {
        var mac = Self.machine(.macOS)
        mac.display = DisplaySpec(width: 1920, height: 1200, scale: 2)
        var spec = Self.spec(of: mac)
        spec.nestedVirtualization = true
        #expect(throws: VirtualMachineSpecError.invalidNestedVirtualization(.notOnMacOS)) { try spec.validate() }

        var windows = Self.spec(of: Self.machine(.windows))
        windows.nestedVirtualization = true
        try windows.validate()
    }

    // Each engine says whether it gives it on this Mac; a new machine's limits follow its engine.
    @Test func limitsFollowTheMachinesEngine() {
        let host = HostCapacity(
            processorCount: 12, memorySize: 24 << 30,
            virtualization: EngineLimits(
                cpuCounts: 1...12, memorySizes: (1 << 30)...(24 << 30), nestedVirtualization: false),
            engineNestedVirtualization: true)
        #expect(ResourceLimits(of: Self.machine(.windows), host: host).nestedVirtualization)
        #expect(!ResourceLimits(of: Self.machine(.linux), host: host).nestedVirtualization)
        #expect(ResourceLimits(of: Self.machine(.linux, engine: .hypervisor), host: host).nestedVirtualization)
    }

    // A machine's info gives the setting its own line; a spec file's has none, so its facts name it (ADR-0187).
    @Test func factsNameItOnlyForASpecFile() {
        var machine = Self.machine(.windows)
        machine.nestedVirtualization = true
        #expect(!machine.engineFacts.has.contains(.nestedVirtualization))
        var spec = Self.spec(of: machine)
        #expect(spec.engineFacts.has.contains(.nestedVirtualization))
        spec.nestedVirtualization = nil
        #expect(!spec.engineFacts.has.contains(.nestedVirtualization))
        #expect(
            EngineFacts(engine: .hypervisor, system: .linux).distinguishing(for: .linux).has == [
                .battery, .fiveMouseButtons, .sound, .camera, .securityKey,
            ])
    }

    // Saved memory holds the processors with or without EL2, so a memory snapshot keeps the setting.
    @Test func aSnapshotsHardwareKeepsIt() {
        var machine = Self.machine(.windows)
        machine.nestedVirtualization = true
        let hardware = machine.hardware
        #expect(hardware.nestedVirtualization == true)
        #expect(MachineDetails(machine).hardware == hardware)

        machine.nestedVirtualization = nil
        machine.hardware = hardware
        #expect(machine.nestedVirtualization == true)
    }
}
