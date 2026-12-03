import Foundation
import OSMatesDomain
import Testing

// ADR-0221: OSMates runs from macOS 26.4; what macOS 27 adds is gated by the Mac's macOS, which osmatesd reads once and
// hands every client and worker, and which a test lowers to run the older paths on a newer Mac.
@Suite struct HostMacOSTests {
    static let floor = HostMacOS(MacOSVersion(26, 4))
    static let macOS265 = HostMacOS(MacOSVersion(26, 5))
    static let macOS266 = HostMacOS(MacOSVersion(26, 6))
    static let macOS27 = HostMacOS(MacOSVersion(27))
    static let limits = EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30))

    static func host(_ macOS: HostMacOS, nested: Bool = true) -> HostCapacity {
        HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(
                cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30), nestedVirtualization: nested),
            engineNestedVirtualization: nested, macOS: macOS)
    }

    @Test func theFloorIsTheDeploymentTargetAndEveryFeatureIsOnMacOS27() {
        #expect(HostMacOS.floor == Self.floor)
        #expect(HostMacOS.everyFeature.version == MacOSVersion(27))
        for feature in MacOSFeature.allCases {
            #expect(Self.macOS27.has(feature), "\(feature)")
            #expect(!Self.floor.has(feature), "\(feature)")
            #expect(feature.minimum > Self.floor.version, "\(feature) needs no gate at the floor")
        }
    }

    @Test func macOS27GuestsNeed26Point6() {
        #expect(MacOSFeature.macOS27Guests.minimum == MacOSVersion(26, 6))
        #expect(!Self.macOS265.has(.macOS27Guests))
        #expect(Self.macOS266.has(.macOS27Guests))
        #expect(!Self.macOS266.has(.macGuestProvisioning))
    }

    @Test func readsTheProcessesVersion() {
        let version = OperatingSystemVersion(majorVersion: 26, minorVersion: 7, patchVersion: 3)
        #expect(HostMacOS(version).version == MacOSVersion("26.7.3"))
        #expect(HostMacOS(OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0)) == Self.macOS27)
    }

    @Test func aTestLowersTheMacsVersionAndNeverRaisesIt() {
        #expect(Self.macOS27.lowered(to: MacOSVersion(26, 4)) == Self.floor)
        #expect(Self.floor.lowered(to: MacOSVersion(27)) == Self.floor)
        #expect(Self.macOS27.lowered(to: nil) == Self.macOS27)
    }

    @Test func eachVisibleGateSaysWhatItNeeds() {
        #expect(
            HostMacOS.unavailable(.usbPassthrough)
                == "This Mac doesn't offer USB devices in machines, which needs macOS 27 or later.")
        #expect(
            HostMacOS.unavailable(.linuxGraphicsOnVirtualization)
                == "This Mac doesn't offer 3D acceleration on Apple Virtualization, which needs macOS 27 or later.")
        #expect(
            HostMacOS.unavailable(.linuxSecureBootOnVirtualization)
                == "This Mac doesn't offer Secure Boot on Apple Virtualization, which needs macOS 27 or later.")
        #expect(
            HostMacOS.unavailable(.macGuestProvisioning)
                == "This Mac doesn't offer unattended macOS setup, which needs macOS 27 or later.")
        #expect(MacOSFeature.allCases.filter { $0.spoken != nil }.count == 4)
        #expect(
            HostMacOS.unavailable(.macOS27Guests)
                == "This Mac doesn't install or run macOS 27, which needs macOS 26.6 or later.")
    }

    @Test func travelsWithTheHostCapacity() throws {
        let host = Self.host(Self.floor)
        let decoded = try JSONDecoder().decode(HostCapacity.self, from: JSONEncoder().encode(host))
        #expect(decoded.macOS == Self.floor)
        #expect(ResourceLimits(host: host, engine: .virtualization, requirements: nil).macOS == Self.floor)
    }

    // The engine table, less what the Mac's macOS or chip lacks.
    @Test func offersAppleVirtualizationsLinux3DAndSecureBootFromMacOS27() {
        for (macOS, offered) in [(Self.floor, false), (Self.macOS266, false), (Self.macOS27, true)] {
            let host = Self.host(macOS)
            #expect(host.offers(.acceleratedGraphics, engine: .virtualization, system: .linux) == offered)
            #expect(host.offers(.secureBoot, engine: .virtualization, system: .linux) == offered)
            #expect(host.offers(.acceleratedGraphics, engine: .hypervisor, system: .linux))
            #expect(host.offers(.secureBoot, engine: .hypervisor, system: .windows))
            #expect(!host.offers(.secureBoot, engine: .hypervisor, system: .linux))
            #expect(host.offers(.rosetta, engine: .virtualization, system: .linux))
        }
        #expect(
            !Self.host(Self.macOS27, nested: false).offers(.nestedVirtualization, engine: .hypervisor, system: .linux))
        #expect(Self.host(Self.floor).offers(.nestedVirtualization, engine: .virtualization, system: .linux))
    }

    @Test func aLinuxCreationSetsSecureBootOnlyWhereTheMacOffersIt() {
        #expect(!LinuxCreationPlan(engine: .virtualization, host: Self.host(Self.floor)).setsSecureBoot)
        #expect(LinuxCreationPlan(engine: .virtualization, host: Self.host(Self.macOS27)).setsSecureBoot)
        #expect(!LinuxCreationPlan(engine: .hypervisor, host: Self.host(Self.macOS27)).setsSecureBoot)
    }

    @Test func pngSignatureIsTheSpecificationsEightBytes() {
        #expect(PNGSignature.starts(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00])))
        #expect(!PNGSignature.starts(Data([0xFF, 0xD8, 0xFF, 0xE0])))
        #expect(!PNGSignature.starts(Data([0x89, 0x50, 0x4E, 0x47])))
        #expect(!PNGSignature.starts(Data()))
    }

    @Test func theMacsOwnAccessibilityPaneFollowsItsMacOS() {
        #expect(MacAccessibilityPane(host: Self.floor) == .accessibility)
        #expect(MacAccessibilityPane(host: Self.macOS266) == .accessibility)
        #expect(MacAccessibilityPane(host: Self.macOS27) == .deviceControlAndDataAccess)
    }
}

// ADR-0221: a macOS machine's unattended setup needs macOS 27 in the guest and on the Mac; macOS 27 guests need 26.6.
@Suite struct RestoreImageOnHostTests {
    static func image(_ version: String) -> RestoreImage {
        RestoreImage(
            url: URL(filePath: "/tmp/UniversalMac.ipsw"), build: "26A1", version: version, minimumCPUCount: 2,
            minimumMemorySize: 4 << 30)
    }

    @Test(arguments: [
        ("26.7", HostMacOSTests.floor, false), ("26.7", HostMacOSTests.macOS266, false),
        ("26.7", HostMacOSTests.macOS27, false), ("27.1", HostMacOSTests.floor, false),
        ("27.1", HostMacOSTests.macOS266, false), ("27.1", HostMacOSTests.macOS27, true),
    ])
    func providesAnAccountOnlyForMacOS27OnMacOS27(_ version: String, _ host: HostMacOS, _ provides: Bool) {
        #expect(Self.image(version).providesAccount(on: host) == provides)
    }

    @Test func refusesMacOS27BelowMacOS26Point6() {
        let refused = RestoreImageProblem.needsMacOS(MacOSVersion(26, 6))
        #expect(Self.image("27.1").problem(on: HostMacOSTests.floor) == refused)
        #expect(Self.image("27.1").problem(on: HostMacOSTests.macOS265) == refused)
        #expect(Self.image("27.1").problem(on: HostMacOSTests.macOS266) == nil)
        #expect(Self.image("26.7").problem(on: HostMacOSTests.floor) == nil)
        let explanation = refused.explanation(file: "UniversalMac.ipsw", creation: "mac")
        #expect(
            explanation.problem.description
                == "This Mac doesn't install or run macOS 27, which needs macOS 26.6 or later.")
        #expect(
            explanation.suggestion
                == "Update this Mac in System Settings > General > Software Update, or use an IPSW of an older macOS.")
    }
}

// ADR-0221: a Mac older than macOS 27 takes no device in any machine and keeps what each remembers.
@Suite struct USBOnHostTests {
    @Test func aMacBeforeMacOS27TakesNoDevice() throws {
        #expect(USBAvailability.on(HostMacOSTests.macOS27) == nil)
        let needs = try #require(USBAvailability.on(HostMacOSTests.floor))
        #expect(needs == .needsMacOS(MacOSVersion(27)))
        #expect(needs.sentence == "This Mac doesn't offer USB devices in machines, which needs macOS 27 or later.")
        let listing = USBDeviceListing.remembered([], machine: "vm", availability: needs)
        #expect(!listing.pointsToAccessoriesMenu)
    }

    @Test func roundTripsAsItsCase() throws {
        let needs = USBAvailability.needsMacOS(MacOSVersion(27))
        let data = try JSONEncoder().encode(needs)
        #expect(String(decoding: data, as: UTF8.self) == #"{"needsMacOS":{"minimum":"27.0"}}"#)
        #expect(try JSONDecoder().decode(USBAvailability.self, from: data) == needs)
        #expect(needs.encodedCase == .needsMacOS)
    }
}

// ADR-0221: on a Mac older than macOS 27, Apple Virtualization's Linux 3D and Secure Boot can go off and not on, and a
// request that asks for them is refused with the reason.
@Suite struct MacOS27SettingsTests {
    static func limits(_ macOS: HostMacOS) -> ResourceLimits {
        ResourceLimits(
            cpuCounts: 1...10, memorySizes: (1 << 30)...(16 << 30), hostProcessors: 12, hostMemory: 24 << 30,
            macOS: macOS)
    }

    static func linux(engine: VirtualMachineEngineKind) -> VirtualMachineSpec {
        let machine = MachineConfiguration(
            name: "vm", operatingSystem: .linux, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            display: DisplaySpec(width: 1920, height: 1080), account: GuestAccount(user: "me"), engine: engine)
        return machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
    }

    @Test func secureBootGoesOffAndNotOnBeforeMacOS27() throws {
        let spec = Self.linux(engine: .virtualization)
        #expect(throws: SecureBootError.needsMacOS) {
            try MachineSettingChange.secureBoot(true).validate(for: spec, limits: Self.limits(.floor))
        }
        try MachineSettingChange.secureBoot(false).validate(for: spec, limits: Self.limits(.floor))
        try MachineSettingChange.secureBoot(true).validate(for: spec, limits: Self.limits(HostMacOSTests.macOS27))
        #expect(
            SecureBootError.needsMacOS.description
                == "This Mac doesn't offer Secure Boot on Apple Virtualization, which needs macOS 27 or later.")
    }

    @Test func threeDGoesOffAndNotOnBeforeMacOS27OnAppleVirtualizationOnly() throws {
        let framework = Self.linux(engine: .virtualization)
        #expect(throws: AcceleratedGraphicsError.needsMacOS) {
            try MachineSettingChange.acceleratedGraphics(true).validate(for: framework, limits: Self.limits(.floor))
        }
        try MachineSettingChange.acceleratedGraphics(false).validate(for: framework, limits: Self.limits(.floor))
        try MachineSettingChange.acceleratedGraphics(true).validate(
            for: framework, limits: Self.limits(HostMacOSTests.macOS27))
        try MachineSettingChange.acceleratedGraphics(true).validate(
            for: Self.linux(engine: .hypervisor), limits: Self.limits(.floor))
    }

    // A desktop on Apple Virtualization hears that its own engine, the OSMates engine, has 3D (ADR-0223).
    @Test func aRequestFor3DOrSecureBootOnAppleVirtualizationNeedsMacOS27() throws {
        let debian = try #require(MachineTemplate.named("debian-13-desktop"))
        var request = MachineRequest(template: debian, name: "dev")
        request.password = "a password"
        request.engine = .virtualization
        request.acceleratedGraphics = true
        request.secureBoot = true
        let older = HostMacOSTests.host(.floor)
        let reasons = request.problems(template: debian, host: older).map(\.reason)
        #expect(reasons.contains(.needsMacOS(.linuxSecureBootOnVirtualization)))
        #expect(reasons.contains(.needsMacOSOnThisEngine(.linuxGraphicsOnVirtualization)))
        let newer = request.problems(template: debian, host: HostMacOSTests.host(HostMacOSTests.macOS27))
        #expect(
            !newer.contains {
                switch $0.reason {
                case .needsMacOS, .needsMacOSOnThisEngine: true
                default: false
                }
            })
    }
}
