import Foundation
import OSMatesDomain
import Testing

// The settings of ADR-0079 on `MachineSettingChange`'s one path.
@Suite struct MachineHardwareSettingTests {
    static let host = HostCapacity(
        processorCount: 12, memorySize: 24 << 30,
        virtualization: EngineLimits(cpuCounts: 1...64, memorySizes: (4 << 20)...(24 << 30)))

    static func limits(of machine: MachineConfiguration) -> ResourceLimits {
        ResourceLimits(of: machine, host: host)
    }

    @Test func hardwareNeedsAStoppedMachine() {
        #expect(MachineSettingChange.cpuCount(2).timing == .whileStopped)
        #expect(MachineSettingChange.memorySize(4 << 30).timing == .whileStopped)
        #expect(MachineSettingChange.network(.nat).timing == .whileStopped)
    }

    @Test func clipboardAndSharesApplyLive() {
        let share = SharedFolder(name: "src", folder: URL(filePath: "/Users/dat/src"))
        #expect(MachineSettingChange.clipboard(.both).timing == .live)
        #expect(MachineSettingChange.share(share).timing == .live)
        #expect(MachineSettingChange.unshare(name: "src").timing == .live)
    }

    @Test func policyAppliesAnyTime() {
        #expect(MachineSettingChange.snapshotPolicy(.standard).timing == .anyTime)
    }

    @Test func memoryIsWholeMebibytes() {
        let machine = MachineSettingChangeTests.machine(.linux)
        #expect(throws: ResourceLimitsError.self) {
            try MachineSettingChange.memorySize((2 << 30) + 512).validate(
                for: MachineSettingChangeTests.spec(of: machine), limits: Self.limits(of: machine))
        }
    }

    @Test func valuesOutsideTheLimitsNameTheRange() {
        let machine = MachineSettingChangeTests.machine(.linux)
        #expect(throws: ResourceLimitsError.cpuCount(16, allowed: 1...12)) {
            try MachineSettingChange.cpuCount(16).validate(
                for: MachineSettingChangeTests.spec(of: machine), limits: Self.limits(of: machine))
        }
    }

    @Test func windowsNeedsTwoCPUsAndFourGiB() {
        let machine = MachineSettingChangeTests.machine(.windows)
        let spec = MachineSettingChangeTests.spec(of: machine)
        #expect(throws: ResourceLimitsError.cpuCount(1, allowed: 2...12)) {
            try MachineSettingChange.cpuCount(1).validate(for: spec, limits: Self.limits(of: machine))
        }
        #expect(throws: ResourceLimitsError.self) {
            try MachineSettingChange.memorySize(3 << 30).validate(for: spec, limits: Self.limits(of: machine))
        }
    }

    @Test func macOSNeedsItsRestoreImagesMinimum() {
        var machine = MachineSettingChangeTests.machine(.macOS)
        machine.requirements = MachineRequirements(cpuCount: 4, memorySize: 8 << 30)
        let spec = MachineSettingChangeTests.spec(of: machine)
        #expect(throws: ResourceLimitsError.cpuCount(2, allowed: 4...12)) {
            try MachineSettingChange.cpuCount(2).validate(for: spec, limits: Self.limits(of: machine))
        }
    }

    @Test func natAndSharedKeepTheMACAddress() {
        var machine = MachineSettingChangeTests.machine(.linux)
        let address = MACAddress.randomLocallyAdministered()
        machine.network = .nat(macAddress: address)
        MachineSettingChange.network(.shared(name: "lab")).apply(to: &machine)
        #expect(machine.network?.macAddress == address)
        #expect(NetworkChoice(machine.network) == .shared(name: "lab"))
        MachineSettingChange.network(.nat).apply(to: &machine)
        #expect(machine.network == .nat(macAddress: address))
    }

    @Test func aSharedNetworkNeedsAName() {
        #expect(throws: NetworkSpecError.emptyName) { try NetworkChoice.shared(name: " ").validate() }
    }

    // Read Only goes on or off by replacing the share of the same name, which the worker switches live (ADR-0043).
    @Test func updateShareChangesOnlyReadOnly() throws {
        let folder = URL(filePath: "/Users/dat/src")
        let shares = [SharedFolder(name: "src", folder: folder)]
        let replaced = MachineSettingChange.share(SharedFolder(name: "src", folder: folder, readOnly: true))
            .applied(to: shares)
        #expect(replaced == [SharedFolder(name: "src", folder: folder, readOnly: true)])
    }

    @Test func sharesAreRefusedOnVirtualizationMachines() {
        let machine = MachineSettingChangeTests.machine(.linux)
        #expect(throws: SharedFolderError.notOnThisEngine) {
            try MachineSettingChange.share(SharedFolder(name: "src", folder: URL(filePath: "/Users/dat/src")))
                .validate(for: MachineSettingChangeTests.spec(of: machine))
        }
    }

    @Test func hardwareReadsAndWritesFourFields() {
        var machine = MachineSettingChangeTests.machine(.windows)
        let hardware = MachineHardware(
            cpuCount: 6, memorySize: 12 << 30, diskSize: 128 << 30, display: DisplaySpec(width: 1920, height: 1200))
        machine.hardware = hardware
        #expect(machine.cpuCount == 6 && machine.memorySize == 12 << 30 && machine.diskSize == 128 << 30)
        #expect(machine.hardware == hardware)
    }

    @Test func policyIsRequiredAndRequirementsOptional() throws {
        let machine = MachineSettingChangeTests.machine(.linux)
        let encoded = try JSONSerialization.jsonObject(with: machine.encoded()) as? [String: Any]
        #expect(encoded?["snapshotPolicy"] != nil && encoded?["requirements"] == nil)
        var withoutPolicy = encoded ?? [:]
        withoutPolicy["snapshotPolicy"] = nil
        let data = try JSONSerialization.data(withJSONObject: withoutPolicy)
        #expect(throws: MachineConfigurationError.self) { try MachineConfiguration.decode(data) }
        #expect(try MachineConfiguration.decode(machine.encoded()).snapshotPolicy == .standard)
    }
}

@Suite struct DisplaySizesTests {
    @Test func presetsPassTheEngineRuleAndFitTheScreen() {
        let sizes = DisplayPreset.sizes(
            engine: .hypervisor, system: .windows, scale: 1, fittingPoints: 1512, height: 945)
        #expect(!sizes.isEmpty)
        #expect(sizes.allSatisfy { $0.width <= 1512 && $0.height <= 945 })
        #expect(sizes.allSatisfy { (try? $0.validate(engine: .hypervisor, system: .windows)) != nil })
    }

    @Test func retinaPresetsDoubleThePixels() {
        let sizes = DisplayPreset.sizes(
            engine: .hypervisor, system: .windows, scale: 2, fittingPoints: 1512, height: 945)
        #expect(sizes.contains(DisplaySpec(width: 2880, height: 1800, scale: 2)))
        #expect(sizes.allSatisfy { $0.scale == 2 })
    }
}
