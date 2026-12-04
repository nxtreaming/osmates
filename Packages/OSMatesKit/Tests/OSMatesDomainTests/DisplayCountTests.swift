import Foundation
import Testing

@testable import OSMatesDomain

// A Windows machine on the engine has 1 to 4 displays, each a scanout of its virtio GPU, counted from 0 (ADR-0188).
@Suite struct DisplayCountTests {
    static func windows(displayCount: Int? = nil, display: DisplaySpec? = DisplaySpec(width: 1920, height: 1200))
        -> VirtualMachineSpec
    {
        VirtualMachineSpec(
            id: VirtualMachineID(UUID(uuidString: "4C9F3F7E-6E36-4B8C-8B76-4E1A2C9F3B10")!), name: "win",
            cpuCount: 2, memorySize: 4 << 30,
            boot: .firmware(
                FirmwareBoot(
                    code: URL(filePath: "/vm/firmware.fd"), variables: URL(filePath: "/vm/nvram.bin"),
                    processor: .standard)),
            disks: [DiskSpec(image: URL(filePath: "/vm/disk.img"))], display: display, displayCount: displayCount,
            guestSystem: .windows)
    }

    @Test func aWindowsMachineOnTheEngineTakesOneToFour() throws {
        for count in DisplaySpec.counts {
            let spec = Self.windows(displayCount: count)
            try spec.validate()
            #expect(spec.displays == count)
        }
        #expect(Self.windows().displays == 1)
        #expect(throws: VirtualMachineSpecError.invalidDisplay(.unsupportedCount(5))) {
            try Self.windows(displayCount: 5).validate()
        }
        #expect(throws: VirtualMachineSpecError.invalidDisplay(.unsupportedCount(0))) {
            try Self.windows(displayCount: 0).validate()
        }
    }

    // A spec file's Linux machine on the engine takes them too: its kernel drives every scanout.
    @Test func machinesOffTheEngineHaveOne() throws {
        var linux = Self.windows(displayCount: 2)
        linux.guestSystem = .linux
        try linux.validate()
        #expect(linux.displays == 2)
        linux.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram")))
        #expect(throws: VirtualMachineSpecError.invalidDisplay(.countUnavailable(.linuxOnVirtualization))) {
            try linux.validate()
        }
        #expect(throws: VirtualMachineSpecError.invalidDisplay(.countUnavailable(.noDisplay))) {
            try Self.windows(displayCount: 2, display: nil).validate()
        }
        #expect(Self.windows(display: nil).displays == 0)
    }

    // The basic display is the firmware's one.
    @Test func aRunOnTheBasicDisplayHasOne() throws {
        var spec = Self.windows(displayCount: 3)
        spec.basicDisplay = true
        try spec.validate()
        #expect(spec.displays == 1)
    }

    @Test func countsDisplaysFromZero() throws {
        let spec = Self.windows(displayCount: 2)
        try spec.checkDisplay(0)
        try spec.checkDisplay(1)
        #expect(throws: DisplayError.noSuchDisplay(index: 2, count: 2)) { try spec.checkDisplay(2) }
        #expect(throws: DisplayError.noSuchDisplay(index: -1, count: 2)) { try spec.checkDisplay(-1) }
        #expect(throws: DisplayError.noSuchDisplay(index: 1, count: 1)) { try Self.windows().checkDisplay(1) }
        #expect(
            DisplayError.noSuchDisplay(index: 1, count: 1).description
                == "The machine has one display, display 0; there is no display 1.")
        #expect(
            DisplayError.noSuchDisplay(index: 4, count: 2).description
                == "The machine has 2 displays, 0 to 1; there is no display 4.")
    }

    // A machine with display ports connects them while it runs, as monitors plug in (ADR-0226).
    @Test func changesWhileStoppedOrOnPortsWhileRunning() throws {
        let change = MachineSettingChange.displayCount(3)
        #expect(change.timing == .whileStopped && change.timing(for: Self.windows()) == .whileStopped)
        var ports = Self.windows()
        ports.guestSystem = .linux
        #expect(ports.hasDisplayPorts && ports.scanouts == 4)
        #expect(change.timing(for: ports) == .live)
        ports.basicDisplay = true
        #expect(!ports.hasDisplayPorts, "the basic display has no ports")
        try change.validate(for: Self.windows())
        #expect(throws: DisplayError.unsupportedCount(5)) {
            try MachineSettingChange.displayCount(5).validate(for: Self.windows())
        }
        var linux = Self.windows()
        linux.guestSystem = .linux
        linux.boot = .uefi(UEFIBoot(variableStore: URL(filePath: "/vm/nvram")))
        #expect(throws: DisplayError.countUnavailable(.linuxOnVirtualization)) { try change.validate(for: linux) }
        #expect(change.description == "3 displays" && MachineSettingChange.displayCount(1).description == "1 display")
    }

    // Linux's virtio_gpu draws every scanout; the signed viogpudo Windows has draws scanout 0 alone. The setting still
    // takes Windows, and the machine's info says what it costs.
    @Test func theGuestsDisplayDriverDecidesWhereTheCountIsOffered() throws {
        #expect(GuestOperatingSystem.linux.displayDriverDrawsEveryScanout)
        #expect(!GuestOperatingSystem.windows.displayDriverDrawsEveryScanout)
        #expect(!GuestOperatingSystem.macOS.displayDriverDrawsEveryScanout)

        var windows = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 1920, height: 1200), account: GuestAccount(user: "me"))
        let bundle = MachineBundle(library: URL(filePath: "/tmp"), id: windows.id)
        #expect(!windows.offersDisplayCount && windows.spec(in: bundle).takesDisplayCount)
        try MachineSettingChange.displayCount(2).validate(for: windows.spec(in: bundle))
        #expect(!windows.guestDrawsOneDisplay, "one display costs nothing")
        let status = VirtualMachineStatus(id: windows.id, name: windows.name, state: .stopped)
        #expect(MachineInfo(status: status, configuration: windows).guestDrawsOneDisplay == nil)

        MachineSettingChange.displayCount(2).apply(to: &windows)
        #expect(windows.guestDrawsOneDisplay && MachineDetails(windows).guestDrawsOneDisplay)
        let info = MachineInfo(status: status, configuration: windows)
        #expect(info.guestDrawsOneDisplay == true)
        let decoded = try JSONDecoder().decode(MachineInfo.self, from: try JSONEncoder().encode(info))
        #expect(decoded.guestDrawsOneDisplay == true)

        var linux = windows
        linux.operatingSystem = .linux
        #expect(!linux.offersDisplayCount && !linux.guestDrawsOneDisplay, "Linux on Virtualization.framework")
        #expect(throws: DisplayError.countUnavailable(.linuxOnVirtualization)) {
            try MachineSettingChange.displayCount(2).validate(for: linux.spec(in: bundle))
        }
        linux.chosenEngine = .hypervisor
        #expect(linux.offersDisplayCount && !linux.guestDrawsOneDisplay)
        try MachineSettingChange.displayCount(3).validate(for: linux.spec(in: bundle))
        #expect(MachineInfo(status: status, configuration: linux).guestDrawsOneDisplay == nil)
        windows.display = nil
        #expect(!windows.offersDisplayCount && !windows.guestDrawsOneDisplay)
    }

    // One display is no setting at all, so config.json carries the field only above it, and the spec follows it.
    @Test func theConfigurationKeepsMoreThanOne() throws {
        var configuration = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30,
            network: nil, display: DisplaySpec(width: 1920, height: 1200), account: GuestAccount(user: "me"))
        MachineSettingChange.displayCount(2).apply(to: &configuration)
        #expect(configuration.displayCount == 2 && MachineDetails(configuration).displayCount == 2)
        let bundle = MachineBundle(library: URL(filePath: "/tmp"), id: configuration.id)
        #expect(configuration.spec(in: bundle).displayCount == 2)
        MachineSettingChange.displayCount(1).apply(to: &configuration)
        #expect(configuration.displayCount == nil)
        #expect(!String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self).contains("displayCount"))
    }
}
