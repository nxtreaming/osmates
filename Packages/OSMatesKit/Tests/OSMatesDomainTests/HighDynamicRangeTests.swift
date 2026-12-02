import Foundation
import Testing

@testable import OSMatesDomain

// HDR is a machine's setting where its GPU gives an EDID, changed while it is stopped; Machine Settings offers it only
// where the guest's driver draws HDR on a screen that shows EDR, which no guest's does yet (ADR-0206).
@Suite struct HighDynamicRangeTests {
    static func configuration(_ system: GuestOperatingSystem, engine: VirtualMachineEngineKind? = nil)
        -> MachineConfiguration
    {
        var configuration = MachineConfiguration(
            name: "m", operatingSystem: system, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30, network: nil,
            display: DisplaySpec(width: 2880, height: 1800, scale: 2), account: GuestAccount(user: "me"))
        if let engine {
            configuration.chosenEngine = engine == .standard(for: system) ? nil : engine
        }
        return configuration
    }

    static let bundle = MachineBundle(library: URL(filePath: "/tmp"), id: VirtualMachineID())

    @Test func takesAMachineWhoseGPUGivesAnEDID() throws {
        let windows = Self.configuration(.windows)
        #expect(windows.takesHighDynamicRange)
        try MachineSettingChange.highDynamicRange(true).validate(for: windows.spec(in: Self.bundle))
        let engineLinux = Self.configuration(.linux, engine: .hypervisor)
        try MachineSettingChange.highDynamicRange(true).validate(for: engineLinux.spec(in: Self.bundle))

        var linux = Self.configuration(.linux)
        #expect(!linux.takesHighDynamicRange, "Virtualization.framework's own GPU gives no EDID")
        #expect(throws: DisplayError.highDynamicRangeUnavailable) {
            try MachineSettingChange.highDynamicRange(true).validate(for: linux.spec(in: Self.bundle))
        }
        try MachineSettingChange.highDynamicRange(false).validate(for: linux.spec(in: Self.bundle))
        linux.acceleratedGraphics = true
        #expect(linux.takesHighDynamicRange)
        try MachineSettingChange.highDynamicRange(true).validate(for: linux.spec(in: Self.bundle))

        var headless = windows
        headless.display = nil
        #expect(!headless.takesHighDynamicRange)
        #expect(
            DisplayError.highDynamicRangeUnavailable.description
                == "Only a machine on the OSMates engine with a display, or a Linux machine with 3D acceleration, "
                + "has HDR.")
    }

    @Test func aSpecRefusesHDRWhereNoEDIDSaysIt() throws {
        var spec = DisplayCountTests.windows(display: DisplaySpec(width: 2880, height: 1800, scale: 2))
        spec.highDynamicRange = true
        try spec.validate()
        spec.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram")))
        spec.guestSystem = .linux
        #expect(throws: VirtualMachineSpecError.invalidDisplay(.highDynamicRangeUnavailable)) { try spec.validate() }
        spec.acceleratedGraphics = true
        try spec.validate()
    }

    // config.json carries it only when on; a Linux machine whose 3D went off keeps it, and its spec leaves it out.
    @Test func theConfigurationKeepsItOnlyWhenOn() throws {
        var configuration = Self.configuration(.linux)
        configuration.acceleratedGraphics = true
        let change = MachineSettingChange.highDynamicRange(true)
        #expect(change.timing == .whileStopped && change.description == "HDR on")
        change.apply(to: &configuration)
        #expect(configuration.highDynamicRange == true && MachineDetails(configuration).highDynamicRange == true)
        #expect(configuration.spec(in: Self.bundle).highDynamicRange == true)
        configuration.acceleratedGraphics = nil
        let spec = configuration.spec(in: Self.bundle)
        #expect(spec.highDynamicRange == nil)
        try spec.validate()
        #expect(configuration.highDynamicRange == true && !configuration.guestDrawsNoHighDynamicRange)
        let status = VirtualMachineStatus(id: configuration.id, name: configuration.name, state: .stopped)
        #expect(
            MachineInfo(status: status, configuration: configuration).guestDrawsNoHighDynamicRange == nil,
            "a setting the machine does not take says nothing of the guest")
        MachineSettingChange.highDynamicRange(false).apply(to: &configuration)
        #expect(configuration.highDynamicRange == nil)
        #expect(!String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self).contains("highDynamicRange"))
    }

    // viogpudo is a display-only driver and Linux's virtio_gpu has 8-bit planes: neither draws HDR, so the machine's
    // info says so, and Machine Settings offers the switch on no screen.
    @Test func noGuestDrawsHDRYet() throws {
        for system in GuestOperatingSystem.allCases {
            #expect(!system.displayDriverDrawsHighDynamicRange)
        }
        var windows = Self.configuration(.windows)
        let details = MachineDetails(windows)
        #expect(!details.offersHighDynamicRange(screenShowsExtendedRange: true))
        #expect(!details.offersHighDynamicRange(screenShowsExtendedRange: false))
        #expect(!windows.guestDrawsNoHighDynamicRange)
        MachineSettingChange.highDynamicRange(true).apply(to: &windows)
        #expect(windows.guestDrawsNoHighDynamicRange)
        let status = VirtualMachineStatus(id: windows.id, name: windows.name, state: .stopped)
        let info = MachineInfo(status: status, configuration: windows)
        #expect(info.guestDrawsNoHighDynamicRange == true)
        let decoded = try JSONDecoder().decode(MachineInfo.self, from: try JSONEncoder().encode(info))
        #expect(decoded.guestDrawsNoHighDynamicRange == true)
        #expect(
            MachineInfo(status: status, configuration: Self.configuration(.windows)).guestDrawsNoHighDynamicRange == nil
        )
    }
}
